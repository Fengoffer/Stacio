import XCTest
import StacioAgentBridge
@testable import StacioApp

@MainActor
final class AgentCommandDeliveryTests: XCTestCase {
    private let prompt = "test@host:~$ "
    private func marker(_ code: String = "0", stages: String = "0") -> String {
        "\u{1b}]7777;StacioExit=\(code);\(stages)\u{7}\u{1b}]7;file://host/home/test\u{1b}\\"
    }

    func testStatusRequiresCompleteFrameAndValidExitCode() throws {
        let frame = marker("1", stages: "0 1")
        for i in frame.indices {
            XCTAssertNil(AgentTerminalExecutor.shellEnd(in: "data\n" + String(frame[..<i])))
        }
        let done = try XCTUnwrap(AgentTerminalExecutor.shellEnd(in: "data\n" + frame + prompt))
        XCTAssertEqual(done.exitCode, 1)
        XCTAssertEqual(done.body, "data\n")
        XCTAssertEqual(done.pipelineExitCodes, [0, 1])
        XCTAssertNil(AgentTerminalExecutor.shellEnd(in: marker("256")))
        XCTAssertNil(AgentTerminalExecutor.shellEnd(in: marker("0", stages: "999 0")))
        XCTAssertNil(AgentTerminalExecutor.shellEnd(in: marker("0", stages: "")))
        XCTAssertNil(AgentTerminalExecutor.shellEnd(in: "StacioExit=0;0\n"))
        XCTAssertNil(AgentTerminalExecutor.shellEnd(in: "result\n" + prompt))
        let end = "\u{1b}]133;D;7\u{7}"
        XCTAssertNil(AgentTerminalExecutor.shellEnd(in: end))
        XCTAssertNil(AgentTerminalExecutor.shellEnd(in: "\u{1b}]133;C\u{7}partial\u{1b}]133;D;300\u{7}"))
        XCTAssertNil(AgentTerminalExecutor.shellEnd(in: end + "still running\n" + prompt, returnedPrompt: prompt.trimmingCharacters(in: .whitespaces)))
        let returned = AgentTerminalExecutor.shellEnd(in: "answer\n" + end + prompt, returnedPrompt: prompt.trimmingCharacters(in: .whitespaces))
        XCTAssertEqual(returned?.exitCode, 7)
        XCTAssertEqual(returned?.body, "answer\n")
        let pair = "\u{1b}]133;C\u{7}answer\n\u{1b}]133;D\u{7}" + frame + prompt
        XCTAssertEqual(AgentTerminalExecutor.shellEnd(in: pair)?.pipelineExitCodes, [0, 1])
        XCTAssertEqual(AgentTerminalExecutor.shellEnd(in: pair)?.body, "answer\n")
        XCTAssertNil(AgentTerminalExecutor.shellEnd(in: frame, allowStatus: false))
        XCTAssertNil(AgentTerminalExecutor.shellEnd(in: frame + prompt + "pwd\r\nworking", command: "pwd"))
    }

    func testPromptInOutputAndSplitStatusDoNotStealACommandResult() async throws {
        let terminal = DeliveryTerminal()
        terminal.transcript = marker() + prompt
        let executor = AgentTerminalExecutor(resolver: ShellEventResolver(target: terminal))
        executor.pollInterval = 0.01
        let target = AgentTerminalExecutor.Target(runtimeID: "t1", connectionGeneration: 1, title: "test")
        let work = Task { await executor.execute(command: "slow", on: target, timeout: 3, onStart: {}) }
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertTrue(executor.hasActiveExecution)
        let frame = marker("5", stages: "5")
        terminal.transcript += "\nactual-result\n" + String(frame.dropLast())
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(executor.hasActiveExecution)
        terminal.transcript += String(frame.suffix(1)) + prompt
        let result = await work.value
        XCTAssertEqual(result.exitCode, 5)
        XCTAssertEqual(result.output, "test@host:~$ \nactual-result")
    }

