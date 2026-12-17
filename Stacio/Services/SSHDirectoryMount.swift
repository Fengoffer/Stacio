import Darwin
import Foundation
import StacioCoreBindings

struct SSHDirectoryMount: Codable, Equatable, Sendable {
    enum Direction: Int, Codable, Sendable { case remoteToMac, macToRemote }

    var id = UUID()
    var direction: Direction
    var remotePath: String
    var localPath: String
    var macEndpoint: String
    var readOnly: Bool
    var reconnect: Bool

    var sourceID: String { "stacio-\(id.uuidString.lowercased())" }
    var mountPath: String { direction == .remoteToMac ? localPath : remotePath }

    var permissionOption: String { readOnly ? "ro" : "rw" }

    func validated() throws -> Self {
        var profile = self
        profile.localPath = (localPath as NSString).expandingTildeInPath
        func validPath(_ path: String) -> Bool {
            path.hasPrefix("/") && path.utf8.count < Int(MAXPATHLEN)
                && !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
        guard validPath(profile.localPath), validPath(remotePath) else {
            throw MountFailure("请输入本地和远端的绝对目录路径。")
        }
        profile.localPath = URL(fileURLWithPath: profile.localPath).standardizedFileURL.resolvingSymlinksInPath().path
        guard profile.mountPath != "/" else { throw MountFailure("不能将根目录用作挂载点。") }
        if direction == .macToRemote {
            let parts = macEndpoint.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, SSHDirectoryMountRunner.validUser(String(parts[0])),
                  SSHDirectoryMountRunner.formattedHost(String(parts[1])) != nil else {
                throw MountFailure("请输入 Mac 的 SFTP 地址，例如 user@mac.local。")
            }
        }
        return profile
    }
}

struct MountFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

final class SSHDirectoryMountRunner: @unchecked Sendable {
    static let shared = SSHDirectoryMountRunner()
    // Serialize mountpoint checks with start/stop, including across windows.
    let queue = DispatchQueue(label: "stacio.ssh-directory-mount", qos: .userInitiated)
    private let processLock = NSLock()
    private var children: [UUID: (process: Process, directory: URL)] = [:]
    private var isShuttingDown = false

    enum State: Equatable { case inactive, mounted, occupied }
    enum Operation { case status, mount, unmount }

    static func validUser(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return !bytes.isEmpty && bytes.first != 45 && bytes.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
        }
    }

