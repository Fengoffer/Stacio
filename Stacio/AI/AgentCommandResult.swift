import Foundation
import StacioAgentBridge

/// A terminal returning, a shell succeeding, and a meaningful application
/// result are different observations. Keep the same evidence on the card and
/// in the tool reply. The caller applies the user's output policy separately.
struct AgentCommandResult {
    let status: AgentToolStatus
    let diagnostic: String?
    let header: AgentRequestBudget.ToolHeader
    let failedFindOption: Bool

    init(command: String, result: AgentExecutionResult) {
        let pipeline = result.pipelineExitCodes
        let reportedError = Self.shellFailure(command: command, output: result.output)
        let failedStage = pipeline.dropLast().contains { $0 != 0 }
        failedFindOption = result.errorMessage == nil && (result.exitCode != 0 || failedStage)
            && reportedError == Self.findParameterError && Self.joinedFindOption(in: command)
        let reason: String?
        if let error = result.errorMessage {
            reason = error
        } else if let reportedError, result.exitCode != 0 || failedStage {
            reason = failedFindOption ? Self.findOptionHint : reportedError
        } else if let code = result.exitCode, code != 0 {
            reason = "命令退出码：\(code)"
        } else {
            reason = nil
        }
        diagnostic = reason
        if result.wasCancelled {
            status = .cancelled
        } else if reason != nil || result.completion == .unconfirmed {
            status = .failure
        } else {
            status = failedStage || result.exitCode == nil ? .returned : .success
        }

        var details: [String] = []
        if let code = result.exitCode {
            details.append("命令退出码：\(code)")
        } else if result.completion == .unknown {
            details.append("终端已返回，未报告退出码。根据实际输出判断，勿假定成功。")
        } else {
            details.append("未确认命令结束。")
        }
        if !pipeline.isEmpty {
            let stages = pipeline.prefix(16).map(String.init).joined(separator: ",")
            details.append("管道各段退出码（从左到右）：\(stages)" + (pipeline.count > 16 ? "…" : ""))
            if failedStage { details.append("上游存在非零状态，请结合输出判断。") }
        }
        if let reason, !details.contains(reason) { details.append(reason) }
        if result.truncated { details.append("终端缓冲区仅保留了末尾输出。") }
        header = .init(text: details.joined(separator: "\n") + "\n",
                       compact: status == .success ? "退出码0" : status == .returned ? "未确认" : "失败",
                       isExecution: true)
    }

    /// Only diagnose the invoked program's own error format. A search hit in
    /// a log, text printed by printf, etc. is not execution status evidence.
    static func shellFailure(command: String, output: String) -> String? {
        guard let executable = command.split(whereSeparator: \.isWhitespace).first,
              executable.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_-./".contains($0)) }),
              let first = output.firstIndex(where: { !$0.isWhitespace }) else { return nil }
        let line = String(output[first...].prefix(1024).prefix(while: { !$0.isNewline })).trimmingCharacters(in: .whitespaces)
        if line == "\(executable): command not found" || line.hasSuffix(": \(executable): command not found")
            || line.hasSuffix(": command not found: \(executable)") {
            return "终端报告找不到命令。"
        }
        let program = String(executable.split(separator: "/").last ?? executable)
        guard !command.contains("--help") else { return nil }
        if program == "curl", line.hasPrefix("curl: ") {
            return "curl 报告错误，请根据输出修正参数或处理连接故障。"
        }
        if program == "mpstat", line.hasPrefix("Usage: mpstat ") {
            return "终端返回了用法说明。请核对参数，勿原样重试。"
        }
        guard line.hasPrefix(program + ": ") || line.hasPrefix(executable + ": ") else { return nil }
        if program == "find",
           ["unknown predicate", "unrecognized option", "unknown primary", "unknown option",
            "paths must precede expression", "invalid argument", "未知的谓词", "未知的判断", "无效的参数"]
            .contains(where: { line.contains($0) }) {
            return findParameterError
        }
        guard ["ls", "cat", "find", "head", "tail", "grep", "stat", "du", "wc", "ss", "ps", "awk", "sed"].contains(program)
        else { return nil }
        if ["No such file or directory", "Permission denied", "Not a directory", "Is a directory",
            "没有那个文件或目录", "没有此文件或目录", "权限不够", "拒绝访问"].contains(where: { line.hasSuffix($0) }) {
            return "\(program) 报告文件或目录访问失败。"
        }
        if ["invalid option", "unrecognized option", "illegal option", "unknown option",
            "invalid argument", "无效的选项", "无法识别的选项"].contains(where: { line.contains($0) }) {
            return "\(program) 报告参数错误。"
        }
        return nil
    }

    private static let findParameterError = "find 参数错误，请根据终端原文修正后再试。"
    static let findOptionHint = "find 参数与数值连写。请保留参数和数值之间的空格，例如 -maxdepth 2，勿只更换路径或数字重试。"

    @MainActor
    static func modelOutput(_ result: AgentExecutionResult, limit: Int, mode: String, compress: Bool) -> String {
        guard mode != "excluded" else { return "已按用户设置排除终端输出。" }
        guard !result.output.isEmpty else { return result.completion == .unconfirmed ? "未取得终端输出。" : "无输出内容。" }
        if mode == "boundedHeadTail" && !compress {
            // Truncating first could expose part of a secret or lose the first error line.
            let redacted = AgentProtocolRedaction.redactPreservingLineBreaks(result.output)
            return AgentSession.excerpt(redacted, limit: limit, omission: outputOmission)
        }
        let text = AIAssistantCoordinator.agentTerminalContext(result.output, limit: limit, mode: mode, compress: compress)
        return text.isEmpty ? "无可提供的终端输出。" : text
    }

    static let outputOmission = "\n[中间输出已省略]\n"

    // This is a retry hint, never an authorization rule or a shell rewrite.
    static func joinedFindOption(in command: String) -> Bool {
        guard !command.contains(where: \.isNewline),
              let executable = command.split(maxSplits: 1, whereSeparator: \.isWhitespace).first,
              executable.split(separator: "/").last == "find" else { return false }
        // Inspect only literal options of the first find invocation. Keep the
        // quotes and escapes so a file name or format cannot become an option.
        var word = ""
        var quote: Character?
        var escaped = false
        var skip = 0
        for ch in command + " " {
            if escaped { word.append(ch); escaped = false; continue }
            if ch == "\\", quote != "'" { word.append(ch); escaped = true; continue }
            if let open = quote {
                if ch == open { quote = nil }
                word.append(ch)
                continue
            }
            if ch == "'" || ch == "\"" { quote = ch; word.append(ch); continue }
            if ch == "#", word.isEmpty { break }
            let stop = "|;&".contains(ch)
            if !ch.isWhitespace && !stop { word.append(ch); continue }
            defer { word.removeAll(keepingCapacity: true) }
            if !word.isEmpty, skip > 0 { skip -= 1; if stop { break }; continue }
            if ["-exec", "-execdir", "-ok", "-okdir"].contains(word) { break }
            if ["-name", "-iname", "-path", "-ipath", "-wholename", "-iwholename", "-lname", "-ilname",
                "-regex", "-iregex", "-printf", "-fprint", "-fprint0", "-fls", "-newer", "-samefile"].contains(word) {
                skip = 1
            } else if word == "-fprintf" { skip = 2 }
            if word.range(of: #"^-(?:maxdepth|mindepth|perm|size|[acm](?:min|time))[+-]?[0-9]+[cbwkMG]?$"#,
                          options: .regularExpression) != nil { return true }
            if stop { break }
        }
        return false
    }
}
