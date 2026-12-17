import AppKit

/// Renders assistant markdown into an attributed string.
enum AgentMarkdownRenderer {
 struct Style {
 var bodyFont: NSFont = AgentTheme.Font.body
 var bodyColor: NSColor = AgentTheme.Color.text
 var codeFont: NSFont = AgentTheme.Font.mono
 var codeColor: NSColor = AgentTheme.Color.text
 var codeBackground: NSColor = AgentTheme.Color.cardInset
 var headingColor: NSColor = AgentTheme.Color.text
 var linkColor: NSColor = AgentTheme.Color.brandSolid
 var lineHeight: CGFloat=20
 var headingLineHeight: CGFloat=24
 }

 static func render(_ markdown: String, style: Style = Style(), width: CGFloat, streaming: Bool = false,
                    onTableTail: ((NSTextTable, Int, Int) -> Void)? = nil) -> NSAttributedString {
 let result = NSMutableAttributedString()
 let lines = markdown.components(separatedBy: "\n")
 var index=0
 var isFirstBlock = true

 while index < lines.count {
 let line = lines[index]
 if streaming, index == lines.count - 1, (["*", "**", "`", "``"].contains(line) || (1...6).contains(line.count) && line.allSatisfy { $0 == "#" }) { break }

 if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
 var codeLines: [String] = []
 index += 1
 while index < lines.count {
 if lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") { break }
 codeLines.append(lines[index])
 index += 1
 }
 if index < lines.count { index += 1 }
 if isFirstBlock == false { result.append(NSAttributedString(string: "\n")) }
 result.append(codeBlock(codeLines.joined(separator: "\n"), style: style))
 isFirstBlock = false
 continue
 }

 if line.trimmingCharacters(in: .whitespaces).isEmpty {
 index += 1
 continue
 }

 if streaming && isPendingTableHeader(at: index, in: lines) { break }

 if let columns = tableColumns(at: index, in: lines) {
 let table = NSTextTable()
 table.numberOfColumns = columns
 table.collapsesBorders = true
 table.layoutAlgorithm = .fixedLayoutAlgorithm
 if !isFirstBlock { result.append(NSAttributedString(string: "\n")) }
 var row = 0
 repeat {
 let cells = tableCells(lines[index])
 result.append(tableRow(cells, table: table, row: row, style: style, streaming: streaming && index == lines.count - 1))
 index += row == 0 ? 2 : 1
 row += 1
 } while index < lines.count && !(onTableTail != nil && index == lines.count - 1)
     && tableCells(lines[index]).count == columns
 if let onTableTail, index == lines.count - 1 {
     // Header, separator and these body rows all ended in a newline.
     onTableTail(table, row, markdown.utf8.count - lines[index].utf8.count)
     return result
 }
 isFirstBlock = false
 continue
 }

 if let heading = headingLevel(of: line) {
 let text = String(line.dropFirst(heading + 1))
 var font = AgentTheme.Font.heading
 if heading == 1 { font = NSFont.systemFont(ofSize:17, weight: .semibold) }
 if heading == 2 { font = NSFont.systemFont(ofSize:15, weight: .semibold) }
 if isFirstBlock == false { result.append(NSAttributedString(string: "\n")) }
 result.append(NSAttributedString(string: text + "\n", attributes: [
 .font: font,
 .foregroundColor: style.headingColor,
 .paragraphStyle: AgentTheme.Font.paragraphStyle(lineHeight: style.headingLineHeight)
 ]))
 isFirstBlock = false
 index += 1
 continue
 }

 if let bullet = bulletContent(of: line) {
 if isFirstBlock == false { result.append(NSAttributedString(string: "\n")) }
 let indent = CGFloat(bullet.level)*14
 let paragraph = NSMutableParagraphStyle()
 paragraph.minimumLineHeight = style.lineHeight
 paragraph.maximumLineHeight = style.lineHeight
 paragraph.headIndent=12 + indent
 paragraph.firstLineHeadIndent = indent
 paragraph.lineBreakMode = .byCharWrapping
 var marker = "\u{00B7} "
 if bullet.ordered {
 let ordinal = bullet.ordinal ?? 1
 marker = String(ordinal) + ". "
 } else if bullet.level == 0 {
 marker = "\u{2022} "
 }
 result.append(NSAttributedString(string: marker, attributes: [
 .font: style.bodyFont,
 .foregroundColor: AgentTheme.Color.textMuted,
 .paragraphStyle: paragraph
 ]))
 result.append(inline(bullet.text, style: style, paragraph: paragraph, streaming: streaming && index == lines.count - 1))
 result.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: paragraph]))
 isFirstBlock = false
 index += 1
 continue
 }

 var paragraphLines: [String] = [line]
 index += 1
 while index < lines.count {
 let next = lines[index]
 if next.trimmingCharacters(in: .whitespaces).isEmpty { break }
 if next.trimmingCharacters(in: .whitespaces).hasPrefix("```") { break }
 if streaming && isPendingTableHeader(at: index, in: lines) { break }
 if tableColumns(at: index, in: lines) != nil || headingLevel(of: next) != nil { break }
 if bulletContent(of: next) != nil { break }
 paragraphLines.append(next)
 index += 1
 }
 if isFirstBlock == false { result.append(NSAttributedString(string: "\n")) }
 let paragraph = AgentTheme.Font.paragraphStyle(lineHeight: style.lineHeight)
 result.append(inline(paragraphLines.joined(separator: "\n"), style: style, paragraph: paragraph, streaming: streaming && index == lines.count))
 isFirstBlock = false
 }

 return result
 }

 private static func isPendingTableHeader(at index: Int, in lines: [String]) -> Bool {
     guard index + 2 >= lines.count, !tableCells(lines[index]).isEmpty else { return false }
     if index + 1 == lines.count { return true }
     return tableColumns(at: index, in: lines) == nil &&
         lines[index + 1].trimmingCharacters(in: CharacterSet(charactersIn: " |:-")).isEmpty
 }

 fileprivate static func tableRow(_ cells: [String], table: NSTextTable, row: Int, style: Style = Style(), streaming: Bool = false) -> NSAttributedString {
 let columns = table.numberOfColumns
 let result = NSMutableAttributedString()
 for column in 0..<columns {
 let block = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
 block.setValue(100 / CGFloat(columns), type: .percentageValueType, for: .width)
 block.setWidth(4, type: .absoluteValueType, for: .padding)
 block.setWidth(0.5, type: .absoluteValueType, for: .border)
 block.setBorderColor(AgentTheme.Color.borderCard)
 let paragraph = NSMutableParagraphStyle()
 paragraph.textBlocks = [block]
 result.append(inline(cells[column], style: style, paragraph: paragraph, streaming: streaming))
 result.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: paragraph]))
 }
 return result
 }

 // The live invalidation decision and the table parser must recognize the
 // same separators, including escapes and backtick runs split across deltas.
 fileprivate struct TableDelimiterScanner {
     private var codeTicks = 0, run = 0
     private var escaped = false

     mutating func isDelimiter(_ scalar: Unicode.Scalar) -> Bool {
         if escaped { escaped = false; return false }
         if scalar == "`" { run += 1; return false }
         if run > 0 {
             if codeTicks == 0 { codeTicks = run } else if codeTicks == run { codeTicks = 0 }
             run = 0
         }
         if scalar == "\\" && codeTicks == 0 { escaped = true }
         return scalar == "|" && codeTicks == 0
     }
 }

 fileprivate static func tableCells(_ line: String) -> [String] {
 guard line.contains("|") else { return [] }
 let content = line.trimmingCharacters(in: .whitespaces)
 var cells: [String] = []
 var start = content.startIndex, scanner = TableDelimiterScanner()
 for cursor in content.unicodeScalars.indices {
     if scanner.isDelimiter(content.unicodeScalars[cursor]) {
         cells.append(String(content[start..<cursor]).trimmingCharacters(in: .whitespaces))
         start = content.unicodeScalars.index(after: cursor)
     }
 }
 guard !cells.isEmpty else { return [] }
 if content.first == "|" { cells.removeFirst() }
 if start < content.endIndex { cells.append(String(content[start...]).trimmingCharacters(in: .whitespaces)) }
 // A leading or trailing pipe alone can be an unfinished header.
 return cells.isEmpty ? [""] : cells
 }

 private static func tableColumns(at index: Int, in lines: [String]) -> Int? {
 guard index + 1 < lines.count else { return nil }
 let columns = tableCells(lines[index]).count
 let separators = tableCells(lines[index + 1])
 guard columns >= 2, separators.count == columns, separators.allSatisfy({
 $0.range(of: #"^:?-{3,}:?$"#, options: .regularExpression) != nil
 }) else { return nil }
 return columns
 }

 private static func headingLevel(of line: String) -> Int? {
 let marks = line.prefix(while: { $0 == "#" })
 guard (1...6).contains(marks.count), line.dropFirst(marks.count).first == " " else { return nil }
 return marks.count
 }

 private struct Bullet {
 var level: Int
 var ordered: Bool
 var ordinal: Int?
 var text: String
 }

 private static func bulletContent(of line: String) -> Bullet? {
 let working = line.drop(while: { $0 == " " })
 let spaces = line.distance(from: line.startIndex, to: working.startIndex)
 let level = spaces / 2
 let trimmed = working.trimmingCharacters(in: .whitespaces)
 if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
 return Bullet(level: level, ordered: false, ordinal: nil, text: String(trimmed.dropFirst(2)))
 }
 let parts = trimmed.split(separator: " ", maxSplits:1)
 if parts.count == 2 {
 let head = String(parts[0])
 if head.hasSuffix(".") {
 let digits = head.dropLast()
 if digits.isEmpty == false, digits.allSatisfy({ $0.isNumber }) {
 return Bullet(level: level, ordered: true, ordinal: Int(digits), text: String(parts[1]))
 }
 }
 }
 return nil
 }

 private static func codeBlock(_ code: String, style: Style) -> NSAttributedString {
 let paragraph = NSMutableParagraphStyle()
 paragraph.minimumLineHeight=18
 paragraph.maximumLineHeight=18
 paragraph.lineBreakMode = .byCharWrapping
 paragraph.headIndent=10
 paragraph.firstLineHeadIndent=10
 let body = code.isEmpty ? " " : code
 let block = NSMutableAttributedString(string: body, attributes: [
 .font: style.codeFont,
 .foregroundColor: style.codeColor,
 .backgroundColor: style.codeBackground,
 .paragraphStyle: paragraph
 ])
 block.append(NSAttributedString(string: "\n\n"))
 return block
 }

 private static func inline(_ text: String, style: Style, paragraph: NSParagraphStyle, streaming: Bool = false) -> NSAttributedString {
 let output = NSMutableAttributedString()
 let scalars = Array(text)
 var index=0
 var plain = ""
 while index < scalars.count {
 let character = scalars[index]
 if streaming && character == "*" && index + 1 == scalars.count { break }
 if character == "*", index + 1 < scalars.count, scalars[index + 1] == "*" {
 var cursor = index + 2
 var content = ""
 var closed = false
 while cursor + 1 < scalars.count {
 if scalars[cursor] == "*", scalars[cursor + 1] == "*" { closed = true; break }
 content.append(scalars[cursor])
 cursor += 1
 }
 if !closed && streaming { content = String(scalars.dropFirst(index + 2)); if content.hasSuffix("*") { content.removeLast() } }
 if closed && !content.isEmpty || !closed && streaming {
 if plain.isEmpty == false {
 output.append(NSAttributedString(string: plain, attributes: [
 .font: style.bodyFont,
 .foregroundColor: style.bodyColor,
 .paragraphStyle: paragraph
 ]))
 plain = ""
 }
 output.append(NSAttributedString(string: content, attributes: [
 .font: NSFont.systemFont(ofSize: style.bodyFont.pointSize, weight: .semibold),
 .foregroundColor: style.bodyColor,
 .paragraphStyle: paragraph
 ]))
 index = cursor + 2
 continue
 }
 }
 if character == "`" {
 var cursor = index + 1
 var content = ""
 var closed = false
 while cursor < scalars.count {
 if scalars[cursor] == "`" { closed = true; break }
 content.append(scalars[cursor])
 cursor += 1
 }
 if closed || streaming {
 if plain.isEmpty == false {
 output.append(NSAttributedString(string: plain, attributes: [
 .font: style.bodyFont,
 .foregroundColor: style.bodyColor,
 .paragraphStyle: paragraph
 ]))
 plain = ""
 }
 output.append(NSAttributedString(string: content, attributes: [
 .font: style.codeFont,
 .foregroundColor: style.codeColor,
 .backgroundColor: style.codeBackground,
 .paragraphStyle: paragraph
 ]))
 index = cursor + 1
 continue
 }
 plain.append(character)
 index += 1
 continue
 }
 plain.append(character)
 index += 1
 }
 if plain.isEmpty == false {
 output.append(NSAttributedString(string: plain, attributes: [
 .font: style.bodyFont,
 .foregroundColor: style.bodyColor,
 .paragraphStyle: paragraph
 ]))
 }
 return output
 }
}

