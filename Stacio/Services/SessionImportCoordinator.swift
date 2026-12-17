import AppKit
import Foundation
import StacioCoreBindings
import UniformTypeIdentifiers

public enum SessionImportSourceType: String, Sendable {
    case bastionHost = "bastion_host"
    case csv
    case legacyINI = "legacy_ini"
    case xterminal
    case stacioJSON = "stacio_json"
    case xShell = "xshell"
    case mobaXterm = "mobaxterm"
    case windTerm = "windterm"
    case secureCRT = "securecrt"
    case finalShell = "finalshell"
    case termius
    case electerm
    case genericJSON = "json"
    case unknown
}

public struct SessionImportFile: Sendable {
    public let sourceName: String
    public let sourceType: SessionImportSourceType
    public let contents: String
    public let sourceURL: URL?

    public init(sourceName: String, sourceType: SessionImportSourceType, contents: String, sourceURL: URL? = nil) {
        self.sourceName = sourceName
        self.sourceType = sourceType
        self.contents = contents
        self.sourceURL = sourceURL
    }
}

public protocol SessionImportFilePicking {
    func pickImportFile(parentWindow: NSWindow?) throws -> SessionImportFile?
    func pickImportFile(
        sourceType: SessionImportSourceType,
        parentWindow: NSWindow?
    ) throws -> SessionImportFile?
}

public extension SessionImportFilePicking {
    func pickImportFile(
        sourceType: SessionImportSourceType,
        parentWindow: NSWindow?
    ) throws -> SessionImportFile? {
        try pickImportFile(parentWindow: parentWindow)
    }
}

public struct SessionImportSourceDescriptor: Sendable {
    public let type: SessionImportSourceType
    public let name: String
    public let hint: String
    public let symbolName: String
    public let iconResourceName: String?
}

public enum AppKitSessionImportSourcePicker {
    public static let supportedSources: [SessionImportSourceDescriptor] = [
        .init(type: .stacioJSON, name: "Stacio", hint: ".json / .stacio-session", symbolName: "terminal", iconResourceName: nil),
        .init(type: .xShell, name: "Xshell", hint: ".xsh / .xts / .zip", symbolName: "chevron.left.forwardslash.chevron.right", iconResourceName: "xshell.svg"),
        .init(type: .xterminal, name: "XTerminal", hint: "剪贴板导入", symbolName: "terminal", iconResourceName: "xterminal.icns"),
        .init(type: .mobaXterm, name: "MobaXterm", hint: ".mxtsessions", symbolName: "rectangle.connected.to.line.below", iconResourceName: "mobaxterm.svg"),
        .init(type: .windTerm, name: "WindTerm", hint: ".sessions", symbolName: "wind", iconResourceName: "windterm.svg"),
        .init(type: .secureCRT, name: "SecureCRT", hint: ".xml / .ini / .zip", symbolName: "lock.shield", iconResourceName: "securecrt.svg"),
        .init(type: .finalShell, name: "FinalShell", hint: "conn 目录", symbolName: "folder", iconResourceName: "finalshell.svg"),
        .init(type: .termius, name: "Termius", hint: ".json", symbolName: "cloud", iconResourceName: "termius.svg"),
        .init(type: .electerm, name: "Electerm", hint: ".json", symbolName: "bolt.horizontal", iconResourceName: "electerm.svg"),
        .init(type: .genericJSON, name: "JSON", hint: ".json", symbolName: "curlybraces", iconResourceName: nil),
        .init(type: .bastionHost, name: "堡垒机", hint: ".xlsx / .zip / 厂商连接文件", symbolName: "server.rack", iconResourceName: "bastion-host.png")
    ]
}

enum SessionImportSourceIconCatalog {
    static func configure(_ item: NSMenuItem, for source: SessionImportSourceDescriptor) {
        item.image = image(for: source)
        // macOS 27 hides most menu images when visibility is left automatic.
        // Source logos identify import formats in both import menus.
        if #available(macOS 27.0, *) {
            item.preferredImageVisibility = .visible
        }
    }

    static func image(for source: SessionImportSourceDescriptor, size: NSSize = NSSize(width: 18, height: 18)) -> NSImage? {
        if source.type == .stacioJSON,
           let image = NSApplication.shared.applicationIconImage.copy() as? NSImage {
            image.size = size
            image.isTemplate = false
            image.accessibilityDescription = source.name
            return image
        }
        if let resourceName = source.iconResourceName {
            let parts = resourceName.split(separator: ".", maxSplits: 1).map(String.init)
            if let image = loadImage(
                basename: parts[0],
                fileExtension: parts.count > 1 ? parts[1] : nil,
                bundle: .main
            ) ?? debugResourceImage(
                basename: parts[0],
                fileExtension: parts.count > 1 ? parts[1] : nil
            ) {
                image.size = size
                image.isTemplate = false
                image.accessibilityDescription = source.name
                return image
            }
        }
        let image = NSImage(systemSymbolName: source.symbolName, accessibilityDescription: source.name)
        image?.size = size
        return image
    }

    private static func loadImage(basename: String, fileExtension: String?, bundle: Bundle) -> NSImage? {
        guard let url = bundle.url(
            forResource: basename,
            withExtension: fileExtension,
            subdirectory: "ImportSourceIcons"
        ) ?? bundle.url(forResource: basename, withExtension: fileExtension) else { return nil }
        return NSImage(contentsOf: url)
    }

    private static func debugResourceImage(basename: String, fileExtension: String?) -> NSImage? {
        #if DEBUG
        return loadImage(basename: basename, fileExtension: fileExtension, bundle: .module)
        #else
        return nil
        #endif
    }
}

