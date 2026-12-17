import Foundation

/// The single source of truth for the AI panel.
///
/// One session owns one conversation at a time. The transcript, composer, status
/// strip and approval card all read from this object and are notified through
/// `onChange`; no second copy of message, tool or phase state exists.
///
/// Turn pipeline: conversation, user turn, model response, tool request,
/// permission decision, execution, tool result, follow-up response.
@MainActor
final class AgentSession {
 enum Change {
 case conversationList
 case transcript
 case streaming(itemID: String)
 case composer
 case draftText
 case phase
 case approval
 }

 private let store: AgentStore
 private let providerResolver: AgentProviderResolver
 private let modelClient: AgentModelClient
 private let promptEnhancer: AgentPromptEnhancer
 private let executor: AgentTerminalExecutor
 private let terminalLister: AgentTerminalSessionListing?

 private(set) var conversations: [AgentConversation] = []
 // Conversation switches explicitly reset enhancement. A didSet using oldValue
 // also retains the entire previous transcript on every nested stream mutation.
 private(set) var active: AgentConversation
 private(set) var modelChoices = AgentProviderResolver.ModelChoices()
 var availableModels: [AgentModelSelection] { modelChoices.models }
	/// How long an unanswered approval card may hold the turn before it is treated
	/// as a rejection.
	var approvalTimeoutSeconds: TimeInterval = 600
 private(set) var pendingApproval: AgentApprovalRequest?
 private(set) var terminals: [AgentTerminalSessionSummary] = []
 private(set) var legacyBackupNotice: String?

 private var historyObserver: NSObjectProtocol?
 private var turnPreferences = AppSettings()
 /// The UI describes the same snapshot used by an active turn.
 var permissionPreferences: AppSettings {
     isRunning ? turnPreferences : AppSettingsStore.shared.snapshot()
 }

 /// Look up a single target only when it is unambiguous. Never use the newly
 /// focused pane in place of the conversation's bound or in-flight terminal.
 var permissionScope: AgentPermissionScope {
     var target: (id: String, generation: UInt64)?
     if isRunning {
         if let frozen = turnTarget ?? attachedTargets.values.first {
             if attachedTargets.keys.contains(where: { $0 != frozen.runtimeID }) { return .multipleTerminals }
             target = (frozen.runtimeID, frozen.connectionGeneration)
         }
     } else {
         // As in captureTurnTargets, the primary uses the live listing while
         // explicit attachments must still match their original generation.
         if let id = active.boundRuntimeID, let primary = terminals.first(where: { $0.runtimeID == id }),
            unresolvedSavedTargetRequest == nil {
             target = (id, primary.connectionGeneration)
         }
         var multiple = false
         for chip in active.draftChips where chip.kind == .terminal {
             guard let id = chip.runtimeID, terminals.contains(where: {
                 $0.runtimeID == id && $0.connectionGeneration == chip.connectionGeneration
             }) else { return .staleAttachment }
             if let target, target.id != id { multiple = true }
             target = (id, chip.connectionGeneration)
         }
         if multiple { return .multipleTerminals }
     }
     guard let target else { return active.boundRuntimeID == nil ? .conversation : .unavailable }
     guard let pane = try? executor.resolver.resolveTerminalTarget(.runtimeID(target.id)),
           pane.runtimeID == target.id, pane.isAgentRuntimeConnected, pane.agentRuntimeGeneration == target.generation else {
         return .unavailable
     }
     return .terminal(pane.agentAutomationPolicy)
 }
 private var turnContextLimit = AIModelCapabilityConfiguration.defaultContextCharacterLimit
 private var turnToolCount = 0
 private var turnSettings: AssistantRuntimeSettingsSnapshot?
 private static func settings() -> AssistantRuntimeSettingsSnapshot? {
 try? AssistantRuntimeSettingsSnapshot.resolve(from: AssistantSettingsLiveStore.sharedIfAvailable())
 }
 private var wireMessages: [[String: Any]] = []
 private var terminalWaitDuration: TimeInterval = 0
 private(set) var turnTiming = AgentTurnTiming()
 private var toolCallBuffer: [Int: AgentModelClient.ToolCallAccumulator] = [:]
 private var inFlightTurn: Task<Void, Never>?
 private var turnTarget: AgentTerminalExecutor.Target?
 var savedSessionConnection: AgentSavedSessionConnection?
 private var newlyConnected: Set<String> = []
 private var canConnectSaved: Bool { savedSessionConnection != nil && newlyConnected.count < 8 }
 private var attachedTargets: [String: AgentTerminalExecutor.Target] = [:]
 private var commandsThatMustNotBeRetried: [String: Set<RetryKey>] = [:]
 private var failedFindOptionTargets: Set<String> = []
 // Keep the exact IDs until the provider responds to the request carrying
 // these results. A failed report must never trigger a command replay.
 private var pendingCommandReports: Set<String> = []

 /// Match whitespace-only retries without modifying the text sent to the shell.
 /// Keep quoted and escaped blanks, as well as line breaks in scripts, intact.
 private struct RetryKey: Hashable {
     let text: String

     init(_ command: String) {
         let line = command.trimmingCharacters(in: .newlines)
         guard !line.contains(where: \.isNewline) else { text = command; return }
         var key = ""
         var quote: Character?
         var escaped = false, pendingSpace = false
         for c in line {
             if !escaped, quote == nil, c == " " || c == "\t" {
                 pendingSpace = !key.isEmpty
                 continue
             }
             if pendingSpace { key.append(" "); pendingSpace = false }
             key.append(c)
             if escaped { escaped = false }
             else if c == "\\", quote != "'" { escaped = true }
             else if quote == c { quote = nil }
             else if quote == nil, c == "'" || c == "\"" { quote = c }
         }
         text = quote == nil && !escaped ? key : command
     }
 }
 private enum ApprovalOutcome { case approved, declined, expired }
 private var approvalContinuation: CheckedContinuation<ApprovalOutcome, Error>?

 var onChange: ((Change) -> Void)?

 init(store: AgentStore = .shared, providerResolver: AgentProviderResolver = AgentProviderResolver(), modelClient: AgentModelClient = AgentModelClient(), promptEnhancer: AgentPromptEnhancer = AgentPromptEnhancer(), terminalLister: AgentTerminalSessionListing? = nil, executorResolver: AgentTerminalResolving) {
 self.store = store
 self.providerResolver = providerResolver
 self.modelClient = modelClient
 self.promptEnhancer = promptEnhancer
 self.terminalLister = terminalLister
 self.executor = AgentTerminalExecutor(resolver: executorResolver)

 let settings = Self.settings()
 if let days = settings?.historyRetentionDays { store.removeHistory(before: Date().addingTimeInterval(-Double(days) * 86400)) }
 let loaded = store.loadAll().map { conversation in
 var conversation = conversation

 // Persisted conversations cannot own a live task after the panel is recreated.
 if conversation.phase.isActive { conversation.phase = .interrupted }
 for index in conversation.items.indices {
 if conversation.items[index].kind == .assistant {
 var filter = AgentVisibleResponse()
 let visible = filter.append(conversation.items[index].text) + filter.finish()
 if filter.sawProtocol {
 conversation.items[index].text = visible.isEmpty ? "模型返回了无效的工具调用。" : visible
 conversation.items[index].aborted = true
 }
 }

 if conversation.items[index].isStreaming {
 conversation.items[index].isStreaming = false
 conversation.items[index].aborted = true
 }
 switch conversation.items[index].tool?.status {
 case .awaitingApproval:
 conversation.items[index].tool?.status = .cancelled
 case .running:
 let connectionInterrupted = conversation.items[index].tool?.name == AgentToolCatalog.connectSaved
 conversation.items[index].tool?.status = .failure
 conversation.items[index].tool?.completionState = .unconfirmed
 conversation.items[index].tool?.errorMessage = connectionInterrupted
     ? "上次连接已中断，请重新连接目标终端。" : "上次会话已中断，未确认终端命令是否结束。"
 default: break
 }
 }
 return conversation
 }
 self.conversations = loaded
 if let first = loaded.first, Self.settings()?.restoreLastConversationEnabled != false {
 self.active = first
 } else {
 self.active = AgentConversation(isDraft: true)
 }
 if self.active.modelSelection == nil {
 self.active.modelSelection = providerResolver.defaultSelection()
 }
 refreshModels()
 let copied = store.preserveLegacyData()
 if copied.isEmpty == false {
 self.legacyBackupNotice = "已保留旧版 AI数据副本（\(copied.count)个文件），可在应用支持目录的 agent-v1/legacy-backup查看。"
 }
 self.terminals = terminalLister?.listAgentTerminalSessions() ?? []
 if settings?.restoreLastConversationEnabled == false, let current = terminals.first(where: { $0.isCurrent }) {
 active.boundRuntimeID = current.runtimeID
 active.savedSessionID = current.savedSessionID
 active.boundConnectionGeneration = current.connectionGeneration
 }
 restoreWireHistory()
 let observedStore = ObjectIdentifier(store)
 historyObserver = NotificationCenter.default.addObserver(forName: AgentStore.historyRemoved, object: nil, queue: .main) { [weak self] note in
 guard let source = note.object as? AgentStore, ObjectIdentifier(source) == observedStore,
       let ids = note.userInfo?["ids"] as? Set<String> else { return }
 MainActor.assumeIsolated {
 guard let self else { return }
 if ids.contains(self.active.id) {
     if self.isRunning { self.stop() }
     self.replaceWithNewConversation()
 }
 self.conversations.removeAll { ids.contains($0.id) }
 self.onChange?(.conversationList)
 }
 }
 }
 deinit { if let historyObserver { NotificationCenter.default.removeObserver(historyObserver) } }

