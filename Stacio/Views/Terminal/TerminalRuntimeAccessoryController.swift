import AppKit
import SwiftTerm

public final class TerminalLineInfoGutterView: NSView {
    private enum Metrics {
        static let leadingInset: CGFloat = 5
        static let trailingInset: CGFloat = 6
        static let separatorGap: CGFloat = 6
        static let separatorWidth: CGFloat = 1
        static let minLineNumberWidth: CGFloat = 28
        static let minTimestampWidth: CGFloat = 78
        static let minCombinedWidth: CGFloat = 108
    }

    private final class LineTimestamp {
        let generation: UInt64
        let textHash: Int?
        let date: Date

        init(_ line: BufferLine, date: Date, textHash: Int? = nil) {
            generation = line.generation
            self.date = date
            self.textHash = textHash
        }
    }

    private struct Label {
        var number: String?
        var timestamp: Date?
    }

    @MainActor
    private struct ColumnLayout {
        let font: NSFont
        let boldFont: NSFont
        let numberWidth: CGFloat
        let gap: CGFloat
        let width: CGFloat
        let digits: Int
        let showsNumbers: Bool
        let showsTimestamps: Bool
        let showsMilliseconds: Bool

        init(settings: AppSettings, font: NSFont, digits: Int) {
            self.font = font
            self.digits = digits
            boldFont = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            showsNumbers = settings.terminalLineNumbersEnabled
            showsTimestamps = settings.terminalTimestampsEnabled
            showsMilliseconds = settings.terminalTimestampMillisecondsEnabled

            // Proportional fonts can have wider digits in bold. Reserve both weights
            // up front so moving the cursor never changes the grid or the timestamp.
            func measure(_ text: String, _ font: NSFont) -> CGFloat {
                (text as NSString).size(withAttributes: [.font: font]).width
            }
            func widestDigit(_ font: NSFont) -> CGFloat {
                (0...9).map { measure(String($0), font) }.max() ?? 0
            }
            let regularDigit = widestDigit(font)
            numberWidth = showsNumbers ? ceil(CGFloat(digits) * max(regularDigit, widestDigit(boldFont))) : 0
            gap = showsNumbers && showsTimestamps ? ceil(measure("  ", font)) : 0
            let timestampWidth = showsTimestamps
                ? ceil(measure(showsMilliseconds ? "[::.]" : "[::]", font) + regularDigit * (showsMilliseconds ? 9 : 6))
                : 0
            let chrome = Metrics.leadingInset + Metrics.trailingInset + Metrics.separatorGap + Metrics.separatorWidth
            let minimum = showsTimestamps
                ? (showsNumbers ? Metrics.minCombinedWidth : Metrics.minTimestampWidth)
                : Metrics.minLineNumberWidth
            width = max(minimum, chrome + numberWidth + gap + timestampWidth)
        }

        func matches(settings: AppSettings, font: NSFont, digits: Int) -> Bool {
            self.font == font && self.digits == digits
                && showsNumbers == settings.terminalLineNumbersEnabled
                && showsTimestamps == settings.terminalTimestampsEnabled
                && showsMilliseconds == settings.terminalTimestampMillisecondsEnabled
        }
    }