/// A streaming response is append-only. Keep one undecided paragraph for
/// Markdown lookahead, and append prose and fenced output directly to TextKit.
/// Only syntax changes or a block ending require parsing the open block again.
@MainActor
final class AgentLiveMarkdown {
    private var consumed = 0
    private var stableBytes = 0
    private var stableLength = 0
    private var visibleEnd = 0
    private var openTable: (table: NSTextTable, nextRow: Int)?
    private var ordinaryLine = false
    private var inFence = false
    private var linePrefix = ""
    private var readingPrefix = true
    private var blankLine = true
    private var fastAttributes: [NSAttributedString.Key: Any]?
    private var tableCandidate = false
    private var tableDelimiters = AgentMarkdownRenderer.TableDelimiterScanner()
    private var plainParagraphTail = false
    private var deferredPlainBreak = false
    private var previousLast: Character?

    /// Keep the committed rows in the same TextKit table. Only an unfinished
    /// row can be replaced; a non-table line is returned to the block parser.
    private func consumeTable(_ source: String, storage: NSTextStorage, width: CGFloat, final: Bool) -> Bool {
        guard var state = openTable else { return false }
        let bytes = source.utf8
        var pos = bytes.index(bytes.startIndex, offsetBy: stableBytes)
        let replacement = NSMutableAttributedString()
        var committed = 0
        while pos < bytes.endIndex {
            let next = bytes[pos...].firstIndex(of: 10) ?? bytes.endIndex
            let complete = next != bytes.endIndex
            let line = String(decoding: bytes[pos..<next], as: UTF8.self)
            let cells = AgentMarkdownRenderer.tableCells(line)
            if cells.count == state.table.numberOfColumns {
                replacement.append(AgentMarkdownRenderer.tableRow(cells, table: state.table, row: state.nextRow, streaming: !complete && !final))
            } else if complete || final {
                openTable = nil
                break
            } else if cells.isEmpty && !line.isEmpty {
                let prefix = AgentMarkdownRenderer.render(line, width: width, streaming: true)
                if prefix.length > 0 {
                    replacement.append(NSAttributedString(string: "\n"))
                    replacement.append(prefix)
                }
            }
            guard complete else { break }
            state.nextRow += 1
            let after = bytes.index(after: next)
            stableBytes += bytes.distance(from: pos, to: after)
            pos = after; committed = replacement.length
        }
        storage.replaceCharacters(in: NSRange(location: stableLength, length: storage.length - stableLength), with: replacement)
        stableLength += committed
        if openTable != nil {
            openTable = state
            consumed = bytes.count
            return true
        }
        consumed = stableBytes
        tableDelimiters = .init()
        previousLast = nil; linePrefix = ""; readingPrefix = true; blankLine = true; ordinaryLine = false
        inFence = false; tableCandidate = false; fastAttributes = nil; plainParagraphTail = false; deferredPlainBreak = false
        return false
    }

