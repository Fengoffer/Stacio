import Foundation

enum RuntimeDiagnosticFormatter {
    static func userMessage(_ diagnostic: String) -> String {
        let normalized = normalize(diagnostic)
        if let message = rdpConnectionFailureMessage(for: normalized) {
            return message
        }
        if isRemoteEditLocalCopyMissingDiagnostic(normalized) {
            return "本地编辑副本已丢失，请重新打开远程文件后再保存"
        }
        return translate(redact(normalized))
    }

    static func userMessage(for error: Error) -> String {
        if let sshError = error as? SSHConnectionCoordinatorError {
            switch sshError {
            case .missingPasswordSecret:
                return "缺少 SSH 密码凭据"
            case .missingPrivateKey:
                return "无法读取 SSH 私钥"
            case .hostKeyRejected:
                return "用户已拒绝主机密钥"
            case let .proxyJumpSessionNotFound(id):
                return "找不到跳板机会话：\(id)"
            }
        }
        if let description = (error as? LocalizedError)?
            .errorDescription?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty
        {
            return userMessage(description)
        }
        return userMessage(String(describing: error))
    }

    private static func normalize(_ input: String) -> String {
        guard let messageRange = input.range(of: "message: ") else {
            return input.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var message = String(input[messageRange.upperBound...])
        if message.hasSuffix(")") {
            message.removeLast()
        }
        if message.hasPrefix("\""), message.hasSuffix("\"") {
            message.removeFirst()
            message.removeLast()
        }
        return message.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func redact(_ input: String) -> String {
        var shouldRedactNextBearerValue = false
        let redacted = input.split(whereSeparator: \.isWhitespace).map { token -> String in
            let value = String(token)
            let lowercased = value.lowercased()
            if shouldRedactNextBearerValue {
                shouldRedactNextBearerValue = false
                return L10n.Diagnostics.redactedCredential
            }
            if lowercased == "bearer" || lowercased.hasSuffix(":bearer") {
                shouldRedactNextBearerValue = true
                return value
            }
            if lowercased.contains("password")
                || lowercased.contains("passphrase")
                || lowercased.contains("credential")
                || lowercased.contains("secret")
                || lowercased.contains("token")
            {
                return L10n.Diagnostics.redactedCredential
            }
            if value.hasPrefix("/")
                || value.hasPrefix("~")
                || lowercased.contains("/.ssh/")
                || lowercased.contains(".ssh/")
            {
                return L10n.Diagnostics.redactedPath
            }
            return value
        }

        return redacted.reduce(into: [String]()) { result, token in
            if result.last == token, token.hasPrefix("[已隐藏") {
                return
            }
            result.append(token)
        }
        .joined(separator: " ")
    }

    private static func isRemoteEditLocalCopyMissingDiagnostic(_ input: String) -> Bool {
        input.lowercased().contains("localcopymissing")
    }

    private static func rdpConnectionFailureMessage(for input: String) -> String? {
        let normalized = input.lowercased()
        if normalized.contains("rdp"),
           normalized.contains("display driver in the remote session did not report any status") {
            return "Windows 远程显示驱动启动超时，会话已断开。请重连，或尝试降低会话分辨率。"
        }
        if normalized.contains("rdp 会话错误"),
           normalized.contains("fast-path") || normalized.contains("fastpath") {
            return "RDP 画面更新失败，会话已断开。请重新连接远程桌面。"
        }
        guard normalized.contains("rdp 连接失败") else {
            return nil
        }

        if normalized.contains("rdp handshake through ssh timed out") {
            return "通过 SSH 隧道建立 RDP 连接超时。请检查网关到目标设备的网络，以及目标 RDP 服务和端口。"
        }

        if normalized.contains("tls upgrade") {
            if normalized.contains("invalid certificate") || normalized.contains("invalid peer certificate") {
                return "无法验证 RDP 服务器证书。请检查证书有效期和服务器地址。"
            }
            return "无法与 RDP 服务器建立 TLS 加密连接。请检查服务器证书和 TLS 配置。"
        }

        if normalized.contains("ssh desktop tunnel rdp handshake") {
            return "SSH 隧道已连接，但目标未能完成 RDP 握手。请检查目标 RDP 服务、安全类型和登录认证设置。"
        }

        if normalized.contains("ssh desktop tunnel") {
            if normalized.contains("connection refused") {
                return "SSH 隧道本地转发连接失败。请检查隧道是否已就绪，以及网关能否访问目标 RDP 地址和端口。"
            }
            if normalized.contains("timed out") || normalized.contains("timeout") {
                return "经 SSH 隧道连接 RDP 服务器超时。请检查网关到目标设备的网络和目标端口。"
            }
            return "无法建立 SSH 隧道连接。请检查 SSH 会话、隧道状态，以及网关到目标 RDP 服务的连通性。"
        }

        guard normalized.contains("tcp connect") else {
            return nil
        }

        if normalized.contains("connection refused") {
            return "目标设备拒绝了 RDP 连接。请检查远程桌面服务是否已启用，并确认目标端口允许连接。"
        }
        if normalized.contains("timed out") || normalized.contains("timeout") {
            return "连接 RDP 服务器超时。请检查设备是否在线、防火墙设置和网络连通性。"
        }
        if normalized.contains("no route to host") || normalized.contains("network is unreachable") {
            return "无法到达 RDP 服务器。请检查设备是否在线以及网络连接。"
        }
        return "无法连接到 RDP 服务器。请检查设备是否在线、已启用远程桌面，并确认目标端口可访问。"
    }

    private static func translate(_ input: String) -> String {
        var message = input
        let didStripTransportWrapper = message.hasPrefix("StacioCoreBindings.SshRuntimeError.Transport(")
        if message.hasPrefix("StacioCoreBindings.SshRuntimeError.Transport(") {
            message = message.replacingOccurrences(
                of: "StacioCoreBindings.SshRuntimeError.Transport(",
                with: ""
            )
        }
        if didStripTransportWrapper,
           message.hasSuffix(")") {
            message.removeLast()
        }
        message = message.removingLowLevelSocketErrorCode()
        if message.localizedCaseInsensitiveContains("would block") || message.contains("Session(-37)") {
            return "SSH 通道暂时不可用，请稍后重试"
        }
        if message.hasPrefix("SSH_REMOTE_FORWARD_FAILED:") {
            let detail = message.dropFirst("SSH_REMOTE_FORWARD_FAILED:".count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // libssh2 uses -32 for SSH_MSG_REQUEST_FAILURE. The server does
            // not include a reason, so neither port contention nor policy
            // rejection can be asserted from this response alone.
            if detail.contains("Session(-32)")
                || detail.contains("Unable to complete request for forward-listen") {
                return "SSH 服务器拒绝远端监听。请检查远端端口是否被占用，以及服务器是否允许远端转发（AllowTcpForwarding / PermitListen）。服务器未提供具体原因。"
            }
            let translatedDetail = detail
                .replacingOccurrences(of: "address already in use", with: "远端端口已被占用")
                .replacingOccurrences(of: "Address already in use", with: "远端端口已被占用")
                .replacingOccurrences(of: "permission denied", with: "权限被拒绝")
                .replacingOccurrences(of: "Permission denied", with: "权限被拒绝")
            return translatedDetail.isEmpty
                ? "SSH 远端转发失败"
                : "SSH 远端转发失败：\(translatedDetail)"
        }
        if let codedMessage = fileTransferMessage(for: message) {
            return codedMessage
        }
        if let codedMessage = deviceMetricsMessage(for: message) {
            return codedMessage
        }
        if message == "FTP_RESUME_UNSUPPORTED" {
            return "FTP 服务器不支持断点续传，请删除本地部分文件后重新下载"
        }
        if message.hasPrefix("FTP_STATUS_") {
            return ftpStatusMessage(for: message)
        }
        let replacements: [(String, String)] = [
            ("TUNNEL_INVALID_PORT", "隧道端口无效"),
            ("TUNNEL_LOCAL_PORT_IN_USE", "本地端口已被占用"),
            ("TUNNEL_SSH_FAILED", "SSH 隧道启动失败，请检查会话认证、主机密钥和网络连接"),
            ("TUNNEL_INVALID_TRANSITION", "隧道状态转换无效"),
            ("StacioCoreBindings.SshRuntimeError.InvalidConfig", "SSH 配置无效"),
            ("StacioCoreBindings.SshRuntimeError.AuthFailed", "SSH 认证失败"),
            ("StacioCoreBindings.SshRuntimeError.Timeout", "SSH 连接超时"),
            ("StacioCoreBindings.SshRuntimeError.HostKeyChanged", "SSH 主机密钥已变更"),
            ("StacioCoreBindings.SshRuntimeError.UnknownHostKey", "SSH 主机密钥未知"),
            ("Terminal runtime I/O error:", "终端读写失败："),
            ("Terminal runtime I/O error", "终端读写失败"),
            ("Device or resource busy", "设备正忙"),
            ("device or resource busy", "设备正忙"),
            ("Input/output error", "设备输入输出错误"),
            ("input/output error", "设备输入输出错误"),
            ("No such file or directory", "设备不存在"),
            ("no such file or directory", "设备不存在"),
            ("Resource busy", "设备正忙"),
            ("resource busy", "设备正忙"),
            ("Device not configured", "设备未就绪"),
            ("device not configured", "设备未就绪"),
            ("Operation not permitted", "没有操作权限"),
            ("operation not permitted", "没有操作权限"),
            ("Inappropriate ioctl for device", "设备不支持该操作"),
            ("inappropriate ioctl for device", "设备不支持该操作"),
            ("Invalid argument", "参数无效"),
            ("invalid argument", "参数无效"),
            ("No such device", "设备不存在"),
            ("no such device", "设备不存在"),
            ("Bad file descriptor", "设备句柄无效"),
            ("bad file descriptor", "设备句柄无效"),
            ("Broken pipe", "连接管道已断开"),
            ("broken pipe", "连接管道已断开"),
            ("Authentication failed", "认证失败"),
            ("authentication failed", "认证失败"),
            ("Host key verification failed", "主机密钥验证失败"),
            ("host key verification failed", "主机密钥验证失败"),
            ("Connection closed", "连接已关闭"),
            ("connection closed", "连接已关闭"),
            ("Permission denied", "权限被拒绝"),
            ("permission denied", "权限被拒绝"),
            ("Connection reset by peer", "连接被远端重置"),
            ("connection reset by peer", "连接被远端重置"),
            ("Network is unreachable", "网络不可达"),
            ("network is unreachable", "网络不可达"),
            ("Connection refused", "连接被拒绝"),
            ("connection refused", "连接被拒绝"),
            ("Address already in use", "端口已被占用"),
            ("address already in use", "端口已被占用"),
            ("EADDRINUSE", "端口已被占用"),
            ("eaddrinuse", "端口已被占用"),
            ("SSH 无法到达主机", "无法到达主机"),
            ("No route to host", "无法到达主机"),
            ("no route to host", "无法到达主机"),
            ("Connection timed out", "连接超时"),
            ("connection timed out", "连接超时"),
            ("Operation timed out", "连接超时"),
            ("operation timed out", "连接超时"),
            ("Timed out", "连接超时"),
            ("timed out", "连接超时"),
            ("Timeout", "连接超时"),
            ("timeout", "连接超时"),
            ("failed at", "失败位置"),
            ("Failed at", "失败位置")
        ]

        for (needle, replacement) in replacements {
            message = message.replacingOccurrences(of: needle, with: replacement)
        }
        message = message.replacingOccurrences(of: "： ", with: "：")
        return message
    }

    private static func fileTransferMessage(for code: String) -> String? {
        switch code {
        case "FILES_PERMISSION_DENIED":
            return "文件传输权限不足"
        case "FILES_TRANSFER_INTERRUPTED":
            return "文件传输中断"
        case "FILES_TRANSFER_TIMEOUT":
            return "网络超时：单次文件读写超过 30 秒，请检查网络稳定性后重试"
        case "FILES_TRANSFER_RETRY_EXHAUSTED":
            return "网络抖动：SSH 通道连续暂不可用，已自动重试 3 次"
        case "FILES_TRANSFER_CANCELED":
            return "文件传输已取消"
        case "FILES_LOCAL_FILE_MISSING":
            return "本地文件不存在"
        case "FILES_LOCAL_WRITE_FAILED":
            return "本地文件写入失败"
        case "FILES_REMOTE_FILE_MISSING":
            return "远端文件不存在"
        case "FILES_DISK_FULL":
            return "磁盘空间不足"
        case "FILES_SIZE_MISMATCH":
            return "文件大小不一致"
        case "FILES_CHECKSUM_MISMATCH":
            return "源文件和目标文件的 SHA-256 不一致，未替换目标文件"
        case "FILES_REMOTE_RENAME_FAILED":
            return "远端未确认将暂存文件改为目标文件名，请检查同名文件和目录权限"
        case "FILES_REMOTE_CHECKSUM_UNAVAILABLE":
            return "无法取得远端文件的 SHA-256"
        case "FILES_SOURCE_CHANGED":
            return "传输期间源文件发生变化，未替换目标文件"
        case "FILES_UNSAFE_PATH":
            return "远程路径不安全"
        case "FILES_UNSAFE_MODE":
            return "远程文件权限模式无效"
        case "FILES_INVALID_DIRECTION":
            return "文件传输方向无效"
        case "FILES_REMOTE_COMMAND_FAILED":
            return "远程文件操作失败"
        case "FILES_REMOTE_LIST_PARSE_FAILED":
            return "远程目录列表解析失败"
        case "FILES_SFTP_OPERATION_FAILED":
            return "SFTP 文件操作失败"
        case "SFTP_TRANSFER_CANCELLED":
            return "SFTP 文件传输已取消"
        case "FTP_TRANSFER_CANCELLED":
            return "FTP 文件传输已取消"
        case "FTP_LIST_UNSUPPORTED":
            return "FTP 服务器不支持目录列表"
        case "FTP_LIST_PARSE_FAILED":
            return "FTP 目录列表解析失败"
        default:
            return nil
        }
    }

    private static func deviceMetricsMessage(for code: String) -> String? {
        switch code {
        case "METRICS_PROBE_MISSING_CPU:/proc/stat":
            return "设备看板采集失败：无法读取 /proc/stat，CPU 探针不可用"
        case "METRICS_PROBE_MISSING_MEMORY:/proc/meminfo":
            return "设备看板采集失败：无法读取 /proc/meminfo，内存探针不可用"
        case "METRICS_PROBE_MISSING_NETWORK:/proc/net/dev":
            return "设备看板采集失败：无法读取 /proc/net/dev，网卡探针不可用"
        case "METRICS_PROBE_MISSING_DISK:df":
            return "设备看板采集失败：无法执行 df，磁盘探针不可用"
        default:
            return nil
        }
    }

    private static func ftpStatusMessage(for code: String) -> String {
        switch code {
        case "FTP_STATUS_421":
            return "FTP 连接超时或服务暂不可用"
        case "FTP_STATUS_530":
            return "FTP 认证失败"
        case "FTP_STATUS_550":
            return "FTP 文件或目录不可用"
        default:
            return "FTP 操作失败：\(code)"
        }
    }
}

private extension String {
    func removingLowLevelSocketErrorCode() -> String {
        replacingOccurrences(
            of: #"\s*\(?os error\s+\d+\)?"#,
            with: "",
            options: [.regularExpression]
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