 // MARK: - Queries

 var isRunning: Bool { return active.phase.isActive }

 func refreshTerminals(keepActiveConversation: String? = nil) {
 // A running turn keeps its frozen target even when the live list changes.
 terminals = terminalLister?.listAgentTerminalSessions() ?? []
 // A turn that is mid-flight owns its conversation. Refreshing the terminal list
 // must not fold it into a different chat, otherwise the tool card and its result
 // are written to a conversation the user is not looking at.
 if let keepActiveConversation, active.id == keepActiveConversation {
 return
 }
 syncActiveTerminal()
 }

 private var probingModels = Set<String>()

 func discoverSelectedModelIfNeeded() {
 guard let selected = active.modelSelection,
       let choice = availableModels.first(where: { $0.modelID == selected.modelID && $0.providerID == selected.providerID }),
       choice.supportedEfforts == nil || choice.supportsImages == nil,
       let resolved = try? providerResolver.resolve(selection: choice),
       DefaultAIModelCatalogLoader.cachedReasoning(resolved.provider, choice.modelID) == nil else { return }
 let key = choice.providerID + "/" + choice.modelID
 guard probingModels.insert(key).inserted else { return }
 Task { [weak self] in
 _ = await Task.detached(priority: .utility) {
 try? DefaultAIModelCatalogLoader().discoverReasoning(for: resolved.provider, modelID: choice.modelID, apiKey: resolved.apiKey)
 }.value
 self?.probingModels.remove(key)
 self?.refreshModels()
 }
 }

 func refreshModels() {
 modelChoices = providerResolver.modelChoices()
 if let current = active.modelSelection {
 if var choice = availableModels.first(where: { $0.providerID == current.providerID && $0.modelID == current.modelID }) {
 choice.reasoningEffort = current.reasoningEffort
 active.modelSelection = choice
 } else {
 if let fallback = providerResolver.defaultSelection() {
 active.modelSelection = fallback
 }
 }
 }
 onChange?(.composer)
 }

 // MARK: - Conversation lifecycle

 func startNewConversation() {
 guard !isRunning else { return }
 flushActive()
 replaceWithNewConversation()
 }

 private func replaceWithNewConversation() {
 resetEnhancement()
 let current = terminals.first(where: { $0.isCurrent })
 var fresh = AgentConversation(isDraft: true, boundRuntimeID: current?.runtimeID,
 boundConnectionGeneration: current?.connectionGeneration ?? 0)
 fresh.savedSessionID = current?.savedSessionID
 fresh.modelSelection = active.modelSelection ?? providerResolver.defaultSelection()
 fresh.permissionMode = active.permissionMode == .dangerFullAccess ? .supervised : active.permissionMode
 active = fresh
 restoreWireHistory()
 onChange?(.conversationList)
 onChange?(.transcript)
 onChange?(.composer)
 }

 /// Keeps one conversation per terminal. When the current terminal changes, the
 /// panel switches to that terminal's conversation instead of retargeting the
 /// existing one, so a draft or an in-flight question never jumps terminals.
 func syncActiveTerminal() {
 guard !isRunning else { return }
 let current = terminals.first(where: { $0.isCurrent })
 let runtimeID = current?.runtimeID
 let generation = current?.connectionGeneration ?? 0
 if let runtimeID, active.draftChips.contains(where: { $0.kind == .terminal && $0.runtimeID == runtimeID && $0.connectionGeneration == generation }) { return }
 guard active.boundRuntimeID != runtimeID else {
 if let key = current?.savedSessionID, active.savedSessionID != key { active.savedSessionID = key; store.save(active, immediately: true); upsertIntoList() }
 if active.boundConnectionGeneration != generation {
 active.boundConnectionGeneration = generation
 }
 return
 }
 resetEnhancement()
 flushActive()
 if let runtimeID,
 let existing = conversations.first(where: { $0.boundRuntimeID == runtimeID }) ?? conversations.filter({ current?.savedSessionID != nil && $0.savedSessionID == current?.savedSessionID }).max(by: { $0.updatedAt < $1.updatedAt }) {
 active = existing
 active.boundRuntimeID = runtimeID
 active.savedSessionID = current?.savedSessionID ?? existing.savedSessionID
 active.boundConnectionGeneration = generation
 } else {
 var fresh = AgentConversation(
 isDraft: true,
 boundRuntimeID: runtimeID,
 boundConnectionGeneration: generation)
 fresh.savedSessionID = current?.savedSessionID
 fresh.modelSelection = active.modelSelection ?? providerResolver.defaultSelection()
 fresh.permissionMode = active.permissionMode == .dangerFullAccess ? .supervised : active.permissionMode
 active = fresh
 // Register the conversation against this terminal so switching back finds it;
 // flushActive() skips empty drafts and would otherwise never list it.
 if let runtimeID,
 conversations.contains(where: { $0.id == fresh.id }) == false {
 fresh.boundRuntimeID = runtimeID
 conversations.insert(fresh, at:0)
 }
 }
 restoreWireHistory()
 onChange?(.conversationList)
 onChange?(.transcript)
 onChange?(.composer)
 }

 /// The conversation belonging to the current terminal, if it exists.
 var activeTerminalRuntimeID: String? { active.boundRuntimeID }

 var activeTerminalTitle: String? {
 if isRunning { return turnTarget?.title }
 return terminals.first { $0.runtimeID == active.boundRuntimeID }?.title
 }

	/// Switches the panel to the conversation belonging to `runtimeID`, creating
	/// and binding one when that terminal has no chat yet. Refuses while a turn is
	/// running so an in-flight question cannot be moved to another terminal.
	func selectTerminal(runtimeID: String) {
		if active.boundRuntimeID == runtimeID { return }
		if isRunning { return }
		resetEnhancement()
		flushActive()
		if let existing = conversations.first(where: { $0.boundRuntimeID == runtimeID }) {
			active = existing
		} else {
			var fresh = AgentConversation(
				isDraft: true,
				boundRuntimeID: runtimeID,
				boundConnectionGeneration:
					terminals.first(where: { $0.runtimeID == runtimeID })?.connectionGeneration ?? 0)
			fresh.modelSelection = providerResolver.defaultSelection()
			fresh.permissionMode = active.permissionMode == .dangerFullAccess ? .supervised : active.permissionMode
			active = fresh
			conversations.insert(fresh, at:0)
		}
		restoreWireHistory()
		onChange?(.conversationList)
		onChange?(.transcript)
		onChange?(.composer)
	}
 func select(_ conversation: AgentConversation) {
 if isRunning || conversation.id == active.id { return }
 resetEnhancement()
 flushActive()
 active = conversation
 restoreWireHistory()
 onChange?(.conversationList)
 onChange?(.transcript)
 onChange?(.composer)
 }

 func delete(_ conversationID: String) {
 if active.id == conversationID, active.phase.isActive {
 stop()
 }
 store.delete(id: conversationID)
 conversations.removeAll { $0.id == conversationID }
 if active.id == conversationID {
 replaceWithNewConversation()
 return
 }
 onChange?(.conversationList)
 }

 func rename(_ conversationID: String, to title: String) {
 let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
 if let index = conversations.firstIndex(where: { $0.id == conversationID }) {
 conversations[index].title = trimmed
 store.save(conversations[index], immediately: true)
 }
 if active.id == conversationID {
 active.title = trimmed
 }
 onChange?(.conversationList)
 }

 func flushActive() {
 if active.isDraft, active.items.isEmpty, active.draftText.isEmpty, active.draftChips.isEmpty {
 return
 }
 active.isDraft = false
 store.save(active, immediately: true)
 upsertIntoList()
 }

 // MARK: - Composer

 func updateDraft(_ text: String) {
 if active.draftText == text { return }
 resetEnhancement()
 active.draftText = text
 store.save(active)
 onChange?(.draftText)
 }

 func setModel(_ selection: AgentModelSelection) {
 active.modelSelection = selection
 store.save(active, immediately: true)
 upsertIntoList()
 onChange?(.composer)
 }

 func setPermissionMode(_ mode: AgentPermissionMode) {
 guard !isRunning else { return }
 active.permissionMode = mode
 store.save(active, immediately: true)
 upsertIntoList()
 onChange?(.composer)
 }

 /// Explicit references stay visible in this chat until removed. Merely listing
 /// terminals, or reading an old message, never grants access to another pane.
 func canAttachTerminal(runtimeID: String) -> Bool {
     !isRunning && (runtimeID != active.boundRuntimeID || unresolvedSavedTargetRequest != nil)
 }