    func testPendingCommandCannotBeReleasedByAPrintedPrompt() async throws {
        let target = AgentTerminalExecutor.Target(runtimeID: "t1", connectionGeneration: 1, title: "test")
        for integrated in [true, false] {
            let terminal = DeliveryTerminal()
            terminal.transcript = (integrated ? marker() : "") + prompt
            let executor = AgentTerminalExecutor(resolver: ShellEventResolver(target: terminal))
            executor.pollInterval = 0.01
            let command = integrated ? "slow" : "open-event"
            let first = await executor.execute(command: command, on: target, timeout: 0.1, onStart: {})
            XCTAssertEqual(first.completion, .unconfirmed)
            let blocked = await executor.execute(command: "pwd", on: target, timeout: 0.1, onStart: {})
            XCTAssertEqual(blocked.completion, .unconfirmed)
            XCTAssertEqual(terminal.inputs, [command + "\r"])
            terminal.transcript += "\ncompleted\n" + (integrated ? marker() : "\u{1b}]133;D;0\u{7}") + prompt
            let next = await executor.execute(command: "pwd", on: target, timeout: 0.5, onStart: {})
            XCTAssertEqual(next.output, "/sample/path")
            XCTAssertEqual(next.exitCode, 0)
        }
    }

    func testLostStatusHookLeavesAnUnconfirmedResultWithoutUnlockingTheTerminal() async throws {
        let terminal = DeliveryTerminal()
        terminal.transcript = marker() + prompt
        let executor = AgentTerminalExecutor(resolver: ShellEventResolver(target: terminal))
        executor.pollInterval = 0.01
        executor.commandTimeout = 0.12
        let target = AgentTerminalExecutor.Target(runtimeID: "t1", connectionGeneration: 1, title: "test")
        let work = Task { await executor.execute(command: "slow", on: target, timeout: .infinity, onStart: {}) }
        try await Task.sleep(for: .milliseconds(350))
        if executor.hasActiveExecution {
            XCTFail("A missing status frame stalled the turn")
            terminal.transcript += marker()
        }
        let result = await work.value
        XCTAssertEqual(result.completion, .unconfirmed)
        XCTAssertTrue(result.errorMessage?.contains("未收到") == true)
        let blocked = await executor.execute(command: "pwd", on: target, timeout: 0.2, onStart: {})
        XCTAssertEqual(blocked.completion, .unconfirmed)
        XCTAssertEqual(terminal.inputs, ["slow\r"])
    }

    func testBareShellWithoutFinalNewlineKeepsTheOutputBeforeItsPrompt() async throws {
        let shell = try AgentCoreTests.LiveShell(prompt: "dev ❯ ")
        defer { shell.terminate() }
        try await shell.waitForPrompt()
        let terminal = DeliveryTerminal()
        terminal.shell = shell
        let executor = AgentTerminalExecutor(resolver: ShellEventResolver(target: terminal))
        executor.pollInterval = 0.02
        let target = AgentTerminalExecutor.Target(runtimeID: "t1", connectionGeneration: 1, title: "test")
        let result = await executor.execute(command: "printf answer", on: target, timeout: 1, onStart: {})
        XCTAssertEqual(result.completion, .unknown)
        XCTAssertEqual(result.output, "answer")
    }

    func testSplitPipelineStatusTakesPrecedenceOverShellEvent() async throws {
        let terminal = DeliveryTerminal()
        terminal.transcript = marker() + prompt
        let executor = AgentTerminalExecutor(resolver: ShellEventResolver(target: terminal))
        executor.pollInterval = 0.01
        let target = AgentTerminalExecutor.Target(runtimeID: "t1", connectionGeneration: 1, title: "test")
        let work = Task { await executor.execute(command: "open-event", on: target, timeout: 2, onStart: {}) }
        for _ in 0..<100 where terminal.inputs.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(terminal.inputs, ["open-event\r"])
        terminal.transcript += "\nbody\n\u{1b}]133;D;0\u{7}"
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(executor.hasActiveExecution)
        terminal.transcript += marker("0", stages: "1 0") + prompt
        let result = await work.value
        XCTAssertEqual(result.pipelineExitCodes, [1, 0])
        XCTAssertEqual(result.output, "test@host:~$ \nbody")
    }

    func testDisconnectKeepsFinalBytesButNeverReadsReplacementConnection() async throws {
        for change in [false, true] {
            let terminal = DeliveryTerminal()
            terminal.replaceOnClose = change
            let executor = AgentTerminalExecutor(resolver: ShellEventResolver(target: terminal))
            executor.pollInterval = 0.01
            let result = await executor.execute(command: "disconnect",
                on: .init(runtimeID: "t1", connectionGeneration: 1, title: "test"), timeout: 1, onStart: {})
            XCTAssertEqual(result.completion, .unconfirmed)
            XCTAssertNil(result.exitCode)
            XCTAssertEqual(result.output, change ? "" : "last-bytes")
            XCTAssertNotNil(result.errorMessage)
        }
    }