enum SessionImportSourceAvailability {
    static func configure(
        _ item: NSMenuItem,
        for source: SessionImportSourceDescriptor,
        licenseAccess: any LicenseFeatureAccessProviding = LocalLicenseFeatureAccessProvider()
    ) {
        let feature: StacioLicensedFeature = source.type == .bastionHost ? .bastionHost : .sessionBulkIO
        let isEnabled = licenseAccess.isEnabled(feature)
        item.isEnabled = isEnabled
        item.toolTip = isEnabled ? nil : L10n.Import.licenseUnavailableTooltip
        item.setAccessibilityValue(isEnabled ? nil : L10n.Import.licenseUnavailableTooltip)
    }
}

final class SessionImportMenuAvailabilityDelegate: NSObject, NSMenuDelegate {
    static let shared = SessionImportMenuAvailabilityDelegate()

    func menuWillOpen(_ menu: NSMenu) {
        for item in menu.items {
            guard let rawValue = item.representedObject as? String,
                  let sourceType = SessionImportSourceType(rawValue: rawValue),
                  let source = AppKitSessionImportSourcePicker.supportedSources.first(where: {
                      $0.type == sourceType
                  })
            else { continue }
            SessionImportSourceAvailability.configure(item, for: source)
        }
    }
}

public protocol SessionImportPreviewPresenting {
    func confirmImport(
        preview: ImportPreview,
        sourceName: String,
        sourceType: SessionImportSourceType,
        parentWindow: NSWindow?
    ) -> Bool
    func showImportResult(_ result: ImportApplyResult, parentWindow: NSWindow?)
    func showImportError(_ error: Error, parentWindow: NSWindow?)
}

public protocol BastionHostVendorSelecting {
    func selectVendor(sourceName: String, parentWindow: NSWindow?) -> BastionHostVendor?
}

public enum BastionHostVendorFallbackError: LocalizedError, Equatable {
    case recognitionFailed(BastionHostVendor)

    public var errorDescription: String? {
        switch self {
        case let .recognitionFailed(vendor):
            return L10n.Import.bastionVendorRetryFailed(vendor.displayName)
        }
    }
}

public enum SessionImportRemovedProtocolError: LocalizedError, Equatable {
    case onlyRemovedFTP

    public var errorDescription: String? {
        switch self {
        case .onlyRemovedFTP:
            return "导入文件只包含已移除的 FTP 会话，请在来源工具中改为导出 SFTP 或 SCP 会话。"
        }
    }
}

public protocol SessionImportCoreBridging {
    func listAllSessionRecords(databasePath: String) throws -> [SessionRecord]
    func sessionConfigJSON(databasePath: String, id: String) throws -> String?
    func previewCSVImport(
        _ input: String,
        sourceName: String,
        existingSessionNames: [String]
    ) throws -> ImportPreview
    func previewLegacyIniImport(
        _ input: String,
        sourceName: String,
        existingSessionNames: [String]
    ) throws -> ImportPreview
    func previewStacioJSONImport(
        _ input: String,
        sourceName: String,
        existingSessionNames: [String]
    ) throws -> ImportPreview
    func applySessionImport(
        databasePath: String,
        sourceType: SessionImportSourceType,
        sourceName: String,
        preview: ImportPreview
    ) throws -> ImportApplyResult
}

public extension SessionImportCoreBridging {
    func sessionConfigJSON(databasePath: String, id: String) throws -> String? {
        nil
    }
}

public protocol SessionImportCoordinating {
    func runImport(parentWindow: NSWindow?) throws -> ImportApplyResult?
    func runImport(
        sourceType: SessionImportSourceType,
        parentWindow: NSWindow?
    ) throws -> ImportApplyResult?
}

public extension SessionImportCoordinating {
    func runImport(
        sourceType: SessionImportSourceType,
        parentWindow: NSWindow?
    ) throws -> ImportApplyResult? {
        try runImport(parentWindow: parentWindow)
    }
}

public protocol ExternalSessionCredentialApplying {
    func applyCredentials(
        from payload: ExternalSessionImportPayload,
        to importedSessions: [SessionRecord],
        databasePath: String
    ) throws
}

public final class KeychainExternalSessionCredentialApplier: ExternalSessionCredentialApplying {
    private let credentialSaverFactory: (String) -> SessionSidebarCredentialSaving

    public init(
        credentialSaverFactory: @escaping (String) -> SessionSidebarCredentialSaving = {
            KeychainSessionSidebarCredentialSaver(databasePath: $0)
        }
    ) {
        self.credentialSaverFactory = credentialSaverFactory
    }

    public func applyCredentials(
        from payload: ExternalSessionImportPayload,
        to importedSessions: [SessionRecord],
        databasePath: String
    ) throws {
        let configJSONBySessionID: [String: String] = try importedSessions.reduce(into: [:]) { result, session in
            if let configJSON = try CoreBridge.getSessionConfigJSON(
                databasePath: databasePath,
                id: session.id
            ) {
                result[session.id] = configJSON
            }
        }
        let saver = credentialSaverFactory(databasePath)
        for source in payload.sessions {
            guard let credential = source.credential,
                  let imported = Self.matchingImportedSession(
                    source: source,
                    importedSessions: importedSessions,
                    configJSONBySessionID: configJSONBySessionID
                  )
            else { continue }
            let kind: String
            let label: String
            let secret: String
            switch credential {
            case let .password(value):
                kind = "password"
                label = "\(source.name) password"
                secret = value
            case let .privateKeyPassphrase(value):
                kind = "private_key_passphrase"
                label = "\(source.name) private key passphrase"
                secret = value
            }
            let account = "\(source.username ?? "")@\(source.host)"
            let record = try saver.saveCredential(kind: kind, label: label, account: account, secret: secret)
            _ = try CoreBridge.updateSessionRecord(
                databasePath: databasePath,
                id: imported.id,
                update: SessionUpdate(
                    name: nil,
                    protocol: nil,
                    folderId: nil,
                    host: nil,
                    port: nil,
                    username: nil,
                    privateKeyPath: nil,
                    credentialId: record.id,
                    tags: nil,
                    configJson: nil
                )
            )
        }
    }