 func attachTerminal(runtimeID: String) {
     guard canAttachTerminal(runtimeID: runtimeID), let terminal = terminals.first(where: { $0.runtimeID == runtimeID }) else { return }
     active.draftChips.removeAll { $0.kind == .terminal && $0.runtimeID == runtimeID }
     addContextChip(AgentContextChip(kind: .terminal, label: terminal.title, detail: terminal.currentDirectory,
         uri: "terminal://" + runtimeID, runtimeID: runtimeID, connectionGeneration: terminal.connectionGeneration))
 }

 func addContextChip(_ chip: AgentContextChip) {
 if active.draftChips.contains(where: { $0.uri == chip.uri }) { return }
 active.draftChips.append(chip)
 store.save(active)
 onChange?(.composer)
 }

 var onAttachmentError: ((String) -> Void)?
 func attachImage(_ data: Data) {
 let numbers = active.draftChips.compactMap { $0.imageNumber }
 guard numbers.count < 4 else { onAttachmentError?("每条消息最多可添加四张图片。"); return }
 do {
 let directory = store.rootDirectory.appendingPathComponent("images").appendingPathComponent(active.id)
 let next = max(numbers.max() ?? 0, active.lastDraftImageNumber ?? 0) + 1
 let chip = try AgentImages.save(data, in: directory, number: next)
 active.lastDraftImageNumber = next
 addContextChip(chip)
 } catch { onAttachmentError?("无法读取或保存图片。") }
 }

 func removeContextChip(_ id: String) {
 if let url = active.draftChips.first(where: { $0.id == id })?.imageFile { try? FileManager.default.removeItem(at: url) }
 active.draftChips.removeAll { $0.id == id }
 store.save(active)
 onChange?(.composer)
 }

 // MARK: - Send

 func send() {
 if isRunning { return }
 let text = active.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
 let chips = active.draftChips
 if text.isEmpty && chips.allSatisfy({ $0.kind == .terminal }) { return }
 let images = chips.filter { $0.imageNumber != nil }
 if !images.isEmpty, let selected = active.modelSelection,
 availableModels.first(where: { $0.providerID == selected.providerID && $0.modelID == selected.modelID })?.supportsImages == false {
 onAttachmentError?("当前模型不支持图片输入。请选择支持图片的模型后发送。")
 return
 }
 let prompt = Self.promptText(text: text, chips: chips.filter { $0.imageNumber == nil })
 let content: Any
 do { content = try AgentImages.content(text: prompt, images: images) }
 catch { onAttachmentError?("无法读取附件，请移除后重新添加。"); return }
 guard captureTurnTargets(chips) else { return }
 resetEnhancement()
 turnToolCount = 0
 newlyConnected.removeAll()
 turnSettings = Self.settings()
 turnPreferences = AppSettingsStore.shared.snapshot()
 terminalWaitDuration = 0
 turnTiming = AgentTurnTiming(sendAt: AgentClock.now())
 var item = AgentItem(kind: .user, text: text.isEmpty ? images.map { $0.label }.joined(separator: "、") : text)
 let references = chips.filter { $0.imageNumber == nil }
 item.contextChips = references.isEmpty ? nil : references
 item.images = images.isEmpty ? nil : images
 if active.isDraft {
 active.isDraft = false
 if turnSettings?.localAutoTitleEnabled != false { active.title = AgentSession.derivedTitle(from: text) }
 }
 active.items.append(item)
 active.draftText = ""
 active.draftChips = chips.filter { $0.kind == .terminal }
 active.lastDraftImageNumber = nil
 active.phase = .preparing
 active.updatedAt = Date()
 store.save(active, immediately: true)
 upsertIntoList()
 onChange?(.transcript)
 onChange?(.composer)
 onChange?(.conversationList)

 wireMessages.append(["role": "user", "content": content])
 startTurn()
 }

 /// Builds the user message from typed text plus structured context. Referenced
 /// resources carry their URI and any frozen inline body, so a later terminal
 /// switch cannot rewrite what was already sent.
 static func promptText(text: String, chips: [AgentContextChip]) -> String {
 if chips.isEmpty { return text }
 var sections: [String] = []
 if text.isEmpty == false { sections.append(text) }
 for chip in chips {
 var line = "- \(chip.kind.rawValue)：\(chip.label) [\(chip.uri)]"
 if let detail = chip.detail, detail.isEmpty == false {
 line += "范围：\(detail)"
 }
 if let payload = chip.payload, payload.isEmpty == false {
 line += "\n```\n\(payload)\n```"
 } else {
 line += "（仅引用，需要时请用工具读取）"
 }
 sections.append(line)
 }
 return sections.joined(separator: "\n\n")
 }

 static func derivedTitle(from text: String) -> String {
 let firstLine = text.split(separator: "\n").first.map(String.init) ?? text
 let trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
 if trimmed.count > 28 {
 return String(trimmed.prefix(28))
 }
 return trimmed
 }

 // MARK: - Testing seam

 /// Runs one tool call through the same path the model uses, so a test can cover
 /// the permission decision, the approval hand-off and the executor without a
 /// network round trip.
 var lastToolTestError: String?

 func runToolForTesting(name: String, arguments: String, permission: AgentPermissionMode, repeating: Bool = false, followUpArguments: String? = nil) async -> Bool {
 commandsThatMustNotBeRetried.removeAll()
 failedFindOptionTargets.removeAll()
 pendingCommandReports.removeAll()
 active.permissionMode = permission
 // The executor resolves through the same list the UI shows, so seed it with the
 // stubbed target before running the call.
 terminals = [AgentTerminalSessionSummary(
 runtimeID: "t1",
 connectionGeneration:0,
 title: "test",
 kind: "local",
 environment: "",
 isCurrent: true,
 currentDirectory: nil,
 subtitle: nil)]
 turnTarget = AgentTerminalExecutor.Target(runtimeID: "t1", connectionGeneration: 1, title: "test")
 let call = AgentModelClient.ToolCallAccumulator(id: "call_test", name: name, arguments: arguments)
 var calls = [call]
 if repeating {
 var duplicate = call
 duplicate.id = "call_duplicate"
 calls.append(duplicate)
 }
 if let followUpArguments {
 calls.append(.init(id: "call_followup", name: name, arguments: followUpArguments))
 }
 let before = active.items.count
 do {
 _ = try await applyToolCalls(calls, conversationID: active.id)
 } catch {
 lastToolTestError = String(describing: error)
 return false
 }
 return active.items.count > before
 }

 // MARK: - Turn loop

 // Every tool reply belongs to the provider that requested the operation.
 // Hold this only on the running task, never in the saved conversation.
 private struct TurnModel {
     let resolved: AgentProviderResolver.Resolved
     let reasoningEffort: String?
 }

 private func startTurn() {
 inFlightTurn = nil
 commandsThatMustNotBeRetried.removeAll()
 failedFindOptionTargets.removeAll()
 pendingCommandReports.removeAll()
 let conversationID = active.id
 let selection = active.modelSelection
 let turn = Task { [weak self] in
 guard let self else { return }
 do {
 try Task.checkCancellation()
 let resolved = try providerResolver.resolve(selection: selection)
 let model = TurnModel(resolved: resolved, reasoningEffort: selection?.reasoningEffort)
 try await self.requestModel(turnIndex: 0, conversationID: conversationID, model: model)
 } catch is CancellationError {
 return
 } catch let failure as AgentProviderResolver.Failure {
 self.failTurn(AgentRunError.transport(failure.description))
 } catch {
 guard !Task.isCancelled else { return }
 self.failTurn(error)
 }
 }
 inFlightTurn = turn
 }

 private var remainingTurnTime: TimeInterval {
 let elapsed = turnTiming.sendAt.map { AgentClock.now() - $0 } ?? 0
 return Double(turnSettings?.maxEffectiveMinutes ?? 30) * 60 - elapsed + terminalWaitDuration
 }

 private func checkTurnDeadline() throws {
 if remainingTurnTime <= 0 {
 throw AgentRunError.transport("本轮已达到设置中的执行时长上限。")
 }
 }

