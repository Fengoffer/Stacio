import Foundation
import StacioAgentBridge

extension AgentPermissionPolicy {
    /// Classify each stage, but pass only the original, unmodified command to
    /// the approval card and executor. Unknown syntax needs a decision, not a veto.
    static func fullAccessDecision(_ command: String, patterns: AgentCommandPatternPolicy,
                                   ask: (String, Bool) -> Decision) -> Decision {
        if isBoundedTopSample(command) { return .allow }
        let stages: [FullAccessCommand.Stage]
        do {
            stages = try FullAccessCommand.parse(command)
        } catch FullAccessCommand.Syntax.incomplete {
            return .deny("命令不完整，请补全引号或管道后再执行。")
        } catch {
            return ask("命令包含动态脚本、重定向或复杂的 Shell 语法，请确认完整命令。", true)
        }
        var review = false
        var dangerous = false
        for stage in stages {
            var args = stage.words[...]
            if args.first == "sudo" { args = args.dropFirst() }
            guard let executable = args.popFirst() else { return .deny("缺少可执行的命令。") }
            let program = (executable as NSString).lastPathComponent
            let words = [program] + args
            let plain = words.joined(separator: " ")
            let arguments = Array(args)
            if patterns.matchedDenyPattern(forInvocation: words) != nil { return .deny("命令匹配设置中的禁止模式。") }
            if AgentCommandSafetyPolicy.catastrophicReason(for: plain) != nil || isDestructiveDiskOperation(plain) {
                return ask("命令可能破坏根文件系统或磁盘数据，必须人工确认。", true)
            }
            if executable.contains("/"), !["/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/"].contains(where: { executable == $0 + program }) {
                review = true
                continue
            }
            if isRoutineAdministration(program, args: arguments) || isBoundedTopSample(plain) { continue }
            if let issue = filterIssue(program, args: arguments, piped: stage.piped) {
                if issue == .writesFile { review = true; continue }
                return .deny(issue.reason)
            }
            if program == "tail" { continue }
            if ["bash", "sh", "zsh", "dash", "fish"].contains(program), stage.piped {
                review = true
                dangerous = true
                continue
            }
            if let reason = manualExecutionReason(program, args: arguments, command: plain) {
                return .deny(reason)
            }
            if !routineStage(program, args: arguments, command: plain) {
                review = true
                if ["bash", "sh", "zsh", "dash", "fish", "eval", "source"].contains(program) ||
                    (!["dd", "wipefs"].contains(program) && AgentActionClassifier.risk(forCommand: plain) == .destructive) {
                    dangerous = true
                }
            }
        }
        if review {
            return ask("这条命令包含脚本或无法自动判断的操作，请确认后执行。", dangerous)
        }
        return .allow
    }

    private static func manualExecutionReason(_ program: String, args: [String], command: String) -> String? {
        switch program {
        case "less", "more", "man", "vi", "vim", "nvim", "nano", "htop", "watch", "read":
            return "该程序需要交互或会持续占用终端，请改用一次性查询。"
        case "top":
            return "请使用有限批次的 top 采样，例如 top -bn1。"
        case "journalctl":
            return "请指定服务、行数和 --no-pager，例如 journalctl -u nginx -n 100 --no-pager。"
        case "docker", "podman", "docker-compose":
            let listsContainers = args.first == "ps" || args.starts(with: ["compose", "ps"]) || args.starts(with: ["container", "ls"])
            if listsContainers, args.contains(where: { $0 == "-w" || $0 == "--watch" || $0.hasPrefix("--watch=") }) {
                return "请移除 --watch，改用单次状态查询。"
            }
            if args.first == "logs", !boundedContainerLog(args) {
                return "请使用 logs --tail 指定 1 到 1000 行，不要持续跟踪日志。"
            }
            if args.first == "stats", !args.contains("--no-stream") { return "请使用 stats --no-stream 获取单次快照。" }
        case "apt", "apt-get":
            if args.contains("install"), args.allSatisfy({ !["-y", "--assume-yes"].contains($0) }) {
                return "自动安装需要非交互参数，请先核对软件包和安装选项。"
            }
        case "python", "python3", "node", "bash", "sh", "zsh", "ruby":
            if args.isEmpty || args.contains("-i") { return "请提供非交互命令，避免进入交互式解释器。" }
        case "ping", "ping6":
            if command.range(of: #"(?:^| )-c *[1-9][0-9]*(?: |$)"#, options: .regularExpression) == nil {
                return "请使用 -c 指定有限的请求次数。"
            }
        default: break
        }
        return nil
    }