    private static func matchingImportedSession(
        source: ExternalImportedSession,
        importedSessions: [SessionRecord],
        configJSONBySessionID: [String: String]
    ) -> SessionRecord? {
        let sourceSummary = BastionSessionDisplaySummaryCodec.summary(
            protocolName: source.protocolName,
            gatewayHost: source.host,
            gatewayPort: UInt32(source.port),
            gatewayUsername: source.username,
            configJSON: source.configJSON
        )
        if let sourceRoute = sourceSummary.routeIdentity(protocolName: source.protocolName),
           let match = importedSessions.first(where: { imported in
               BastionSessionDisplaySummaryCodec.summary(
                   protocolName: imported.protocol,
                   gatewayHost: imported.host,
                   gatewayPort: imported.port,
                   gatewayUsername: imported.username,
                   configJSON: configJSONBySessionID[imported.id]
               ).routeIdentity(protocolName: imported.protocol) == sourceRoute
           }) {
            return match
        }
        let normalizedName = source.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return importedSessions.first {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedName
        }
    }

    static func matchedSessionIDForTesting(
        source: ExternalImportedSession,
        importedSessions: [SessionRecord],
        configJSONBySessionID: [String: String]
    ) -> String? {
        matchingImportedSession(
            source: source,
            importedSessions: importedSessions,
            configJSONBySessionID: configJSONBySessionID
        )?.id
    }
}

@MainActor
public protocol SessionImportErrorPresenting {
    func presentSessionImportError(_ error: Error, parentWindow: NSWindow?)
}

public final class CoreBridgeSessionImportCoreBridge: SessionImportCoreBridging {
    public init() {}

    public func listAllSessionRecords(databasePath: String) throws -> [SessionRecord] {
        try CoreBridge.listAllSessionRecords(databasePath: databasePath)
    }

    public func sessionConfigJSON(databasePath: String, id: String) throws -> String? {
        try CoreBridge.getSessionConfigJSON(databasePath: databasePath, id: id)
    }

    public func previewCSVImport(
        _ input: String,
        sourceName: String,
        existingSessionNames: [String]
    ) throws -> ImportPreview {
        try CoreBridge.previewCSVImport(input, existingSessionNames: existingSessionNames)
    }

    public func previewLegacyIniImport(
        _ input: String,
        sourceName: String,
        existingSessionNames: [String]
    ) throws -> ImportPreview {
        try CoreBridge.previewLegacyIniImport(input, existingSessionNames: existingSessionNames)
    }

    public func previewStacioJSONImport(
        _ input: String,
        sourceName: String,
        existingSessionNames: [String]
    ) throws -> ImportPreview {
        try CoreBridge.previewStacioJSONImport(input, existingSessionNames: existingSessionNames)
    }

    public func applySessionImport(
        databasePath: String,
        sourceType: SessionImportSourceType,
        sourceName: String,
        preview: ImportPreview
    ) throws -> ImportApplyResult {
        try CoreBridge.applySessionImport(
            databasePath: databasePath,
            sourceType: sourceType.rawValue,
            sourceName: sourceName,
            preview: preview
        )
    }
}

public final class SessionImportCoordinator: SessionImportCoordinating {
    private struct PreparedImport {
        let file: SessionImportFile
        let secureTransfer: SecureSessionTransferPayload?
    }

    private struct ExistingSession {
        let record: SessionRecord
        let configJSON: String?
    }

    private let databasePath: String
    private let filePicker: SessionImportFilePicking
    private let presenter: SessionImportPreviewPresenting
    private let core: SessionImportCoreBridging
    private let credentialApplier: ExternalSessionCredentialApplying
    private let secureSessionTransferPassphrasePrompter: SecureSessionTransferPassphrasePrompting
    private let importedPrivateKeyInstaller: SecureSessionTransferPrivateKeyInstalling
    private let bastionHostAuthorizer: BastionHostFeatureAuthorizing
    private let bastionHostImportResolver: BastionHostSessionImportResolving
    private let bastionHostVendorSelector: BastionHostVendorSelecting
    private let licensedFeatureAuthorizer: LicensedFeatureAuthorizing
    private let onImported: () -> Void
    private let diagnosticTraceRecorder: FeedbackDiagnosticTraceRecording
    private let diagnosticLogRecorder: FeedbackDiagnosticLogRecording

    public init(
        databasePath: String,
        filePicker: SessionImportFilePicking = AppKitSessionImportFilePicker(),
        presenter: SessionImportPreviewPresenting = AppKitSessionImportPreviewPresenter(),
        core: SessionImportCoreBridging = CoreBridgeSessionImportCoreBridge(),
        credentialApplier: ExternalSessionCredentialApplying = KeychainExternalSessionCredentialApplier(),
        secureSessionTransferPassphrasePrompter: SecureSessionTransferPassphrasePrompting = AppKitSecureSessionTransferPassphrasePrompter(),
        importedPrivateKeyInstaller: SecureSessionTransferPrivateKeyInstalling = StacioImportedPrivateKeyInstaller(),
        bastionHostAuthorizer: BastionHostFeatureAuthorizing = LicenseBastionHostFeatureAuthorizer(),
        bastionHostImportResolver: BastionHostSessionImportResolving = DefaultBastionHostSessionImportResolver(),
        bastionHostVendorSelector: BastionHostVendorSelecting = AppKitBastionHostVendorSelector(),
        licensedFeatureAuthorizer: LicensedFeatureAuthorizing = LicenseFeatureAuthorizer(
            accessProvider: UnrestrictedLicenseFeatureAccessProvider()
        ),
        onImported: @escaping () -> Void = {},
        diagnosticTraceRecorder: FeedbackDiagnosticTraceRecording = FeedbackDiagnosticTraceStore.shared,
        diagnosticLogRecorder: FeedbackDiagnosticLogRecording = FeedbackDiagnosticLogStore.shared
    ) {
        self.databasePath = databasePath
        self.filePicker = filePicker
        self.presenter = presenter
        self.core = core
        self.credentialApplier = credentialApplier
        self.secureSessionTransferPassphrasePrompter = secureSessionTransferPassphrasePrompter
        self.importedPrivateKeyInstaller = importedPrivateKeyInstaller
        self.bastionHostAuthorizer = bastionHostAuthorizer
        self.bastionHostImportResolver = bastionHostImportResolver
        self.bastionHostVendorSelector = bastionHostVendorSelector
        self.licensedFeatureAuthorizer = licensedFeatureAuthorizer
        self.onImported = onImported
        self.diagnosticTraceRecorder = diagnosticTraceRecorder
        self.diagnosticLogRecorder = diagnosticLogRecorder
    }