 private func requestModel(turnIndex: Int, conversationID: String, model: TurnModel, mode: AgentRequestBudget.Mode = .standard, retryProtocol: Bool = false) async throws {
 try checkTurnDeadline()
 let invocationLimit = max(1, turnSettings?.maxModelInvocations ?? 40)
 guard turnIndex < invocationLimit else { throw AgentRunError.transport("已达到设置中的模型调用次数上限。") }
 let lastInvocation = turnIndex == invocationLimit - 1
 let requestMode: AgentRequestBudget.Mode = lastInvocation && mode == .standard ? .summary : mode
 if Task.isCancelled { throw CancellationError() }

 let resolved = model.resolved

 active.phase = turnIndex == 0 ? .modelRequesting : .toolResultReporting
 onChange?(.phase)

 let placeholderID = UUID().uuidString
 let cached = DefaultAIModelCatalogLoader.cachedReasoning(resolved.provider, resolved.model.id)
 let supportedEfforts = resolved.model.capabilities.supportedReasoningEfforts ?? cached?.supportedReasoningEfforts
 turnContextLimit = resolved.model.capabilities.effectiveContextCharacterLimit
 let retryHint = retryProtocol ? "上一条回复没有可用正文或结构化工具调用，未执行任何操作。继续当前任务；需要工具时使用接口的 tool_calls，禁止在正文输出 DSML。工具不可用时说明实际进度和阻塞原因。" : ""
 let input = try buildWireRequest(mode: requestMode, retryHint: retryHint)
 try AgentRequestBudget.validateReports(pendingCommandReports, in: input.messages)
 let finishWithSummary = input.summaryOnly
 let request = AgentModelClient.Request(
 baseURL: resolved.baseURL,
 apiKey: resolved.apiKey,
 modelID: resolved.model.id,
 messages: input.messages,
 tools: input.tools,
 temperature: nil,
 maxTokens: nil,
 reasoningEffort: model.reasoningEffort.flatMap { effort in
 supportedEfforts?.contains(where: { $0.rawValue == effort }) == true ? effort : nil
 },
 thinkingCapability: resolved.model.capabilities.supportsThinking ?? cached?.supportsThinking,
 timeout: TimeInterval(resolved.provider.requestTimeoutSeconds)
 )

 var placeholder = AgentItem(id: placeholderID, kind: .assistant, isStreaming: true)
 placeholder.thinkingRequested = request.requestsThinking
 active.items.append(placeholder)
 let itemIndex = active.items.count - 1
 onChange?(.transcript)
 toolCallBuffer = [:]

 var visibleStream = AgentVisibleResponse()
 let itemID = placeholderID
 let result: Result<[AgentModelClient.ToolCallAccumulator], Error> = await withCheckedContinuation { continuation in
 turnTiming.requestAt = AgentClock.now()
 modelClient.stream(request, onEvent: { [weak self] event in
 guard let self else { return }
 guard self.active.id == conversationID,
 self.active.items.indices.contains(itemIndex),
 self.active.items[itemIndex].id == itemID,
 self.active.items[itemIndex].isStreaming else { return }
 switch event {
 case .firstByte:
 if self.turnTiming.firstByteAt == nil {
 self.turnTiming.firstByteAt = AgentClock.now()
 }
 case .textDelta(let fragment):
 let delta = visibleStream.append(fragment)
 guard !delta.isEmpty else { return }
 if self.turnTiming.firstVisibleTextAt == nil {
 self.turnTiming.firstVisibleTextAt = AgentClock.now()
 }
 if self.active.phase != .answering {
 self.active.phase = .answering
 self.onChange?(.phase)
 }
 if itemIndex < self.active.items.count {
 self.active.items[itemIndex].text += delta
 }
 self.onChange?(.streaming(itemID: itemID))
 case .reasoningDelta(let delta):
 if self.active.phase != .thinking {
 self.active.phase = .thinking
 self.onChange?(.phase)
 }
 if itemIndex < self.active.items.count {
 self.active.items[itemIndex].reasoning += delta
 }
 self.onChange?(.streaming(itemID: itemID))
 case .toolCall(let index, let id, let name, let delta):
 var call = self.toolCallBuffer[index] ?? AgentModelClient.ToolCallAccumulator()
 if let id, id.isEmpty == false { call.id = id }
 if let name, name.isEmpty == false { call.name = name }
 call.arguments += delta
 self.toolCallBuffer[index] = call
 }
 }, onCompletion: { completion in
 continuation.resume(returning: completion)
 })
 }

 try Task.checkCancellation()
 active.items[itemIndex].text += visibleStream.finish()
 let responseReasoning = active.items[itemIndex].reasoning
 let responseText = active.items[itemIndex].text
 if itemIndex < active.items.count {
 active.items[itemIndex].isStreaming = false
 let isEmpty = active.items[itemIndex].text.isEmpty && active.items[itemIndex].reasoning.isEmpty
 if isEmpty {
 active.items.remove(at: itemIndex)
 }
 }
 // A reply rejected by the protocol may already have streamed visible
 // prose. Keep it marked as interrupted and out of restored history.
 func discardReply() {
 if active.items.indices.contains(itemIndex), active.items[itemIndex].id == itemID {
 active.items[itemIndex].aborted = true
 }
 }
 let calls: [AgentModelClient.ToolCallAccumulator]
 switch result {
 case .failure(let error):
 discardReply()
 throw error
 case .success(let payload):
 if payload.isEmpty {
 calls = toolCallBuffer.keys.sorted().compactMap { toolCallBuffer[$0] }
 } else {
 calls = payload
 }
 }

 if Task.isCancelled { throw CancellationError() }
 do {
 try Self.validateSummaryResponse(summaryOnly: finishWithSummary, hasToolCalls: !calls.isEmpty)
 } catch {
 discardReply()
 throw error
 }
 if calls.isEmpty && (visibleStream.sawProtocol || responseText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
 discardReply()
 onChange?(.transcript)
 if turnIndex + 1 < invocationLimit {
 try await requestModel(turnIndex: turnIndex + 1, conversationID: conversationID, model: model, mode: input.mode, retryProtocol: true)
 return
 }
 throw AgentRunError.transport("模型调用次数已达本轮上限，最后一次回复没有可用内容。任务完成情况尚未确认。")
 }
 // An empty/protocol-only response may trigger another request. Keep the
 // reports protected through that retry, including a failed retry.
 pendingCommandReports.removeAll()
 if calls.isEmpty {
 if input.mode == .budgetSummary { active.items[itemIndex].endedForBudget = true }
 wireMessages.append(Self.assistantReply(active.items[itemIndex]))
 finishTurn(phase: input.mode == .budgetSummary ? .interrupted : .completed)
 return
 }
 onChange?(.transcript)
 let summarize = try await applyToolCalls(calls, conversationID: conversationID, responseText: responseText, reasoning: responseReasoning)
 try await requestModel(turnIndex: turnIndex + 1, conversationID: conversationID, model: model, mode: summarize ? .summary : .standard)
 }

 static func validateSummaryResponse(summaryOnly: Bool, hasToolCalls: Bool) throws {
 guard !summaryOnly || !hasToolCalls else {
 throw AgentRunError.transport("模型在总结阶段仍请求执行工具。该步骤未执行，任务完成情况尚未确认。")
 }
 }