    private let separator = NSView()
    private var settings = AppSettings()
    private var presentationEnabled = true
    // Match the lifetime of actual scrollback lines, including while an alternate
    // screen is active. Neither the lines nor a second copy of their text is retained.
    private let timestamps = NSMapTable<BufferLine, LineTimestamp>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory
    )
    private var lastScreenStart = 0
    private weak var lastHistoryLine: BufferLine?
    private var labels: [Label] = []
    private weak var normalBuffer: Buffer?
    private var maximumLineNumber = 0
    private var digits = 2
    private var columns: ColumnLayout?
    private var lineInfoColor: NSColor?
    private var rowHeight: CGFloat = 0
    private var visibleCursorRow: Int?

    var highlightedRow: Int? { settings.terminalLineNumbersEnabled ? visibleCursorRow : nil }

    private var visibleLabels: ArraySlice<Label> {
        if settings.terminalLineNumbersEnabled { return labels[...] }
        guard let last = labels.lastIndex(where: { $0.timestamp != nil }) else { return [] }
        return labels[...last]
    }

    private func timestampText(_ label: Label) -> String? {
        guard settings.terminalTimestampsEnabled, let date = label.timestamp else { return nil }
        let formatter = settings.terminalTimestampMillisecondsEnabled ? Self.milliseconds : Self.seconds
        return formatter.string(from: date)
    }

    public var visibleTextForTesting: String {
        visibleLabels.map { label in
            let number = settings.terminalLineNumbersEnabled ? label.number.map {
                String(repeating: " ", count: max(0, digits - $0.count)) + $0
            } : nil
            return [timestampText(label), number].compactMap { $0 }.joined(separator: "  ")
        }.joined(separator: "\n")
    }
    public var preferredWidthForTesting: CGFloat { columns?.width ?? 0 }
    public private(set) var usesTerminalSurfaceStyleForTesting = true
    public var lineInfoFontPointSizeForTesting: CGFloat { columns?.font.pointSize ?? 0 }
    public var lineInfoLabelCountForTesting: Int { visibleLabels.count }
    public var lineInfoRowHeightForTesting: CGFloat { rowHeight }
    public var lineInfoColorForTesting: NSColor? {
        lineInfoColor.map { StacioDesignSystem.resolvedColor($0, for: self) }
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityIdentifier("Stacio.Terminal.lineInfoGutter")
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true
        separator.wantsLayer = true
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)
        NSLayoutConstraint.activate([
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.topAnchor.constraint(equalTo: topAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
            separator.widthAnchor.constraint(equalToConstant: Metrics.separatorWidth)
        ])
        applySurfaceColors()
        isHidden = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        nil
    }

    public func apply(settings: AppSettings, terminalView: TerminalView, date: Date = Date()) {
        self.settings = settings
        isHidden = presentationEnabled == false
            || (settings.terminalLineNumbersEnabled == false && settings.terminalTimestampsEnabled == false)
        applySurfaceColors()
        rebuild(from: terminalView, date: date)
    }

    public func setPresentationEnabled(_ enabled: Bool) {
        presentationEnabled = enabled
    }

    public func refresh(from terminalView: TerminalView, date: Date = Date()) {
        rebuild(from: terminalView, date: date)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applySurfaceColors()
    }

    public static func preferredWidth(
        for settings: AppSettings,
        rows: Int,
        maximumLineNumber: Int? = nil
    ) -> CGFloat {
        guard settings.terminalLineNumbersEnabled || settings.terminalTimestampsEnabled else { return 0 }
        let digits = max(2, String(max(maximumLineNumber ?? 0, rows)).count)
        return ColumnLayout(settings: settings, font: TerminalAppearanceApplier.font(for: settings), digits: digits).width
    }

    private func rebuild(from terminalView: TerminalView, date: Date) {
        guard !isHidden else {
            guard columns != nil else { return }
            terminalView.synchronizeMetalPresentation(false, cursorChanged: false)
            labels.removeAll(keepingCapacity: true)
            timestamps.removeAllObjects()
            lastScreenStart = 0
            lastHistoryLine = nil
            normalBuffer = nil
            columns = nil
            visibleCursorRow = nil
            maximumLineNumber = 0
            digits = 2
            rowHeight = 0
            return
        }
        let terminal = terminalView.getTerminal()
        // SwiftTerm displays the previous frame until commit or timeout. Keep
        // that snapshot, but still allow the user to change the visible columns.
        if !terminal.synchronizedOutputActive {
            let oldRow = visibleCursorRow
            captureRows(from: terminal, date: date)
            terminalView.synchronizeMetalPresentation(
                settings.terminalLineNumbersEnabled && terminal.isFullScreenApplication,
                cursorChanged: oldRow != visibleCursorRow
            )
        }
        let font = TerminalAppearanceApplier.font(for: settings)
        if columns?.matches(settings: settings, font: font, digits: digits) != true {
            columns = ColumnLayout(settings: settings, font: font, digits: digits)
        }
        rowHeight = Self.rowHeight(for: terminalView, font: font)
        needsDisplay = true
    }

    private func captureRows(from terminal: Terminal, date: Date) {
        let buffer = terminal.buffer
        let alternate = terminal.isCurrentBufferAlternate
        let rows = terminal.getDims().rows
        if !alternate {
            if normalBuffer !== buffer {
                timestamps.removeAllObjects()
                lastScreenStart = 0
                lastHistoryLine = nil
                maximumLineNumber = 0
                normalBuffer = buffer
            }
            // Clearing scrollback shrinks the buffer. Scrolling up or erasing
            // a completion only changes the viewport and must not shrink it.
            maximumLineNumber = min(maximumLineNumber, terminal.screenStartRow + rows)
        }
        let offset = alternate ? 0 : buffer.totalLinesTrimmed + buffer.yDisp
        let historyOffset = alternate ? 0 : max(0, terminal.screenStartRow - offset)
        let cursor = terminal.getCursorLocation()
        let cursorRow = historyOffset + cursor.y
        let lines = (0..<rows).map { terminal.getLine(row: $0) }
        // Vim can draw directly in the normal buffer when t_ti/t_te are empty.
        // Keep scrollback absolute even while the application owns the live screen.
        let fullScreen = historyOffset == 0 && terminal.isFullScreenApplication
        var count = rows
        if !fullScreen && historyOffset == 0 {
            while count > max(1, cursorRow + 1) && (lines[count - 1]?.getTrimmedLength() ?? 0) == 0 {
                count -= 1
            }
            if count == 1 && maximumLineNumber == 0 && cursor.x == 0 && (lines[0]?.getTrimmedLength() ?? 0) == 0 {
                count = 0
            }
        }
        if !fullScreen && count > 0 { maximumLineNumber = max(maximumLineNumber, offset + count) }
        digits = max(2, String(fullScreen ? rows : maximumLineNumber).count)
        visibleCursorRow = nil
        if !terminal.cursorHidden, (0..<count).contains(cursorRow) {
            var row = cursorRow
            while !fullScreen && row > 0 && lines[row]?.isWrapped == true { row -= 1 }
            if fullScreen || lines[row]?.isWrapped != true { visibleCursorRow = row }
        }

        if !alternate {
            for line in lines.dropFirst(count) {
                if let line { timestamps.removeObject(forKey: line) }
            }
            // A single output batch can skip entire screens. Record its time now,
            // deferring text extraction for rows already archived in scrollback.
            // ED 3 and fresh output can arrive together and leave the same row
            // count. Resume only if the previous scrollback boundary survived.
            let historyContinues = lastScreenStart > buffer.totalLinesTrimmed && lastHistoryLine != nil
                && lastHistoryLine === terminal.getScrollInvariantLine(row: lastScreenStart - 1)
            let first = historyContinues ? lastScreenStart : buffer.totalLinesTrimmed
            let end = terminal.screenStartRow + rows
            if first < offset { recordOffscreenRows(first..<offset, in: terminal, date: date) }
            let below = max(first, offset + rows)
            if below < end { recordOffscreenRows(below..<end, in: terminal, date: date) }
            lastScreenStart = terminal.screenStartRow
            lastHistoryLine = terminal.getScrollInvariantLine(row: lastScreenStart - 1)
        }
        let numberOffset = fullScreen ? 0 : offset
        labels = (0..<count).map { row in
            let stamp = lines[row].flatMap { timestamp(for: $0, date: date) }
            guard fullScreen || lines[row]?.isWrapped != true else { return Label() }
            return Label(number: String(numberOffset + row + 1), timestamp: stamp)
        }
    }

    private func recordOffscreenRows(_ rows: Range<Int>, in terminal: Terminal, date: Date) {
        for row in rows {
            guard let line = terminal.getScrollInvariantLine(row: row) else { continue }
            _ = timestamp(for: line, date: date, archived: row < terminal.screenStartRow)
        }
    }

    private func timestamp(for line: BufferLine, date: Date, archived: Bool = false) -> Date? {
        // The circular buffer recycles objects. Even identical text then belongs
        // to a new row. A layout change alone must keep the original output time.
        var previous = timestamps.object(forKey: line)
        if let cached = previous, cached.generation < line.lastClearGeneration { previous = nil }
        if let previous, previous.generation == line.generation, previous.textHash != nil {
            return previous.date
        }
        if archived && previous?.textHash == nil {
            if previous == nil { timestamps.setObject(LineTimestamp(line, date: date), forKey: line) }
            return nil
        }
        let text = line.translateToString(trimRight: true)
        guard text.contains(where: { !$0.isWhitespace && $0 != "\0" }) else {
            timestamps.removeObject(forKey: line)
            return nil
        }
        let hash = text.hashValue
        let unchanged = previous?.textHash == nil || previous?.textHash == hash
        let stamp = unchanged ? (previous?.date ?? date) : date
        timestamps.setObject(LineTimestamp(line, date: stamp, textHash: hash), forKey: line)
        return stamp
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let labels = visibleLabels
        guard !isHidden, !labels.isEmpty, let columns, let lineInfoColor, rowHeight > 0 else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right
        paragraph.lineBreakMode = .byClipping
        let font = columns.font
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: StacioDesignSystem.resolvedColor(lineInfoColor, for: self),
            .paragraphStyle: paragraph
        ]
        var active = attributes
        active[.font] = columns.boldFont
        active[.foregroundColor] = highlightedNumberColor
        let height = ceil(font.ascender - font.descender + font.leading)
        let inset = max(0, (rowHeight - height) / 2)
        let right = bounds.width - Metrics.trailingInset - Metrics.separatorGap - Metrics.separatorWidth
        let numberX = right - columns.numberWidth
        let timeWidth = max(0, numberX - columns.gap - Metrics.leadingInset)
        for (row, label) in labels.enumerated() {
            let y = bounds.height - CGFloat(row + 1) * rowHeight
            guard y + rowHeight >= dirtyRect.minY, y <= dirtyRect.maxY else { continue }
            if let timestamp = timestampText(label) {
                let rect = NSRect(x: Metrics.leadingInset, y: y + inset, width: timeWidth, height: height)
                (timestamp as NSString).draw(in: rect, withAttributes: attributes)
            }
            if settings.terminalLineNumbersEnabled, let number = label.number {
                let rect = NSRect(x: numberX, y: y + inset, width: columns.numberWidth, height: height)
                (number as NSString).draw(in: rect, withAttributes: row == highlightedRow ? active : attributes)
            }
        }
    }

    var highlightedNumberColor: NSColor {
        StacioDesignSystem.resolvedColor(StacioDesignSystem.theme.accentColor, for: self)
    }

    private static let seconds = timestampFormatter(format: "HH:mm:ss")
    private static let milliseconds = timestampFormatter(format: "HH:mm:ss.SSS")

    private static func timestampFormatter(format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "'['\(format)']'"
        return formatter
    }

    private static func rowHeight(for terminalView: TerminalView, font: NSFont) -> CGFloat {
        let caretHeight = terminalView.caretFrame.size.height
        if caretHeight > 0 {
            return caretHeight
        }
        return ceil(font.ascender - font.descender + font.leading)
    }

    private static func terminalBackgroundColor(for settings: AppSettings) -> NSColor {
        switch settings.terminalTheme {
        case .dark:
            return TerminalColorTheme.resolvedBuiltInTheme(id: settings.terminalBuiltInThemeID).backgroundColor
        case .custom:
            return settings.customTerminalTheme?.backgroundColor ?? .textBackgroundColor
        case .system, .light:
            return .textBackgroundColor
        }
    }

    private static func lineInfoColor(for settings: AppSettings) -> NSColor {
        switch settings.terminalTheme {
        case .dark:
            return TerminalColorTheme.resolvedBuiltInTheme(id: settings.terminalBuiltInThemeID).foregroundColor.withAlphaComponent(0.48)
        case .custom:
            return (settings.customTerminalTheme?.foregroundColor ?? .secondaryLabelColor).withAlphaComponent(0.48)
        case .system, .light:
            return StacioDesignSystem.dynamicColor(.secondaryLabelColor, alpha: 0.78)
        }
    }

    private func applySurfaceColors() {
        let background = Self.terminalBackgroundColor(for: settings)
        let foreground = Self.lineInfoColor(for: settings)
        StacioDesignSystem.setLayerBackgroundColor(self, color: background)
        StacioDesignSystem.setLayerBackgroundColor(separator, color: foreground.withAlphaComponent(0.08))
        lineInfoColor = foreground
        needsDisplay = true
    }
}

