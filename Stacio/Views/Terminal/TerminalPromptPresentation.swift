import AppKit
import SwiftTerm

/// Display-only prompt repair after SwiftTerm has assembled UTF-8 and escape
/// sequences. No bytes are buffered, resent, or removed from normal output.
final class TerminalPromptPresentation {
    static let redrawMarker = "\u{1b}]7777;StacioPrompt=redraw\u{7}"

    struct Anchor {
        let buffer: Buffer
        let row: Int
        let line: BufferLine
    }

    private var cachedTheme: TerminalColorTheme?
    private var cachedColors: (foreground: Attribute.Color, background: Attribute.Color)?

    static func installRedrawHandler(in terminal: Terminal) {
        terminal.registerOscHandler(code: 7777) { [weak terminal] payload in
            guard payload.elementsEqual("StacioPrompt=redraw".utf8) else { return }
            terminal?.rewindWrappedInputLine()
        }
    }

    func anchor(in terminal: Terminal, configuration: TerminalSemanticHighlightConfiguration?) -> Anchor? {
        guard let configuration, configuration.level != .off, !terminal.isCurrentBufferAlternate else { return nil }
        let row = logicalStart(in: terminal, row: terminal.screenStartRow + terminal.buffer.y)
        guard let line = terminal.getScrollInvariantLine(row: row) else { return nil }
        return Anchor(buffer: terminal.buffer, row: row, line: line)
    }

    @discardableResult
    func finish(in terminal: Terminal, anchor: Anchor?, configuration: TerminalSemanticHighlightConfiguration?) -> Bool {
        guard let configuration, configuration.level != .off, !terminal.isCurrentBufferAlternate else { return false }
        let current = terminal.screenStartRow + terminal.buffer.y
        let previous = anchor.flatMap { anchor -> Int? in
            guard anchor.buffer === terminal.buffer,
                  terminal.getScrollInvariantLine(row: anchor.row) === anchor.line else { return nil }
            return anchor.row
        }
        // Bound work for bulk output. The previous partial line is checked
        // separately even if this chunk scrolls more than a viewport of logs.
        let start = max(min(previous ?? current, current), current - 128)
        var candidates = Set<Int>()
        if let previous { candidates.insert(previous) }
        for row in start...current { candidates.insert(logicalStart(in: terminal, row: row)) }
        var changed = false
        for row in candidates {
            changed = highlightLine(in: terminal, startingAt: row, configuration: configuration) || changed
        }
        if changed { terminal.refresh(startRow: 0, endRow: terminal.rows - 1) }
        return changed
    }

    private func logicalStart(in terminal: Terminal, row: Int) -> Int {
        var start = row
        var remaining = 1_024
        while remaining > 0, let line = terminal.getScrollInvariantLine(row: start), line.isWrapped,
              terminal.getScrollInvariantLine(row: start - 1) != nil {
            start -= 1
            remaining -= 1
        }
        return start
    }

    private func highlightLine(in terminal: Terminal, startingAt start: Int, configuration: TerminalSemanticHighlightConfiguration) -> Bool {
        struct Cell {
            let line: BufferLine
            let column: Int
            let width: Int
            let range: NSRange
        }
        var cells: [Cell] = []
        var text = ""
        var offset = 0
        var row = start
        var remaining = 1_024
        while let line = terminal.getScrollInvariantLine(row: row), remaining > 0 {
            let length = min(line.count, line.getTrimmedLength())
            for column in 0..<length {
                let cell = line[column]
                guard cell.width > 0 else { continue }
                let character = terminal.getCharacter(for: cell)
                let value = character == "\0" ? " " : String(character)
                let count = value.utf16.count
                cells.append(Cell(line: line, column: column, width: Int(cell.width), range: NSRange(location: offset, length: count)))
                text += value
                offset += count
                remaining -= Int(cell.width)
                if remaining <= 0 { return false }
            }
            row += 1
            guard terminal.getScrollInvariantLine(row: row)?.isWrapped == true else { break }
        }
        guard let prompt = TerminalSemanticOutputHighlighter.promptRange(in: text) else { return false }
        if cachedTheme != configuration.theme || cachedColors == nil {
            let colors = TerminalHighlightPalette(theme: configuration.theme).promptCellColors()
            cachedColors = (
                .trueColor(red: colors.foreground.0, green: colors.foreground.1, blue: colors.foreground.2),
                .trueColor(red: colors.background.0, green: colors.background.1, blue: colors.background.2)
            )
            cachedTheme = configuration.theme
        }
        guard let colors = cachedColors else { return false }
        var changed = false
        for cell in cells where NSIntersectionRange(cell.range, prompt).length > 0 {
            for column in cell.column..<min(cell.line.count, cell.column + cell.width) {
                var value = cell.line[column]
                let styled = value.attribute.withColors(foreground: colors.foreground, background: colors.background, addingStyle: .bold)
                if styled != value.attribute {
                    value.attribute = styled
                    cell.line[column] = value
                    changed = true
                }
            }
        }
        return changed
    }
}