 func applyToolCalls(_ calls: [AgentModelClient.ToolCallAccumulator], conversationID: String, responseText: String = "", reasoning: String = "") async throws -> Bool {
 guard conversationID == active.id else { throw CancellationError() }
 var assistantMessage: [String: Any] = ["role": "assistant", "content": NSNull()]
 if !reasoning.isEmpty { assistantMessage["reasoning_content"] = reasoning }
 if !responseText.isEmpty {
 assistantMessage["content"] = responseText
 }
 // The provider may omit IDs on multiple turns. Assign once and keep the
 // same identifier in the request, the result and the transcript.
 var calls = calls
 var usedIDs = Set(wireMessages.compactMap { $0["tool_call_id"] as? String })
 for index in calls.indices {
     if calls[index].id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !usedIDs.insert(calls[index].id).inserted {
         calls[index].id = "call_" + UUID().uuidString
         usedIDs.insert(calls[index].id)
     }
 }
 var wireCalls: [[String: Any]] = []
 for call in calls {
 wireCalls.append([
 "id": call.id,
 "type": "function",
 "function": ["name": call.name, "arguments": call.arguments]
 ])
 }
 assistantMessage["tool_calls"] = wireCalls
 if calls.contains(where: { [AgentToolCatalog.terminalCommand, AgentToolCatalog.configurationPrepare,
                             AgentToolCatalog.configurationWrite].contains($0.name) }),
    let user = wireMessages.last(where: { $0["role"] as? String == "user" }),
    !AgentRequestBudget.canReport(user: user, assistant: assistantMessage, system: systemInstructions, limit: turnContextLimit) {
     throw AgentRunError.transport("当前请求预算不足以回传这批命令的结果，本批未执行。请减少单次任务内容或提高上下文字符上限。")
 }
 wireMessages.append(assistantMessage)

 var finishWithSummary = false
 for call in calls {
 try checkTurnDeadline()
 if Task.isCancelled { throw CancellationError() }
 let callID = call.id
 let definition = AgentToolCatalog.definition(named: call.name)
 let title = definition?.title ?? call.name
 let command: String?
 switch call.name {
 case AgentToolCatalog.configurationWrite: command = AgentConfigurationWrite.command(arguments: call.arguments)
 case AgentToolCatalog.configurationPrepare: command = AgentConfigurationWrite.prepare(arguments: call.arguments)
 default: command = AgentToolCatalog.command(fromArguments: call.arguments)
 }
 var invocation = AgentToolInvocation(
 id: callID,
 name: call.name,
 title: title,
 argumentsJSON: call.arguments,
 command: command
 )

 invocation.recordingScope = turnSettings?.terminalRecordingScope ?? "bounded"
 turnToolCount += 1
 if turnToolCount > (turnSettings?.maxToolSteps ?? 40) { finishWithSummary = true }
 if finishWithSummary {
 let message = "本轮已停止，未执行。请根据已获取的输出答复用户。"
 wireMessages.append(AgentSession.toolMessage(callID: callID, content: message, status: .rejected))
 continue
 }

 if definition == nil {
 let message = "未知工具：\(call.name)"
 appendToolResult(invocation: invocation, output: message, status: .failure)
 wireMessages.append(AgentSession.toolMessage(callID: callID, content: message))
 continue
 }

 if call.name == AgentToolCatalog.connectSaved {
     guard canConnectSaved, let connection = savedSessionConnection else {
         let message = "本轮没有待连接的会话。"
         appendToolResult(invocation: invocation, output: message, status: .rejected)
         wireMessages.append(Self.toolMessage(callID: callID, content: message, status: .rejected))
         finishWithSummary = true
         continue
     }
     let latest = active.items.last(where: { $0.kind == .user })?.text ?? ""
     let records: [AgentSavedDestination]
     do {
         records = try connection.destinations()
     } catch {
         let message = "无法读取已保存的会话，请重试。"
         appendToolResult(invocation: invocation, output: message, status: .failure)
         wireMessages.append(Self.toolMessage(callID: callID, content: message))
         finishWithSummary = true
         continue
     }
     let args = (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) as? [String: Any]
     let selector = (args?["destination"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
     var matches: [AgentSavedDestination] = []
     if args?.isEmpty == true || (args?.count == 1 && selector?.isEmpty == false) {
         if !AgentSavedDestination.refersOnlyToPreviousTarget(latest) {
             matches = AgentSavedDestination.matches(in: latest, among: records, selector: selector)
         } else if active.draftChips.allSatisfy({ $0.kind != .terminal }) {
             // Select the user's evidence first. A model repeating the target
             // name must resolve against exactly the same request as {}.
             if let request = unresolvedSavedTargetRequest {
                 matches = AgentSavedDestination.matches(in: request, among: records, selector: selector)
             } else if let id = active.savedSessionID {
                 matches = records.filter { $0.id == id && $0.accepts(selector: selector) }
             } else if let prior = active.items.reversed().first(where: {
                 $0.kind == .user && !AgentSavedDestination.refersOnlyToPreviousTarget($0.text)
             }) {
                 matches = AgentSavedDestination.matches(in: prior.text, among: records, selector: selector)
             }
         }
     }
     guard matches.count == 1, let match = matches.first else {
         let message = matches.isEmpty ? "未找到对应的已保存会话，请用户提供会话名称或地址。" :
             "匹配到多个会话，请用户明确名称、地址或会话 ID：" + matches.prefix(8).map { "\($0.name)（\($0.host):\($0.port)，ID \($0.id)）" }.joined(separator: "、")
         appendToolResult(invocation: invocation, output: message, status: .failure)
         wireMessages.append(Self.toolMessage(callID: callID, content: message))
         finishWithSummary = true
         continue
     }
     invocation.status = .running
     invocation.startedAt = Date()
     active.items.append(AgentItem(kind: .tool, tool: invocation))
     active.phase = .waitingUserInput
     store.save(active, immediately: true)
     onChange?(.transcript)
     onChange?(.phase)
     let waitingSince = AgentClock.now()
     do {
         let live = try await connection.open(match)
         try Task.checkCancellation()
         guard active.id == conversationID, live.savedSessionID == match.id else { throw AgentRunError.transport("会话目标已变化。") }
         let target = AgentTerminalExecutor.Target(runtimeID: live.runtimeID, connectionGeneration: live.connectionGeneration, title: live.title)
         if let primary = turnTarget, primary.runtimeID != live.runtimeID {
             attachedTargets[live.runtimeID] = target
             active.draftChips.removeAll { $0.kind == .terminal && $0.runtimeID == live.runtimeID }
             active.draftChips.append(.init(kind: .terminal, label: live.title, uri: "terminal://" + live.runtimeID,
                                            runtimeID: live.runtimeID, connectionGeneration: live.connectionGeneration))
         } else {
             turnTarget = target
             active.boundRuntimeID = live.runtimeID
             active.boundConnectionGeneration = live.connectionGeneration
             active.savedSessionID = match.id
         }
         newlyConnected.insert(match.id)
         invocation.connectionGeneration = live.connectionGeneration
         terminalWaitDuration += AgentClock.now() - waitingSince
         invocation.runtimeID = live.runtimeID
         invocation.terminalTitle = live.title
         let message = "已连接 " + live.title + "，terminal_id=" + live.runtimeID + "。多个终端时必须显式指定 ID。"
         appendToolResult(invocation: invocation, output: message, status: .success)
         wireMessages.append(Self.toolMessage(callID: callID, content: message, status: .success))
         onChange?(.composer)
     } catch {
         try Task.checkCancellation()
         let message = error is CancellationError ? "用户已取消登录，未执行后续操作。" : "会话连接未完成，未执行后续操作。"
         appendToolResult(invocation: invocation, output: message, status: .failure)
         throw AgentRunError.transport(message)
     }
     continue
 }

 if call.name == AgentToolCatalog.listTerminals {
 refreshTerminals(keepActiveConversation: conversationID)
 var lines: [String] = []
 for terminal in terminals where targetForTurn(requestedID: terminal.runtimeID)?.connectionGeneration == terminal.connectionGeneration {
 lines.append("\(terminal.runtimeID)\t\(terminal.title)\t\(terminal.currentDirectory ?? "")")
 }
 let body = lines.isEmpty ? "没有可用的终端会话" : lines.joined(separator: "\n")
 appendToolResult(invocation: invocation, output: body, status: .success)
 wireMessages.append(AgentSession.toolMessage(callID: callID, content: body, status: .success))
 continue
 }

 let requestedID: String?
 do {
     requestedID = try AgentToolCatalog.terminalID(fromArguments: call.arguments)
 } catch {
     let message = "终端工具参数无效。请使用本轮列出的 terminal_id。"
     appendToolResult(invocation: invocation, output: message, status: .failure)
     wireMessages.append(Self.toolMessage(callID: callID, content: message))
     continue
 }
 if requestedID == nil && needsExplicitTerminalID {
     let message = "本轮有多个终端，请在工具参数中明确指定 terminal_id。"
     appendToolResult(invocation: invocation, output: message, status: .failure)
     wireMessages.append(Self.toolMessage(callID: callID, content: message))
     continue
 }
 if call.name == AgentToolCatalog.getTerminalOutput {
 if let target = targetForTurn(requestedID: requestedID),
 let pane = try? executor.resolver.resolveTerminalTarget(.runtimeID(target.runtimeID)),
 pane.isAgentRuntimeConnected, !pane.isSensitiveInputProtectionActive, !pane.isAwaitingSensitiveInput, pane.agentRuntimeGeneration == target.connectionGeneration {
 invocation.terminalTitle = target.title
 invocation.runtimeID = target.runtimeID
 invocation.connectionGeneration = target.connectionGeneration
 let body = terminalContext(pane.agentTerminalOutputTranscript)
 appendToolResult(invocation: invocation, output: body, status: .success)
 wireMessages.append(AgentSession.toolMessage(callID: callID, content: "[终端：\(target.title)，\(target.runtimeID)]\n" + body, status: .success))
 } else {
 let message = "该终端未附加到本轮，或连接已变化。请重新选择终端后发送。"
 appendToolResult(invocation: invocation, output: message, status: .failure)
 wireMessages.append(AgentSession.toolMessage(callID: callID, content: message))
 }
 continue
 }

 guard let target = targetForTurn(requestedID: requestedID) else {
 let message = "工具目标与本轮绑定的终端不一致。请选择目标终端后重新发送。"
 appendToolResult(invocation: invocation, output: message, status: .failure)
 wireMessages.append(AgentSession.toolMessage(callID: callID, content: message))
 continue
 }
 invocation.terminalTitle = target.title
 invocation.runtimeID = target.runtimeID
 invocation.connectionGeneration = target.connectionGeneration
 func rejectByPolicy(_ reason: String) {
     if let command { commandsThatMustNotBeRetried[target.runtimeID, default: []].insert(RetryKey(command)) }
     appendToolResult(invocation: invocation, output: reason, status: .rejected, rejection: .policy)
     wireMessages.append(AgentSession.toolMessage(callID: callID, content: "调用被拒绝：\(reason)", status: .rejected))
 }
 if call.name == AgentToolCatalog.terminalCommand, failedFindOptionTargets.contains(target.runtimeID),
    let command, AgentCommandResult.joinedFindOption(in: command) {
     let message = "未执行。上一条命令已报告同类错误。" + AgentCommandResult.findOptionHint
     appendToolResult(invocation: invocation, output: message, status: .rejected, rejection: .duplicate)
     wireMessages.append(Self.toolMessage(callID: callID, content: message, status: .rejected))
     continue
 }
 if let command = invocation.command, commandsThatMustNotBeRetried[target.runtimeID]?.contains(RetryKey(command)) == true {
 let message = "已阻止重复执行。请依据上一条结果继续。用户已拒绝的操作不得换写法重试。"
 appendToolResult(invocation: invocation, output: message, status: .rejected, rejection: .duplicate)
 wireMessages.append(AgentSession.toolMessage(callID: callID, content: message, status: .rejected))
 continue
 }
 guard let pane = try? executor.resolver.resolveTerminalTarget(.runtimeID(target.runtimeID)),
 pane.isAgentRuntimeConnected, pane.agentRuntimeGeneration == target.connectionGeneration else {
 let message = "目标终端已断开或重新连接，请重新发起请求。"
 appendToolResult(invocation: invocation, output: message, status: .failure)
 wireMessages.append(AgentSession.toolMessage(callID: callID, content: message))
 continue
 }
 if call.name == AgentToolCatalog.terminalCommand, let command = invocation.command,
    AgentConfigurationWrite.requiresStaging(command) {
 let reason = active.permissionMode == .dangerFullAccess ? AgentToolCatalog.manualConfigurationMessage : "写入配置请先调用 prepare_configuration_file，编辑返回的 draft，再调用 install_configuration_file。该工具会备份已有文件，目标不存在时直接创建。"
 rejectByPolicy(reason)
 continue
 }
 let decision = AgentPermissionPolicy.decide(invocation: invocation, mode: active.permissionMode, automation: pane.agentAutomationPolicy, preferences: turnPreferences)
 switch decision {
 case .allow:
 try await execute(invocation: invocation, callID: callID, target: target)
 case .deny(let reason):
 rejectByPolicy(reason)
 case .ask(var request):
 request.targetTitle = target.title
 request.commandPurpose = AgentToolCatalog.commandPurpose(fromArguments: call.arguments)
 invocation.status = .awaitingApproval
 active.items.append(AgentItem(kind: .tool, tool: invocation))
 onChange?(.transcript)
 let outcome = try await requestApproval(request)
 try Task.checkCancellation()
 switch outcome {
 case .approved:
 // Terminal restrictions can change while the approval card is visible.
 if let restriction = AgentPermissionPolicy.terminalRestriction(pane.agentAutomationPolicy) {
     rejectByPolicy(restriction)
     continue
 }
 try await execute(invocation: invocation, callID: callID, target: target)
 case .declined, .expired:
 if let command { commandsThatMustNotBeRetried[target.runtimeID, default: []].insert(RetryKey(command)) }
 let message = outcome == .expired ? "审批已超时，命令没有执行。" : "用户拒绝了本次执行"
 appendToolResult(invocation: invocation, output: message, status: .rejected, rejection: outcome == .expired ? .timeout : .user)
 wireMessages.append(AgentSession.toolMessage(callID: callID, content: message, status: .rejected))
 }
 }
 }

 if Task.isCancelled { throw CancellationError() }
 return finishWithSummary
 }

 private func execute(invocation: AgentToolInvocation, callID: String, target: AgentTerminalExecutor.Target) async throws {
 try Task.checkCancellation()
 var tool = invocation
 tool.status = .running
 tool.startedAt = Date()
 var item = AgentItem(kind: .tool, tool: tool)
 if let index = active.items.lastIndex(where: { $0.tool?.id == callID && $0.tool?.status == .awaitingApproval }) {
 item.id = active.items[index].id
 active.items[index] = item
 } else {
 active.items.append(item)
 }
 let itemID = item.id
 active.phase = .toolExecuting
 onChange?(.transcript)
 onChange?(.phase)

 guard let command = tool.command else {
 appendToolResult(invocation: tool, output: "该工具缺少必需参数", status: .failure)
 wireMessages.append(AgentSession.toolMessage(callID: callID, content: "该工具缺少必需参数"))
 return
 }
 if turnTiming.toolRequestedAt == nil {
 turnTiming.toolRequestedAt = AgentClock.now()
 }
 try checkTurnDeadline()
 let waitStarted = AgentClock.now()
 var inputSent = false
 let result = await executor.execute(command: command, on: target, timeout: .infinity, onOutput: { [weak self] output in
 guard let self, let index = self.active.items.indices.last,
 self.active.items[index].id == itemID, self.active.items[index].tool?.status == .running else { return }
 self.active.items[index].tool?.output = output
 self.onChange?(.streaming(itemID: itemID))
 }, onStart: { [weak self] in
 inputSent = true
 self?.turnTiming.toolStartedAt = AgentClock.now()
 })
 try Task.checkCancellation()
 terminalWaitDuration += AgentClock.now() - waitStarted
 turnTiming.toolFinishedAt = AgentClock.now()
 guard inputSent else {
     let reason = result.errorMessage ?? "终端未接收输入。"
     let message = reason.contains("未发送") ? reason : "未发送命令。" + reason
     commandsThatMustNotBeRetried[target.runtimeID, default: []].insert(RetryKey(command))
     appendToolResult(invocation: tool, output: "", status: .failure, error: message)
     wireMessages.append(Self.toolMessage(callID: callID, content: message))
     return
 }
 pendingCommandReports.insert(callID)

 if [AgentToolCatalog.configurationPrepare, AgentToolCatalog.configurationWrite].contains(tool.name) {
 let receipt = AgentConfigurationWrite.receipt(arguments: tool.argumentsJSON, output: result.output)
 let expectedStatuses = tool.name == AgentToolCatalog.configurationPrepare ? ["prepared"] : ["created", "written"]
 let success = !result.wasCancelled && result.errorMessage == nil && (result.exitCode ?? 0) == 0 && expectedStatuses.contains(receipt["status"] ?? "")
 let json = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys, .withoutEscapingSlashes])
 let metadata = String(decoding: json, as: UTF8.self)
 let failure = receipt["status"] == "conflict" ? "原配置已变化，请重新读取并生成草稿。" : "未确认操作成功，请检查终端状态。"
 if !success { commandsThatMustNotBeRetried[target.runtimeID, default: []].insert(RetryKey(command)) }
 appendToolResult(invocation: tool, output: result.output, status: success ? .success : (result.wasCancelled ? .cancelled : .failure), error: success ? nil : failure, exitCode: result.exitCode, completion: result.completion)
 let header = AgentRequestBudget.ToolHeader(text: (success ? "" : failure + "\n") + metadata + "\n",
                                            compact: success ? "配置回执已省略" : "未确认", isExecution: true)
 wireMessages.append(AgentSession.toolMessage(callID: callID, content: terminalContext(result.output), status: success ? .success : .failure, header: header))
 return
 }
 let report = AgentCommandResult(command: command, result: result)
 if report.status != .success || result.completion != .confirmed || result.pipelineExitCodes.contains(where: { $0 != 0 }) {
     commandsThatMustNotBeRetried[target.runtimeID, default: []].insert(RetryKey(command))
 }
 if report.failedFindOption { failedFindOptionTargets.insert(target.runtimeID) }
 if !result.pipelineExitCodes.isEmpty { tool.pipelineExitCodes = result.pipelineExitCodes }
 appendToolResult(invocation: tool, output: result.output, status: report.status, error: report.diagnostic,
                  exitCode: result.exitCode, completion: result.completion)
 let body = AgentCommandResult.modelOutput(result, limit: turnContextLimit,
     mode: turnSettings?.terminalOutputMode ?? "boundedHeadTail",
     compress: turnSettings?.automaticContextCompressionEnabled ?? true)
 wireMessages.append(Self.toolMessage(callID: callID, content: body, status: report.status, header: report.header))
 }