    static func formattedHost(_ text: String) -> String? {
        let host = text.hasPrefix("[") && text.hasSuffix("]") ? String(text.dropFirst().dropLast()) : text
        if host.contains(":") {
            var address = in6_addr()
            return host.withCString { inet_pton(AF_INET6, $0, &address) } == 1 ? "[\(host)]" : nil
        }
        let bytes = Array(host.utf8)
        guard !bytes.isEmpty, bytes.first != 45, bytes.count < 254,
              bytes.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 }) else { return nil }
        return host
    }

    static func remoteCommand(_ profile: SSHDirectoryMount, operation: Operation) -> String {
        let quote: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let parts = profile.macEndpoint.split(separator: "@", maxSplits: 1)
        let host = parts.count == 2 ? Self.formattedHost(String(parts[1])) : nil
        let endpoint = host.map { "\(parts[0])@\($0)" } ?? ""
        let target = quote(profile.remotePath)
        let expected = quote("\(profile.sourceID) fuse.sshfs")
        // Compare the exact mountpoint and ID. Never remove another product's mount.
        let prefix = """
        command -v findmnt >/dev/null 2>&1 || exit 70
        target=$(realpath -m -- \(target)) || exit 72
        [ "$target" != / ] || exit 72
        state() { findmnt --noheadings --raw --mountpoint "$target" --output SOURCE,FSTYPE 2>/dev/null; }
        expected=\(expected)
        """ + "\n"
        if operation == .status {
            return prefix + """
            current=$(state)
            [ -n "$current" ] || exit 10
            [ "$current" = "$expected" ] || exit 11
            """
        }
        if operation == .unmount {
            return prefix + """
            current=$(state)
            [ -n "$current" ] || exit 0
            [ "$current" = "$expected" ] || exit 11
            if command -v fusermount3 >/dev/null 2>&1; then
                fusermount3 -u -- "$target" || exit 75
            elif command -v fusermount >/dev/null 2>&1; then
                fusermount -u -- "$target" || exit 75
            else
                umount -- "$target" || exit 75
            fi
            [ -z "$(state)" ] || exit 75
            """
        }
        let options = ["BatchMode=yes", "StrictHostKeyChecking=yes", "ConnectTimeout=10", "fsname=\(profile.sourceID)", profile.permissionOption]
            + (profile.reconnect ? ["reconnect", "ServerAliveInterval=15", "ServerAliveCountMax=3"] : [])
        return prefix + """
        command -v sshfs >/dev/null 2>&1 || exit 71
        command -v timeout >/dev/null 2>&1 || exit 70
        [ -z "$(state)" ] || exit 11
        mkdir -p -- "$target" || exit 72
        physical=$(cd -- "$target" && pwd -P) || exit 72
        [ "$physical" = "$target" ] || exit 72
        contents=$(find "$target" -mindepth 1 -maxdepth 1 -print -quit) || exit 72
        [ -z "$contents" ] || exit 72
        timeout 20s sshfs -o \(quote(options.joined(separator: ","))) \(quote(endpoint + ":" + profile.localPath)) "$target" || exit 73
        [ "$(state)" = "$expected" ] || exit 74
        """
    }

    func state(_ profile: SSHDirectoryMount, context: TunnelLiveSessionContext) throws -> State {
        if profile.direction == .remoteToMac {
            guard let source = mountedSource(at: profile.localPath) else { return .inactive }
            return source == profile.sourceID ? .mounted : .occupied
        }
        let outcome = try runRemote(profile, .status, context: context)
        switch outcome.exitCode {
        case 0: return .mounted
        case 10: return .inactive
        case 11: return .occupied
        default: throw remoteError(outcome)
        }
    }

    func mount(_ profile: SSHDirectoryMount, context: TunnelLiveSessionContext) throws {
        if profile.direction == .macToRemote {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: profile.localPath, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw MountFailure("选择一个已存在的 Mac 源目录。")
            }
            let result = try runRemote(profile, .mount, context: context)
            guard result.exitCode == 0 else { throw remoteError(result) }
        } else {
            try mountOnMac(profile, context: context)
        }
    }

    func unmount(_ profile: SSHDirectoryMount, context: TunnelLiveSessionContext) throws {
        if profile.direction == .macToRemote {
            let result = try runRemote(profile, .unmount, context: context)
            guard result.exitCode == 0 else { throw remoteError(result) }
        } else {
            if let source = mountedSource(at: profile.localPath) {
                guard source == profile.sourceID else { throw MountFailure("挂载点已被其他挂载占用。") }
                let process = try Process.run(URL(fileURLWithPath: "/sbin/umount"), arguments: [profile.localPath])
                process.waitUntilExit()
                guard process.terminationStatus == 0, mountedSource(at: profile.localPath) == nil else {
                    throw MountFailure("无法卸载，请关闭仍在使用该目录的文件后重试。")
                }
            }
            processLock.withLock { children.removeValue(forKey: profile.id) }?.process.terminateIfRunning()
        }
    }

    private func runRemote(_ profile: SSHDirectoryMount, _ operation: Operation, context: TunnelLiveSessionContext) throws -> RemoteCommandResult {
        guard context.proxyJump == nil else { throw MountFailure("目录挂载目前需要直连的 SSH 会话。") }
        return try CoreBridge.runLiveRemoteCommand(
            config: context.config, secret: context.secret,
            expectedFingerprintSHA256: context.expectedFingerprintSHA256,
            command: "/bin/sh -c '" + Self.remoteCommand(profile, operation: operation).replacingOccurrences(of: "'", with: "'\\''") + "'"
        )
    }

    private func remoteError(_ outcome: RemoteCommandResult) -> MountFailure {
        let message: String
        switch outcome.exitCode {
        case 11: message = "挂载点已被其他磁盘或挂载占用。"
        case 70: message = "远端需要 Linux 的 findmnt 和 timeout 命令。"
        case 71: message = "远端尚未安装 sshfs。"
        case 72: message = "远端挂载点必须是可写、空的实际目录。"
        case 73: message = "远端无法挂载 Mac。请检查远程登录、网络、SSH 密钥和已信任的 Mac 主机密钥。"
        case 74: message = "远端没有确认挂载成功。"
        case 75: message = "远端卸载失败，请关闭仍在使用目录的程序后重试。"
        default: message = "远端挂载操作失败（退出码 \(outcome.exitCode)）。"
        }
        return MountFailure(message)
    }

    private func mountOnMac(_ profile: SSHDirectoryMount, context: TunnelLiveSessionContext) throws {
        guard context.proxyJump == nil else { throw MountFailure("目录挂载目前需要直连的 SSH 会话。") }
        let fm = FileManager.default
        let locations = ["/opt/homebrew/bin/sshfs", "/usr/local/bin/sshfs", "/usr/bin/sshfs"]
        guard let executable = locations.first(where: fm.isExecutableFile(atPath:)) else {
            throw MountFailure("Mac 上未找到 sshfs。请安装 macFUSE 和 SSHFS。")
        }
        guard let host = Self.formattedHost(context.config.host), Self.validUser(context.config.username) else {
            throw MountFailure("SSHFS 不支持此会话的主机名或用户名。")
        }
        guard mountedSource(at: profile.localPath) == nil else { throw MountFailure("挂载点已被占用。") }
        try fm.createDirectory(atPath: profile.localPath, withIntermediateDirectories: true)
        guard try fm.contentsOfDirectory(atPath: profile.localPath).isEmpty else {
            throw MountFailure("Mac 挂载点必须是空目录。")
        }
        let key = try CoreBridge.probeLiveSSHHostKey(config: context.config)
        guard key.fingerprintSha256 == context.expectedFingerprintSHA256,
              let knownHost = Self.knownHostLine(key.rawKey) else {
            throw MountFailure("SSH 主机密钥与当前会话不一致，未启动挂载。")
        }

        // mkdtemp creates 0700 before any credential is written. The short path
        // also avoids SSH/FUSE option parsing of spaces and commas.
        var template = Array("/private/tmp/stacio-sshfs.XXXXXXXX".utf8CString)
        guard let temp = template.withUnsafeMutableBufferPointer({ buffer in
            mkdtemp(buffer.baseAddress!).map { URL(fileURLWithPath: String(cString: $0), isDirectory: true) }
        }) else { throw MountFailure("无法创建本次挂载的专用临时目录。") }
        var started = false
        let process = Process()
        defer {
            if !started {
                process.terminateIfRunning()
                try? fm.removeItem(at: temp)
            }
        }
        let knownHostsPath = try write(knownHost, name: "known_hosts", in: temp)
        var args = ["-f", "-F", "/dev/null", "-o", "ssh_command=/usr/bin/ssh"]
        let options = ["HostKeyAlias=stacio-target", "UserKnownHostsFile=\(knownHostsPath)", "GlobalKnownHostsFile=/dev/null",
                       "StrictHostKeyChecking=yes", "UpdateHostKeys=no", "ConnectTimeout=10",
                       "NumberOfPasswordPrompts=1", "port=\(context.config.port)", "fsname=\(profile.sourceID)", profile.permissionOption]
        for option in options { args += ["-o", option] }
        if profile.reconnect { args += ["-o", "reconnect,ServerAliveInterval=15,ServerAliveCountMax=3"] }

        var secret: String?
        switch context.secret {
        case let .password(password):
            secret = password
            args += ["-o", "PreferredAuthentications=keyboard-interactive,password", "-o", "PubkeyAuthentication=no"]
        case let .privateKey(pem, passphrase):
            let path = try write(pem.hasSuffix("\n") ? pem : pem + "\n", name: "identity", in: temp)
            args += ["-o", "IdentityFile=\(path)", "-o", "IdentitiesOnly=yes", "-o", "PreferredAuthentications=publickey"]
            secret = passphrase
        case .agent:
            args += ["-o", "BatchMode=yes", "-o", "PreferredAuthentications=publickey"]
        }
        if let secret, !secret.isEmpty {
            guard !secret.contains("\n"), !secret.contains("\r") else { throw MountFailure("SSHFS 无法使用包含换行的密码或私钥口令。") }
            _ = try write(secret, name: "prompt.secret", in: temp)
            let helper = try write("#!/bin/sh\ncase \"$1\" in *[Pp]assword*|*[Pp]assphrase*) exec /bin/cat \"$0.secret\";; *) exit 1;; esac\n", name: "prompt", in: temp, mode: 0o700)
            // Keep the helper and its input together, and keep secrets out of argv/environment.
            var environment = ProcessInfo.processInfo.environment
            environment["SSH_ASKPASS"] = helper
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["LC_ALL"] = "C"
            process.environment = environment
        }
        args += ["\(context.config.username)@\(host):\(profile.remotePath)", profile.localPath]
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let profileID = profile.id
        process.terminationHandler = { [weak self] child in
            if let self {
                self.processLock.withLock {
                    if self.children[profileID]?.process === child { self.children.removeValue(forKey: profileID) }
                }
            }
            try? FileManager.default.removeItem(at: temp)
        }
        try processLock.withLock {
            guard !isShuttingDown else { throw MountFailure("Stacio 正在退出。") }
            try process.run()
            children[profileID] = (process, temp)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 18
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            if mountedSource(at: profile.localPath) == profile.sourceID {
                started = true
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw MountFailure("未确认挂载成功。请检查 macFUSE、SSH 认证和源目录权限。")
    }

    func shutdown() {
        let active = processLock.withLock {
            isShuttingDown = true
            let snapshot = Array(children.values)
            children.removeAll()
            return snapshot
        }
        for child in active {
            child.process.terminateIfRunning()
            try? FileManager.default.removeItem(at: child.directory)
        }
    }

    private func write(_ text: String, name: String, in directory: URL, mode: Int = 0o600) throws -> String {
        let path = directory.appendingPathComponent(name).path
        guard FileManager.default.createFile(atPath: path, contents: Data(text.utf8), attributes: [.posixPermissions: mode]) else {
            throw MountFailure("无法创建本次挂载所需的临时文件。")
        }
        return path
    }

    static func knownHostLine(_ key: Data) -> String? {
        guard key.count > 4 else { return nil }
        let length = key.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard (1...64).contains(length), length + 4 < key.count,
              let type = String(data: key[4..<(4 + length)], encoding: .ascii),
              ["ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"].contains(type) else {
            return nil
        }
        return "stacio-target \(type) \(key.base64EncodedString())\n"
    }

    private func mountedSource(at path: String) -> String? {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return nil }
        for index in 0..<Int(count) {
            var stat = buffer[index]
            let target = withUnsafeBytes(of: &stat.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if target == path {
                return withUnsafeBytes(of: &stat.f_mntfromname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            }
        }
        return nil
    }
}

private extension Process {
    func terminateIfRunning() { if isRunning { terminate() } }
}
