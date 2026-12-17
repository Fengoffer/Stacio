import AppKit
import Sparkle

@MainActor
protocol WorkbenchWindowShowing: AnyObject {
    func showWindow(_ sender: Any?)
    func openSavedSession(id: String)
    func openBastionHostConnection(_ request: BastionHostDeepLinkRequest)
    func toggleDeviceDashboardFromMenu(_ sender: Any?)
    func allowsWorkspaceCapability(_ capability: WorkspaceCapability) -> Bool
    func prepareForApplicationTermination() -> Bool
    @discardableResult
    func prepareForApplicationTermination(
        completion: @escaping (Bool) -> Void
    ) -> RemoteTextEditorCloseDisposition
}

extension WorkbenchWindowShowing {
    func openBastionHostConnection(_ request: BastionHostDeepLinkRequest) {}
    func allowsWorkspaceCapability(_ capability: WorkspaceCapability) -> Bool { true }

    @discardableResult
    func prepareForApplicationTermination(
        completion: @escaping (Bool) -> Void
    ) -> RemoteTextEditorCloseDisposition {
        let result = prepareForApplicationTermination()
        completion(result)
        return result ? .ready : .cancelled
    }
}

extension WorkbenchWindowController: WorkbenchWindowShowing {
    func prepareForApplicationTermination() -> Bool {
        guard requiresAIAssistantHostClosure == false else {
            Task { @MainActor [weak self] in
                _ = await self?.prepareAIAssistantForHostClosure()
            }
            return false
        }
        return workspaceViewController.closeAllTerminals()
    }

    @discardableResult
    func prepareForApplicationTermination(
        completion: @escaping (Bool) -> Void
    ) -> RemoteTextEditorCloseDisposition {
        if pendingApplicationTerminationCompletion != nil {
            return .pending
        }
        if requiresAIAssistantHostClosure {
            pendingApplicationTerminationCompletion = completion
            Task { @MainActor [weak self] in
                guard let self else {
                    completion(false)
                    return
                }
                let ready = await self.prepareAIAssistantForHostClosure()
                let pending = self.pendingApplicationTerminationCompletion ?? completion
                self.pendingApplicationTerminationCompletion = nil
                guard ready else {
                    pending(false)
                    return
                }
                _ = self.prepareForApplicationTermination(completion: pending)
            }
            return .pending
        }
        let finish: (RemoteTextEditorCloseResolution) -> Void = { [weak self] resolution in
            guard let self else {
                completion(false)
                return
            }
            guard resolution == .ready else {
                self.pendingApplicationTerminationCompletion = nil
                completion(false)
                return
            }
            self.pendingApplicationTerminationCompletion = nil
            completion(self.workspaceViewController.closeAllTerminals())
        }
        let disposition = remoteEditorPresentationCoordinator?.requestClose(
            parentWindow: window,
            completion: finish
        ) ?? .ready
        switch disposition {
        case .ready:
            if remoteEditorPresentationCoordinator == nil {
                completion(workspaceViewController.closeAllTerminals())
            }
        case .cancelled:
            completion(false)
        case .pending:
            pendingApplicationTerminationCompletion = completion
        }
        return disposition
    }
}

@MainActor
public protocol RunningTunnelReporting {
    var runningTunnelCount: Int { get }
}

public enum StacioAppMetadata {
    public static let applicationName = "Stacio"
    public static let bundleIdentifier = "com.stacio.Stacio"
    private static let fallbackDisplayVersion = "Stacio-0.14.4"
    public static var displayVersion: String { displayVersion(in: .main) }
    public static let websiteURL = "https://www.stacio.cn/"
    public static let documentationURL = "https://www.stacio.cn/wiki/"
    public static let repositoryURL = "https://github.com/Fengoffer/Stacio"
    public static let giteeRepositoryURL = "https://gitee.com/fengoffer/Stacio"
    public static let supportedURLSchemes = Set(["stacio", "stacio"])

    public static func displayVersion(in bundle: Bundle) -> String {
        guard bundle.object(forInfoDictionaryKey: "CFBundleIdentifier") as? String == bundleIdentifier,
              let shortVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return fallbackDisplayVersion
        }
        let trimmed = shortVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallbackDisplayVersion : "Stacio-\(trimmed)"
    }
}

@MainActor
public protocol AboutPanelPresenting: AnyObject {
    func showAboutPanel(content: StacioAboutContent)
}

@MainActor
public protocol RunningTunnelTerminationConfirming {
    func confirmTerminationWithRunningTunnels(count: Int, parentWindow: NSWindow?) -> Bool
}

@MainActor
public protocol SparkleUpdateChecking: AnyObject {
    func checkForUpdates(_ sender: Any?)
    func checkForUpdateInformation(_ sender: Any?)
    func checkForUpdateInformation(
        _ sender: Any?,
        statusHandler: @escaping (SparkleManualUpdateCheckState) -> Void
    )
}

public extension SparkleUpdateChecking {
    func checkForUpdateInformation(_ sender: Any?) {
        checkForUpdates(sender)
    }

    func checkForUpdateInformation(
        _ sender: Any?,
        statusHandler: @escaping (SparkleManualUpdateCheckState) -> Void
    ) {
        statusHandler(.checking)
        checkForUpdateInformation(sender)
    }
}

public struct SparkleUpdatePromptInfo: Equatable {
    public var version: String
    public var build: String
    public var releaseNotes: String
    public var packageSize: UInt64?

    public init(
        version: String,
        build: String,
        releaseNotes: String = "",
        packageSize: UInt64? = nil
    ) {
        self.version = version
        self.build = build
        self.releaseNotes = releaseNotes
        self.packageSize = packageSize
    }

    func matchesRelease(_ other: SparkleUpdatePromptInfo) -> Bool {
        version == other.version && build == other.build
    }

    public func isNewerThanCurrentVersion(_ currentVersion: String, build currentBuild: String) -> Bool {
        let update = UpdateInfo(
            version: version,
            build: build,
            channel: .stable,
            releaseNotes: "",
            artifactURL: nil,
            publishedAt: nil,
            minSupportedVersion: nil
        )
        return UpdateVersionComparator.isUpdate(update, newerThanVersion: currentVersion, build: currentBuild)
    }
}

public enum SparkleManualUpdateCheckState: Equatable {
    case checking
    case upToDate
    case available(SparkleUpdatePromptInfo)
    case failed(String)
}

public enum SparkleUpdateCheckOrigin: Equatable {
    case launch
    case manual
}

public final class SparkleUpdateSuppressionStore {
    public static let defaultsKey = "Stacio.ProductOps.updateSuppression"

    private enum Kind: String, Codable {
        case skipped
        case remindLater
    }

    private struct Payload: Codable {
        var version: String
        var build: String
        var kind: Kind
        var remindAfter: Date?
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func skip(_ update: SparkleUpdatePromptInfo) {
        save(Payload(
            version: update.version,
            build: update.build,
            kind: .skipped,
            remindAfter: nil
        ))
    }

    public func remindLater(_ update: SparkleUpdatePromptInfo, until: Date) {
        save(Payload(
            version: update.version,
            build: update.build,
            kind: .remindLater,
            remindAfter: until
        ))
    }

    public func clearSuppression(for update: SparkleUpdatePromptInfo) {
        guard let payload = load(), matches(payload, update) else {
            return
        }
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    // Sparkle 2.9.4's SPUSkippedUpdate also records a permanent skip when
    // showUpdateFound cancels a resumed install. Restore only that write
    // after the cycle, leaving Stacio's own "remind later" decision intact.
    func restoreAfterCancellingResumedInstall(build: String, majorVersion: String?) -> () -> Void {
        let skipped: [String: String]
        if let majorVersion {
            skipped = ["SUSkippedMajorVersion": majorVersion, "SUSkippedMajorSubreleaseVersion": build]
        } else {
            skipped = ["SUSkippedVersion": build]
        }
        let previous = skipped.keys.reduce(into: [String: String]()) { values, key in
            values[key] = defaults.string(forKey: key)
        }
        return { [defaults] in
            guard skipped.allSatisfy({ defaults.string(forKey: $0.key) == $0.value }) else { return }
            for key in skipped.keys {
                defaults.set(previous[key], forKey: key)
            }
        }
    }

    public func shouldSuppress(
        _ update: SparkleUpdatePromptInfo,
        origin: SparkleUpdateCheckOrigin,
        now: Date
    ) -> Bool {
        guard origin == .launch,
              let payload = load(),
              matches(payload, update)
        else {
            return false
        }
        switch payload.kind {
        case .skipped:
            return true
        case .remindLater:
            guard let remindAfter = payload.remindAfter,
                  remindAfter > now else {
                defaults.removeObject(forKey: Self.defaultsKey)
                return false
            }
            return true
        }
    }

    private func save(_ payload: Payload) {
        guard let data = try? JSONEncoder().encode(payload) else {
            return
        }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    private func load() -> Payload? {
        guard let data = defaults.data(forKey: Self.defaultsKey) else {
            return nil
        }
        return try? JSONDecoder().decode(Payload.self, from: data)
    }

    private func matches(_ payload: Payload, _ update: SparkleUpdatePromptInfo) -> Bool {
        payload.version == update.version && payload.build == update.build
    }
}

public enum SparkleUpdateButtonState: Equatable {
    case hidden
    case available(SparkleUpdatePromptInfo)
    case waitingForCheck(SparkleUpdatePromptInfo)
    case downloading(progress: Double?)
    case extracting(progress: Double?)
    case installing
    case installationPaused
    case failed(String)

    public var isVisible: Bool {
        switch self {
        case .hidden:
            return false
        case .available, .waitingForCheck, .downloading, .extracting, .installing, .installationPaused, .failed:
            return true
        }
    }

    public var title: String {
        switch self {
        case .hidden:
            return ""
        case .available:
            return "更新"
        case .waitingForCheck:
            return "正在检查更新…"
        case .downloading(let progress):
            return "正在下载\(Self.percentSuffix(progress))"
        case .extracting(let progress):
            return "正在解压\(Self.percentSuffix(progress))"
        case .installing:
            return "正在安装"
        case .installationPaused:
            return "安装已暂停，点击重试"
        case .failed:
            return "更新失败"
        }
    }

    public var accessibilityLabel: String {
        switch self {
        case .hidden:
            return "无可用更新"
        case .available(let info):
            return "发现 Stacio 更新 \(info.version) Build \(info.build)"
        case .waitingForCheck(let info):
            return "正在检查 Stacio 更新 \(info.version) Build \(info.build)"
        case .downloading(let progress):
            return "正在下载 Stacio 更新\(Self.percentSuffix(progress))"
        case .extracting(let progress):
            return "正在解压 Stacio 更新\(Self.percentSuffix(progress))"
        case .installing:
            return "正在安装 Stacio 更新"
        case .installationPaused:
            return L10n.ProductOps.updateTerminationPaused + L10n.ProductOps.updateTerminationRetry
        case .failed(let message):
            return "Stacio 更新失败：\(message)"
        }
    }

    private static func percentSuffix(_ progress: Double?) -> String {
        guard let progress else {
            return "…"
        }
        let percent = min(100, max(0, Int((progress * 100).rounded())))
        return " \(percent)%"
    }
}

@MainActor
public protocol SparkleUpdateButtonControlling: SparkleUpdateChecking {
    var buttonState: SparkleUpdateButtonState { get }
    var onButtonStateChanged: ((SparkleUpdateButtonState) -> Void)? { get set }

    func probeForAvailableUpdate()
    func installAvailableUpdateFromPrompt()
}

@MainActor
public protocol SparkleAvailableUpdateNotifying: AnyObject {
    var onAvailableUpdate: ((SparkleUpdatePromptInfo) -> Void)? { get set }
}

@MainActor
public protocol SparkleUpdateTerminationProtecting: AnyObject {
    func prepareForApplicationTermination() -> Bool
    func applicationTerminationWasCancelled()
}

public extension SparkleUpdateTerminationProtecting {
    func applicationTerminationWasCancelled() {}
}

@MainActor
public protocol SparkleUpdateActionHandling: AnyObject {
    func downloadUpdate(_ update: SparkleUpdatePromptInfo)
    func remindLater(_ update: SparkleUpdatePromptInfo)
    func skip(_ update: SparkleUpdatePromptInfo)
}

private enum SparkleUpdateMessage {
    static let informationOnly = "该更新只包含说明，无法在应用内安装。"
    static let emptyAppcast = "Appcast 未包含当前更新通道的可用版本。"
    static let noCompatibleVersion = "Appcast 中没有适用于当前设备的可安装版本。"
    static let systemTooOld = "当前 macOS 版本过低，无法安装可用更新。"
    static let systemTooNew = "当前 macOS 版本过高，无法安装可用更新。"
    static let hardwareUnsupported = "当前 Mac 的硬件架构不支持可用更新。"
    static let installedWithoutRelaunchTitle = "更新已安装"
    static let installedWithoutRelaunchBody = "Stacio 已完成更新，但未能自动重新启动。请手动重新打开应用。"
}

@MainActor
public protocol SparkleUpdateConfirmationPresenting: AnyObject {
    func confirmInstallAndRelaunch(_ update: SparkleUpdatePromptInfo) -> Bool
    func confirmRetryTerminatingApplication() -> Bool
    func showInstallCompletedWithoutRelaunch()
}

@MainActor
public final class AppKitSparkleUpdateConfirmationPresenter: SparkleUpdateConfirmationPresenting {
    public init() {}

    public func confirmInstallAndRelaunch(_ update: SparkleUpdatePromptInfo) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.ProductOps.updateInstallConfirmTitle
        alert.informativeText = L10n.ProductOps.updateInstallConfirmMessage(
            version: update.version,
            build: update.build
        )
        alert.addButton(withTitle: L10n.ProductOps.updateInstallAndRelaunch)
        alert.addButton(withTitle: L10n.ProductOps.updateLater)
        return alert.runModal() == .alertFirstButtonReturn
    }

    public func confirmRetryTerminatingApplication() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.ProductOps.updateTerminationRetryTitle
        alert.informativeText = L10n.ProductOps.updateTerminationRetryMessage
        alert.addButton(withTitle: L10n.ProductOps.updateTerminationRetry)
        alert.addButton(withTitle: L10n.ProductOps.updateLater)
        return alert.runModal() == .alertFirstButtonReturn
    }