    public func runImport(parentWindow: NSWindow?) throws -> ImportApplyResult? {
        try runImport(sourceType: nil, parentWindow: parentWindow)
    }

    public func runImport(
        sourceType: SessionImportSourceType,
        parentWindow: NSWindow?
    ) throws -> ImportApplyResult? {
        try runImport(sourceType: Optional(sourceType), parentWindow: parentWindow)
    }

    private func runImport(
        sourceType requestedSourceType: SessionImportSourceType?,
        parentWindow: NSWindow?
    ) throws -> ImportApplyResult? {
        do {
            if requestedSourceType == .bastionHost {
                try bastionHostAuthorizer.authorizeBastionHostAccess()
            } else {
                try licensedFeatureAuthorizer.authorize(.sessionBulkIO)
            }
        } catch {
            recordTrace(
                stage: .selection,
                sourceType: requestedSourceType ?? .unknown,
                result: .failed,
                errorCode: "selection_failed"
            )
            throw error
        }
        let file: SessionImportFile?
        do {
            if let requestedSourceType {
                file = try filePicker.pickImportFile(
                    sourceType: requestedSourceType,
                    parentWindow: parentWindow
                )
            } else {
                file = try filePicker.pickImportFile(parentWindow: parentWindow)
            }
        } catch {
            recordTrace(
                stage: .selection,
                sourceType: requestedSourceType ?? .unknown,
                result: .failed,
                errorCode: "selection_failed"
            )
            throw error
        }
        guard let file else {
            recordTrace(
                stage: .selection,
                sourceType: requestedSourceType ?? .unknown,
                result: .cancelled,
                errorCode: "selection_cancelled"
            )
            return nil
        }
        let preparedImport: PreparedImport?
        do {
            preparedImport = try prepareImportFile(file, parentWindow: parentWindow)
        } catch {
            recordTrace(
                stage: .selection,
                sourceType: file.sourceType,
                result: .failed,
                errorCode: "selection_failed"
            )
            throw error
        }
        guard let preparedImport else {
            recordTrace(
                stage: .selection,
                sourceType: file.sourceType,
                result: .cancelled,
                errorCode: "selection_cancelled"
            )
            return nil
        }
        let importFile = preparedImport.file
        recordTrace(
            stage: .selection,
            sourceType: importFile.sourceType,
            result: .selected,
            errorCode: nil
        )

        let existingRecords: [SessionRecord]
        let existingSessions: [ExistingSession]
        do {
            existingRecords = try core.listAllSessionRecords(databasePath: databasePath)
            existingSessions = try existingRecords.map { record in
                ExistingSession(
                    record: record,
                    configJSON: try core.sessionConfigJSON(databasePath: databasePath, id: record.id)
                )
            }
        } catch {
            recordTrace(
                stage: .recognition,
                sourceType: importFile.sourceType,
                result: .failed,
                errorCode: "parse_failed"
            )
            throw error
        }
        let existingSessionNames = existingRecords.map(\.name)
        let preparedPreview: (SessionImportSourceType, ImportPreview, ExternalSessionImportPayload?)
        do {
            preparedPreview = try makePreview(
                for: importFile,
                existingSessionNames: existingSessionNames,
                bastionVendorHint: nil
            )
        } catch {
            guard importFile.sourceType == .bastionHost,
                  error is ExternalSessionImportParserError
            else {
                recordTrace(
                    stage: .recognition,
                    sourceType: importFile.sourceType,
                    result: .failed,
                    errorCode: "parse_failed"
                )
                throw error
            }
            guard let vendor = bastionHostVendorSelector.selectVendor(
                sourceName: importFile.sourceName,
                parentWindow: parentWindow
            ) else {
                recordTrace(
                    stage: .recognition,
                    sourceType: importFile.sourceType,
                    result: .cancelled,
                    errorCode: "vendor_not_selected"
                )
                return nil
            }
            do {
                preparedPreview = try makePreview(
                    for: importFile,
                    existingSessionNames: existingSessionNames,
                    bastionVendorHint: vendor
                )
            } catch {
                recordTrace(
                    stage: .recognition,
                    sourceType: importFile.sourceType,
                    result: .failed,
                    errorCode: "parse_failed"
                )
                throw BastionHostVendorFallbackError.recognitionFailed(vendor)
            }
        }
        let (sourceType, unverifiedPreview, externalPayload) = preparedPreview
        let originalPreview = reconciledPreview(
            unverifiedPreview,
            existingSessions: existingSessions
        )
        if sourceType != .bastionHost,
           let externalPayload,
           BastionHostSessionDetector.containsBastionHostSession(externalPayload) {
            do {
                try bastionHostAuthorizer.authorizeBastionHostAccess()
            } catch {
                recordTrace(
                    stage: .recognition,
                    sourceType: sourceType,
                    preview: originalPreview,
                    externalPayload: externalPayload,
                    result: .failed,
                    errorCode: "authorization_failed"
                )
                throw error
            }
        }
        if let secureTransfer = preparedImport.secureTransfer,
           secureTransferMatchesPreview(secureTransfer, preview: originalPreview) == false {
            recordTrace(
                stage: .recognition,
                sourceType: sourceType,
                preview: originalPreview,
                externalPayload: externalPayload,
                result: .failed,
                errorCode: "parse_failed"
            )
            throw SecureSessionTransferError.invalidPayload
        }
        recordTrace(
            stage: .recognition,
            sourceType: sourceType,
            preview: originalPreview,
            externalPayload: externalPayload,
            result: .ready,
            errorCode: nil
        )
        let preview: ImportPreview
        do {
            preview = try previewExcludingRemovedProtocols(originalPreview)
        } catch {
            recordTrace(
                stage: .preview,
                sourceType: sourceType,
                preview: originalPreview,
                externalPayload: externalPayload,
                result: .failed,
                errorCode: "preview_failed"
            )
            throw error
        }
        let credentialPayload = externalPayload.map(payloadExcludingRemovedProtocols)
        recordTrace(
            stage: .preview,
            sourceType: sourceType,
            preview: preview,
            externalPayload: externalPayload,
            result: .ready,
            errorCode: nil
        )
        guard presenter.confirmImport(
            preview: preview,
            sourceName: importFile.sourceName,
            sourceType: sourceType,
            parentWindow: parentWindow
        ) else {
            recordTrace(
                stage: .preview,
                sourceType: sourceType,
                preview: preview,
                externalPayload: externalPayload,
                result: .cancelled,
                errorCode: "preview_cancelled"
            )
            return nil
        }
        let result: ImportApplyResult
        do {
            result = try core.applySessionImport(
                databasePath: databasePath,
                sourceType: sourceType,
                sourceName: importFile.sourceName,
                preview: preview
            )
        } catch {
            recordTrace(
                stage: .apply,
                sourceType: sourceType,
                preview: preview,
                externalPayload: externalPayload,
                result: .failed,
                errorCode: "apply_failed"
            )
            throw error
        }
        recordTrace(
            stage: .apply,
            sourceType: sourceType,
            preview: preview,
            externalPayload: externalPayload,
            result: .succeeded,
            errorCode: nil
        )
        do {
            if let secureTransfer = preparedImport.secureTransfer,
               result.importedSessions.isEmpty == false {
                try applySecureTransfer(
                    secureTransfer,
                    to: result.importedSessions
                )
                recordTrace(
                    stage: .credentials,
                    sourceType: sourceType,
                    preview: preview,
                    externalPayload: externalPayload,
                    result: .succeeded,
                    errorCode: nil
                )
            } else if let credentialPayload, result.importedSessions.isEmpty == false {
                try credentialApplier.applyCredentials(
                    from: credentialPayload,
                    to: result.importedSessions,
                    databasePath: databasePath
                )
                recordTrace(
                    stage: .credentials,
                    sourceType: sourceType,
                    preview: preview,
                    externalPayload: externalPayload,
                    result: .succeeded,
                    errorCode: nil
                )
            }
        } catch {
            recordTrace(
                stage: .credentials,
                sourceType: sourceType,
                preview: preview,
                externalPayload: externalPayload,
                result: .failed,
                errorCode: "credentials_failed"
            )
            throw error
        }
        if result.report.importedCount > 0 {
            onImported()
        }
        presenter.showImportResult(result, parentWindow: parentWindow)
        return result
    }