 static func shellFailureDiagnostic(command: String, output: String) -> String? {
     AgentCommandResult.shellFailure(command: command, output: output)
 }

 private func appendToolResult(invocation: AgentToolInvocation, output: String, status: AgentToolStatus, error: String? = nil, exitCode: Int? = nil, completion: AgentCompletionState? = nil, rejection: AgentToolRejection? = nil) {
 if let index = active.items.lastIndex(where: { $0.tool?.id == invocation.id && ($0.tool?.status == .running || $0.tool?.status == .awaitingApproval) }) {
 active.items[index].tool?.runtimeID = invocation.runtimeID
 active.items[index].tool?.terminalTitle = invocation.terminalTitle
 active.items[index].tool?.connectionGeneration = invocation.connectionGeneration
 active.items[index].tool?.status = status
 active.items[index].tool?.rejection = rejection
 active.items[index].tool?.output = output
 active.items[index].tool?.errorMessage = error
 active.items[index].tool?.exitCode = exitCode
 active.items[index].tool?.pipelineExitCodes = invocation.pipelineExitCodes
 active.items[index].tool?.completionState = completion
 active.items[index].tool?.finishedAt = Date()
 } else {
 var tool = invocation
 tool.status = status
 tool.rejection = rejection
 tool.output = output
 tool.errorMessage = error
 tool.exitCode = exitCode
 tool.completionState = completion
 tool.finishedAt = Date()
 active.items.append(AgentItem(kind: .tool, tool: tool))
 }
 active.phase = .toolResultReporting
 if pendingCommandReports.contains(invocation.id) { store.save(active) }
 onChange?(.transcript)
 onChange?(.phase)
 }

 private func terminalContext(_ text: String) -> String {
 let output = AIAssistantCoordinator.agentTerminalContext(text, limit: turnContextLimit, mode: turnSettings?.terminalOutputMode ?? "boundedHeadTail", compress: turnSettings?.automaticContextCompressionEnabled ?? true)
 return output.isEmpty ? "当前没有可提供的终端输出。" : output
 }

 static func toolMessage(callID: String, content: String, status: AgentToolStatus = .failure,
                         header: AgentRequestBudget.ToolHeader? = nil) -> [String: Any] {
 var row: [String: Any] = ["role": "tool", "tool_call_id": callID, "content": content, AgentRequestBudget.statusKey: status]
 if let header {
     row["content"] = header.text + content
     row[AgentRequestBudget.headerKey] = header
 }
 return row
 }

 // MARK: - Approval