    func testCancelDuringStartResumesOnceAndBlocksTheNextInput() async {
        let terminal = DeliveryTerminal()
        terminal.transcript = marker() + prompt
        let executor = AgentTerminalExecutor(resolver: ShellEventResolver(target: terminal))
        let target = AgentTerminalExecutor.Target(runtimeID: "t1", connectionGeneration: 1, title: "test")
        let result = await executor.execute(command: "slow", on: target, timeout: 1) {
            XCTAssertTrue(executor.cancelActive())
        }
        XCTAssertTrue(result.wasCancelled)
        XCTAssertFalse(executor.cancelActive())
        let blocked = await executor.execute(command: "pwd", on: target, timeout: 0.1, onStart: {})
        XCTAssertEqual(blocked.completion, .unconfirmed)
        XCTAssertEqual(terminal.inputs, ["slow\r", "\u{03}"])
    }

    func testRolledTranscriptDoesNotDropAnOutputLineEqualToTheCommand() async {
        let terminal = DeliveryTerminal()
        let executor = AgentTerminalExecutor(resolver: ShellEventResolver(target: terminal))
        executor.pollInterval = 0.01
        let target = AgentTerminalExecutor.Target(runtimeID: "t1", connectionGeneration: 1, title: "test")
        let result = await executor.execute(command: "rollover", on: target, timeout: 1, onStart: {})
        XCTAssertEqual(result.output, "rollover\nlast-line")
        XCTAssertTrue(result.truncated)
        let header = AgentCommandResult(command: "rollover", result: result).header.text
        XCTAssertTrue(header.contains("仅保留"))
    }