    func update(_ source: String, in storage: NSTextStorage, width: CGFloat, final: Bool) {
        let bytes = source.utf8
        let count = bytes.count
        if consumed == 0 || count < consumed {
            tableDelimiters = .init()
            openTable = nil; ordinaryLine = false
            stableBytes = 0; stableLength = 0; consumed = 0; visibleEnd = 0
            inFence = false; linePrefix = ""; readingPrefix = true; blankLine = true
            previousLast = nil; tableCandidate = false; fastAttributes = nil; plainParagraphTail = false; deferredPlainBreak = false
        }
        if consumeTable(source, storage: storage, width: width, final: final) { return }
        let wasOrdinary = ordinaryLine
        let start = bytes.index(bytes.startIndex, offsetBy: consumed)
        let delta = String(decoding: bytes[start...], as: UTF8.self)
        var offset = consumed
        var boundary = stableBytes
        let wasInFence = inFence
        var sawFence = false
        var completedLine = false
        for scalar in delta.unicodeScalars {
            offset += scalar.utf8.count
            if scalar == "\n" {
                tableDelimiters = .init()
                completedLine = true; ordinaryLine = false
                if linePrefix == "```" { inFence.toggle(); sawFence = true }
                if blankLine && !inFence { boundary = offset; tableCandidate = false }
                linePrefix = ""; readingPrefix = true; blankLine = true
            } else {
                if !inFence && tableDelimiters.isDelimiter(scalar) { tableCandidate = true }
                if CharacterSet.whitespaces.contains(scalar) {
                    if !blankLine { readingPrefix = false }
                    continue
                }
                if readingPrefix {
                    if scalar == "`" {
                        linePrefix.unicodeScalars.append(scalar)
                        readingPrefix = linePrefix.count < 3
                    } else { readingPrefix = false }
                }
                if CharacterSet.letters.contains(scalar) { ordinaryLine = true }
                blankLine = false
            }
        }
        defer { consumed = count; if let last = delta.last { previousLast = last } }
        let rawCode = wasInFence && inFence && !sawFence && !delta.contains("`")
        // Periods and hyphens inside an established line are not block markers.
        let markers = wasOrdinary && !completedLine ? "*`|#" : "*`|#-+."
        let tailIndent = (fastAttributes?[.paragraphStyle] as? NSParagraphStyle)?.headIndent ?? 0
        let listTrailingSpace = !inFence && delta.last?.isWhitespace == true && tailIndent > 0
        let plain = !deferredPlainBreak && !completedLine && !tableCandidate && !listTrailingSpace && !delta.contains(where: { markers.contains($0) }) &&
            previousLast.map { $0 != "\n" && !markers.contains($0) } == true
        // A trailing line feed in prose is invisible until the next line
        // contains text. Retain just that break instead of reparsing all
        // previous lines. Ambiguous Markdown lines go through the parser.
        if !final, plainParagraphTail, boundary == stableBytes, !inFence, !tableCandidate,
           let attrs = fastAttributes, !delta.isEmpty,
           !delta.contains(where: { markers.contains($0) }),
           (wasOrdinary && !completedLine || previousLast != "."), (!deferredPlainBreak || delta.first?.isWhitespace == false),
           !delta.contains("\n "), !delta.contains("\n\t") {
            var visible = delta
            if visible.last == "\n" { visible.removeLast() }
            if deferredPlainBreak { visible = "\n" + visible }
            if !visible.isEmpty {
                storage.replaceCharacters(in: NSRange(location: visibleEnd, length: 0), with: NSAttributedString(string: visible, attributes: attrs))
                visibleEnd += visible.utf16.count
            }
            deferredPlainBreak = delta.last == "\n"
            return
        }
        if !final, boundary == stableBytes, let attrs = fastAttributes, !delta.isEmpty, rawCode || plain {
            storage.replaceCharacters(in: NSRange(location: visibleEnd, length: 0), with: NSAttributedString(string: delta, attributes: attrs))
            visibleEnd += delta.utf16.count
            return
        }
        if delta.isEmpty && !final && consumed > 0 { return }
        if final { boundary = count }
        func slice(_ a: Int, _ b: Int) -> String {
            let i = bytes.index(bytes.startIndex, offsetBy: a), j = bytes.index(i, offsetBy: b-a)
            return String(decoding: bytes[i..<j], as: UTF8.self)
        }
        let replacement = NSMutableAttributedString()
        var tail: (NSTextTable, Int, Int)?
        func append(_ text: String, preview: Bool) {
            guard !text.isEmpty else { return }
            let attributed = AgentMarkdownRenderer.render(text, width: width, streaming: preview,
                onTableTail: preview ? { table, rows, bytes in tail = (table, rows, bytes) } : nil)
            guard attributed.length > 0 else { return }
            if stableLength + replacement.length > 0 { replacement.append(NSAttributedString(string: "\n")) }
            replacement.append(attributed)
        }
        append(slice(stableBytes, boundary), preview: false)
        let committed = replacement.length
        let pending = slice(boundary, count)
        append(pending, preview: true)
        let replacementOrigin = stableLength
        storage.replaceCharacters(in: NSRange(location: stableLength, length: storage.length-stableLength), with: replacement)
        if let (table, rows, bytes) = tail {
            stableLength = storage.length; stableBytes = boundary + bytes
            openTable = (table, rows)
            _ = consumeTable(source, storage: storage, width: width, final: final)
            return
        }
        stableLength += committed; stableBytes = boundary
        fastAttributes = nil; plainParagraphTail = false; deferredPlainBreak = false; visibleEnd = storage.length
        // The renderer adds layout newlines to headings, bullets and code.
        // Insert subsequent text before those newlines and inherit its style.
        let chars = storage.mutableString
        var end = storage.length
        while end > stableLength && chars.character(at: end-1) == 10 { end -= 1 }
        if inFence && linePrefix != "```" && !pending.isEmpty && !pending.hasSuffix("`") {
            let endOfCode = storage.length - 2
            if endOfCode > stableLength, !(pending.hasSuffix("\n") && chars.character(at: endOfCode-1) == 32),
               let _ = storage.attribute(.backgroundColor, at: endOfCode-1, effectiveRange: nil),
               !pending.hasSuffix("\n") || !pending.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("```") {
                visibleEnd = endOfCode; fastAttributes = replacement.attributes(at: endOfCode-1-replacementOrigin, effectiveRange: nil)
            }
        } else if !inFence, end > stableLength, let last = pending.last, !last.isWhitespace, !"*`|#".contains(last),
                  let displayed = UnicodeScalar(UInt32(chars.character(at: end-1))), String(last).hasSuffix(String(displayed)) {
            // "-" and "1." are ordinary text only until a space and a body
            // arrive. Do not freeze their attributes across that transition.
            if !ordinaryLine && (last == "-" || last == ".") { return }
            // NSTextStorage substitutes fonts for individual glyphs. Inherit
            // the renderer's font so later Latin text keeps the intended face.
            visibleEnd = end; fastAttributes = replacement.attributes(at: end-1-replacementOrigin, effectiveRange: nil)
            plainParagraphTail = end == storage.length && fastAttributes?[.font] as? NSFont == AgentTheme.Font.body && !tableCandidate
        }
    }
}