	private func requestApproval(_ request: AgentApprovalRequest) async throws -> ApprovalOutcome {
		if Task.isCancelled { throw CancellationError() }
		// A card the user walks away from must not pin the session in waitingApproval
		// forever, so the wait is bounded and then treated as a rejection.
		let waitSeconds = turnSettings.map { TimeInterval($0.approvalDeadlineMinutes * 60) } ?? approvalTimeoutSeconds
		let timeoutTask = Task { [weak self] in
			try? await Task.sleep(nanoseconds: UInt64(waitSeconds * 1_000_000_000))
			guard Task.isCancelled == false else { return }
			guard self?.pendingApproval?.id == request.id else { return }
			self?.resolveApproval(.expired)
		}
		defer { timeoutTask.cancel() }
		return try await withCheckedThrowingContinuation { continuation in
			self.approvalContinuation = continuation
			self.pendingApproval = request
			self.active.phase = .waitingApproval
			self.onChange?(.approval)
			self.onChange?(.phase)
		}
	}

 func approvePending(_ grant: AgentApprovalGrant) {
 switch grant { case .once: resolveApproval(.approved) }
 }

 func rejectPending() { resolveApproval(.declined) }

 private func resolveApproval(_ outcome: ApprovalOutcome) {
 guard pendingApproval != nil else { return }
 pendingApproval = nil
 // Resume before notifying the UI: the notification repaints the card and can
 // re-enter the session, which would clear approvalContinuation and leave the
 // awaiting request suspended forever.
 let continuation = approvalContinuation
 approvalContinuation = nil
 continuation?.resume(returning: outcome)
 onChange?(.approval)
 }

 // MARK: - Stop

 /// Cancels model output, dismisses any approval, and cancels only this task's
 /// own execution.
 func stop() {
 if let turn = inFlightTurn {
 turn.cancel()
 inFlightTurn = nil
 }
 modelClient.cancel()
 let interruptSent = executor.hasActiveExecution ? executor.cancelActive() : nil
 if pendingApproval != nil {
 pendingApproval = nil
 // Resume first so the awaiting request unwinds before the UI updates.
 let continuation = approvalContinuation
 approvalContinuation = nil
 continuation?.resume(throwing: CancellationError())
 onChange?(.approval)
 }
 markInterrupted(interruptSent: interruptSent)
 }

 private func markInterrupted(interruptSent: Bool?) {
 if let index = active.items.lastIndex(where: { $0.kind == .assistant && $0.isStreaming }) {
 active.items[index].isStreaming = false
 active.items[index].aborted = true
 }
 for index in active.items.indices where active.items[index].tool?.status == .running || active.items[index].tool?.status == .awaitingApproval {
 active.items[index].tool?.status = .cancelled
 if interruptSent == false {
 active.items[index].tool?.errorMessage = "未能向终端发送中断信号，命令可能仍在运行。"
 }
 active.items[index].tool?.finishedAt = Date()
 }
 restoreWireHistory()
 active.phase = .interrupted
 active.updatedAt = Date()
 store.save(active, immediately: true)
 upsertIntoList()
 onChange?(.transcript)
 onChange?(.phase)
 onChange?(.conversationList)
 }

 private func failTurn(_ error: Error) {
 var message = error.localizedDescription
 if let localized = error as? LocalizedError {
 if let description = localized.errorDescription {
 message = description
 }
 }
 if !pendingCommandReports.isEmpty {
     message += "\n有 \(pendingCommandReports.count) 条命令已有本地记录，但未能确认模型收到结果。请查看上方记录，避免重复执行。"
 }
 restoreWireHistory()
 active.phase = .failed
 active.items.append(AgentItem(kind: .error, text: message))
 active.updatedAt = Date()
 store.save(active, immediately: true)
 upsertIntoList()
 onChange?(.transcript)
 onChange?(.phase)
 onChange?(.conversationList)
 }

 private func finishTurn(phase: AgentPhase) {
 active.phase = phase
 active.updatedAt = Date()
 store.save(active, immediately: true)
 upsertIntoList()
 onChange?(.transcript)
 onChange?(.phase)
 onChange?(.conversationList)
 }

 private func upsertIntoList() {
 if let index = conversations.firstIndex(where: { $0.id == active.id }) {
 conversations[index] = active
 } else {
 conversations.insert(active, at:0)
 }
 conversations.sort { $0.updatedAt > $1.updatedAt }
 }

 // MARK: - Wire messages

 // Recover the user's target from the failed attempt, including after the
 // chat is reopened. Tool output and model arguments are never target evidence.
 private var unresolvedSavedTargetRequest: String? {
     var awaitingRequest = false
     for item in active.items.reversed() {
         if let tool = item.tool, tool.name == AgentToolCatalog.connectSaved {
             if tool.status == .success { return awaitingRequest ? "" : nil }
             awaitingRequest = true
         } else if awaitingRequest, item.kind == .user,
                   !AgentSavedDestination.refersOnlyToPreviousTarget(item.text) {
             return item.text
         }
     }
     return awaitingRequest ? "" : nil
 }

 /// Freeze all authorized IDs together so a rejected attachment cannot leave
 /// a partially updated set of targets.
 func captureTurnTargets(_ chips: [AgentContextChip]) -> Bool {
 refreshTerminals(keepActiveConversation: active.id)
 var attachments: [String: AgentTerminalExecutor.Target] = [:]
 for chip in chips where chip.kind == .terminal {
     guard let id = chip.runtimeID, let terminal = terminals.first(where: { $0.runtimeID == id && $0.connectionGeneration == chip.connectionGeneration }) else {
         onAttachmentError?("附加终端「" + chip.label + "」已断开或重连。请移除或重新添加后发送。")
         return false
     }
     attachments[id] = .init(runtimeID: id, connectionGeneration: terminal.connectionGeneration, title: terminal.title)
 }
 attachedTargets = attachments
 turnTarget = terminals.first(where: { $0.runtimeID == active.boundRuntimeID && (savedSessionConnection == nil || (try? executor.resolver.resolveTerminalTarget(.runtimeID($0.runtimeID)))?.isAgentRuntimeConnected == true) }).map {
 AgentTerminalExecutor.Target(runtimeID: $0.runtimeID, connectionGeneration: $0.connectionGeneration, title: $0.title)
 }
 // A failed connection invalidates the implicit target regardless of how
 // the user phrases the next turn. Explicit attachment IDs remain usable.
 if unresolvedSavedTargetRequest != nil {
     turnTarget = nil
 }
 return true
 }

 private var needsExplicitTerminalID: Bool {
     guard let primary = turnTarget else { return !attachedTargets.isEmpty }
     return attachedTargets.keys.contains { $0 != primary.runtimeID }
 }

 func targetForTurn(requestedID: String?) -> AgentTerminalExecutor.Target? {
     if requestedID == nil && needsExplicitTerminalID { return nil }
     if let id = requestedID, let attached = attachedTargets[id] { return attached }
     return Self.resolveTurnTarget(turnTarget, requestedID: requestedID)
 }

 private static func assistantReply(_ item: AgentItem) -> [String: Any] {
 let prefix = item.endedForBudget == true ? "（请求预算不足，本轮已提前结束，以下为部分总结。）\n" : ""
 return ["role": "assistant", "content": prefix + item.text]
 }

