import Foundation

struct AgentExecutionResult {
 var output: String
 var exitCode: Int?
 var completion: AgentCompletionState
 var errorMessage: String?
 var wasCancelled: Bool
 var pipelineExitCodes: [Int] = []
 var truncated = false
}

/// Executes a command inside an explicitly bound terminal session.
///
/// The executor never consults window focus: it resolves the frozen runtimeID and
/// connection generation through a resolver, writes through the pane's agent input
/// path, and observes shell completion separately from the command text.
/// A generation change, a timeout, or a disconnect all end as unconfirmed.
@MainActor
final class AgentTerminalExecutor {
 struct Target: Hashable {
 var runtimeID: String
 var connectionGeneration: UInt64
 var title: String
 }

 @MainActor private final class Execution {
 let runtimeID: String
 let generation: UInt64
 let completionGeneration: UInt64
 let previousPrompt: String?
 let expectsStatus: Bool
 var sawShellStart = false
 var requiresShellEnd: Bool { expectsStatus || sawShellStart }
 var recheckAt: Date?
 var missingEndDeadline: Date?
 let sentCommand: String
 let outputStart: Int
 var observedCompletionGeneration: UInt64
 var lastOutputPosition: Int
 let deadline: Date
 var timer: Timer?
 var settled = false
 var output = ""
		// The continuation is owned here rather than behind a callback: the
		// deadline can fire before a caller attaches anything, and a missing
		// hook used to swallow the resume and strand the turn forever.
		var continuation: CheckedContinuation<AgentExecutionResult, Never>?

 init(runtimeID: String, generation: UInt64, completionGeneration: UInt64, previousPrompt: String?, expectsStatus: Bool, sentCommand: String, outputStart: Int, deadline: Date) {
 self.runtimeID = runtimeID
 self.generation = generation
 self.completionGeneration = completionGeneration
 self.observedCompletionGeneration = completionGeneration
 self.previousPrompt = previousPrompt
 self.expectsStatus = expectsStatus
 self.sentCommand = sentCommand
 self.outputStart = outputStart
 self.lastOutputPosition = outputStart
 self.deadline = deadline
 }
 }

 let resolver: AgentTerminalResolving
 private var active: Execution?
 private struct PendingCommand {
     let generation: UInt64
     let completionGeneration: UInt64
     let outputStart: Int
     let prompt: String?
     let requiresShellEnd: Bool
     let command: String
 }
 private var pending: [String: PendingCommand] = [:]

 var commandTimeout: TimeInterval=60
 var pollInterval: TimeInterval=0.10

 init(resolver: AgentTerminalResolving) {
 self.resolver = resolver
 }