    func testStoredUnknownAndUpstreamStatusRemainNeutralWhenReloaded() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AgentStore(rootDirectory: root, saveDebounce: 0)
        var old = AgentToolInvocation(id: "a", name: AgentToolCatalog.terminalCommand, title: "terminal",
                                      argumentsJSON: "{}", status: .success, output: "private", completionState: .unknown)
        old.recordingScope = "none"
        var pipeline = old
        pipeline.id = "b"
        pipeline.completionState = .confirmed
        pipeline.exitCode = 0
        pipeline.pipelineExitCodes = [1, 0]
        pipeline.status = .returned
        let conversation = AgentConversation(items: [old, pipeline].map { AgentItem(kind: .tool, tool: $0) })
        store.save(conversation, immediately: true)
        let saved = try XCTUnwrap(store.load(id: conversation.id))
        let tools = saved.items.compactMap(\.tool)
        XCTAssertEqual(tools.map(\.status), [.returned, .returned])
        XCTAssertEqual(tools.map(\.statusLabel), ["退出码未知", "管道需核对"])
        XCTAssertTrue(tools.allSatisfy { $0.output.isEmpty })
        XCTAssertEqual(tools.last?.pipelineExitCodes, [1, 0])
        XCTAssertEqual(store.loadAll().first?.items, saved.items)
    }

    func testPrefixedEchoIsRemovedExactlyOnceAndPreservesRealOutput() {
        let command = "ls -l"
        let echoed = "\u{1B}[32m" + prompt + "\u{1B}[0m" + command + "\r\n"
        let cleaned = AgentTerminalExecutor.clean(echoed + command + "\r\n" + prompt, command: command,
            trailingPrompt: "test@host:~$", previousPrompt: "test@host:~$")
        XCTAssertEqual(cleaned, command)
        XCTAssertEqual(AgentTerminalExecutor.clean("log entry: ls -l\n", command: command), "log entry: ls -l")
        XCTAssertEqual(AgentTerminalExecutor.clean(echoed + prompt, command: command, trailingPrompt: "test@host:~$"), "")
        let redraw = "\u{1b}[1m\u{1b}[7m%\u{1b}[27m\u{1b}[0m" + String(repeating: " ", count: 81) + "\r \r"
        let zle = "e\u{8}echo 100%\u{1b}[?2004l\r\r\n100%"
        XCTAssertEqual(AgentTerminalExecutor.clean(zle + redraw, command: "echo 100%"), "100%")
        XCTAssertEqual(AgentTerminalExecutor.clean("100%\r\n%\r\n", command: nil), "100%\n%")
    }

    func testWrappedReadlineAndZLEEchoDoNotHideTheErrorLine() {
        let command = "find . -maxdepth3 -type f -name \"does-not-exist\""
        let diagnostic = "find: -maxdepth3: unknown primary or operator"
        for echo in [
            command.replacingOccurrences(of: "not-exist", with: "not \r-exist") + "\r\n",
            "f\u{8}" + command.replacingOccurrences(of: "not-exist", with: "not \r\u{1b}[K-\r-exist") + "\u{1b}[?2004l\r\r\n"
        ] {
            let output = AgentTerminalExecutor.clean(echo + diagnostic + "\r\n" + command + "\r\n", command: command)
            XCTAssertEqual(output, diagnostic + "\n" + command)
            XCTAssertNotNil(AgentCommandResult.shellFailure(command: command, output: output))
        }
        let progress = "download started \r90%\r100%\r\n"
        XCTAssertEqual(AgentTerminalExecutor.clean(progress, command: command), "download started \n90%\n100%")
    }

    func testParameterDiagnosticsAndNoFalseFailureOnPrintedData() {
        for option in ["-maxdepth3", "-maxdepth2", "-maxdepth1", "-maxdepth4", "-perm0664", "-size128c"] {
            let result = AgentExecutionResult(output: "find: unknown predicate '\(option)'", exitCode: nil,
                                              completion: .unknown, errorMessage: nil, wasCancelled: false)
            let report = AgentCommandResult(command: "find . \(option) -type f", result: result)
            XCTAssertEqual(report.diagnostic, AgentCommandResult.findOptionHint)
            XCTAssertTrue(report.failedFindOption)
        }
        XCTAssertNil(AgentSession.shellFailureDiagnostic(command: "cat demo.log", output: "find: unknown predicate '-maxdepth3'"))
        XCTAssertNotNil(AgentSession.shellFailureDiagnostic(command: "ls missing", output: "ls: missing: No such file or directory"))
        XCTAssertFalse(AgentCommandResult.joinedFindOption(in: "find . -name '-maxdepth3'"))
        XCTAssertFalse(AgentCommandResult.joinedFindOption(in: "find . -maxdepth 3 -size 128c"))
        let result = AgentExecutionResult(output: "find: unknown predicate '-maxdepth3'", exitCode: 0,
            completion: .confirmed, errorMessage: nil, wasCancelled: false, pipelineExitCodes: [1, 0])
        let report = AgentCommandResult(command: "find . -maxdepth3 | head", result: result)
        XCTAssertEqual(report.status, .failure)
        XCTAssertTrue(report.header.text.contains("1,0"))
    }

    func testRetryHintOnlyRecognizesActualFindOptions() {
        for valid in [
            "find '/tmp/literal -maxdepth3 files' -print",
            "find /tmp/escaped\\ -maxdepth3 -print",
            "find . -name -size128c -print",
            "find . -type f -exec echo -perm0664 {} +",
            "find . -print # -maxdepth3",
            "find . -print | grep -- -perm0664",
            "find . -printf 'size -size128c file'",
            "printf 'find . -size128c'"
        ] {
            XCTAssertFalse(AgentCommandResult.joinedFindOption(in: valid), valid)
        }
        for invalid in [
            "find . -name '*.txt' -maxdepth3",
            "/usr/bin/find '/tmp/a|b' -type f -size128c",
            "find . -not -path '*/cache/*' -perm0664 | head"
        ] {
            XCTAssertTrue(AgentCommandResult.joinedFindOption(in: invalid), invalid)
        }
    }

    func testOutputPolicyPreservesEvidenceAndRedactsBeforeTrimming() {
        let raw = "first\nAuthorization: Bearer fixture-private-data\n" + String(repeating: "sample\n", count: 500) + "last"
        let result = AgentExecutionResult(output: raw, exitCode: nil, completion: .unknown, errorMessage: nil, wasCancelled: false)
        func output(_ mode: String, compress: Bool = false) -> String {
            AgentCommandResult.modelOutput(result, limit: 256, mode: mode, compress: compress)
        }
        let bounded = output("boundedHeadTail")
        XCTAssertTrue(bounded.hasPrefix("first"))
        XCTAssertTrue(bounded.hasSuffix("last"))
        XCTAssertTrue(bounded.contains("已省略"))
        XCTAssertLessThanOrEqual(bounded.count, 256)
        XCTAssertEqual(output("excluded"), "已按用户设置排除终端输出。")
        XCTAssertTrue(output("summaryOnly").contains("摘要"))
        for text in [bounded, output("summaryOnly"), output("boundedHeadTail", compress: true)] {
            XCTAssertFalse(text.contains("fixture-private-data"))
        }
        let report = AgentCommandResult(command: "demo", result: result)
        XCTAssertEqual(report.status, .returned)
        XCTAssertTrue(report.header.text.contains("未报告退出码"))
    }

    func testWireCarriesEveryResultAndRecoveryDoesNotExecuteSameBadOption() async throws {
        let (items, inputs) = try await runTurn("delivery")
        XCTAssertEqual(inputs, ["find . -maxdepth3\r", "pwd\r", "ls\r", "find . -maxdepth 2\r"])
        let cards = items.compactMap(\.tool)
        XCTAssertEqual(cards.map(\.status), [.failure, .success, .success, .rejected, .success])
        XCTAssertEqual(cards.first?.output, "find: unknown predicate '-maxdepth3'")
        XCTAssertEqual(cards.last?.pipelineExitCodes, [0, 0])
        XCTAssertEqual(Set(cards.map(\.id)).count, 5)
        XCTAssertEqual(items.last?.text, "verified-all-results")
    }

    func testTransportFailureKeepsLocalResultAndNeverReexecutes() async throws {
        let (items, inputs) = try await runTurn("drop-report")
        XCTAssertEqual(inputs, ["pwd\r"])
        XCTAssertEqual(items.compactMap(\.tool).first?.exitCode, 0)
        XCTAssertEqual(items.last?.kind, .error)
        XCTAssertTrue(items.last?.text.contains("未能确认模型收到结果") == true)
    }

    func testIncompleteModelResponseCannotRunAnApparentToolCall() async throws {
        for mode in ["stream-eof", "stream-length", "stream-corrupt", "stream-after-done", "stream-bad-arguments"] {
            let (items, inputs) = try await runTurn(mode)
            XCTAssertEqual(inputs, [], mode)
            XCTAssertEqual(items.last?.kind, .error, mode)
        }
    }

    func testFinishReasonOrFinalUnterminatedDoneLineCanCompleteAnSSECall() async throws {
        for mode in ["stream-reason", "stream-final-line", "stream-fragments"] {
            let (items, inputs) = try await runTurn(mode)
            XCTAssertEqual(inputs, ["pwd\r"], mode)
            XCTAssertEqual(items.last?.text, "verified-complete-stream")
        }
    }

    func testEmptyReplyThenTransportFailureStillWarnsAboutUndeliveredResult() async throws {
        let (items, inputs) = try await runTurn("empty-reply")
        XCTAssertEqual(inputs, ["pwd\r"])
        XCTAssertEqual(items.last?.kind, .error)
        XCTAssertTrue(items.last?.text.contains("未能确认模型收到结果") == true)
    }

    func testResultCannotMoveToAnotherEndpointWhenSettingsChangeDuringApproval() async throws {
        let (items, inputs) = try await runTurn("endpoint")
        XCTAssertEqual(inputs, ["pwd\r"])
        XCTAssertEqual(items.last?.text, "verified-same-endpoint")
    }

    func testRefusedTerminalInputIsReportedAsNotSent() async throws {
        let (items, inputs) = try await runTurn("not-sent")
        XCTAssertEqual(inputs, [])
        XCTAssertEqual(items.compactMap(\.tool).first?.status, .failure)
        XCTAssertNil(items.compactMap(\.tool).first?.completionState)
        XCTAssertEqual(items.last?.text, "verified-not-sent")
    }

    func testRealShellResultsReachTheNextRequestWithoutChangingInput() async throws {
        for zsh in [false, true] {
            let shell = try AgentCoreTests.LiveShell(zsh: zsh)
            defer { shell.terminate() }
            try await shell.waitForPrompt()
            shell.send(TerminalOSC7ShellIntegration.quietRemoteBootstrapCommand())
            try await shell.waitForPrompt(after: "\u{1b}]7777;StacioExit=")
            let (items, inputs) = try await runTurn("shell", shell: shell)
            let cards = items.compactMap(\.tool)
            XCTAssertEqual(inputs, ["echo test-output\r", "false\r", "false | true\r", "ls /missing-stacio-qa-file\r"])
            XCTAssertEqual(cards.map(\.exitCode), [0, 1, 0, 1])
            XCTAssertEqual(cards.map(\.completionState), Array(repeating: .confirmed, count: 4))
            XCTAssertEqual(cards.first?.output, "test-output")
            XCTAssertEqual(cards.dropFirst().first?.output, "")
            XCTAssertEqual(cards.dropFirst(2).first?.statusLabel, "管道需核对")
            XCTAssertEqual(cards.last?.status, .failure)
            XCTAssertEqual(items.last?.text, "verified-shell")
        }
    }

    func testOversizedReplyDoesNotLeaveAnExecutedCommandWithoutReportSpace() async throws {
        let (items, inputs) = try await runTurn("oversized")
        XCTAssertTrue(inputs.isEmpty)
        XCTAssertTrue(items.last?.text.contains("本批未执行") == true)
    }

    private func runTurn(_ mode: String, shell: AgentCoreTests.LiveShell? = nil) async throws -> ([AgentItem], [String]) {
        let suite = "StacioCommandDelivery.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = AppSettingsStore(defaults: defaults)
        let model = AIProviderModelConfiguration(id: "model", isEnabled: true, isManual: true, wasReturnedByLatestCatalog: false)
        let provider = AIProviderConfiguration(id: UUID(), profile: .openAICompatible, displayName: "Test",
            baseURL: "https://example.invalid/v1", models: [model], defaultModelID: model.id,
            compatibilityProtocol: .chatCompletions, maxRetryCount: 0, requestTimeoutSeconds: 10,
            userAgent: "Stacio", isEnabled: true, lastVerifiedAt: nil, lastModelSyncAt: nil)
        try settings.saveAIProviderSettings(.init(aiProviders: [provider], defaultAIProviderID: provider.id))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DeliveryProtocol.self]
        let terminal = DeliveryTerminal()
        terminal.shell = shell
        terminal.rejectInput = mode == "not-sent"
        let session = AgentSession(store: AgentStore(rootDirectory: root, saveDebounce: 0),
            providerResolver: AgentProviderResolver(settingsStore: settings, keyStore: DeliveryKeys()),
            modelClient: AgentModelClient(configuration: config), terminalLister: FixedTerminalLister(),
            executorResolver: ShellEventResolver(target: terminal))
        session.selectTerminal(runtimeID: "t1")
        session.setPermissionMode(.supervised)
        session.updateDraft(mode)
        session.send()
        for _ in 0..<500 where session.isRunning {
            if session.pendingApproval != nil {
                if mode == "endpoint" {
                    var changed = provider
                    changed.baseURL = "https://changed.invalid/v1"
                    try settings.saveAIProviderSettings(.init(aiProviders: [changed], defaultAIProviderID: changed.id))
                }
                session.approvePending(.once)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        if session.isRunning { session.stop(); XCTFail("Tool loop stalled") }
        return (session.active.items, terminal.inputs)
    }
}