public enum TerminalFilePathInput {
    public static func shellText(for paths: [String]) -> String {
        let arguments = paths
            .filter { $0.isEmpty == false }
            .map(shellArgument(for:))
        guard arguments.isEmpty == false else { return "" }
        return arguments.joined(separator: " ") + " "
    }

    public static func shellArgument(for path: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./:~+-")
        if path.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            return path
        }
        return "'\(path.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

public enum TerminalPastePreparation {
    public static func preparedPasteString(
        settings: AppSettings,
        pasteboard: NSPasteboard = .general,
        confirmer: (String) -> Bool = TerminalPastePreparation.confirmMultiLinePaste
    ) -> String? {
        if settings.terminalPasteImageAsPathEnabled,
           let path = firstFilePath(from: pasteboard) {
            return path
        }
        guard let string = pasteboard.string(forType: .string) else {
            return nil
        }
        guard string.contains("\n") || string.contains("\r") else {
            return string
        }
        if settings.terminalMultiLinePasteConfirmationEnabled == false {
            return string
        }
        return confirmer(string) ? string : nil
    }

    public static func pastePreparedString(
        into terminalView: TerminalView,
        settings: AppSettings,
        pasteboard: NSPasteboard = .general,
        confirmer: (String) -> Bool = TerminalPastePreparation.confirmMultiLinePaste
    ) -> Bool {
        guard let string = preparedPasteString(
            settings: settings,
            pasteboard: pasteboard,
            confirmer: confirmer
        ) else {
            return false
        }
        let generalPasteboard = NSPasteboard.general
        let originalItems = (generalPasteboard.pasteboardItems ?? []).map(PasteboardItemSnapshot.init)
        generalPasteboard.clearContents()
        generalPasteboard.writeObjects([string as NSString])
        terminalView.paste(terminalView)
        generalPasteboard.clearContents()
        if originalItems.isEmpty == false {
            generalPasteboard.writeObjects(originalItems.map { $0.makePasteboardItem() })
        }
        return true
    }