    public func showInstallCompletedWithoutRelaunch() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = SparkleUpdateMessage.installedWithoutRelaunchTitle
        alert.informativeText = SparkleUpdateMessage.installedWithoutRelaunchBody
        alert.addButton(withTitle: L10n.Common.ok)
        alert.runModal()
    }
}

@MainActor
protocol SparkleUpdaterDriving: AnyObject {
    var sessionInProgress: Bool { get }
    var canCheckForUpdates: Bool { get }
    var automaticallyChecksForUpdates: Bool { get set }
    var updateCheckInterval: TimeInterval { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    var sendsSystemProfile: Bool { get set }

    func start() throws
    func checkForUpdateInformation()
    func checkForUpdates()
}

extension SPUUpdater: SparkleUpdaterDriving {}

typealias SparkleUpdaterFactory = (
    _ bundle: Bundle,
    _ userDriver: StacioSparkleUserDriver,
    _ delegate: SparkleUpdateController
) -> any SparkleUpdaterDriving

public struct InstalledUpdateReleaseNotesPayload: Codable, Equatable {
    public var version: String
    public var build: String
    public var releaseNotes: String

    public init(version: String, build: String, releaseNotes: String) {
        self.version = version
        self.build = build
        self.releaseNotes = releaseNotes
    }
}

public final class InstalledUpdateReleaseNotesStore {
    public static let defaultsKey = "Stacio.ProductOps.pendingInstalledUpdateReleaseNotes"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func savePendingNotes(version: String, build: String, releaseNotes: String) {
        let trimmedNotes = releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedNotes.isEmpty == false else {
            return
        }
        let payload = InstalledUpdateReleaseNotesPayload(
            version: version,
            build: build,
            releaseNotes: trimmedNotes
        )
        if let data = try? JSONEncoder().encode(payload) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    public func pendingNotesMatchingCurrentBundle(bundle: Bundle = .main) -> InstalledUpdateReleaseNotesPayload? {
        let shortVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return pendingNotesMatching(version: shortVersion, build: build)
    }

    public func pendingNotesMatching(version shortVersion: String?, build: String?) -> InstalledUpdateReleaseNotesPayload? {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let payload = try? JSONDecoder().decode(InstalledUpdateReleaseNotesPayload.self, from: data)
        else {
            return nil
        }
        guard payload.version == shortVersion, payload.build == build else {
            return nil
        }
        return payload
    }

    public func markPresented() {
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    public func clearPendingNotes() {
        defaults.removeObject(forKey: Self.defaultsKey)
    }
}

@MainActor
public protocol InstalledUpdateReleaseNotesPresenting: AnyObject {
    func showInstalledUpdateReleaseNotes(version: String, releaseNotes: String)
}

@MainActor
public final class AppKitInstalledUpdateReleaseNotesPresenter: InstalledUpdateReleaseNotesPresenting {
    static let releaseNotesViewportWidth: CGFloat = 520
    static let releaseNotesViewportMinimumHeight: CGFloat = 150
    static let releaseNotesViewportMaximumHeight: CGFloat = 340

    public init() {}

    public func showInstalledUpdateReleaseNotes(version: String, releaseNotes: String) {
        makeAlert(version: version, releaseNotes: releaseNotes).runModal()
    }

    func makeAlert(version: String, releaseNotes: String, visibleFrame: NSRect? = nil) -> NSAlert {
        let screenFrame = visibleFrame ?? NSApp?.keyWindow?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        let width = screenFrame.map { min(Self.releaseNotesViewportWidth, max(240, $0.width - 80)) }
            ?? Self.releaseNotesViewportWidth
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Stacio 已更新到 \(version)"
        alert.informativeText = ""
        let scrollView = makeReleaseNotesScrollView(releaseNotes, width: width)
        alert.accessoryView = scrollView
        alert.addButton(withTitle: L10n.Common.ok)
        if let screenFrame {
            // Measure AppKit's title, icon and button row. Only the notes may shrink.
            alert.layout()
            let overflow = alert.window.frame.height + 32 - screenFrame.height
            if overflow > 0 {
                scrollView.setFrameSize(NSSize(width: width, height: max(48, scrollView.frame.height - overflow)))
                alert.layout()
            }
        }
        return alert
    }

    private func makeReleaseNotesScrollView(_ releaseNotes: String, width: CGFloat) -> NSScrollView {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let textContainerInset = NSSize(width: 10, height: 10)
        let attributedReleaseNotes = UpdateReleaseNotesRenderer.attributedString(
            from: releaseNotes,
            baseFont: font,
            textColor: StacioDesignSystem.theme.primaryTextColor
        )
        let measuredTextHeight = ceil(attributedReleaseNotes.boundingRect(
            with: NSSize(
                width: width - (textContainerInset.width * 2),
                height: .greatestFiniteMagnitude
            ),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).height)
        let documentHeight = measuredTextHeight + (textContainerInset.height * 2)
        let viewportHeight = min(
            max(documentHeight, Self.releaseNotesViewportMinimumHeight),
            Self.releaseNotesViewportMaximumHeight
        )

        let scrollView = NSTextView.scrollableTextView()
        scrollView.frame = NSRect(
            x: 0,
            y: 0,
            width: width,
            height: viewportHeight
        )
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder
        scrollView.setAccessibilityIdentifier("Stacio.Update.installedReleaseNotes")

        guard let textView = scrollView.documentView as? NSTextView else {
            return scrollView
        }
        let contentSize = scrollView.contentSize
        textView.frame = NSRect(
            x: 0,
            y: 0,
            width: contentSize.width,
            height: max(documentHeight, contentSize.height)
        )
        textView.minSize = NSSize(width: 0, height: contentSize.height)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(
            width: contentSize.width,
            height: .greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainerInset = textContainerInset
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.textColor = StacioDesignSystem.theme.primaryTextColor
        textView.textStorage?.setAttributedString(attributedReleaseNotes)
        textView.setAccessibilityIdentifier("Stacio.Update.installedReleaseNotes.text")
        textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
        return scrollView
    }
}

enum UpdateReleaseNotesRenderer {
    static func attributedString(
        from releaseNotes: String,
        baseFont: NSFont = .systemFont(ofSize: NSFont.systemFontSize),
        textColor: NSColor = StacioDesignSystem.theme.primaryTextColor
    ) -> NSAttributedString {
        let normalizedMarkdown = releaseNotes
            .stacioNormalizedReleaseNotesForDisplay()
            .stacioReleaseNotesWithNormalizedListMarkers()
        return AIAssistantMarkdownRenderer.attributedString(
            from: normalizedMarkdown,
            baseFont: baseFont,
            textColor: textColor
        )
    }
}

extension String {
    func stacioNormalizedReleaseNotesForDisplay() -> String {
        let decodedLineBreaks = replacingOccurrences(of: "\\r\\n", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\r", with: "\n")
        let withoutHTMLComments = decodedLineBreaks.replacingOccurrences(
            of: "<!--[\\s\\S]*?-->",
            with: "",
            options: .regularExpression
        )
        let trimmed = withoutHTMLComments.trimmingCharacters(in: .whitespacesAndNewlines)
        let plainText: String
        if trimmed.range(of: "<[^>]+>", options: .regularExpression) != nil,
           let data = trimmed.data(using: .utf8),
              let attributed = try? NSAttributedString(
                data: data,
                options: [
                    .documentType: NSAttributedString.DocumentType.html,
                    .characterEncoding: String.Encoding.utf8.rawValue
                ],
                documentAttributes: nil
              ) {
            plainText = attributed.string
        } else {
            plainText = trimmed
        }
        return plainText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    fileprivate func stacioReleaseNotesWithNormalizedListMarkers() -> String {
        components(separatedBy: .newlines)
            .map { line in
                line.replacingOccurrences(
                    of: "^(\\s*)[-*+]\\s+",
                    with: "$1• ",
                    options: .regularExpression
                )
            }
            .joined(separator: "\n")
    }
}

@MainActor
final class StacioSparkleUserDriver: NSObject, SPUUserDriver {
    weak var controller: SparkleUpdateController?

    private var expectedDownloadLength: UInt64 = 0
    private var downloadedLength: UInt64 = 0

    init(controller: SparkleUpdateController? = nil) {
        self.controller = controller
        super.init()
    }

    func resetProgress() {
        expectedDownloadLength = 0
        downloadedLength = 0
    }

    func show(
        _ request: SPUUpdatePermissionRequest,
        reply: @escaping (SUUpdatePermissionResponse) -> Void
    ) {
        reply(SUUpdatePermissionResponse(
            automaticUpdateChecks: true,
            automaticUpdateDownloading: NSNumber(value: false),
            sendSystemProfile: false
        ))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        controller?.handleUserInitiatedUpdateCheckStarted()
    }

    func showUpdateFound(
        with appcastItem: SUAppcastItem,
        state: SPUUserUpdateState,
        reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        controller?.preparePendingInstalledReleaseNotes(from: appcastItem)
        guard appcastItem.isInformationOnlyUpdate == false else {
            reply(controller?.handleInformationOnlyUpdate() ?? .dismiss)
            return
        }
        guard let controller else {
            reply(.dismiss)
            return
        }
        let update = controller.promptInfo(from: appcastItem)
        reply(controller.resolveAvailableUpdateChoice(update, state: state))
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        controller?.cachePendingInstalledReleaseNotes(from: downloadData)
    }

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {
        controller?.cacheReleaseNotesFallbackAfterDownloadFailure()
    }

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        controller?.handleNoUpdateAvailable(error: error)
        acknowledgement()
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        controller?.handleUpdaterError(error)
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        resetProgress()
        controller?.publish(.downloading(progress: nil))
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        expectedDownloadLength = expectedContentLength
        controller?.publish(.downloading(progress: downloadProgress))
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        downloadedLength += length
        controller?.publish(.downloading(progress: downloadProgress))
    }

    func showDownloadDidStartExtractingUpdate() {
        controller?.publish(.extracting(progress: nil))
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        controller?.publish(.extracting(progress: progress))
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard let controller,
              controller.confirmInstallAndRelaunch() else {
            controller?.cancelPreparedInstallation()
            reply(.skip)
            return
        }
        controller.publish(.installing)
        reply(.install)
    }

    func showInstallingUpdate(
        withApplicationTerminated applicationTerminated: Bool,
        retryTerminatingApplication: @escaping () -> Void
    ) {
        controller?.handleInstallingUpdate(
            applicationTerminated: applicationTerminated,
            retryTerminatingApplication: retryTerminatingApplication
        )
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        controller?.handleUpdateInstalledAndRelaunched(relaunched)
        acknowledgement()
    }

    func dismissUpdateInstallation() {
        resetProgress()
        // Sparkle invokes this on successful completion too; committed notes must survive relaunch.
    }

    private var downloadProgress: Double? {
        guard expectedDownloadLength > 0 else {
            return nil
        }
        return min(1, max(0, Double(downloadedLength) / Double(expectedDownloadLength)))
    }
}

@MainActor
public final class SparkleUpdateController: NSObject, SparkleUpdateButtonControlling, SparkleAvailableUpdateNotifying, SparkleUpdateActionHandling, SparkleUpdateTerminationProtecting, SPUUpdaterDelegate {
    public static let shared = SparkleUpdateController()

    private let configurationStore: ProductOpsConfigurationStore
    private let releaseNotesStore: InstalledUpdateReleaseNotesStore
    private let suppressionStore: SparkleUpdateSuppressionStore
    private let confirmationPresenter: SparkleUpdateConfirmationPresenting
    private let nowProvider: () -> Date
    private let bundle: Bundle
    private let updaterFactory: SparkleUpdaterFactory
    private lazy var userDriver = StacioSparkleUserDriver(controller: self)
    private lazy var updater: any SparkleUpdaterDriving = updaterFactory(bundle, userDriver, self)
    private var hasStartedUpdater = false
    private var hasPerformedLaunchUpdateProbe = false
    private var activeUpdateCheck: ActiveUpdateCheck = .none
    private var pendingReleaseNotesItem: SUAppcastItem?
    private var pendingReleaseNotesText: String?
    private var hasCommittedPendingReleaseNotes = false
    private var manualStatusHandler: ((SparkleManualUpdateCheckState) -> Void)?
    private var latestUpdateInfo: SparkleUpdatePromptInfo?
    private var pendingInformationOnlyPromptDismissal = false
    private var pendingTerminationRetry: (() -> Void)?
    private var pendingInstallationCancellation: InstallationCancellation?
    private var lastUpdaterStartError: Error?

    public private(set) var buttonState: SparkleUpdateButtonState = .hidden
    public var onButtonStateChanged: ((SparkleUpdateButtonState) -> Void)?
    public var onAvailableUpdate: ((SparkleUpdatePromptInfo) -> Void)?

    public init(
        configurationStore: ProductOpsConfigurationStore = ProductOpsConfigurationStore(),
        releaseNotesStore: InstalledUpdateReleaseNotesStore = InstalledUpdateReleaseNotesStore(),
        suppressionStore: SparkleUpdateSuppressionStore = SparkleUpdateSuppressionStore(),
        confirmationPresenter: SparkleUpdateConfirmationPresenting? = nil,
        nowProvider: @escaping () -> Date = Date.init,
        bundle: Bundle = .main
    ) {
        self.configurationStore = configurationStore
        self.releaseNotesStore = releaseNotesStore
        self.suppressionStore = suppressionStore
        self.confirmationPresenter = confirmationPresenter ?? AppKitSparkleUpdateConfirmationPresenter()
        self.nowProvider = nowProvider
        self.bundle = bundle
        self.updaterFactory = { bundle, userDriver, delegate in
            SPUUpdater(
                hostBundle: bundle,
                applicationBundle: bundle,
                userDriver: userDriver,
                delegate: delegate
            )
        }
        super.init()
    }

    init(
        configurationStore: ProductOpsConfigurationStore,
        releaseNotesStore: InstalledUpdateReleaseNotesStore,
        bundle: Bundle = .main,
        updaterFactory: @escaping SparkleUpdaterFactory,
        suppressionStore: SparkleUpdateSuppressionStore = SparkleUpdateSuppressionStore(),
        confirmationPresenter: SparkleUpdateConfirmationPresenting? = nil,
        nowProvider: @escaping () -> Date = Date.init
    ) {
        self.configurationStore = configurationStore
        self.releaseNotesStore = releaseNotesStore
        self.suppressionStore = suppressionStore
        self.confirmationPresenter = confirmationPresenter ?? AppKitSparkleUpdateConfirmationPresenter()
        self.nowProvider = nowProvider
        self.bundle = bundle
        self.updaterFactory = updaterFactory
        super.init()
    }

    public func checkForUpdates(_ sender: Any?) {
        checkForUpdateInformation(sender)
    }

    public func checkForUpdateInformation(_ sender: Any?) {
        beginManualUpdateCheck(statusHandler: nil)
    }

    public func checkForUpdateInformation(
        _ sender: Any?,
        statusHandler: @escaping (SparkleManualUpdateCheckState) -> Void
    ) {
        beginManualUpdateCheck(statusHandler: statusHandler)
    }

    private func beginManualUpdateCheck(
        statusHandler: ((SparkleManualUpdateCheckState) -> Void)?
    ) {
        statusHandler?(.checking)
        guard canBeginUpdateCheck(showErrors: false) else {
            if let lastUpdaterStartError {
                statusHandler?(.failed(lastUpdaterStartError.localizedDescription))
            } else {
                statusHandler?(.failed("更新检查正在进行，请稍后重试。"))
            }
            return
        }
        pendingInformationOnlyPromptDismissal = false
        manualStatusHandler = statusHandler
        activeUpdateCheck = .manualProbe
        updater.checkForUpdates()
    }

    public func probeForAvailableUpdate() {
        guard hasPerformedLaunchUpdateProbe == false else {
            return
        }
        guard canBeginUpdateCheck(showErrors: false) else {
            return
        }
        hasPerformedLaunchUpdateProbe = true
        activeUpdateCheck = .launchProbe
        updater.checkForUpdateInformation()
    }

    public func installAvailableUpdateFromPrompt() {
        switch buttonState {
        case .available(let update):
            downloadUpdate(update)
        case .installationPaused:
            guard pendingTerminationRetry != nil,
                  confirmationPresenter.confirmRetryTerminatingApplication(),
                  case .installationPaused = buttonState,
                  let retry = pendingTerminationRetry else { return }
            // The same Sparkle handler may be needed again if another quit is vetoed.
            activeUpdateCheck = .manualInstall(requested: nil)
            publish(.installing)
            retry()
        case .waitingForCheck, .downloading, .extracting, .installing:
            return
        case .hidden, .failed:
            beginInstallCheck(requested: nil)
        }
    }

    public func downloadUpdate(_ update: SparkleUpdatePromptInfo) {
        guard activeUpdateCheck == .none, pendingTerminationRetry == nil else { return }
        if case .waitingForCheck = buttonState { return }
        if updater.sessionInProgress {
            // didFindValidUpdate can publish an offer before Sparkle releases its
            // session. Keep one click bound to the offer, never to the next feed.
            publish(.waitingForCheck(update))
            return
        }
        beginInstallCheck(requested: update)
    }

    private func beginInstallCheck(requested update: SparkleUpdatePromptInfo?) {
        guard canBeginUpdateCheck(showErrors: true) else {
            if update != nil, activeUpdateCheck == .none, lastUpdaterStartError == nil {
                publish(.failed("当前无法检查更新，请稍后重试。"))
            }
            return
        }
        if let update {
            suppressionStore.clearSuppression(for: update)
            latestUpdateInfo = update
        }
        pendingInformationOnlyPromptDismissal = false
        activeUpdateCheck = .manualInstall(requested: update)
        userDriver.resetProgress()
        publish(.downloading(progress: nil))
        updater.checkForUpdates()
    }

    public func remindLater(_ update: SparkleUpdatePromptInfo) {
        guard canDismissOffer(update) else { return }
        postponeUpdate(update)
    }

    // A manual check window can outlive its offer. Its controls must not
    // replace the selected build, hide progress or release the quit guard.
    private func canDismissOffer(_ update: SparkleUpdatePromptInfo) -> Bool {
        switch buttonState {
        case .available(let offer):
            return offer.matchesRelease(update)
        case .hidden:
            return latestUpdateInfo?.matchesRelease(update) ?? true
        default:
            return false
        }
    }

    private func postponeUpdate(_ update: SparkleUpdatePromptInfo) {
        suppressionStore.remindLater(
            update,
            until: nowProvider().addingTimeInterval(Self.remindLaterInterval)
        )
        publish(.hidden)
    }

    public func skip(_ update: SparkleUpdatePromptInfo) {
        guard canDismissOffer(update) else { return }
        suppressionStore.skip(update)
        publish(.hidden)
    }

    func publish(_ state: SparkleUpdateButtonState) {
        buttonState = state
        onButtonStateChanged?(state)
    }

    fileprivate func handleUserInitiatedUpdateCheckStarted() {
        if activeUpdateCheck == .manualProbe {
            publish(.hidden)
        } else {
            publish(.downloading(progress: nil))
        }
    }

    public func prepareForApplicationTermination() -> Bool {
        // Sparkle processes the cancel reply asynchronously. Do not quit into
        // an installer that hasn't yet been told to stop.
        guard pendingInstallationCancellation == nil else { return false }
        switch buttonState {
        case .downloading, .extracting:
            return false
        case .hidden, .available, .waitingForCheck, .installing, .installationPaused, .failed:
            return true
        }
    }

    fileprivate func preparePendingInstalledReleaseNotes(from item: SUAppcastItem) {
        pendingReleaseNotesItem = item
        pendingReleaseNotesText = item.itemDescription
        hasCommittedPendingReleaseNotes = false
    }

    fileprivate func cachePendingInstalledReleaseNotes(from downloadData: SPUDownloadData) {
        guard pendingReleaseNotesItem != nil,
              let releaseNotes = String(data: downloadData.data, encoding: .utf8) else {
            return
        }
        pendingReleaseNotesText = releaseNotes
    }

    fileprivate func cacheReleaseNotesFallbackAfterDownloadFailure() {
        guard pendingReleaseNotesText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else {
            return
        }
        pendingReleaseNotesText = L10n.ProductOps.updateReleaseNotesUnavailable
    }

    fileprivate func commitPendingInstalledReleaseNotes(from item: SUAppcastItem) {
        let releaseNotes = [pendingReleaseNotesText, item.itemDescription]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.isEmpty == false }
            ?? L10n.ProductOps.updateReleaseNotesUnavailable
        pendingReleaseNotesItem = item
        releaseNotesStore.savePendingNotes(
            version: item.displayVersionString,
            build: item.versionString,
            releaseNotes: releaseNotes
        )
        hasCommittedPendingReleaseNotes = true
    }

    fileprivate func promptInfo(from item: SUAppcastItem) -> SparkleUpdatePromptInfo {
        SparkleUpdatePromptInfo(
            version: item.displayVersionString,
            build: item.versionString,
            releaseNotes: item.itemDescription ?? pendingReleaseNotesText ?? "",
            packageSize: item.contentLength > 0 ? item.contentLength : nil
        )
    }

    fileprivate func resolveAvailableUpdateChoice(
        _ update: SparkleUpdatePromptInfo,
        state: SPUUserUpdateState
    ) -> SPUUserUpdateChoice {
        resolveAvailableUpdateChoice(update, stage: state.stage)
    }

    func resolveAvailableUpdateChoiceForTesting(
        _ update: SparkleUpdatePromptInfo,
        stage: SPUUserUpdateStage
    ) -> SPUUserUpdateChoice {
        resolveAvailableUpdateChoice(update, stage: stage)
    }

    private func resolveAvailableUpdateChoice(
        _ update: SparkleUpdatePromptInfo,
        stage: SPUUserUpdateStage
    ) -> SPUUserUpdateChoice {
        // Sparkle also calls the user driver after background and menu probes.
        // Only a click on the displayed release authorizes a download.
        guard case let .manualInstall(requested?) = activeUpdateCheck else {
            return declineUpdate(update, stage: stage)
        }
        guard requested.matchesRelease(update) else {
            // The feed changed between discovery and the click. Offer the new release in the sidebar.
            activeUpdateCheck = .none
            let choice = declineUpdate(update, stage: stage)
            processDiscoveredUpdate(update)
            return choice
        }
        activeUpdateCheck = .manualInstall(requested: nil)
        latestUpdateInfo = update
        if stage == .installing {
            // A resumed installation can relaunch immediately without calling showReady.
            guard confirmInstallAndRelaunch() else {
                return declineUpdate(update, stage: stage)
            }
            publish(.installing)
        } else {
            publish(.downloading(progress: stage == .downloaded ? 1 : nil))
        }
        return .install
    }

    private func declineUpdate(
        _ update: SparkleUpdatePromptInfo,
        stage: SPUUserUpdateStage
    ) -> SPUUserUpdateChoice {
        defer { discardPendingInstalledReleaseNotes(clearCommittedNotes: false) }
        guard stage == .installing else { return .dismiss }
        // At this stage .dismiss keeps installation armed for the next quit.
        let item = pendingReleaseNotesItem
        let restore = suppressionStore.restoreAfterCancellingResumedInstall(
            build: update.build,
            majorVersion: item?.isMajorUpgrade == true ? item?.minimumAutoupdateVersion : nil
        )
        pendingInstallationCancellation = .resumed(restoreSkipPreference: restore)
        return .skip
    }

    fileprivate func cancelPreparedInstallation() {
        // Unlike showUpdateFound, a skip from showReady only cancels this attempt.
        pendingInstallationCancellation = .prepared
        discardPendingInstalledReleaseNotes(clearCommittedNotes: false)
    }

    fileprivate func confirmInstallAndRelaunch() -> Bool {
        guard let update = latestUpdateInfo else {
            return false
        }
        guard confirmationPresenter.confirmInstallAndRelaunch(update) else {
            postponeUpdate(update)
            return false
        }
        return true
    }

    fileprivate func handleInstallingUpdate(
        applicationTerminated: Bool,
        retryTerminatingApplication: @escaping () -> Void
    ) {
        // Sparkle can send this before it even asks the application to quit.
        // A running app alone does not mean that termination was cancelled.
        pendingTerminationRetry = applicationTerminated ? nil : retryTerminatingApplication
        if !applicationTerminated, case .installationPaused = buttonState { return }
        publish(.installing)
    }

    public func applicationTerminationWasCancelled() {
        guard case .installing = buttonState else { return }
        publish(.installationPaused)
    }

    fileprivate func discardPendingInstalledReleaseNotes(clearCommittedNotes: Bool = true) {
        pendingReleaseNotesItem = nil
        pendingReleaseNotesText = nil
        if clearCommittedNotes, hasCommittedPendingReleaseNotes {
            releaseNotesStore.clearPendingNotes()
        }
        hasCommittedPendingReleaseNotes = false
    }

    fileprivate func handleInformationOnlyUpdate() -> SPUUserUpdateChoice {
        discardPendingInstalledReleaseNotes()
        if pendingInformationOnlyPromptDismissal {
            pendingInformationOnlyPromptDismissal = false
            publish(.hidden)
        } else {
            publish(.failed(SparkleUpdateMessage.informationOnly))
        }
        return .dismiss
    }

    func handleInformationOnlyUpdateForTesting() -> SPUUserUpdateChoice {
        handleInformationOnlyUpdate()
    }

    fileprivate func handleNoUpdateAvailable(error: Error) {
        let check = activeUpdateCheck
        guard check != .none else {
            return
        }
        activeUpdateCheck = .none
        pendingInformationOnlyPromptDismissal = false
        pendingTerminationRetry = nil
        discardPendingInstalledReleaseNotes(clearCommittedNotes: false)
        let outcome = noUpdateOutcome(from: error)
        switch check {
        case .none:
            break
        case .launchProbe:
            publish(.hidden)
        case .manualProbe:
            publish(.hidden)
            let handler = manualStatusHandler
            manualStatusHandler = nil
            switch outcome {
            case .upToDate:
                handler?(.upToDate)
            case .failed(let message):
                handler?(.failed(message))
            }
        case .manualInstall:
            publishNoUpdateOutcome(outcome)
        }
    }

    private func publishNoUpdateOutcome(_ outcome: NoUpdateOutcome) {
        switch outcome {
        case .upToDate:
            publish(.hidden)
        case .failed(let message):
            publish(.failed(message))
        }
    }

    private func noUpdateOutcome(from error: Error) -> NoUpdateOutcome {
        let nsError = error as NSError
        guard nsError.domain == SUSparkleErrorDomain,
              nsError.code == Self.sparkleNoUpdateErrorCode,
              let reasonNumber = nsError.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber,
              let reason = SPUNoUpdateFoundReason(rawValue: reasonNumber.int32Value)
        else {
            return .failed(error.localizedDescription)
        }
        let hasLatestItem = nsError.userInfo[SPULatestAppcastItemFoundKey] != nil
        switch reason {
        case .onLatestVersion:
            return hasLatestItem ? .upToDate : .failed(SparkleUpdateMessage.emptyAppcast)
        case .onNewerThanLatestVersion:
            return .upToDate
        case .systemIsTooOld:
            return .failed(noUpdateFailureMessage(SparkleUpdateMessage.systemTooOld, error: nsError))
        case .systemIsTooNew:
            return .failed(noUpdateFailureMessage(SparkleUpdateMessage.systemTooNew, error: nsError))
        case .hardwareDoesNotSupportARM64:
            return .failed(noUpdateFailureMessage(SparkleUpdateMessage.hardwareUnsupported, error: nsError))
        case .unknown:
            let message = hasLatestItem
                ? SparkleUpdateMessage.noCompatibleVersion
                : SparkleUpdateMessage.emptyAppcast
            return .failed(noUpdateFailureMessage(message, error: nsError))
        @unknown default:
            return .failed(noUpdateFailureMessage(SparkleUpdateMessage.noCompatibleVersion, error: nsError))
        }
    }

    private func noUpdateFailureMessage(_ message: String, error: NSError) -> String {
        guard let suggestion = error.localizedRecoverySuggestion?.trimmingCharacters(in: .whitespacesAndNewlines),
              suggestion.isEmpty == false else {
            return message
        }
        return "\(message)\n\(suggestion)"
    }

    fileprivate func handleUpdateInstalledAndRelaunched(_ relaunched: Bool) {
        activeUpdateCheck = .none
        pendingInformationOnlyPromptDismissal = false
        pendingTerminationRetry = nil
        discardPendingInstalledReleaseNotes(clearCommittedNotes: false)
        if relaunched == false {
            confirmationPresenter.showInstallCompletedWithoutRelaunch()
        }
        publish(.hidden)
    }

    func handleUpdaterError(_ error: Error) {
        let check = activeUpdateCheck
        activeUpdateCheck = .none
        pendingInformationOnlyPromptDismissal = false
        pendingTerminationRetry = nil
        switch check {
        case .none:
            if case .failed = buttonState {
                return
            }
            publish(.hidden)
        case .launchProbe:
            publish(.hidden)
        case .manualProbe:
            discardPendingInstalledReleaseNotes(clearCommittedNotes: false)
            publish(.hidden)
            let handler = manualStatusHandler
            manualStatusHandler = nil
            handler?(.failed(error.localizedDescription))
        case .manualInstall:
            discardPendingInstalledReleaseNotes()
            publish(.failed(error.localizedDescription))
        }
    }

    private func startUpdaterIfNeeded(showErrors: Bool) -> Bool {
        lastUpdaterStartError = nil
        if hasStartedUpdater {
            return true
        }
        do {
            try updater.start()
        } catch {
            lastUpdaterStartError = error
            if showErrors {
                publish(.failed(error.localizedDescription))
            } else {
                publish(.hidden)
            }
            return false
        }
        hasStartedUpdater = true
        updater.automaticallyChecksForUpdates = true
        updater.updateCheckInterval = SparkleUpdateConfiguration.scheduledCheckInterval
        updater.automaticallyDownloadsUpdates = false
        updater.sendsSystemProfile = false
        return true
    }

    private func canBeginUpdateCheck(showErrors: Bool) -> Bool {
        guard activeUpdateCheck == .none else {
            return false
        }
        guard startUpdaterIfNeeded(showErrors: showErrors) else {
            return false
        }
        // Sparkle owns the active session. A second request must not replace the
        // current check or turn its progress into a generic "unavailable" error.
        guard updater.sessionInProgress == false,
              updater.canCheckForUpdates
        else {
            return false
        }
        return true
    }

    public func feedURLString(for updater: SPUUpdater) -> String? {
        configurationStore.load().effectiveAppcastURL?.absoluteString
    }

    public func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        let configuration = configurationStore.load()
        return configuration.effectiveUpdateChannel == .beta ? ["beta"] : []
    }

    public func updater(
        _ updater: SPUUpdater,
        mayPerform updateCheck: SPUUpdateCheck
    ) throws {
        guard updateCheck == .updates ||
                updateCheck == .updatesInBackground ||
                updateCheck == .updateInformation else {
            throw NSError(
                domain: "Stacio.SparkleUpdateController",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Stacio 仅允许用户确认后的更新，以及无下载的后台版本探测。"]
            )
        }
    }

    public func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        false
    }

    public func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        processDiscoveredUpdate(
            promptInfo(from: item),
            isInformationOnly: item.isInformationOnlyUpdate
        )
    }