 func execute(command: String, on target: Target, timeout: TimeInterval? = nil, onOutput: @escaping @MainActor (String) -> Void = { _ in }, onStart: @escaping @MainActor () -> Void) async -> AgentExecutionResult {
 guard let pane = try? resolver.resolveTerminalTarget(.runtimeID(target.runtimeID)) else {
 return AgentTerminalExecutor.failure("指定的终端 \(target.runtimeID)未找到或未登录")
 }
 guard pane.isAgentRuntimeConnected else {
 return AgentTerminalExecutor.failure("终端会话已断开，无法确认命令执行结果")
 }
 guard pane.agentRuntimeGeneration == target.connectionGeneration else {
 return AgentTerminalExecutor.failure("终端连接已更新，本次执行作废，未发送命令")
 }

 let commandText = command.replacingOccurrences(of: "\r\n", with: "\n")
 guard !commandText.unicodeScalars.contains(where: {
     CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t"
 }) else { return Self.failure("命令包含终端控制字符，未发送。") }
 let needsPaste = commandText.contains("\n") || commandText.contains("\t")
 guard !needsPaste || pane.agentBracketedPasteEnabled else {
     return Self.failure("当前终端不支持安全粘贴多行命令或制表符。请改用单行命令。")
 }
 pane.refreshAgentTerminalOutput()
 guard pane.isAgentRuntimeConnected, pane.agentRuntimeGeneration == target.connectionGeneration else {
     return Self.failure("终端连接已变化，未发送命令。")
 }
 if let restriction = AgentPermissionPolicy.terminalRestriction(pane.agentAutomationPolicy) {
     return Self.failure(restriction)
 }
 guard !pane.isSensitiveInputProtectionActive, !pane.isAwaitingSensitiveInput else {
     return Self.failure("终端正在等待敏感输入，未发送命令。请先在终端中完成输入。")
 }
 guard active == nil else { return Self.failure("终端正在执行命令，未发送新的输入。") }
 if let last = pending[target.runtimeID], last.generation == target.connectionGeneration {
     let tail = pane.agentOutput(since: last.outputStart, limit: TranscriptRecorder.defaultMaximumByteCount)
     let prompt = Self.trailingPrompt(tail, matching: last.prompt)
     let returned = prompt == last.prompt || last.completionGeneration != pane.agentCommandCompletionGeneration
     let end = Self.shellEnd(in: tail, returnedPrompt: returned ? prompt : nil,
                             allowStatus: pane.supportsAgentCompletionMarker, command: last.command)
     let plain = !last.requiresShellEnd && !tail.contains(Self.startPrefix) && returned && prompt != nil
     guard end != nil || plain else {
         return Self.failure("上一条命令尚未确认结束，未发送新的输入。请查看终端输出。")
     }
 }
 pending.removeValue(forKey: target.runtimeID)
 let waitBudget = timeout ?? commandTimeout
 guard waitBudget > 0 else { return Self.failure("已达到执行时限，未发送命令。") }
 let position = pane.agentOutputPosition
 let previous = pane.agentOutput(since: max(0, position - 8192), limit: 8192)
 let execution = Execution(
 runtimeID: target.runtimeID,
 generation: target.connectionGeneration,
 completionGeneration: pane.agentCommandCompletionGeneration,
 previousPrompt: Self.promptCandidate(previous),
 expectsStatus: pane.supportsAgentCompletionMarker && Self.promptHasStatus(previous),
 sentCommand: commandText,
 outputStart: position,
 deadline: waitBudget.isFinite ? Date().addingTimeInterval(waitBudget) : .distantFuture
 )
 active = execution

 let payload = needsPaste ? "\u{1B}[200~" + commandText + "\u{1B}[201~\r" : commandText + "\r"
		return await withCheckedContinuation { continuation in
			execution.continuation = continuation
            // Install the waiter before calling into the pane. Either the
            // input handler or onStart can synchronously cancel this task.
            let accepted = pane.sendAgentInput(Array(payload.utf8))
            guard !execution.settled else { return }
            guard accepted else {
                active = nil
                execution.continuation = nil
                continuation.resume(returning: Self.failure("终端拒绝了本次输入（可能处于敏感输入保护或已断开）"))
                return
            }
            onStart()
            guard !execution.settled else { return }
			let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
				Task { @MainActor in
					self?.poll(execution, onOutput: onOutput)
				}
			}
			RunLoop.main.add(timer, forMode: .common)
			execution.timer = timer
			// This independent deadline can outlive a stopped poll timer. Both
			// paths always settle the same continuation on the main actor.
			guard waitBudget.isFinite else { return }
			let wait = waitBudget + 2
			DispatchQueue.global().asyncAfter(deadline: .now() + wait) { [weak self, weak execution] in
				Task { @MainActor in
					guard let execution, execution.settled == false else { return }
					self?.settle(
						execution,
						output: execution.output,
						exitCode: nil,
						state: .unconfirmed,
						error: "等待命令输出超时，尚未确认命令结束。终端中的进程可能仍在运行，请先查询其状态，勿重复执行原命令。"
					)
					// Even without the executor, the waiter must be released.
					if execution.settled == false {
						execution.settled = true
						execution.timer?.invalidate()
						execution.timer = nil
						execution.continuation?.resume(returning: AgentTerminalExecutor.failure(
							"等待命令输出超时，尚未确认命令结束。"))
						execution.continuation = nil
					}
				}
			}
		}
 }

 private func poll(_ execution: Execution, onOutput: @MainActor (String) -> Void) {
 if execution.settled { return }
 guard let pane = try? resolver.resolveTerminalTarget(.runtimeID(execution.runtimeID)) else {
 settle(execution, output: execution.output, exitCode: nil, state: .unconfirmed, error: "终端会话已断开，无法确认命令执行结果")
 return
 }
 if pane.agentRuntimeGeneration != execution.generation {
 settle(execution, output: execution.output, exitCode: nil, state: .unconfirmed, error: "终端在命令执行期间重新连接，无法确认命令结果")
 return
 }

 if pane.isAgentRuntimeConnected { pane.refreshAgentTerminalOutput() }
 // Draining pending output can deliver the final bytes and then close or
 // replace the connection. Never mix another generation into this result.
 guard pane.agentRuntimeGeneration == execution.generation else {
     settle(execution, output: execution.output, exitCode: nil, state: .unconfirmed, error: "终端在命令执行期间重新连接，无法确认命令结果")
     return
 }
 let position = pane.agentOutputPosition
 let generation = pane.agentCommandCompletionGeneration
 let shellPromptEvent = generation != execution.observedCompletionGeneration
 let changed = position != execution.lastOutputPosition || shellPromptEvent
 let recheck = !changed && (execution.recheckAt.map { Date() >= $0 } ?? false)
 if changed || recheck {
 execution.recheckAt = nil
 execution.missingEndDeadline = nil
 execution.lastOutputPosition = position
 execution.observedCompletionGeneration = generation
     let recent = pane.agentOutput(since: execution.outputStart, limit: 32 * 1024)
     if recent.contains(Self.startPrefix) { execution.sawShellStart = true }
     let prompt = Self.trailingPrompt(recent, matching: execution.previousPrompt)
     let returnedPrompt = pane.isAgentRuntimeConnected && prompt != nil && (prompt == execution.previousPrompt || shellPromptEvent || recheck)
     let possibleShellEnd = recent.contains("\u{1B}]133;D") || (pane.supportsAgentCompletionMarker && recent.contains(Self.statusPrefix))
     if possibleShellEnd || returnedPrompt {
         let retained = pane.agentOutput(since: execution.outputStart, limit: TranscriptRecorder.defaultMaximumByteCount)
         let truncated = position - execution.outputStart > retained.utf8.count
         if retained.contains(Self.startPrefix) { execution.sawShellStart = true }
         let end = possibleShellEnd ? Self.shellEnd(in: retained, returnedPrompt: returnedPrompt ? prompt : nil,
                                                    allowStatus: pane.supportsAgentCompletionMarker, command: execution.sentCommand) : nil
         if let end, execution.expectsStatus, !end.hasStatusFrame, !returnedPrompt, !recheck,
            pane.isAgentRuntimeConnected, Date() < execution.deadline {
             // OSC 133 D can precede the prompt hook by a separate read.
             // Only a real end event may fall back after the grace period.
             execution.recheckAt = min(execution.deadline, Date().addingTimeInterval(1))
         } else if end != nil || (returnedPrompt && !execution.requiresShellEnd) {
             let output = Self.clean(end?.body ?? retained,
                                     command: truncated || end?.hasStart == true ? nil : execution.sentCommand,
                                     trailingPrompt: end == nil ? prompt : nil,
                                     previousPrompt: execution.previousPrompt)
             settle(execution, output: output, exitCode: end?.exitCode,
                    state: end?.exitCode == nil ? .unknown : .confirmed, error: nil,
                    pipelineExitCodes: end?.pipelineExitCodes ?? [],
                    truncated: truncated)
             return
         } else if returnedPrompt && execution.requiresShellEnd && execution.deadline == .distantFuture {
             // An interactive shell can replace its prompt hook. Give a
             // stationary prompt a bounded wait, but never call that proof
             // of completion or let another command through on this basis.
             execution.missingEndDeadline = Date().addingTimeInterval(commandTimeout)
         }
     }
     let output = AgentTerminalExecutor.clean(recent, command: position - execution.outputStart > recent.utf8.count ? nil : execution.sentCommand,
                                             previousPrompt: execution.previousPrompt)
     if output != execution.output {
         execution.output = output
         onOutput(output)
     }
 }
 let missingEnd = execution.missingEndDeadline.map { Date() >= $0 } ?? false
 if !pane.isAgentRuntimeConnected || Date() >= execution.deadline || missingEnd {
 let captured = pane.agentOutput(since: execution.outputStart, limit: TranscriptRecorder.defaultMaximumByteCount)
 let truncated = position - execution.outputStart > captured.utf8.count
 let body = captured.isEmpty ? execution.output : Self.clean(captured, command: truncated ? nil : execution.sentCommand,
                                                            previousPrompt: execution.previousPrompt)
 settle(
 execution,
 output: body,
 exitCode: nil,
 state: .unconfirmed,
 error: missingEnd && pane.isAgentRuntimeConnected
    ? "终端出现提示符但未收到命令结束标记，以下为已取得的输出。已暂停向该终端发送命令，请先确认终端状态。"
    : pane.isAgentRuntimeConnected
    ? "等待命令输出超时，尚未确认命令结束。终端中的进程可能仍在运行，请先查询其状态，勿重复执行原命令。"
    : "终端会话已断开，无法确认命令执行结果。以下仅为断开前收到的输出。",
 truncated: truncated
 )
 }
 }

 private func settle(_ execution: Execution, output: String, exitCode: Int?, state: AgentCompletionState, error: String?, wasCancelled: Bool = false, pipelineExitCodes: [Int] = [], truncated: Bool = false) {
 // Idempotent: the deadline, the poll timer and cancelActive all race to end
 // the same execution, and only the first one may resume the waiter.
 guard execution.settled == false else { return }
 execution.settled = true
 execution.timer?.invalidate()
 execution.timer = nil
		if active === execution {
 self.active = nil
 if state == .unconfirmed {
     pending[execution.runtimeID] = PendingCommand(generation: execution.generation,
         completionGeneration: execution.completionGeneration, outputStart: execution.outputStart, prompt: execution.previousPrompt,
         requiresShellEnd: execution.requiresShellEnd, command: execution.sentCommand)
 }
 }
 let result = AgentExecutionResult(output: output, exitCode: exitCode, completion: state,
                                   errorMessage: error, wasCancelled: wasCancelled,
                                   pipelineExitCodes: pipelineExitCodes, truncated: truncated)
 execution.continuation?.resume(returning: result)
 execution.continuation = nil
 }

 static func failure(_ message: String) -> AgentExecutionResult {
 return AgentExecutionResult(output: "", exitCode: nil, completion: .unconfirmed, errorMessage: message, wasCancelled: false)
 }

 /// Cancels the active execution and sends Ctrl-C only to the terminal this task
 /// owns; other terminals are untouched.
 @discardableResult
 func cancelActive() -> Bool {
 guard let execution = active, execution.settled == false else { return false }
 let sentInterrupt: Bool
 if let pane = try? resolver.resolveTerminalTarget(.runtimeID(execution.runtimeID)),
    pane.isAgentRuntimeConnected,
    pane.agentRuntimeGeneration == execution.generation {
 sentInterrupt = pane.sendAgentInput([0x03])
 } else {
 sentInterrupt = false
 }
 let message = sentInterrupt ? "已发送中断信号" : "未能向终端发送中断信号，命令可能仍在运行。"
 settle(execution, output: execution.output, exitCode: nil, state: .unconfirmed, error: message, wasCancelled: true)
 return sentInterrupt
 }

 var hasActiveExecution: Bool { return active?.settled == false }

 struct CompletionStatus {
 var body: String
 var exitCode: Int?
 var hasStart = true
 var pipelineExitCodes: [Int] = []
 var hasStatusFrame = false
 }

 private static let startPrefix = "\u{1B}]133;C"
 private static let shellEventPattern = try! NSRegularExpression(
     pattern: #"\x1b\]133;([CD])(?:;([0-9]{1,3}))?(?:\x07|\x1b\\)"#)

 private static let statusPrefix = "\u{1B}]7777;StacioExit="
 // The SSH prompt hook emits these two control records together. A partial
 // record or a literal line of command output cannot complete a command.
 private static let statusPattern = try! NSRegularExpression(
     pattern: #"\x1b\]7777;StacioExit=([0-9]{1,3});([0-9 ]{1,4095})\x07\x1b\]7;file://[^\x07\x1b\r\n]*(?:\x07|\x1b\\)"#)

 private static func statusFrame(in text: String) -> NSTextCheckingResult? {
     guard let prefix = text.range(of: statusPrefix, options: .backwards) else { return nil }
     return statusPattern.firstMatch(in: text, options: .anchored, range: NSRange(prefix.lowerBound..., in: text))
 }

 private static func promptHasStatus(_ previous: String) -> Bool {
     guard let match = statusFrame(in: previous), let frame = Range(match.range, in: previous) else { return false }
     // A previous shell in the same transcript may have installed the hook.
     // Don't require its markers after entering an unintegrated shell.
     let suffix = stripANSI(String(previous[frame.upperBound...]))
     return !suffix.trimmingCharacters(in: .whitespacesAndNewlines).contains(where: \.isNewline)
 }

 static func shellEnd(in text: String, returnedPrompt: String? = nil, allowStatus: Bool = true, command: String? = nil) -> CompletionStatus? {
     var outputStart: String.Index?
     let range = NSRange(text.startIndex..., in: text)
     var standaloneEnd: CompletionStatus?
     var pairedEnd: CompletionStatus?
     if text.contains("\u{1B}]133;") {
       for match in shellEventPattern.matches(in: text, range: range) {
         guard let kind = Range(match.range(at: 1), in: text),
               let event = Range(match.range, in: text) else { continue }
         if text[kind] == "C" { outputStart = event.upperBound; continue }
         let code = Range(match.range(at: 2), in: text).flatMap { UInt8(text[$0]).map(Int.init) }
         if match.range(at: 2).location != NSNotFound, code == nil { continue }
         if let outputStart {
             pairedEnd = CompletionStatus(body: String(text[outputStart..<event.lowerBound]), exitCode: code)
             break
         }
         // Some shells supply only the exit event. Corroborate it with the
         // actual returning prompt and leave input echo cleanup enabled.
         if let code, let returnedPrompt,
            stripANSI(String(text[event.upperBound...])).trimmingCharacters(in: .whitespacesAndNewlines) == returnedPrompt {
             standaloneEnd = CompletionStatus(body: String(text[..<event.lowerBound]), exitCode: code, hasStart: false)
         }
       }
     }
     guard allowStatus, let match = statusFrame(in: text), let frame = Range(match.range, in: text),
           let codeRange = Range(match.range(at: 1), in: text), let code = UInt8(text[codeRange]),
           let pipeline = Range(match.range(at: 2), in: text) else { return pairedEnd ?? standaloneEnd }
     // The initial login/redraw event may precede the echo of our input.
     if let command, !command.isEmpty, text[frame.upperBound...].contains(where: \.isNewline),
        stripANSI(String(text[frame.upperBound...])).split(whereSeparator: \.isNewline).first?.hasSuffix(command) == true {
         return pairedEnd ?? standaloneEnd
     }
     let parts = text[pipeline].split(separator: " ")
     let codes = parts.compactMap { UInt8($0).map(Int.init) }
     guard !codes.isEmpty, codes.count == parts.count else { return pairedEnd ?? standaloneEnd }
     let start = outputStart ?? text.startIndex
     guard start <= frame.lowerBound else { return pairedEnd ?? standaloneEnd }
     return CompletionStatus(body: pairedEnd?.body ?? String(text[start..<frame.lowerBound]), exitCode: Int(code),
                             hasStart: outputStart != nil,
                             pipelineExitCodes: codes.count > 1 ? codes : [], hasStatusFrame: true)
 }

 private static func promptCandidate(_ text: String) -> String? {
     let visible = stripANSI(text)
     guard visible.last?.isNewline == false,
           let last = visible.split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces) else {
         return nil
     }
     guard last.range(of: #"^\d+(?:\.\d+)?%$"#, options: .regularExpression) == nil else { return nil }
     guard !last.isEmpty, last.utf8.count <= 1024 else { return nil }
     return last
 }

 private static func trailingPrompt(_ text: String, matching previous: String?) -> String? {
     guard let last = promptCandidate(text) else { return nil }
     if last == previous { return last }
     // printf and similar commands can leave the prompt on the output line.
     // Never infer a suffix from an ambiguous single-character prompt.
     if let previous, previous.count >= 3, last.hasSuffix(previous) { return previous }
     let unix = #"^(?:[^\s@]+@[^\s@]+[: ][^\r\n]*|[\w.-]+[ ]?)?[#$%]$"#
     let windows = #"^(?:[^\s]+[ ]+)?(?:PS[ ]+)?[A-Za-z]:\\[^\r\n]*>$"#
     let device = #"^[A-Za-z0-9._-]+(?:\([^\r\n]*\))?[#>]$"#
     let bracketed = #"^\[[^\s@]+@[^\s]+\s+[^\]]+\][#$]$"#
     return last.range(of: device, options: .regularExpression) != nil || last.range(of: bracketed, options: .regularExpression) != nil || last.range(of: unix, options: .regularExpression) != nil
         || last.range(of: windows, options: .regularExpression) != nil ? last : nil
 }

 // Match against the original command before discarding any bytes. Readline
 // fills a wrapped column with a space and CR. ZLE also draws and repeats the
 // next character, and can redraw the very first keystroke via backspace.
 private static func matchesEcho(_ line: String, command: String, previousPrompt: String?) -> Bool {
     guard !command.isEmpty else { return false }
     var input = line
     if input.contains(" \r") {
         input = input.replacingOccurrences(of: #" \r(?:(.)\r(?=\1))?"#, with: "", options: .regularExpression)
     }
     if input.contains("\u{8}") {
         input = input.reduce(into: "") { text, ch in
             if ch == "\u{8}" { _ = text.popLast() } else { text.append(ch) }
         }
     }
     guard input.hasSuffix(command) else { return false }
     let prefix = String(input.dropLast(command.count)).trimmingCharacters(in: .whitespaces)
     return prefix.isEmpty || trailingPrompt(prefix, matching: previousPrompt) != nil
 }

 /// Drop the initial input echo only; an identical line later may be real output.
 static func clean(_ text: String, command: String?, trailingPrompt: String? = nil, previousPrompt: String? = nil) -> String {
 var value = AgentTerminalExecutor.stripANSI(text)
 // Zsh's PROMPT_SP draws an inverse % (or #) and immediately erases it.
 // Strip only that redraw before the prompt, including for empty output.
 if (value.hasSuffix("\r \r") || trailingPrompt != nil),
    let end = value.range(of: "\r \r", options: .backwards)?.upperBound,
    end == value.endIndex || value[end...].trimmingCharacters(in: .whitespacesAndNewlines) == trailingPrompt {
     if let redraw = value.range(of: #"[%#] {2,}\r \r\z"#, options: .regularExpression, range: value.startIndex..<end) {
         value.removeSubrange(redraw)
     }
 }
 var echoCommand = command
 if let command, !command.contains("\n"),
    let boundary = value.firstIndex(where: { $0 == "\n" || $0 == "\r\n" }),
    value[..<boundary].contains("\r") {
     let first = String(value[..<boundary]).trimmingCharacters(in: .newlines)
     if matchesEcho(first, command: command, previousPrompt: previousPrompt) {
         value.removeSubrange(...boundary)
         echoCommand = nil
     }
 }
 value = value.replacingOccurrences(of: "\r\n", with: "\n")
 value = value.replacingOccurrences(of: "\r", with: "\n")
 var lines = ArraySlice(value.components(separatedBy: "\n"))
 while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeFirst() }
 if let command = echoCommand, !command.isEmpty, let first = lines.first {
     let echo = command.components(separatedBy: "\n")
     if let head = echo.first, matchesEcho(first, command: head, previousPrompt: previousPrompt),
               lines.dropFirst().starts(with: echo.dropFirst()) {
         lines.removeFirst(echo.count)
     }
 }
 while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
 if let trailingPrompt, let last = lines.last, let end = last.lastIndex(where: { !$0.isWhitespace }) {
     let line = last[...end]
     if line.trimmingCharacters(in: .whitespaces) == trailingPrompt {
         lines.removeLast()
     } else if trailingPrompt.count >= 3, line.hasSuffix(trailingPrompt) {
         lines[lines.index(before: lines.endIndex)] = String(line.dropLast(trailingPrompt.count))
     }
 }
 return lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
 }

 static func stripANSI(_ text: String) -> String {
 var output = ""
 output.reserveCapacity(text.count)
 let scalars = Array(text.unicodeScalars)
 var index=0
 while index < scalars.count {
 let scalar = scalars[index]
 if scalar == "\u{1B}" {
 index += 1
 if index >= scalars.count { break }
 if scalars[index] == "[" {
 index += 1
 while index < scalars.count {
 let value = scalars[index].value
 index += 1
 if value >= 0x40, value <= 0x7E { break }
 }
 continue
 }
 if scalars[index] == "]" {
 index += 1
 while index < scalars.count {
 let value = scalars[index].value
 if value == 0x07 {
 index += 1
 break
 }
 if value == 0x1B {
 if index + 1 < scalars.count, scalars[index + 1] == "\\" {
 index += 2
 break
 }
 }
 index += 1
 }
 continue
 }
 continue
 }
 if scalar.value == 0x07 {
 index += 1
 continue
 }
 output.unicodeScalars.append(scalar)
 index += 1
 }
 return output
 }
}