private final class DeliveryKeys: AIApiKeyStoring {
    func saveAPIKey(_ apiKey: String, for providerID: UUID) throws {}
    func readAPIKey(for providerID: UUID) throws -> String? { "fixture" }
    func deleteAPIKey(for providerID: UUID) throws {}
}

@MainActor
private final class DeliveryTerminal: AgentTerminalTarget {
    let runtimeID = "t1"
    let agentTitle = "test"
    var agentRuntimeGeneration: UInt64 = 1
    var isAgentRuntimeConnected = true
    var replaceOnClose = false
    var agentLiveSessionContext: TunnelLiveSessionContext? { nil }
    var shell: AgentCoreTests.LiveShell?
    var supportsAgentCompletionMarker: Bool { true }
    var agentTerminalOutputTranscript: String { shell?.transcript ?? transcript }
    var transcript = "qa@host:~# "
    private var captureLimit = Int.max
    func agentOutput(since position: Int, limit: Int) -> String {
        let bytes = agentTerminalOutputTranscript.utf8
        let count = min(max(0, bytes.count - position), limit, captureLimit)
        return String(decoding: bytes.suffix(count), as: UTF8.self)
    }
    var inputs: [String] = []
    func appendAgentTrace(_ event: AgentTraceEvent) {}
    var rejectInput = false
    func sendAgentInput(_ bytes: [UInt8]) -> Bool {
        guard !rejectInput else { return false }
        sendInput(bytes)
        return true
    }
    func sendInput(_ bytes: [UInt8]) {
        let text = String(decoding: bytes, as: UTF8.self)
        inputs.append(text)
        if text == "\u{03}" { return }
        if let shell { shell.send(text); return }
        if text == "disconnect\r" {
            transcript += "disconnect\r\nlast-bytes"
            if replaceOnClose { agentRuntimeGeneration += 1 } else { isAgentRuntimeConnected = false }
            return
        }
        if text == "slow\r" { transcript += "slow\r\ntest@host:~$ "; return }
        if text == "open-event\r" { transcript += "open-event\r\n\u{1b}]133;C\u{7}test@host:~$ "; return }
        let prompt = "qa@host:~# "
        transcript += prompt + text + "\n"
        switch text {
        case "find . -maxdepth3\r":
            transcript += "find: unknown predicate '-maxdepth3'\n"
        case "pwd\r":
            transcript += "/sample/path\n\u{1b}]7777;StacioExit=0;0\u{7}\u{1b}]7;file://host/sample/path\u{1b}\\"
        case "ls\r":
            transcript += "\u{1b}]133;C\u{7}\u{1b}]133;D;0\u{7}"
        case "rollover\r":
            let kept = "rollover\r\nlast-line\r\n\u{1b}]7777;StacioExit=0;0\u{7}\u{1b}]7;file://host/sample/path\u{1b}\\"
            transcript += "discarded\r\n" + kept
            captureLimit = (kept + prompt).utf8.count
        case "find . -maxdepth 2\r":
            transcript += "start-sample\n" + String(repeating: "data\n", count: 12000) + "end-sample\n"
            transcript += "\u{1b}]7777;StacioExit=0;0 0\u{7}\u{1b}]7;file://host/sample/path\u{1b}\\"
        default: XCTFail("Unexpected terminal input")
        }
        transcript += prompt
    }
}