    func processDiscoveredUpdateForTesting(
        _ promptInfo: SparkleUpdatePromptInfo,
        isInformationOnly: Bool = false
    ) {
        processDiscoveredUpdate(promptInfo, isInformationOnly: isInformationOnly)
    }

    private func processDiscoveredUpdate(
        _ promptInfo: SparkleUpdatePromptInfo,
        isInformationOnly: Bool = false
    ) {
        let check = activeUpdateCheck
        if isInformationOnly {
            activeUpdateCheck = .none
            discardPendingInstalledReleaseNotes(clearCommittedNotes: false)
            switch check {
            case .launchProbe:
                pendingInformationOnlyPromptDismissal = true
                publish(.hidden)
            case .manualProbe:
                pendingInformationOnlyPromptDismissal = true
                let handler = manualStatusHandler
                manualStatusHandler = nil
                handler?(.failed(SparkleUpdateMessage.informationOnly))
                publish(.hidden)
            case .manualInstall, .none:
                _ = handleInformationOnlyUpdate()
            }
            return
        }
        if check == .manualProbe {
            activeUpdateCheck = .none
            publish(.hidden)
            let handler = manualStatusHandler
            manualStatusHandler = nil
            if promptInfo.isNewerThanCurrentVersion(currentVersion, build: currentBuild) {
                latestUpdateInfo = promptInfo
                handler?(.available(promptInfo))
            } else {
                handler?(.upToDate)
            }
            return
        }
        guard promptInfo.isNewerThanCurrentVersion(currentVersion, build: currentBuild) else {
            activeUpdateCheck = .none
            publish(.hidden)
            return
        }
        latestUpdateInfo = promptInfo
        if case .manualInstall(.some) = check {
            return
        }
        if case let .waitingForCheck(requested) = buttonState, requested.matchesRelease(promptInfo) {
            return
        }
        activeUpdateCheck = .none
        let isSuppressed = suppressionStore.shouldSuppress(
            promptInfo,
            origin: .launch,
            now: nowProvider()
        )
        guard isSuppressed == false else {
            publish(.hidden)
            return
        }
        publish(.available(promptInfo))
        onAvailableUpdate?(promptInfo)
    }

