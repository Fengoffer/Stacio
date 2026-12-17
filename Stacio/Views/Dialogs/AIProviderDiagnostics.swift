import AppKit

enum AIProviderDiagnostics {
    /// A remote diagnostic may include a long, unbroken request ID. Its intrinsic
    /// width must never become a minimum width for the settings window or sheet.
    @MainActor
    static func makeStatusLabel(maximumLines: Int = 0) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.translatesAutoresizingMaskIntoConstraints = false
        label.maximumNumberOfLines = maximumLines
        label.cell?.truncatesLastVisibleLine = maximumLines > 0
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        return label
    }

    static func authenticationFailure(
        for error: Error, apiKey: String?, resource: String
    ) -> String? {
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail: String
        switch error as? AIAssistantProviderError {
        case .httpStatus(401):
            detail = ""
        case let .apiError(401, message):
            detail = RuntimeDiagnosticFormatter.userMessage(
                OpenAICompatibleAIAssistantProvider.redactingExplicitAPIKey(key, from: message)
            )
        default:
            return nil
        }
        let message = key?.isEmpty == false
            ? "使用已保存的 API Key 访问\(resource)时认证失败（HTTP 401）。请核对密钥及访问权限。"
            : "访问\(resource)时认证失败（HTTP 401）。当前配置未发送 API Key，请检查供应商的认证要求。"
        return detail.isEmpty ? message : message + "\n" + detail
    }
}