/// Receives the actual serialized HTTP body. Return a positive answer only if
/// every tool reply matches its own call. Nothing leaves the test process.
private final class DeliveryProtocol: URLProtocol {
    typealias Row = [String: Any]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    private func payload() throws -> [Row] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = stream.read(&bytes, maxLength: bytes.count)
                if n < 0 { throw URLError(.cannotDecodeContentData) }
                if n == 0 { break }
                data.append(contentsOf: bytes.prefix(n))
            }
        }
        let json = try JSONSerialization.jsonObject(with: data) as? Row
        return json?["messages"] as? [Row] ?? []
    }

    private func message(_ request: [Row]) throws -> Row {
        let mode = request.first { $0["role"] as? String == "user" }?["content"] as? String
        let replies = request.filter { $0["role"] as? String == "tool" }
        let calls = request.flatMap { $0["tool_calls"] as? [Row] ?? [] }
        func batch(_ commands: [String]) throws -> Row {
            let calls: [Row] = try commands.enumerated().map { index, command in
                let args = try JSONSerialization.data(withJSONObject: ["command": command, "terminal_id": "t1"])
                return ["id": "reused", "index": index, "type": "function",
                        "function": ["name": "execute_terminal_command", "arguments": String(decoding: args, as: UTF8.self)]]
            }
            return ["tool_calls": calls]
        }
        if replies.isEmpty && calls.isEmpty {
            if mode?.hasPrefix("stream-") == true || ["empty-reply", "endpoint", "not-sent"].contains(mode) { return try batch(["pwd"]) }
            if mode == "oversized" { return try batch(["pwd" + String(repeating: " ", count: 200000)]) }
            if mode == "drop-report" { return try batch(["pwd"]) }
            if mode == "shell" { return try batch(["echo test-output", "false", "false | true", "ls /missing-stacio-qa-file"]) }
            return try batch(["find . -maxdepth3", "pwd", "ls"])
        }
        if mode == "drop-report" { throw URLError(.networkConnectionLost) }
        if mode == "not-sent" {
            let result = replies.first?["content"] as? String ?? ""
            let accurate = result.contains("未发送") && !result.contains("未确认命令结束") && !result.contains("退出码")
            return ["content": accurate ? "verified-not-sent" : "confused-with-execution"]
        }
        if mode == "endpoint" {
            let same = self.request.url?.host == "example.invalid" && (replies.first?["content"] as? String)?.contains("/sample/path") == true
            return ["content": same ? "verified-same-endpoint" : "changed-endpoint"]
        }
        if mode == "empty-reply" {
            let instructions = request.first?["content"] as? String ?? ""
            if instructions.contains("上一条回复") { throw URLError(.networkConnectionLost) }
            return ["content": ""]
        }
        if mode?.hasPrefix("stream-") == true { return ["content": "verified-complete-stream"] }
        let identifiers = replies.compactMap { $0["tool_call_id"] as? String }
        let results = replies.compactMap { $0["content"] as? String }
        guard identifiers.count == replies.count, Set(identifiers).count == identifiers.count,
              identifiers == calls.compactMap({ $0["id"] as? String }),
              replies.allSatisfy({ Set($0.keys) == ["role", "tool_call_id", "content"] }) else {
            return ["content": "mismatched-id"]
        }
        if mode == "shell" {
            guard results.count == 4, results[0].contains("退出码：0"), results[0].contains("test-output"),
                  results[1].contains("退出码：1"), results[1].contains("无输出"),
                  results[2].contains("1,0"), results[2].contains("上游"),
                  results[3].contains("No such file or directory"), results[3].contains("退出码：1"),
                  results.allSatisfy({ !$0.contains("StacioExit") }) else { return ["content": "missing-shell-data"] }
            return ["content": "verified-shell"]
        }
        guard results.count >= 3, results[0].contains("find: unknown predicate"), results[0].contains("空格"),
              !results[0].contains("qa@host"), !results[0].contains("退出码：0"),
              results[1].contains("退出码：0"), results[1].contains("/sample/path"),
              results[2].contains("退出码：0"), results[2].contains("无输出") else {
            return ["content": "missing-result"]
        }
        if replies.count == 3 { return try batch(["find . -maxdepth2", "find . -maxdepth 2"]) }
        guard results.count == 5, results[3].contains("未执行"), results[4].contains("start-sample"),
              results[4].contains("end-sample"), results[4].contains("0,0") else { return ["content": "wrong-followup"] }
        return ["content": "verified-all-results"]
    }

    override func startLoading() {
        do {
            let rows = try payload()
            let reply = try message(rows)
            let mode = reply["tool_calls"] == nil ? nil : rows.first { $0["role"] as? String == "user" }?["content"] as? String
            let frame = try JSONSerialization.data(withJSONObject: ["choices": [["delta": reply]]])
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let done = "data: [DONE]\n\n"
            if mode == "stream-fragments" {
                // Split the JSON argument across SSE events, then split the
                // transport bytes inside a UTF-8 scalar, as a real stream can.
                let first: Row = ["index": 0, "id": "fragment", "type": "function",
                    "function": ["name": "execute_terminal_command", "arguments": "{\"command\":\"pw"]]
                let last: Row = ["index": 0, "function": ["arguments": "d\",\"terminal_id\":\"t1\",\"purpose_zh\":\"目录\"}"]]
                for fragment in [first, last] {
                    let object: Row = ["choices": [["delta": ["tool_calls": [fragment]]]]]
                    let json = try JSONSerialization.data(withJSONObject: object)
                    let event = Data("data: ".utf8) + json + Data("\r\n\r\n".utf8)
                    let cut = event.range(of: Data("目".utf8)).map { $0.lowerBound + 1 } ?? 8
                    client?.urlProtocol(self, didLoad: event.prefix(cut))
                    client?.urlProtocol(self, didLoad: event.dropFirst(cut))
                }
                client?.urlProtocol(self, didLoad: Data(done.utf8))
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let ending: String
            switch mode {
            case "stream-eof": ending = ""
            case "stream-length": ending = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n\n" + done
            case "stream-corrupt": ending = "data: {\"choices\":\n\n" + done
            case "stream-bad-arguments":
                let partial = ["index": 1, "type": "function", "function": ["name": "execute_terminal_command", "arguments": "{\"command\":"]] as Row
                let data = try JSONSerialization.data(withJSONObject: ["choices": [["delta": ["tool_calls": [partial]]]]])
                ending = "data: " + String(decoding: data, as: UTF8.self) + "\n\n" + done
            case "stream-after-done": ending = done + "data: " + String(decoding: frame, as: UTF8.self) + "\n\n"
            case "stream-reason": ending = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n"
            case "stream-final-line": ending = "data: [DONE]"
            default: ending = done
            }
            client?.urlProtocol(self, didLoad: Data("data: ".utf8) + frame + Data("\n\n".utf8))
            client?.urlProtocol(self, didLoad: Data(ending.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