    private func previewExcludingRemovedProtocols(_ preview: ImportPreview) throws -> ImportPreview {
        let supportedSessions = preview.sessions.filter {
            isRemovedFTPProtocol($0.protocol) == false
        }
        let removedCount = preview.sessions.count - supportedSessions.count
        guard removedCount > 0 else { return preview }
        guard supportedSessions.isEmpty == false else {
            throw SessionImportRemovedProtocolError.onlyRemovedFTP
        }
        var warnings = preview.warnings
        warnings.append("已跳过 \(removedCount) 个 FTP 会话；FTP 已移除，请改用 SFTP 或 SCP。")
        return ImportPreview(
            sessions: supportedSessions,
            warnings: warnings,
            conflictCount: UInt32(supportedSessions.filter(\.conflict).count),
            ignoredSecretFieldCount: preview.ignoredSecretFieldCount
        )
    }

    private func payloadExcludingRemovedProtocols(
        _ payload: ExternalSessionImportPayload
    ) -> ExternalSessionImportPayload {
        ExternalSessionImportPayload(
            sessions: payload.sessions.filter { isRemovedFTPProtocol($0.protocolName) == false },
            warnings: payload.warnings
        )
    }

    private func isRemovedFTPProtocol(_ protocolName: String) -> Bool {
        protocolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "ftp"
    }

    private func prepareImportFile(
        _ file: SessionImportFile,
        parentWindow: NSWindow?
    ) throws -> PreparedImport? {
        guard SecureSessionTransfer.isEncryptedTransfer(file.contents) else {
            return PreparedImport(file: file, secureTransfer: nil)
        }
        guard let passphrase = secureSessionTransferPassphrasePrompter.promptForImportPassphrase(
            sourceName: file.sourceName,
            parentWindow: parentWindow
        ) else {
            return nil
        }
        let secureTransfer = try SecureSessionTransfer.decrypt(file.contents, passphrase: passphrase)
        return PreparedImport(
            file: SessionImportFile(
                sourceName: file.sourceName,
                sourceType: .stacioJSON,
                contents: secureTransfer.sessionJSON,
                sourceURL: file.sourceURL
            ),
            secureTransfer: secureTransfer
        )
    }