    public func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        handleNoUpdateAvailable(error: error)
    }

    public func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        activeUpdateCheck = .none
        pendingInformationOnlyPromptDismissal = false
        pendingTerminationRetry = nil
        discardPendingInstalledReleaseNotes()
        publish(.failed(error.localizedDescription))
    }

    public func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        commitPendingInstalledReleaseNotes(from: item)
        publish(.installing)
    }

    public func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: Error?
    ) {
        handleDidFinishUpdateCycle(updateCheck: updateCheck, error: error)
    }

    func finishUpdateCycleForTesting(updateCheck: SPUUpdateCheck, error: Error?) {
        handleDidFinishUpdateCycle(updateCheck: updateCheck, error: error)
    }

    private func handleDidFinishUpdateCycle(updateCheck: SPUUpdateCheck, error: Error?) {
        if case let .resumed(restore) = pendingInstallationCancellation { restore() }
        pendingInstallationCancellation = nil
        if case let .waitingForCheck(requested) = buttonState {
            discardPendingInstalledReleaseNotes(clearCommittedNotes: false)
            if let error {
                publishNoUpdateOutcome(noUpdateOutcome(from: error))
            } else {
                beginInstallCheck(requested: requested)
            }
            return
        }
        guard let error else {
            if updateCheck == .updateInformation || updateCheck == .updates {
                activeUpdateCheck = .none
                pendingInformationOnlyPromptDismissal = false
                pendingTerminationRetry = nil
                discardPendingInstalledReleaseNotes(clearCommittedNotes: false)
                if case .installationPaused = buttonState { publish(.hidden) }
            }
            return
        }
        guard updateCheck == .updates else {
            handleUpdaterError(error)
            return
        }
        let nsError = error as NSError
        if nsError.domain == SUSparkleErrorDomain {
            if nsError.code == Self.sparkleNoUpdateErrorCode {
                handleNoUpdateAvailable(error: error)
                return
            }
            if nsError.code == Self.sparkleInstallationCanceledErrorCode {
                activeUpdateCheck = .none
                pendingInformationOnlyPromptDismissal = false
                pendingTerminationRetry = nil
                discardPendingInstalledReleaseNotes(clearCommittedNotes: false)
                publish(.hidden)
                return
            }
        }
        handleUpdaterError(error)
    }

    private static let sparkleNoUpdateErrorCode = 1001
    private static let sparkleInstallationCanceledErrorCode = 4007
    private static let remindLaterInterval: TimeInterval = 24 * 60 * 60

    private var currentVersion: String {
        if let bundleVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           bundleVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            return bundleVersion
        }
        return StacioAppMetadata.displayVersion
            .replacingOccurrences(of: "Stacio-", with: "")
    }

    private var currentBuild: String {
        if let bundleBuild = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           bundleBuild.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            return bundleBuild
        }
        return "0"
    }

    private enum ActiveUpdateCheck: Equatable {
        case none
        case launchProbe
        case manualProbe
        // Consume the requested release once when Sparkle asks for a download choice.
        case manualInstall(requested: SparkleUpdatePromptInfo?)
    }

    private enum InstallationCancellation {
        case prepared
        case resumed(restoreSkipPreference: () -> Void)
    }

    private enum NoUpdateOutcome {
        case upToDate
        case failed(String)
    }
}