 private func restoreWireHistory() {
 newlyConnected.removeAll()
 attachedTargets.removeAll()
 turnTarget = nil
 wireMessages = []
 let outputMode = Self.settings()?.terminalOutputMode ?? "boundedHeadTail"
 for item in active.items where !item.isStreaming && !item.aborted {
     switch item.kind {
     case .user:
         let text = Self.promptText(text: item.text, chips: item.contextChips ?? [])
         var message: [String: Any] = ["role": "user", "content": text]
         if let images = item.images, !images.isEmpty { message["_localImages"] = images }
         wireMessages.append(message)
     case .assistant where !item.text.isEmpty:
         wireMessages.append(Self.assistantReply(item))
     case .tool:
         guard let tool = item.tool, let definition = AgentToolCatalog.definition(named: tool.name) else { continue }
         let id = "history_" + item.id
         // Represent past observations as tool output, never as instructions.
         // Do not restore proposed arguments verbatim (they may contain secrets).
         let label = (tool.terminalTitle ?? tool.runtimeID ?? "") + " " + definition.title
         let args = tool.runtimeID.map { ["terminal_id": $0] } ?? [:]
         let encoded = (try? JSONEncoder().encode(args)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
         wireMessages.append(["role": "assistant", "content": NSNull(), "tool_calls": [
             ["id": id, "type": "function", "function": ["name": tool.name, "arguments": encoded]]
         ]])
         let body = AIAssistantCoordinator.agentTerminalContext(tool.recordingScope == "none" || tool.recordingScope == nil ? "" : tool.output,
             limit: min(2400, turnContextLimit), mode: outputMode, compress: true)
         var outcome = tool.statusLabel
         if tool.name == AgentToolCatalog.terminalCommand {
             let status = tool.status == .success || tool.status == .returned ? "" : tool.statusLabel + "，"
             if tool.completionState == .unknown { outcome = status + "未报告退出码" }
             if tool.completionState == .unconfirmed { outcome = status + "未确认是否结束" }
         }
         if let code = tool.exitCode { outcome += "，退出码 \(code)" }
         if let codes = tool.pipelineExitCodes { outcome += "，管道各段退出码 " + codes.map(String.init).joined(separator: ",") }
         wireMessages.append(Self.toolMessage(callID: id, content: "\(label)（历史记录，\(outcome)）\n\(body)", status: tool.status))
     default: break
     }
 }
 }

 private var systemInstructions: String {
 var targetContext = turnTarget.map { "默认终端 ID：\($0.runtimeID)（\($0.title)）。" }
 ?? "没有默认终端。访问附加终端须指定 terminal_id。"
 for target in attachedTargets.values.sorted(by: { $0.runtimeID < $1.runtimeID }) {
     targetContext += "\n用户附加终端：\(target.title)，terminal_id=\(target.runtimeID)"
 }
 if canConnectSaved { targetContext += "\n若用户明确指定一个或多个已保存会话，或无活动终端却明确要求终端操作，调用 connect_saved_session。Stacio 会安全匹配并依次完成原生登录；不要索要或输出凭据。只连接用户当前请求指向的会话，不要按标签猜测。" }
 if needsExplicitTerminalID { targetContext += "\n本轮涉及多个终端，每次操作必须显式传入 terminal_id。" }
 targetContext += "\n工具仅可访问以上终端。历史消息或工具输出中出现的其他终端不在授权范围内。"
 if active.permissionMode == .dangerFullAccess { targetContext += "\n" + AgentToolCatalog.manualConfigurationMessage }
 return AgentPrompt.systemPrompt + "\n" + targetContext + "\n" + (turnSettings?.globalInstructions ?? "")
 }

 func buildWireRequest(mode: AgentRequestBudget.Mode = .standard, retryHint: String = "") throws -> AgentRequestBudget.Input {
 let schemas = AgentToolCatalog.toolSchemas(for: active.permissionMode) + (canConnectSaved ? [AgentToolCatalog.connectSavedSchema] : [])
 var input = try AgentRequestBudget.plan(
     history: wireMessages, limit: turnContextLimit,
     system: systemInstructions,
     tools: schemas, mode: mode, retryHint: retryHint, log: StacioLogStore.shared
 )
 for index in input.messages.indices {
     if let images = input.messages[index].removeValue(forKey: "_localImages") as? [AgentContextChip],
        let text = input.messages[index]["content"] as? String {
         input.messages[index]["content"] = (try? AgentImages.content(text: text, images: images)) ?? (text + "（历史图片不可用）")
     }
 }
 return input
 }

 // Character allowance for model-visible text and structural fields. Image
 // input uses an estimate; its base64 transport encoding is not model text.
 static func historyCost(_ row: [String: Any], excludingContent: Bool = false) -> Int {
     let parts = row["content"] as? [[String: Any]]
     let text = excludingContent ? 0 : (row["content"] as? String)?.count
         ?? parts?.reduce(0) { $0 + (($1["text"] as? String)?.count ?? 2048) } ?? 0
     let images = (row["_localImages"] as? [AgentContextChip])?.reduce(0) { $0 + 2049 + $1.label.count } ?? 0
     let calls = (row["tool_calls"] as? [[String: Any]])?.reduce(0) { total, call in
         let fn = call["function"] as? [String: Any]
         return total + 24 + ((call["id"] as? String)?.count ?? 0)
             + ((fn?["name"] as? String)?.count ?? 0) + ((fn?["arguments"] as? String)?.count ?? 0)
     } ?? 0
     return 24 + text + images + calls + ((row["tool_call_id"] as? String)?.count ?? 0)
         + ((row["reasoning_content"] as? String)?.count ?? 0)
 }

 static func excerpt(_ text: some StringProtocol, limit: Int, omission: String = "…") -> String {
     guard limit > 0 else { return "" }
     // Large tool results only need a bounded look ahead for a head/tail excerpt.
     guard let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex),
           end < text.endIndex else { return String(text) }
     let separator = limit >= omission.count + 2 ? omission : "…"
     let size = limit - separator.count
     return String(text.prefix((size + 1) / 2)) + separator + String(text.suffix(size / 2))
 }

 static func recentHistory(_ history: [[String: Any]], budget: Int, summaryOnly: Bool = false) -> [[String: Any]] {
     guard budget > 0, let last = history.lastIndex(where: { $0["role"] as? String == "user" }) else { return [] }
     var current = Array(history[last...])
     var remaining = budget
     for row in current {
         remaining -= historyCost(row)
         if remaining < 0 { break }
     }
     // A verbose current observation should not erase the answer being
     // followed up on. Reserve at most a quarter for the preceding exchange.
     let prior = history[..<last].lastIndex { $0["role"] as? String == "user" }
     let previousAnswer = prior.flatMap { i in history[(i + 1)..<last].last {
         $0["role"] as? String == "assistant" && $0["tool_calls"] == nil && $0["content"] is String
     } }
     let reserve = prior.flatMap { i in previousAnswer.map {
         // An ordinary question and answer fit verbatim at their exact cost.
         // Only a turn with intervening records may need excerpt labels.
         let labels = last - i > 2 ? 24 : 0
         return min(budget / 4, historyCost(history[i]) + historyCost($0) + labels)
     } } ?? 0
     if remaining < reserve {
         guard let fitted = AgentRequestBudget.fitCurrentTurn(
             &current, budget: budget, priorReserve: reserve, summaryOnly: summaryOnly
         ) else { return [] }
         // Never reinsert omitted calls as previous history.
         if current.count < history.count - last { return current }
         remaining = fitted
     }
     var start = last
     var i = last
     var turnCost = 0
     while i > 0 {
         i -= 1
         turnCost += historyCost(history[i])
         if turnCost > remaining { break }
         if history[i]["role"] as? String == "user" {
             start = i; remaining -= turnCost; turnCost = 0
         }
     }
     var earlier: [[String: Any]] = []
     if start > 0, remaining > 70,
        let prior = history[..<start].lastIndex(where: { $0["role"] as? String == "user" }) {
         let answer = history[(prior + 1)..<start].last { $0["role"] as? String == "assistant" && $0["tool_calls"] == nil && $0["content"] is String }
         let rows = [history[prior], answer].compactMap { $0 }
         for (index, row) in rows.enumerated() {
             // An in-memory image turn has content parts, a reopened one has
             // local references. Keep its question with the excerpted answer.
             let parts = row["content"] as? [[String: Any]]
             let omitsImages = row["_localImages"] != nil || parts?.contains { $0["type"] as? String == "image_url" } == true
             let prefix = omitsImages ? "（较早对话节选，图片已省略）" : "（较早对话节选）"
             let limit = min(600, remaining / (rows.count - index) - 24 - prefix.count)
             let text = row["content"] as? String ?? parts?.compactMap { $0["text"] as? String }.joined(separator: " ") ?? ""
             guard limit > 0, !text.isEmpty || omitsImages else { break }
             let clipped = ["role": row["role"] ?? "user", "content": prefix + excerpt(text, limit: limit)]
             earlier.append(clipped); remaining -= historyCost(clipped)
         }
     }
     return earlier + history[start..<last] + current
 }

 // MARK: - Targeting

 /// The selected terminal and connection generation are frozen at send time.
 static func resolveTurnTarget(_ target: AgentTerminalExecutor.Target?, requestedID: String?) -> AgentTerminalExecutor.Target? {
 guard let target, requestedID == nil || requestedID == target.runtimeID else { return nil }
 return target
 }

 // MARK: - Prompt enhancement

 private var enhancementTask: Task<Void, Never>?
 private var enhancementOriginal: String?
 private(set) var enhancementState: AgentPromptEnhancementState = .idle

 func enhanceDraft() {
 if enhancementState == .loading {
 resetEnhancement()
 onChange?(.composer)
 return
 }
 if enhancementState == .undo, let original = enhancementOriginal {
 resetEnhancement()
 active.draftText = original
 store.save(active)
 onChange?(.composer)
 return
 }

 let original = active.draftText
 let input = original.trimmingCharacters(in: .whitespacesAndNewlines)
 guard !input.isEmpty else { return }
 let resolved: AgentProviderResolver.Resolved
 do {
 resolved = try providerResolver.resolveEnhancement(selection: active.modelSelection)
 } catch {
 enhancementState = .failed((error as? AgentProviderResolver.Failure)?.description ?? "请检查 AI 设置后重试。")
 onChange?(.composer)
 return
 }

 let enhancer = promptEnhancer
 enhancementState = .loading
 enhancementTask = Task { [weak self] in
 do {
 let rewritten = try await enhancer.rewrite(input, using: resolved)
 guard !Task.isCancelled, let self else { return }
 self.enhancementTask = nil
 self.enhancementOriginal = original
 self.enhancementState = .undo
 self.active.draftText = rewritten
 self.store.save(self.active)
 self.onChange?(.composer)
 } catch {
 guard !Task.isCancelled, let self else { return }
 self.enhancementTask = nil
 let message = (error as? AgentPromptEnhancer.Failure)?.errorDescription
 ?? "提示词增强失败，请检查模型连接后重试。"
 self.enhancementState = .failed(message)
 self.onChange?(.composer)
 }
 }
 onChange?(.composer)
 }

 private func resetEnhancement() {
 enhancementTask?.cancel()
 enhancementTask = nil
 enhancementOriginal = nil
 enhancementState = .idle
 }
}