    private func secureTransferMatchesPreview(
        _ transfer: SecureSessionTransferPayload,
        preview: ImportPreview
    ) -> Bool {
        guard preview.sessions.count == 1,
              let session = preview.sessions.first
        else {
            return false
        }
        return session.name == transfer.metadata.name
            && session.protocol.caseInsensitiveCompare(transfer.metadata.protocolName) == .orderedSame
            && session.host == transfer.metadata.host
            && session.port == transfer.metadata.port
            && session.username == transfer.metadata.username
    }

    private func applySecureTransfer(
        _ transfer: SecureSessionTransferPayload,
        to importedSessions: [SessionRecord]
    ) throws {
        guard importedSessions.count == 1,
              let importedSession = importedSessions.first,
              importedSession.name == transfer.metadata.name,
              importedSession.host == transfer.metadata.host
        else {
            throw SecureSessionTransferError.invalidPayload
        }
        if let privateKey = transfer.privateKey {
            try importedPrivateKeyInstaller.install(
                privateKey,
                for: importedSession,
                databasePath: databasePath
            )
        }
        if let credentialPayload = transfer.externalCredentialPayload() {
            try credentialApplier.applyCredentials(
                from: credentialPayload,
                to: importedSessions,
                databasePath: databasePath
            )
        }
    }

    private func makePreview(
        for file: SessionImportFile,
        existingSessionNames: [String],
        bastionVendorHint: BastionHostVendor?
    ) throws -> (SessionImportSourceType, ImportPreview, ExternalSessionImportPayload?) {
        switch file.sourceType {
        case .bastionHost:
            let payload = try bastionHostImportResolver.resolve(
                file: file,
                vendorHint: bastionVendorHint
            )
            return (
                .bastionHost,
                externalPreview(payload, existingSessionNames: existingSessionNames),
                payload
            )
        case .csv:
            return (
                .csv,
                try core.previewCSVImport(
                    file.contents,
                    sourceName: file.sourceName,
                    existingSessionNames: existingSessionNames
                ),
                nil
            )
        case .legacyINI:
            return (
                .legacyINI,
                try core.previewLegacyIniImport(
                    file.contents,
                    sourceName: file.sourceName,
                    existingSessionNames: existingSessionNames
                ),
                nil
            )
        case .stacioJSON:
            return (
                .stacioJSON,
                try core.previewStacioJSONImport(
                    file.contents,
                    sourceName: file.sourceName,
                    existingSessionNames: existingSessionNames
                ),
                nil
            )
        case .xterminal:
            let payload = try ExternalSessionImportParser.parseText(
                file.contents,
                sourceType: .xterminal,
                sourceName: file.sourceName
            )
            return (.xterminal, externalPreview(payload, existingSessionNames: existingSessionNames), payload)
        case .mobaXterm, .windTerm, .termius, .electerm:
            let payload = try ExternalSessionImportParser.parseText(
                file.contents,
                sourceType: file.sourceType,
                sourceName: file.sourceName
            )
            return (file.sourceType, externalPreview(payload, existingSessionNames: existingSessionNames), payload)
        case .secureCRT:
            let payload: ExternalSessionImportPayload
            if let sourceURL = file.sourceURL,
               sourceURL.pathExtension.caseInsensitiveCompare("zip") == .orderedSame {
                payload = try parseClientArchive(at: sourceURL)
            } else {
                payload = try ExternalSessionImportParser.parseText(
                    file.contents,
                    sourceType: .secureCRT,
                    sourceName: file.sourceName
                )
            }
            return (.secureCRT, externalPreview(payload, existingSessionNames: existingSessionNames), payload)
        case .xShell:
            let payload: ExternalSessionImportPayload
            if let sourceURL = file.sourceURL,
               sourceURL.pathExtension.caseInsensitiveCompare("zip") == .orderedSame {
                payload = try parseClientArchive(at: sourceURL)
            } else if let sourceURL = file.sourceURL, sourceURL.hasDirectoryPath {
                payload = try ExternalSessionImportParser.parseDirectory(
                    sourceURL,
                    sourceType: .xShell,
                    sourceName: file.sourceName
                )
            } else {
                payload = try ExternalSessionImportParser.parseText(
                    file.contents,
                    sourceType: .xShell,
                    sourceName: file.sourceName
                )
            }
            return (.xShell, externalPreview(payload, existingSessionNames: existingSessionNames), payload)
        case .finalShell:
            guard let sourceURL = file.sourceURL else { throw ExternalSessionImportParserError.invalidFormat }
            let payload = try ExternalSessionImportParser.parseDirectory(
                sourceURL,
                sourceType: .finalShell,
                sourceName: file.sourceName
            )
            return (.finalShell, externalPreview(payload, existingSessionNames: existingSessionNames), payload)
        case .genericJSON:
            if let preview = try? core.previewStacioJSONImport(
                file.contents,
                sourceName: file.sourceName,
                existingSessionNames: existingSessionNames
            ), !preview.sessions.isEmpty {
                return (.stacioJSON, preview, nil)
            }
            if let payload = try? ExternalSessionImportParser.parseText(
                file.contents,
                sourceType: .electerm,
                sourceName: file.sourceName
            ) {
                return (.electerm, externalPreview(payload, existingSessionNames: existingSessionNames), payload)
            }
            let payload = try ExternalSessionImportParser.parseText(
                file.contents,
                sourceType: .termius,
                sourceName: file.sourceName
            )
            return (.termius, externalPreview(payload, existingSessionNames: existingSessionNames), payload)
        case .unknown:
            if let payload = try? ExternalSessionImportParser.parseText(
                file.contents,
                sourceType: .xterminal,
                sourceName: file.sourceName
            ), !payload.sessions.isEmpty {
                return (.xterminal, externalPreview(payload, existingSessionNames: existingSessionNames), payload)
            }
            if let preview = try? core.previewStacioJSONImport(
                file.contents,
                sourceName: file.sourceName,
                existingSessionNames: existingSessionNames
            ), !preview.sessions.isEmpty {
                return (.stacioJSON, preview, nil)
            }
            if let preview = try? core.previewLegacyIniImport(
                file.contents,
                sourceName: file.sourceName,
                existingSessionNames: existingSessionNames
            ), !preview.sessions.isEmpty {
                return (.legacyINI, preview, nil)
            }
            return (
                .csv,
                try core.previewCSVImport(
                    file.contents,
                    sourceName: file.sourceName,
                    existingSessionNames: existingSessionNames
                ),
                nil
            )
        }
    }