@MainActor
public struct AppKitRunningTunnelTerminationConfirmation: RunningTunnelTerminationConfirming {
    public init() {}

    public func confirmTerminationWithRunningTunnels(count: Int, parentWindow: NSWindow?) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.Tunnels.quitWithRunningTitle
        alert.informativeText = L10n.Tunnels.quitWithRunningMessage(count: count)
        alert.addButton(withTitle: L10n.Tunnels.quitWithRunningConfirm)
        alert.addButton(withTitle: L10n.Common.cancel)
        return alert.runModal() == .alertFirstButtonReturn
    }
}

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let workbenchWindowControllerFactory: () -> WorkbenchWindowShowing
    private let feedbackWindowControllerFactory: () -> FeedbackWindowController
    private let runningTunnelTerminationConfirmation: RunningTunnelTerminationConfirming
    private let sparkleUpdateChecker: SparkleUpdateChecking
    private let installedUpdateReleaseNotesStore: InstalledUpdateReleaseNotesStore
    private let installedUpdateReleaseNotesPresenter: InstalledUpdateReleaseNotesPresenting
    private let licenseRevalidator: LicenseRevalidating?
    private let licenseNetworkMonitor: LicenseNetworkMonitoring?
    private let appLog: StacioLogWriting?
    private let diagnosticLogRecorder: FeedbackDiagnosticLogRecording
    private let licenseAccess: any LicenseFeatureAccessProviding
    private let licenseStateProvider: () -> LicenseState
    private let productOpsPresenceSender: (ProductOpsConfiguration, ProductOpsPresencePayload) async throws -> Void
    private let shouldShowFreePlanNotice: Bool
    private let hasValidLicense: @MainActor () -> Bool
    private let freePlanNoticeWindowControllerFactory: @MainActor () -> FreePlanNoticeWindowController
    private let loadPersistedLicenseForFreePlanNotice: Bool
    private var workbenchWindowController: WorkbenchWindowShowing?
    private var settingsWindowController: AppSettingsWindowController?
    private var credentialManagerWindowController: CredentialManagerWindowController?
    private var feedbackWindowController: FeedbackWindowController?
    private var updatePromptWindowController: UpdatePromptWindowController?
    private var licenseWindowController: LicenseWindowController?
    private var freePlanNoticeWindowController: FreePlanNoticeWindowController?
    private var agentBridgeServer: AgentBridgeServer?
    private var licenseRevalidationTask: Task<Void, Never>?
    private var licenseRevalidationTimer: Timer?
    private var licenseNetworkMonitoringStarted = false
    private var licenseAuthorizationObserver: NSObjectProtocol?
    private var shortcutStoreObserver: NSObjectProtocol?
    private var lastPresenceReportKey: String?
    private var presenceReportInFlightKey: String?
    private var presenceReportGeneration: UInt64 = 0
    private var presenceReportInFlightGeneration: UInt64?
    private var presenceReportTask: Task<Void, Never>?
    private var presenceRetryTask: Task<Void, Never>?
    private var presenceRetryReportKey: String?
    private var presenceRetryAttempt = 0
    private var freePlanNoticeEligibilityTask: Task<Void, Never>?
    private var didEvaluateFreePlanNotice = false
    private let terminationReply: @MainActor (NSApplication, Bool) -> Void
    private var pendingTerminationReplyID: UUID?
    private var didReplyToPendingTermination = false

    public override init() {
        let updateController = SparkleUpdateController.shared
        let licenseStore = LicenseKeychainStore()
        let licenseService = LicenseService(store: licenseStore)
        let licenseSnapshot = LicenseAuthorizationSnapshot.shared
        let featureAccess = LocalLicenseFeatureAccessProvider()
        let productOpsConfiguration = ProductOpsConfigurationStore().load()
        workbenchWindowControllerFactory = {
            WorkbenchWindowController(
                workspaceViewController: WorkspaceViewController(),
                licenseAccess: featureAccess,
                sparkleUpdateController: updateController
            )
        }
        feedbackWindowControllerFactory = {
            let configuration = ProductOpsConfigurationStore().load()
            return FeedbackWindowController(
                configuration: configuration,
                contextProvider: {
                    FeedbackDiagnosticContext.current(
                        configuration: configuration,
                        licenseStatusProvider: {
                            licenseSnapshot.currentState()?.status ?? .inactive
                        }
                    )
                }
            )
        }
        runningTunnelTerminationConfirmation = AppKitRunningTunnelTerminationConfirmation()
        sparkleUpdateChecker = updateController
        installedUpdateReleaseNotesStore = InstalledUpdateReleaseNotesStore()
        installedUpdateReleaseNotesPresenter = AppKitInstalledUpdateReleaseNotesPresenter()
        licenseRevalidator = LicenseRevalidationCoordinator(
            store: licenseStore,
            service: licenseService,
            onlineValidator: LicenseOnlineValidationService(configuration: productOpsConfiguration),
            offlineStatusRefresher: OfflineLicenseStatusService(configuration: productOpsConfiguration),
            contextProvider: {
                LicenseRevalidationContext(
                    appVersion: StacioAppMetadata.displayVersion,
                    buildNumber: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev",
                    anonymousDeviceID: AnonymousDeviceIdentifierStore.shared.deviceID()
                )
            }
        )
        licenseNetworkMonitor = NWPathLicenseNetworkMonitor()
        appLog = StacioLogStore.shared
        diagnosticLogRecorder = FeedbackDiagnosticLogStore.shared
        licenseAccess = featureAccess
        licenseStateProvider = { licenseSnapshot.currentState() ?? LicenseState() }
        productOpsPresenceSender = { configuration, payload in
            try await ProductOpsPresenceService(configuration: configuration).send(payload)
        }
        shouldShowFreePlanNotice = true
        hasValidLicense = { true }
        freePlanNoticeWindowControllerFactory = { FreePlanNoticeWindowController() }
        loadPersistedLicenseForFreePlanNotice = true
        terminationReply = { app, shouldTerminate in
            app.reply(toApplicationShouldTerminate: shouldTerminate)
        }
        super.init()
        observeLicenseAuthorizationSnapshot()
    }

    convenience init(factory: @escaping () -> WorkbenchWindowShowing) {
        self.init(
            factory: factory,
            runningTunnelTerminationConfirmation: AppKitRunningTunnelTerminationConfirmation(),
            appLog: nil
        )
    }

    convenience init(
        factory: @escaping () -> WorkbenchWindowShowing,
        appLog: StacioLogWriting?,
        diagnosticLogRecorder: FeedbackDiagnosticLogRecording = FeedbackDiagnosticLogStore.shared
    ) {
        self.init(
            factory: factory,
            runningTunnelTerminationConfirmation: AppKitRunningTunnelTerminationConfirmation(),
            appLog: appLog,
            diagnosticLogRecorder: diagnosticLogRecorder
        )
    }

    init(
        factory: @escaping () -> WorkbenchWindowShowing,
        runningTunnelTerminationConfirmation: RunningTunnelTerminationConfirming,
        sparkleUpdateChecker: SparkleUpdateChecking,
        installedUpdateReleaseNotesStore: InstalledUpdateReleaseNotesStore = InstalledUpdateReleaseNotesStore(),
        installedUpdateReleaseNotesPresenter: InstalledUpdateReleaseNotesPresenting? = nil,
        licenseRevalidator: LicenseRevalidating? = nil,
        licenseNetworkMonitor: LicenseNetworkMonitoring? = nil,
        licenseStateProvider: @escaping () -> LicenseState = { LicenseState() },
        productOpsPresenceSender: @escaping (ProductOpsConfiguration, ProductOpsPresencePayload) async throws -> Void = { configuration, payload in
            try await ProductOpsPresenceService(configuration: configuration).send(payload)
        },
        feedbackWindowControllerFactory: (() -> FeedbackWindowController)? = nil,
        appLog: StacioLogWriting? = nil,
        diagnosticLogRecorder: FeedbackDiagnosticLogRecording = FeedbackDiagnosticLogStore.shared,
        shouldShowFreePlanNotice: Bool = false,
        hasValidLicense: @escaping @MainActor () -> Bool = { true },
        freePlanNoticeWindowControllerFactory: @escaping @MainActor () -> FreePlanNoticeWindowController = {
            FreePlanNoticeWindowController()
        },
        loadPersistedLicenseForFreePlanNotice: Bool = false
        ,terminationReply: @escaping @MainActor (NSApplication, Bool) -> Void = { app, shouldTerminate in
            app.reply(toApplicationShouldTerminate: shouldTerminate)
        }
    ) {
        workbenchWindowControllerFactory = factory
        self.feedbackWindowControllerFactory = feedbackWindowControllerFactory ?? {
            let configuration = ProductOpsConfigurationStore().load()
            return FeedbackWindowController(
                configuration: configuration,
                contextProvider: {
                    FeedbackDiagnosticContext.current(
                        configuration: configuration,
                        licenseStatusProvider: { licenseStateProvider().status }
                    )
                }
            )
        }
        self.runningTunnelTerminationConfirmation = runningTunnelTerminationConfirmation
        self.sparkleUpdateChecker = sparkleUpdateChecker
        self.installedUpdateReleaseNotesStore = installedUpdateReleaseNotesStore
        self.installedUpdateReleaseNotesPresenter = installedUpdateReleaseNotesPresenter
            ?? AppKitInstalledUpdateReleaseNotesPresenter()
        self.licenseRevalidator = licenseRevalidator
        self.licenseNetworkMonitor = licenseNetworkMonitor
        self.licenseStateProvider = licenseStateProvider
        self.productOpsPresenceSender = productOpsPresenceSender
        self.appLog = appLog
        self.diagnosticLogRecorder = diagnosticLogRecorder
        self.shouldShowFreePlanNotice = shouldShowFreePlanNotice
        self.hasValidLicense = hasValidLicense
        self.freePlanNoticeWindowControllerFactory = freePlanNoticeWindowControllerFactory
        self.loadPersistedLicenseForFreePlanNotice = loadPersistedLicenseForFreePlanNotice
        self.terminationReply = terminationReply
        licenseAccess = LocalLicenseFeatureAccessProvider(
            stateProvider: { licenseStateProvider() }
        )
        super.init()
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(showDirectoryMountsFromMenu(_:)) {
            let available = (workbenchWindowController as? WorkbenchWindowController)?.canShowDirectoryMounts == true
            menuItem.toolTip = available ? nil : "需要当前连接的直连 SSH 会话"
            return available
        }
        let capability: WorkspaceCapability?
        switch menuItem.action {
        case #selector(showFilesFromMenu(_:)): capability = .files
        case #selector(showBrowserFromMenu(_:)): capability = .browser
        case #selector(showTunnelsFromMenu(_:)): capability = .tunnels
        case #selector(toggleDeviceDashboardFromMenu(_:)): capability = .deviceDashboard
        case #selector(showDiagnosticsFromMenu(_:)): capability = .diagnostics
        case #selector(showAIAssistantFromMenu(_:)): capability = .ai
        default: capability = nil
        }
        if let capability,
           workbenchWindowController?.allowsWorkspaceCapability(capability) == false
        {
            menuItem.toolTip = L10n.Workbench.sshSessionRequiredTooltip
            return false
        }
        if capability != nil {
            menuItem.toolTip = nil
        }

        let feature: StacioLicensedFeature?
        switch menuItem.action {
        case #selector(performMultiExecFromMenu(_:)): feature = .multiExec
        case #selector(showTunnelsFromMenu(_:)): feature = .sshTunnel
        case #selector(toggleDeviceDashboardFromMenu(_:)): feature = .advancedMetrics
        case #selector(showAIAssistantFromMenu(_:)): feature = .aiAgent
        default: feature = nil
        }
        guard let feature else { return true }
        let enabled = licenseAccess.isEnabled(feature)
        menuItem.toolTip = enabled ? nil : L10n.Import.licenseUnavailableTooltip
        return enabled
    }

    convenience init(
        factory: @escaping () -> WorkbenchWindowShowing,
        runningTunnelTerminationConfirmation: RunningTunnelTerminationConfirming,
        appLog: StacioLogWriting? = nil,
        diagnosticLogRecorder: FeedbackDiagnosticLogRecording = FeedbackDiagnosticLogStore.shared,
        shouldShowFreePlanNotice: Bool = false,
        hasValidLicense: @escaping @MainActor () -> Bool = { true },
        freePlanNoticeWindowControllerFactory: @escaping @MainActor () -> FreePlanNoticeWindowController = {
            FreePlanNoticeWindowController()
        }
    ) {
        self.init(
            factory: factory,
            runningTunnelTerminationConfirmation: runningTunnelTerminationConfirmation,
            sparkleUpdateChecker: SparkleUpdateController(),
            appLog: appLog,
            diagnosticLogRecorder: diagnosticLogRecorder,
            shouldShowFreePlanNotice: shouldShowFreePlanNotice,
            hasValidLicense: hasValidLicense,
            freePlanNoticeWindowControllerFactory: freePlanNoticeWindowControllerFactory
        )
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        migrateLegacyApplicationSupportIfNeeded()
        logApplicationStarted()
        diagnosticLogRecorder.record(
            level: .info,
            subsystem: .application,
            eventCode: .applicationStarted,
            stage: .startup,
            result: .succeeded,
            errorCategory: nil,
            resourceIdentities: []
        )
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
        rebuildMainMenu()
        shortcutStoreObserver = NotificationCenter.default.addObserver(
            forName: StacioShortcutStore.didChangeNotification,
            object: StacioShortcutStore.shared,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.rebuildMainMenu()
            }
        }
        // Stacio has no searchable Help Book. Leaving the system Help menu unset
        // avoids its oversized, non-functional search field while retaining support actions.
        NSApplication.shared.helpMenu = nil
        bindAutomaticUpdatePresentationIfSupported()
        let controller = workbenchWindowControllerFactory()
        controller.showWindow(self)
        workbenchWindowController = controller
        // 注册 oh-my-zsh 资源附带的 Nerd Font（若已下载或内置），供终端与主题预览使用。
        OhMyZshResourceManager.shared.registerNerdFontIfNeeded()
        // 后台预热 oh-my-zsh 扫描缓存：打开设置时命中缓存，避免主线程首次扫描。
        OhMyZshCatalog.warmCacheIfNeeded()
        startAgentBridgeServerIfNeeded()
        NSApplication.shared.activate(ignoringOtherApps: true)
        showFreePlanNoticeIfNeeded()
        scheduleWorkbenchVisibilityRepair()
        presentInstalledUpdateReleaseNotesIfNeeded()
        startLicenseRevalidation()
        sendProductOpsPresence()
    }

    private func rebuildMainMenu() {
        NSApplication.shared.mainMenu = StacioMenuBuilder(
            target: self,
            licenseAccess: licenseAccess,
            shortcutStore: .shared
        ).makeMainMenu()
    }

    private func bindAutomaticUpdatePresentationIfSupported() {
        (sparkleUpdateChecker as? SparkleAvailableUpdateNotifying)?.onAvailableUpdate = { [weak self] update in
            self?.showAutomaticallyDiscoveredUpdate(update)
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        SSHDirectoryMountRunner.shared.shutdown()
        StyledTerminalRecording.finishAllAndWait()
        TransferHistoryWriter.shared.ordered(database: nil) {}
        TransferCompletionNotificationPresenter.dismissAllForApplicationTermination()
        licenseNetworkMonitor?.cancel()
        licenseNetworkMonitoringStarted = false
        licenseRevalidationTask?.cancel()
        licenseRevalidationTask = nil
        licenseRevalidationTimer?.invalidate()
        licenseRevalidationTimer = nil
        presenceReportTask?.cancel()
        presenceReportTask = nil
        presenceReportInFlightKey = nil
        presenceReportInFlightGeneration = nil
        presenceRetryTask?.cancel()
        presenceRetryTask = nil
        freePlanNoticeEligibilityTask?.cancel()
        freePlanNoticeEligibilityTask = nil
        if let licenseAuthorizationObserver {
            NotificationCenter.default.removeObserver(licenseAuthorizationObserver)
            self.licenseAuthorizationObserver = nil
        }
    }

    private func observeLicenseAuthorizationSnapshot() {
        licenseAuthorizationObserver = NotificationCenter.default.addObserver(
            forName: .stacioLicenseAuthorizationDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard notification.object is LicenseAuthorizationSnapshot else { return }
            MainActor.assumeIsolated {
                self?.startLicenseRevalidation()
                self?.sendProductOpsPresence()
            }
        }
    }

    private func startLicenseRevalidation() {
        guard licenseRevalidator != nil else { return }
        scheduleLicenseRenewalTimer()
        guard licenseStateProvider().expiresAt != nil else { return }
        startLicenseNetworkMonitoringIfNeeded()
        scheduleLicenseRevalidation(afterNetworkRestore: false)
    }

    private func sendProductOpsPresence() {
        let configuration = ProductOpsConfigurationStore().load()
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? StacioAppMetadata.displayVersion
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
        let anonymousDeviceID = AnonymousDeviceIdentifierStore.shared.deviceID()
        let licenseState = licenseStateProvider()
        let licenseIDFromSignedToken: (String) -> String? = { token in
            try? Ed25519SignedLicenseTokenVerifier(
                publicKeyBase64: configuration.licensePublicKeyBase64,
                expectedProductID: configuration.productID
            ).verifiedClaims(from: token).licenseID
        }
        guard ProductOpsPresenceIdentityResolver.isEligible(
            state: licenseState,
            licenseIDFromSignedToken: licenseIDFromSignedToken
        ) else {
            cancelProductOpsPresenceReport()
            lastPresenceReportKey = nil
            presenceRetryTask?.cancel()
            presenceRetryTask = nil
            presenceRetryReportKey = nil
            presenceRetryAttempt = 0
            return
        }
        let identity = ProductOpsPresenceIdentityResolver.resolve(
            state: licenseState,
            anonymousDeviceID: anonymousDeviceID,
            licenseIDFromSignedToken: licenseIDFromSignedToken
        )
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "unknown"
        #endif
        let payload = ProductOpsPresencePayload(
            licenseID: identity.licenseID,
            anonymousDeviceID: identity.deviceID,
            appVersion: appVersion,
            buildNumber: build,
            architecture: architecture,
            updateChannel: configuration.effectiveUpdateChannel
        )
        let reportKey = [
            identity.licenseID ?? "",
            identity.deviceID,
            appVersion,
            build,
            architecture,
            configuration.effectiveUpdateChannel.rawValue
        ].joined(separator: "\u{0}")
        if presenceRetryReportKey != reportKey {
            presenceRetryReportKey = reportKey
            presenceRetryAttempt = 0
        }
        guard reportKey != lastPresenceReportKey,
              reportKey != presenceReportInFlightKey
        else {
            return
        }
        presenceReportTask?.cancel()
        presenceRetryTask?.cancel()
        presenceRetryTask = nil
        presenceReportGeneration &+= 1
        let generation = presenceReportGeneration
        presenceReportInFlightKey = reportKey
        presenceReportInFlightGeneration = generation
        presenceReportTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            do {
                try await self.productOpsPresenceSender(configuration, payload)
                guard Task.isCancelled == false else { return }
                self.completeProductOpsPresenceReport(reportKey: reportKey, generation: generation)
            } catch is CancellationError {
                self.clearProductOpsPresenceReport(reportKey: reportKey, generation: generation)
            } catch {
                self.failProductOpsPresenceReport(reportKey: reportKey, generation: generation, error: error)
            }
        }
    }

    private func completeProductOpsPresenceReport(reportKey: String, generation: UInt64) {
        guard presenceReportInFlightKey == reportKey,
              presenceReportInFlightGeneration == generation
        else { return }
        lastPresenceReportKey = reportKey
        presenceRetryReportKey = nil
        presenceRetryAttempt = 0
        clearProductOpsPresenceReport(reportKey: reportKey, generation: generation)
    }

    private func failProductOpsPresenceReport(reportKey: String, generation: UInt64, error: Error) {
        guard presenceReportInFlightKey == reportKey,
              presenceReportInFlightGeneration == generation
        else { return }
        clearProductOpsPresenceReport(reportKey: reportKey, generation: generation)
        let classifiedError = ProductOpsError.classify(error)
        guard let delay = ProductOpsPresenceRetryPolicy.delay(
            for: classifiedError,
            attempt: presenceRetryAttempt
        ) else {
            presenceRetryReportKey = nil
            presenceRetryAttempt = 0
            return
        }
        presenceRetryAttempt += 1
        scheduleProductOpsPresenceRetry(after: delay)
    }

    private func clearProductOpsPresenceReport(reportKey: String, generation: UInt64) {
        guard presenceReportInFlightKey == reportKey,
              presenceReportInFlightGeneration == generation
        else { return }
        presenceReportInFlightKey = nil
        presenceReportInFlightGeneration = nil
        presenceReportTask = nil
    }

    private func cancelProductOpsPresenceReport() {
        presenceReportTask?.cancel()
        presenceReportTask = nil
        presenceReportInFlightKey = nil
        presenceReportInFlightGeneration = nil
    }

    private func scheduleProductOpsPresenceRetry(after delay: TimeInterval) {
        presenceRetryTask?.cancel()
        presenceRetryTask = Task { @MainActor [weak self] in
            do {
                let nanoseconds = UInt64((max(0, delay) * 1_000_000_000).rounded(.up))
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard Task.isCancelled == false else { return }
            self?.presenceRetryTask = nil
            self?.sendProductOpsPresence()
        }
    }

    private func startLicenseNetworkMonitoringIfNeeded() {
        guard licenseNetworkMonitoringStarted == false else { return }
        licenseNetworkMonitoringStarted = true
        let onNetworkRestored = { [weak self] in
            _ = Task { @MainActor in
                self?.cancelProductOpsPresenceReport()
                self?.presenceRetryTask?.cancel()
                self?.presenceRetryTask = nil
                self?.presenceRetryReportKey = nil
                self?.presenceRetryAttempt = 0
                self?.lastPresenceReportKey = nil
                self?.sendProductOpsPresence()
                self?.scheduleLicenseRevalidation(afterNetworkRestore: true)
            }
        }
        let onNetworkUnavailable = { [weak self] in
            _ = Task { @MainActor in
                self?.cancelProductOpsPresenceReport()
                self?.presenceRetryTask?.cancel()
                self?.presenceRetryTask = nil
                self?.presenceRetryReportKey = nil
                self?.presenceRetryAttempt = 0
            }
        }
        if let statusMonitor = licenseNetworkMonitor as? LicenseNetworkStatusMonitoring {
            statusMonitor.start(
                onNetworkRestored: onNetworkRestored,
                onNetworkUnavailable: onNetworkUnavailable
            )
        } else {
            licenseNetworkMonitor?.start(onNetworkRestored: onNetworkRestored)
        }
    }

    private func scheduleLicenseRevalidation(afterNetworkRestore: Bool) {
        guard let milestone = pendingLicenseSyncMilestone() else { return }
        licenseRevalidationTask?.cancel()
        licenseRevalidationTask = Task { @MainActor [weak self] in
            guard let self, let licenseRevalidator else { return }
            do {
                if afterNetworkRestore {
                    let outcome = try await licenseRevalidator.revalidateAfterNetworkRestore()
                    self.recordLicenseSyncMilestoneIfRefreshed(milestone, outcome: outcome)
                } else {
                    let outcome = try await licenseRevalidator.revalidateOnLaunch()
                    self.recordLicenseSyncMilestoneIfRefreshed(milestone, outcome: outcome)
                }
            } catch is CancellationError {
                return
            } catch {
                // LicenseService preserves the last verified state for explicit offline failures.
            }
        }
    }

    private func scheduleLicenseRenewalTimer() {
        guard licenseRevalidationTimer == nil else { return }
        licenseRevalidationTimer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) {
            [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.licenseStateProvider().expiresAt != nil else { return }
                self.startLicenseNetworkMonitoringIfNeeded()
                self.scheduleLicenseRevalidation(afterNetworkRestore: false)
            }
        }
    }

    private func pendingLicenseSyncMilestone(now: Date = Date()) -> String? {
        let state = licenseStateProvider()
        guard let expiresAt = state.expiresAt else { return nil }
        let remainingDays = Int(ceil(expiresAt.timeIntervalSince(now) / 86_400))
        let threshold: Int
        if remainingDays <= 0 {
            threshold = 0
        } else if remainingDays <= 1 {
            threshold = 1
        } else if remainingDays <= 3 {
            threshold = 3
        } else if remainingDays <= 15 {
            threshold = 15
        } else if remainingDays <= 30 {
            threshold = 30
        } else {
            return nil
        }
        let milestone = "\(Int(expiresAt.timeIntervalSince1970)):\(threshold)"
        let key = "Stacio.License.lastSilentSyncMilestone"
        return UserDefaults.standard.string(forKey: key) == milestone ? nil : milestone
    }

    private func recordLicenseSyncMilestoneIfRefreshed(
        _ milestone: String,
        outcome: LicenseRevalidationOutcome
    ) {
        guard case .refreshed = outcome else { return }
        UserDefaults.standard.set(milestone, forKey: "Stacio.License.lastSilentSyncMilestone")
    }

    private func scheduleLicenseNetworkUnavailable() {
        licenseRevalidationTask?.cancel()
        licenseRevalidationTask = Task { @MainActor [weak self] in
            guard let self,
                  let handler = licenseRevalidator as? LicenseNetworkUnavailableHandling
            else { return }
            do {
                _ = try await handler.markNetworkUnavailable()
            } catch is CancellationError {
                return
            } catch {
                // LicenseService keeps terminal states and stores explicit network-unavailable state when possible.
            }
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        ensureWorkbenchWindowVisible(sender: self, hasVisibleWindows: flag)
        return true
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if pendingTerminationReplyID != nil {
            return .terminateLater
        }
        let updateTerminationProtection = sparkleUpdateChecker as? SparkleUpdateTerminationProtecting
        if updateTerminationProtection?.prepareForApplicationTermination() == false {
            return .terminateCancel
        }
        let runningTunnelCount = (workbenchWindowController as? RunningTunnelReporting)?.runningTunnelCount ?? 0
        if runningTunnelCount > 0 {
            let parentWindow = (workbenchWindowController as? NSWindowController)?.window
            guard runningTunnelTerminationConfirmation.confirmTerminationWithRunningTunnels(
                count: runningTunnelCount,
                parentWindow: parentWindow
            ) else {
                updateTerminationProtection?.applicationTerminationWasCancelled()
                return .terminateCancel
            }
        }

        let requestID = UUID()
        pendingTerminationReplyID = requestID
        didReplyToPendingTermination = false
        var disposition: RemoteTextEditorCloseDisposition = .ready
        let finish: (Bool) -> Void = { [weak self, weak sender] shouldTerminate in
            guard let self,
                  self.pendingTerminationReplyID == requestID,
                  self.didReplyToPendingTermination == false
            else { return }
            self.didReplyToPendingTermination = true
            if shouldTerminate {
                self.agentBridgeServer?.stop()
                self.agentBridgeServer = nil
            } else {
                updateTerminationProtection?.applicationTerminationWasCancelled()
            }
            self.terminationReply(sender ?? NSApplication.shared, shouldTerminate)
            self.pendingTerminationReplyID = nil
            self.didReplyToPendingTermination = false
        }
        disposition = workbenchWindowController?.prepareForApplicationTermination(completion: finish) ?? .ready
        switch disposition {
        case .ready:
            if pendingTerminationReplyID == requestID {
                finish(true)
            }
            return .terminateNow
        case .cancelled:
            if pendingTerminationReplyID == requestID {
                finish(false)
            }
            return .terminateCancel
        case .pending:
            return .terminateLater
        }
    }

    @objc
    public func showAboutPanel(_ sender: Any?) {
        showAboutPanel(sender, presenter: StacioAboutWindowPresenter.shared)
    }

    public func showAboutPanel(_ sender: Any?, presenter: AboutPanelPresenting) {
        presenter.showAboutPanel(content: StacioAboutContent.current())
    }

    @objc
    public func showSettingsWindow(_ sender: Any?) {
        if settingsWindowController == nil {
            settingsWindowController = AppSettingsWindowController()
        }
        settingsWindowController?.showWindow(sender)
        settingsWindowController?.window?.makeKeyAndOrderFront(sender)
    }

    func showAIModelSettings() {
        showSettingsWindow(nil)
        settingsWindowController?.showAIModels()
    }

    func showAIExecutionPermissions() {
        showSettingsWindow(nil)
        settingsWindowController?.showAIExecutionPermissions()
    }

    @objc
    public func showCredentialManagerWindow(_ sender: Any?) {
        if credentialManagerWindowController == nil {
            credentialManagerWindowController = CredentialManagerWindowController.makeDefault()
        }
        guard let credentialManagerWindowController else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "凭证中心不可用"
            alert.informativeText = "无法打开 Stacio 本地凭证数据库。"
            alert.addButton(withTitle: "好")
            if let parentWindow = (workbenchWindowController as? NSWindowController)?.window ?? NSApp.keyWindow {
                alert.beginSheetModal(for: parentWindow) { _ in }
            } else {
                _ = alert.runModal()
            }
            return
        }
        credentialManagerWindowController.showWindow(sender)
        credentialManagerWindowController.window?.makeKeyAndOrderFront(sender)
    }

    @objc
    public func openDocumentation(_ sender: Any?) {
        guard let url = URL(string: StacioAppMetadata.documentationURL) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc
    public func showFeedbackWindow(_ sender: Any?) {
        if feedbackWindowController == nil
            || (feedbackWindowController?.window?.isVisible != true
                && feedbackWindowController?.shouldReuseAfterClose == false) {
            feedbackWindowController = feedbackWindowControllerFactory()
        }
        feedbackWindowController?.showWindow(sender)
        feedbackWindowController?.window?.makeKeyAndOrderFront(sender)
    }

    @objc
    public func showUpdateCheckWindow(_ sender: Any?) {
        if updatePromptWindowController == nil {
            updatePromptWindowController = UpdatePromptWindowController(
                sparkleChecker: sparkleUpdateChecker,
                actionHandler: sparkleUpdateChecker as? SparkleUpdateActionHandling
            )
        }
        updatePromptWindowController?.showWindow(sender)
        updatePromptWindowController?.window?.makeKeyAndOrderFront(sender)
        updatePromptWindowController?.beginManualCheck(sender)
    }

    private func showAutomaticallyDiscoveredUpdate(_ update: SparkleUpdatePromptInfo) {
        // The sidebar receives automatic updates through onButtonStateChanged.
        // Only an explicit menu action opens the manual update window.
    }

    public func presentInstalledUpdateReleaseNotesIfNeeded(bundle: Bundle = .main) {
        let shortVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        presentInstalledUpdateReleaseNotesIfNeeded(currentVersion: shortVersion, build: build)
    }

    public func presentInstalledUpdateReleaseNotesIfNeeded(currentVersion: String?, build: String?) {
        guard let payload = installedUpdateReleaseNotesStore.pendingNotesMatching(
            version: currentVersion,
            build: build
        ) else {
            return
        }
        installedUpdateReleaseNotesPresenter.showInstalledUpdateReleaseNotes(
            version: payload.version,
            releaseNotes: payload.releaseNotes
        )
        installedUpdateReleaseNotesStore.markPresented()
    }

    func showFreePlanNoticeIfNeededForTesting() {
        showFreePlanNoticeIfNeeded()
    }

    private func showFreePlanNoticeIfNeeded() {
        guard shouldShowFreePlanNotice,
              didEvaluateFreePlanNotice == false,
              freePlanNoticeEligibilityTask == nil
        else {
            return
        }

        if loadPersistedLicenseForFreePlanNotice {
            freePlanNoticeEligibilityTask = Task { [weak self] in
                let result = await Task.detached(priority: .utility) {
                    do {
                        return (state: try LicenseKeychainStore().load(), didLoad: true)
                    } catch {
                        return (state: Optional<LicenseState>.none, didLoad: false)
                    }
                }.value
                guard let self, Task.isCancelled == false else { return }
                freePlanNoticeEligibilityTask = nil
                didEvaluateFreePlanNotice = true
                // A transient vault read failure must never be presented as lost authorization.
                guard result.didLoad,
                      Self.hasProfessionalAuthorization(result.state) == false
                else {
                    return
                }
                presentFreePlanNotice()
            }
            return
        }

        didEvaluateFreePlanNotice = true
        guard hasValidLicense() == false else { return }
        presentFreePlanNotice()
    }

    private nonisolated static func hasProfessionalAuthorization(_ state: LicenseState?) -> Bool {
        guard let state else { return false }
        return StacioLicensedFeature.allCases.contains { state.enables($0) }
    }

    private func presentFreePlanNotice() {
        guard freePlanNoticeWindowController?.window?.isVisible != true else { return }
        freePlanNoticeWindowController = freePlanNoticeWindowControllerFactory()
        freePlanNoticeWindowController?.showWindow(self)
        freePlanNoticeWindowController?.window?.makeKeyAndOrderFront(self)
    }

    @objc
    public func showLicenseWindow(_ sender: Any?) {
        if licenseWindowController?.window?.isVisible != true {
            licenseWindowController = LicenseWindowController(
                configuration: ProductOpsConfigurationStore().load(),
                persistedStateProvider: {
                    LicenseAuthorizationSnapshot.shared.currentState() ?? LicenseState()
                }
            )
        }
        licenseWindowController?.showWindow(sender)
        licenseWindowController?.window?.makeKeyAndOrderFront(sender)
    }

    @objc
    public func createSessionFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.performNewSessionFromToolbar(sender)
    }

    @objc
    public func openLocalShellFromMenu(_ sender: Any?) {
        _ = try? (workbenchWindowController as? WorkbenchWindowController)?.openLocalShellFromToolbar(sender)
    }

    @objc
    public func importSessionsFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.performImportSourceFromMenu(sender)
    }

    @objc
    public func quickConnectFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.performQuickConnectFromToolbar(sender)
    }

    @objc
    public func closeCurrentTerminalFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.closeCurrentTerminalFromMenu(sender)
    }

    @objc
    public func copyFromTerminalMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.workspaceViewController.copyFromCurrentTerminal()
    }

    @objc
    public func pasteIntoTerminalMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.workspaceViewController.pasteIntoCurrentTerminal()
    }

    @objc
    public func findInTerminalMenu(_ sender: Any?) {
        let responder = (NSApp.keyWindow ?? NSApp.mainWindow)?.firstResponder
        if let browser = BrowserPaneViewController.containing(responder: responder) {
            browser.showFindInPage()
            return
        }
        (workbenchWindowController as? WorkbenchWindowController)?.workspaceViewController.showFindInCurrentTerminal()
    }

    @objc
    public func splitTerminalFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.performMultiExecFromToolbar(sender)
    }

    @objc
    public func useSingleTerminalLayoutFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.performSingleTerminalLayoutFromToolbar(sender)
    }

    @objc
    public func splitTerminalVerticallyFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.performVerticalSplitTerminalFromToolbar(sender)
    }

    @objc
    public func splitTerminalHorizontallyFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.performHorizontalSplitTerminalFromToolbar(sender)
    }

    @objc
    public func splitTerminalAsGridFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.performGridSplitTerminalFromToolbar(sender)
    }

    @objc
    public func performMultiExecFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.performMultiExecFromToolbar(sender)
    }

    @objc
    public func toggleSidebarFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.toggleSidebarFromToolbar(sender)
    }

    @objc
    public func showFilesFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.showFilesFromToolbar(sender)
    }

    @objc
    public func showDirectoryMountsFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.showDirectoryMounts()
    }

    @objc
    public func showBrowserFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.showBrowserFromToolbar(sender)
    }

    @objc
    public func showTunnelsFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.showTunnelsFromToolbar(sender)
    }

    @objc
    public func showDiagnosticsFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.showDiagnosticsFromToolbar(sender)
    }

    @objc
    public func showTerminalMacrosFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.showTerminalMacrosFromToolbar(sender)
    }

    @objc
    public func showCommandHistoryFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.showCommandHistoryFromToolbar(sender)
    }

    @objc
    public func showAIAssistantFromMenu(_ sender: Any?) {
        (workbenchWindowController as? WorkbenchWindowController)?.showAIAssistantFromToolbar(sender)
    }

    @objc
    public func toggleDeviceDashboardFromMenu(_ sender: Any?) {
        workbenchWindowController?.toggleDeviceDashboardFromMenu(sender)
    }

    func ensureWorkbenchWindowVisible(sender: Any?, hasVisibleWindows: Bool) {
        guard hasVisibleWindows == false else {
            return
        }
        appLog?.append(
            level: .info,
            category: "App",
            message: "app.window.repair reason=no-visible-workbench-window"
        )
        let controller: WorkbenchWindowShowing
        if let workbenchWindowController {
            controller = workbenchWindowController
        } else {
            controller = workbenchWindowControllerFactory()
            workbenchWindowController = controller
        }
        controller.showWindow(sender)
    }

    @objc
    public func handleGetURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent replyEvent: NSAppleEventDescriptor) {
        guard let rawURL = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: rawURL)
        else {
            return
        }
        openStacioURL(url)
    }

    public func openStacioURLForTesting(_ url: URL) {
        openStacioURL(url)
    }

    private func openStacioURL(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              StacioAppMetadata.supportedURLSchemes.contains(scheme),
              let route = url.host?.lowercased()
        else {
            return
        }

        switch route {
        case "open-session":
            let sessionID = String(url.path.dropFirst()).removingPercentEncoding ?? String(url.path.dropFirst())
            guard !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return
            }
            workbenchWindowController?.showWindow(self)
            workbenchWindowController?.openSavedSession(id: sessionID)
        case "connect":
            guard let request = try? BastionHostDeepLinkParser.parse(url) else { return }
            workbenchWindowController?.showWindow(self)
            workbenchWindowController?.openBastionHostConnection(request)
        default:
            return
        }
    }

    private func startAgentBridgeServerIfNeeded() {
        guard agentBridgeServer == nil,
              let provider = workbenchWindowController as? AgentBridgeHandlerProviding
        else {
            return
        }
        do {
            let server = AgentBridgeServer(
                handler: provider.makeAgentBridgeRequestHandler(),
                socketPath: try StacioPaths.agentBridgeSocketPath().path
            )
            try server.start()
            agentBridgeServer = server
        } catch {
            StacioLogStore.shared.append(
                level: .warning,
                category: "agent.bridge",
                message: RuntimeDiagnosticFormatter.userMessage(for: error)
            )
        }
    }

    private func scheduleWorkbenchVisibilityRepair() {
        for delay in [300, 1_000] {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                guard let self else { return }
                let hasVisibleWindows = NSApplication.shared.windows.contains { $0.isVisible }
                self.ensureWorkbenchWindowVisible(sender: self, hasVisibleWindows: hasVisibleWindows)
            }
        }
    }

    private func migrateLegacyApplicationSupportIfNeeded() {
        do {
            try StacioPaths.migrateLegacyApplicationSupportIfNeeded()
        } catch {
            appLog?.append(
                level: .warning,
                category: "App",
                message: "app.support.migration.failed \(RuntimeDiagnosticFormatter.userMessage(for: error))"
            )
        }
    }

    private func logApplicationStarted() {
        let bundle = Bundle.main.bundleURL.path
        let executable = Bundle.main.executableURL?.path ?? ""
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? "unknown"
        let processIdentifier = ProcessInfo.processInfo.processIdentifier
        appLog?.append(
            level: .info,
            category: "App",
            message: [
                "app.started",
                "bundle=\(bundle)",
                "executable=\(executable)",
                "identifier=\(bundleIdentifier)",
                "version=\(StacioAppMetadata.displayVersion)",
                "process=\(processIdentifier)"
            ].joined(separator: " ")
        )
    }
}