    private static func routineStage(_ program: String, args: [String], command: String) -> Bool {
        if isReadOnly(command: command) { return true }
        if args == ["--version"], ["curl", "wget", "pip", "pip3", "python", "python3", "node", "ruby"].contains(program) { return true }
        switch program {
        case "mkdir", "touch":
            var paths = args[...]
            if program == "mkdir", paths.first == "-p" { paths = paths.dropFirst() }
            return !paths.isEmpty && paths.allSatisfy {
                !$0.isEmpty && !$0.hasPrefix("-") && (!$0.hasPrefix("/") || $0.hasPrefix("/tmp/")) &&
                    $0 != "." && !$0.split(separator: "/").contains("..")
            }
        case "hostname": return args.count == 1 && ["-I", "-i", "-f", "-s", "-d", "-A", "--fqdn", "--all-ip-addresses"].contains(args[0])
        case "ip":
            let rest = args.drop(while: { ["-br", "-brief", "-4", "-6", "-o", "-j"].contains($0) })
            return ["a", "addr", "address", "link", "route", "neigh"].contains(rest.first ?? "")
                && (rest.count == 1 || ["show", "list"].contains(rest.dropFirst().first ?? ""))
        case "command": return ["-v", "-V"].contains(args.first ?? "") && args.count > 1
        case "systemctl":
            let action = args.first { !$0.hasPrefix("-") }
            return ["list-units", "list-unit-files", "show", "status", "cat", "is-active", "is-enabled"].contains(action ?? "")
                && args.allSatisfy { !$0.hasPrefix("-") || ["--no-pager", "--all", "--failed", "--full", "-l"].contains($0) }
        case "docker", "podman":
            if args == ["stats", "--no-stream"] || boundedContainerLog(args) { return true }
            if ["images", "ps", "version", "info"].contains(args.first ?? "") { return true }
            return [["image", "ls"], ["container", "ls"], ["compose", "version"], ["compose", "ps"]].contains(Array(args.prefix(2)))
        case "docker-compose": return ["version", "ps"].contains(args.first ?? "")
        case "git":
            if args.first == "config" { return args.dropFirst().allSatisfy { ["--global", "--system", "--local", "--list", "-l", "--show-origin"].contains($0) } && (args.contains("--list") || args.contains("-l")) }
            return ["ls-remote", "clone"].contains(args.first ?? "") && (2...3).contains(args.count)
                && args[1].hasPrefix("https://") && args.dropFirst().allSatisfy { !$0.hasPrefix("-") }
        case "curl", "wget": return routineDownload(program, args)
        case "pip", "pip3": return args == ["config", "list"] || ["list", "show", "freeze"].contains(args.first ?? "")
        case "dpkg", "dpkg-query": return ["-l", "--list", "-s", "--status", "-L", "--listfiles"].contains(args.first ?? "") && args.dropFirst().allSatisfy { !$0.hasPrefix("-") }
        case "apt-cache": return ["policy", "show", "search", "depends"].contains(args.first ?? "") && args.dropFirst().allSatisfy { !$0.hasPrefix("-") }
        case "lsmod", "ping", "ping6": return true
        case "nvidia-smi":
            return args.allSatisfy { $0 == "-L" || $0.hasPrefix("--query-gpu=") || $0.hasPrefix("--format=") }
        case "awk":
            return args.first?.range(of: #"\A\{\s*print\s+\$[0-9]+\s*\}\z"#, options: .regularExpression) != nil
                && args.dropFirst().allSatisfy { !$0.hasPrefix("-") && !isAwkAssignment($0) }
        case "grep", "egrep", "fgrep": return true
        case "ls", "cat", "head", "getent", "lspci", "lsusb", "which", "whereis", "type", "readlink", "realpath", "stat", "file", "cut", "wc", "ps", "pgrep", "du", "df", "uname", "lsblk", "lscpu", "lsof", "free", "uptime", "id", "whoami", "pwd", "netstat":
            return AgentActionClassifier.risk(forCommand: command) == .readOnly
        default: return false
        }
    }

    private static func isAwkAssignment(_ argument: String) -> Bool {
        argument.range(of: #"\A[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil
    }

    enum FilterIssue {
        case terminalInput, continuous, writesFile
        var reason: String {
            switch self {
            case .terminalInput: return "命令会等待终端输入，请指定输入文件或通过管道传入内容。"
            case .continuous: return "请使用 tail -n 指定行数，避免持续跟踪日志。"
            case .writesFile: return "该命令会写入输出文件，请确认目标路径。"
            }
        }
    }

    /// A pipe supplies stdin only to its immediate right. Options that take
    /// values and a search pattern are not filenames, even if they contain spaces.
    static func filterIssue(_ program: String, args: [String], piped: Bool) -> FilterIssue? {
        func readsTerminal(_ path: String) -> Bool {
            path == "/dev/tty" || (!piped && ["-", "/dev/stdin", "/dev/fd/0", "/proc/self/fd/0"].contains(path))
        }
        func checkInputs(_ files: [String]) -> FilterIssue? {
            (!piped && files.isEmpty) || files.contains(where: readsTerminal) ? .terminalInput : nil
        }
        let shortValues: String
        let longValues: Set<String>
        var needsPattern = false
        switch program {
        case "tail":
            guard let files = finiteTailOperands(args) else { return .continuous }
            return checkInputs(files)
        case "grep", "egrep", "fgrep":
            needsPattern = true
            shortValues = "efABCmDd"
            longValues = ["regexp", "file", "after-context", "before-context", "context", "max-count",
                          "include", "exclude", "exclude-from", "exclude-dir", "binary-files", "label", "devices", "directories"]
        case "awk":
            guard args.first?.hasPrefix("{") == true else { return nil }
            return checkInputs(args.dropFirst().filter { !isAwkAssignment($0) })
        case "cat": shortValues = ""; longValues = []
        case "wc": shortValues = ""; longValues = ["files0-from"]
        case "head": shortValues = "nc"; longValues = ["lines", "bytes"]
        case "cut": shortValues = "bcdf"; longValues = ["bytes", "characters", "delimiter", "fields", "output-delimiter"]
        case "uniq": shortValues = "fsw"; longValues = ["skip-fields", "skip-chars", "check-chars"]
        case "sort":
            shortValues = "kotST"
            longValues = ["key", "output", "field-separator", "buffer-size", "temporary-directory", "parallel", "sort", "files0-from"]
        default: return nil
        }
        var files: [String] = []
        var recursive = false
        var remaining = args[...]
        while let arg = remaining.popFirst() {
            if arg == "--" { files.append(contentsOf: remaining); break }
            if arg == "--help" || arg == "--version" { return nil }
            if arg == "-" || !arg.hasPrefix("-") { files.append(arg); continue }
            let option: String
            let value: String?
            if arg.hasPrefix("--") {
                let parts = arg.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                option = String(parts[0])
                if ["recursive", "dereference-recursive"].contains(option) { recursive = true }
                guard longValues.contains(option) else { continue }
                value = parts.count == 2 ? String(parts[1]) : remaining.popFirst()
            } else {
                var flags = arg.dropFirst()
                while let flag = flags.first, !shortValues.contains(flag) {
                    if flag == "r" || flag == "R" { recursive = true }
                    if flag == "V", ["grep", "egrep", "fgrep"].contains(program) { return nil }
                    flags = flags.dropFirst()
                }
                guard let flag = flags.popFirst() else { continue }
                option = String(flag)
                value = flags.isEmpty ? remaining.popFirst() : String(flags)
            }
            if ["e", "regexp", "f", "file"].contains(option), ["grep", "egrep", "fgrep"].contains(program) {
                needsPattern = false
                if ["f", "file"].contains(option), let value, readsTerminal(value) { return .terminalInput }
            }
            if option == "files0-from", let value { files.append(value) }
        }
        if needsPattern, !files.isEmpty { files.removeFirst() }
        if files.isEmpty, recursive, ["grep", "egrep", "fgrep"].contains(program) { return nil }
        if program == "uniq", files.count > 1 { return .writesFile }
        return checkInputs(files)
    }

    /// Accept ordinary HTTP(S) reads. Uploads, option files and output to
    /// arbitrary destinations need review even if the command starts with curl.
    private static func routineDownload(_ program: String, _ arguments: [String]) -> Bool {
        var foundURL = false
        var args = arguments[...]
        while let arg = args.popFirst() {
            if arg.hasPrefix("https://") || arg.hasPrefix("http://") {
                guard !foundURL else { return false }
                foundURL = true
            } else if (program == "curl" && ["-o", "--output"].contains(arg)) || (program == "wget" && ["-O", "-qO", "--output-document"].contains(arg)) {
                guard let path = args.popFirst(), path == "-" || path == "/dev/null" ||
                    (path.hasPrefix("/tmp/") && !path.split(separator: "/").contains("..") && !AgentConfigurationWrite.requiresStaging("tee " + path)) else { return false }
            } else if program == "curl", ["-m", "--max-time", "--connect-timeout"].contains(arg) {
                guard let value = args.popFirst(), Double(value) != nil else { return false }
            } else if program == "curl", ["-w", "--write-out"].contains(arg) {
                guard let format = args.popFirst(), !format.contains("%output"), !format.contains("@") else { return false }
            } else if program == "curl", arg.range(of: #"\A(?:-[fsSILi]+|(?:-m|--max-time=?)[0-9]+|--(?:silent|fail|location|head|show-error))\z"#, options: .regularExpression) != nil {
                continue
            } else if program == "wget", ["-q", "--quiet", "--spider"].contains(arg) {
                continue
            } else { return false }
        }
        return foundURL
    }
}

/// A deliberately small, non-evaluating lexer for literal shell arguments.
/// Complex constructs are handed back to the existing approval flow intact.
private enum FullAccessCommand {
    enum Syntax: Error { case incomplete, review }

    struct Stage {
        let words: [String]
        let piped: Bool
    }

    static func parse(_ text: String) throws -> [Stage] {
        var result: [Stage] = [], words: [String] = []
        var piped = false
        var word = "", started = false, escaped = false
        var quote: Character?
        func flush() {
            if started { words.append(word) }
            word = ""
            started = false
        }
        var rest = text[...]
        while let c = rest.popFirst() {
            if c.isNewline { throw Syntax.review }
            if escaped { word.append(c); escaped = false; continue }
            if c == "\\", quote != "'" { escaped = true; started = true; continue }
            if quote != "'", c == "$" || c == "`" { throw Syntax.review }
            if let active = quote {
                if c == active { quote = nil } else { word.append(c) }
                continue
            }
            if c == "'" || c == "\"" { quote = c; started = true; continue }
            if c == " " || c == "\t" { flush(); continue }
            if c == ">", rest.hasPrefix("&1"), word.last == "2", rest.dropFirst(2).first.map({ " \t;|&".contains($0) }) ?? true {
                // Only a standalone 2 denotes the descriptor. Never shorten
                // the executable or turn an operand into a different option.
                if word == "2" {
                    word = ""
                    started = false
                }
                flush()
                rest = rest.dropFirst(2)
                continue
            }
            if c == "|" || c == "&" || c == ";" {
                guard c != "&" || rest.first == "&" else { throw Syntax.review }
                let paired = c != ";" && rest.first == c
                if paired { rest = rest.dropFirst() }
                flush()
                guard !words.isEmpty else { throw Syntax.incomplete }
                result.append(Stage(words: words, piped: piped))
                words = []
                piped = c == "|" && !paired
                if c == ";", rest.allSatisfy({ $0 == " " || $0 == "\t" }) { return result }
                guard result.count < 64 else { throw Syntax.review }
                continue
            }
            if "<>()#".contains(c) { throw Syntax.review }
            started = true
            word.append(c)
        }
        guard quote == nil, !escaped else { throw Syntax.incomplete }
        flush()
        guard !words.isEmpty else { throw Syntax.incomplete }
        result.append(Stage(words: words, piped: piped))
        return result
    }
}