    private func parseClientArchive(at sourceURL: URL) throws -> ExternalSessionImportPayload {
        do {
            return try TopsecSessionImportParser.parseFile(at: sourceURL)
        } catch {
            return try TopsecSessionImportParser.parseGenericClientArchive(at: sourceURL)
        }
    }

    private func externalPreview(
        _ payload: ExternalSessionImportPayload,
        existingSessionNames: [String]
    ) -> ImportPreview {
        let existing = Set(existingSessionNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let sessions = payload.sessions.map { session in
            ImportSessionPreview(
                name: session.name,
                folder: session.folderPath,
                protocol: session.protocolName,
                host: session.host,
                port: session.port,
                username: session.username,
                privateKeyPath: session.privateKeyPath,
                configJson: session.configJSON,
                conflict: existing.contains(session.name.lowercased())
            )
        }
        return ImportPreview(
            sessions: sessions,
            warnings: payload.warnings,
            conflictCount: UInt32(sessions.filter(\.conflict).count),
            ignoredSecretFieldCount: 0
        )
    }

    private func reconciledPreview(
        _ preview: ImportPreview,
        existingSessions: [ExistingSession]
    ) -> ImportPreview {
        var reservedNames = Set(existingSessions.map {
            normalizedImportName($0.record.name)
        })
        var reservedRoutes = Set(existingSessions.compactMap { existing in
            BastionSessionDisplaySummaryCodec.summary(
                protocolName: existing.record.protocol,
                gatewayHost: existing.record.host,
                gatewayPort: existing.record.port,
                gatewayUsername: existing.record.username,
                configJSON: existing.configJSON
            ).routeIdentity(protocolName: existing.record.protocol)
        })
        let sessions = preview.sessions.map { session -> ImportSessionPreview in
            let summary = BastionSessionDisplaySummaryCodec.summary(
                protocolName: session.protocol,
                gatewayHost: session.host,
                gatewayPort: UInt32(session.port),
                gatewayUsername: session.username,
                configJSON: session.configJson
            )
            let route = summary.routeIdentity(protocolName: session.protocol)
            let normalizedName = normalizedImportName(session.name)
            let conflict = route.map(reservedRoutes.contains)
                ?? reservedNames.contains(normalizedName)
            var displayName = session.name
            if conflict == false,
               route != nil,
               reservedNames.contains(normalizedName) {
                displayName = uniqueBastionImportName(
                    requestedName: session.name,
                    targetLabel: summary.targetHost ?? summary.primaryTarget,
                    reservedNames: reservedNames
                )
            }
            if conflict == false {
                reservedNames.insert(normalizedImportName(displayName))
                if let route {
                    reservedRoutes.insert(route)
                }
            }
            return ImportSessionPreview(
                name: displayName,
                folder: session.folder,
                protocol: session.protocol,
                host: session.host,
                port: session.port,
                username: session.username,
                privateKeyPath: session.privateKeyPath,
                configJson: session.configJson,
                conflict: conflict
            )
        }
        return ImportPreview(
            sessions: sessions,
            warnings: preview.warnings,
            conflictCount: UInt32(sessions.filter(\.conflict).count),
            ignoredSecretFieldCount: preview.ignoredSecretFieldCount
        )
    }

    private func uniqueBastionImportName(
        requestedName: String,
        targetLabel: String,
        reservedNames: Set<String>
    ) -> String {
        let requestedName = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetLabel = String(targetLabel.prefix(96))
        let base = "\(requestedName) · \(targetLabel)"
        if reservedNames.contains(normalizedImportName(base)) == false {
            return base
        }
        var suffix = 2
        while reservedNames.contains(normalizedImportName("\(base) (\(suffix))")) {
            suffix += 1
        }
        return "\(base) (\(suffix))"
    }

    private func normalizedImportName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func recordTrace(
        stage: FeedbackDiagnosticTraceStage,
        sourceType: SessionImportSourceType,
        preview: ImportPreview? = nil,
        externalPayload: ExternalSessionImportPayload? = nil,
        result: FeedbackDiagnosticTraceResult,
        errorCode: String?
    ) {
        let sessions = preview?.sessions ?? []
        let routeData = sessions.map { session in
            (
                summary: BastionSessionDisplaySummaryCodec.summary(
                    protocolName: session.protocol,
                    gatewayHost: session.host,
                    gatewayPort: UInt32(session.port),
                    gatewayUsername: session.username,
                    configJSON: session.configJson
                ),
                protocolName: session.protocol
            )
        }
        let routeIdentities = routeData.compactMap {
            $0.summary.routeIdentity(protocolName: $0.protocolName)
        }
        diagnosticTraceRecorder.record(
            stage: stage,
            sourceType: sourceType,
            vendor: routeData.compactMap { $0.summary.vendor?.rawValue }.first,
            sessionCount: sessions.isEmpty ? (externalPayload?.sessions.count ?? 0) : sessions.count,
            conflictCount: sessions.filter(\.conflict).count,
            result: result,
            errorCode: errorCode,
            routeIdentities: routeIdentities,
            hasTargetMetadata: routeData.contains(where: { $0.summary.hasTargetMetadata })
        )
        diagnosticLogRecorder.record(
            level: result == .failed ? .error : .info,
            subsystem: .importFlow,
            eventCode: .sessionImportStage,
            stage: diagnosticLogStage(for: stage),
            result: diagnosticLogResult(for: result),
            errorCategory: diagnosticLogErrorCategory(for: stage, result: result),
            resourceIdentities: routeIdentities
        )
    }

    private func diagnosticLogStage(
        for stage: FeedbackDiagnosticTraceStage
    ) -> FeedbackDiagnosticLogStage {
        switch stage {
        case .selection: return .selection
        case .recognition: return .recognition
        case .preview: return .preview
        case .apply: return .apply
        case .credentials: return .credentials
        }
    }

    private func diagnosticLogResult(
        for result: FeedbackDiagnosticTraceResult
    ) -> FeedbackDiagnosticLogResult {
        switch result {
        case .selected, .ready: return .ready
        case .cancelled: return .cancelled
        case .succeeded: return .succeeded
        case .failed: return .failed
        }
    }

    private func diagnosticLogErrorCategory(
        for stage: FeedbackDiagnosticTraceStage,
        result: FeedbackDiagnosticTraceResult
    ) -> FeedbackDiagnosticLogErrorCategory? {
        guard result == .failed else { return nil }
        switch stage {
        case .selection: return .configuration
        case .recognition, .preview: return .parsing
        case .apply: return .persistence
        case .credentials: return .credentials
        }
    }
}

enum SessionImportClipboardError: Error, Equatable, LocalizedError {
    case empty
    case invalidXTerminalContent