    private static func firstFilePath(from pasteboard: NSPasteboard) -> String? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
           let fileURL = urls.first(where: { $0.isFileURL }) {
            return fileURL.path
        }
        if let fileName = pasteboard.propertyList(forType: .fileURL) as? String,
           let url = URL(string: fileName),
           url.isFileURL {
            return url.path
        }
        return nil
    }

    public static func confirmMultiLinePaste(_ string: String) -> Bool {
        let lineCount = max(1, string.components(separatedBy: .newlines).count)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确认粘贴多行内容？"
        alert.informativeText = "即将向终端粘贴 \(lineCount) 行内容，可能会立即执行其中的命令。"
        alert.addButton(withTitle: L10n.Common.ok)
        alert.addButton(withTitle: L10n.Common.cancel)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private struct PasteboardItemSnapshot {
        private let entries: [(type: NSPasteboard.PasteboardType, data: Data)]

        init(item: NSPasteboardItem) {
            entries = item.types.compactMap { type in
                guard let data = item.data(forType: type) else { return nil }
                return (type: type, data: data)
            }
        }

        func makePasteboardItem() -> NSPasteboardItem {
            let item = NSPasteboardItem()
            for entry in entries {
                item.setData(entry.data, forType: entry.type)
            }
            return item
        }
    }
}