    var errorDescription: String? {
        switch self {
        case .empty:
            return L10n.Import.clipboardEmpty
        case .invalidXTerminalContent:
            return L10n.Import.xterminalClipboardInvalid
        }
    }
}

public struct AppKitSessionImportFilePicker: SessionImportFilePicking {
    private let clipboardTextProvider: () -> String?

    public init() {
        clipboardTextProvider = { NSPasteboard.general.string(forType: .string) }
    }

    init(clipboardTextProvider: @escaping () -> String?) {
        self.clipboardTextProvider = clipboardTextProvider
    }

    public func pickImportFile(parentWindow: NSWindow?) throws -> SessionImportFile? {
        try pickImportFile(sourceType: .genericJSON, parentWindow: parentWindow)
    }

    public func pickImportFile(
        sourceType: SessionImportSourceType,
        parentWindow: NSWindow?
    ) throws -> SessionImportFile? {
        if !Thread.isMainThread {
            return try DispatchQueue.main.sync {
                try pickImportFile(sourceType: sourceType, parentWindow: parentWindow)
            }
        }
        if sourceType == .xterminal {
            return try readXTerminalClipboard()
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = sourceType == .finalShell || sourceType == .xShell || sourceType == .bastionHost
        panel.canChooseFiles = sourceType != .finalShell
        panel.allowsMultipleSelection = false
        panel.message = L10n.Import.chooseFile
        panel.allowedContentTypes = Self.allowedContentTypes(for: sourceType)

        let response: NSApplication.ModalResponse
        if let parentWindow {
            response = panel.runModal()
            parentWindow.makeKey()
        } else {
            response = panel.runModal()
        }
        guard response == .OK, let url = panel.url else {
            return nil
        }

        let contents = url.hasDirectoryPath || Self.isBinaryContainer(url)
            ? ""
            : try Self.readTextFile(url)
        return SessionImportFile(
            sourceName: url.lastPathComponent,
            sourceType: sourceType,
            contents: contents,
            sourceURL: url
        )
    }

    private func readXTerminalClipboard() throws -> SessionImportFile {
        guard let contents = clipboardTextProvider(),
              !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw SessionImportClipboardError.empty
        }
        do {
            _ = try ExternalSessionImportParser.parseText(
                contents,
                sourceType: .xterminal,
                sourceName: L10n.Import.xterminalClipboardSource
            )
        } catch is ExternalSessionImportParserError {
            throw SessionImportClipboardError.invalidXTerminalContent
        }
        return SessionImportFile(
            sourceName: L10n.Import.xterminalClipboardSource,
            sourceType: .xterminal,
            contents: contents
        )
    }

    private static func allowedContentTypes(for sourceType: SessionImportSourceType) -> [UTType] {
        let extensions: [String]
        switch sourceType {
        case .bastionHost:
            return [UTType.folder] + ["xlsx", "zip", "stacio-bastion", "xsh", "xts", "xml", "ini", "txt", "json"].compactMap {
                UTType(filenameExtension: $0)
            }
        case .stacioJSON, .genericJSON:
            extensions = ["json", SecureSessionTransfer.fileExtension]
        case .xterminal:
            extensions = ["xterminal", "txt", "conf"]
        case .termius, .electerm:
            extensions = ["json"]
        case .xShell:
            return [UTType.folder] + ["xsh", "xts", "zip"].compactMap { UTType(filenameExtension: $0) }
        case .mobaXterm:
            extensions = ["mxtsessions"]
        case .windTerm:
            extensions = ["sessions"]
        case .secureCRT:
            extensions = ["xml", "ini", "zip"]
        case .finalShell:
            return [.folder]
        case .csv:
            extensions = ["csv"]
        case .legacyINI:
            extensions = ["ini", "txt"]
        case .unknown:
            return [.data]
        }
        return extensions.compactMap { UTType(filenameExtension: $0) }
    }

    private static func readTextFile(_ url: URL) throws -> String {
        try decodeTextData(Data(contentsOf: url))
    }

    private static func isBinaryContainer(_ url: URL) -> Bool {
        ["xlsx", "zip"].contains(url.pathExtension.lowercased())
    }

    static func decodeTextData(_ data: Data) throws -> String {
        try SessionImportTextDecoder.decode(data)
    }
}
