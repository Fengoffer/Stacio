import AppKit
import MetalKit
import SwiftTerm
import XCTest
@testable import StacioApp

@MainActor
final class TerminalGutterAbsoluteLineTests: XCTestCase {
    func testEditorNumbersEntireAlternateScreenAcrossCursorMovesAndResize() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let terminal = view.getTerminal()
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        terminal.resize(cols: 160, rows: 50)
        view.feed(text: "shell\r\n$ vim sample.yaml\r\n")
        gutter.apply(settings: AppSettings(terminalLineNumbersEnabled: true), terminalView: view)
        let shell = gutter.visibleTextForTesting
        view.feed(text: "\u{1B}[?1049h\u{1B}[H\u{1B}[2Jfirst\u{1B}[47;1Hlast\u{1B}[H")
        XCTAssertTrue(terminal.isCurrentBufferAlternate)
        for row in [1, 8, 10, 28, 46, 47, 38, 20, 1] {
            view.feed(text: "\u{1B}[\(row);1H")
            gutter.refresh(from: view)
            XCTAssertEqual(lineNumbers(gutter), Array(1...50), "cursor at row \(row)")
            XCTAssertEqual(gutter.highlightedRow, row - 1)
        }
        view.feed(text: "\u{1B}[?25l\u{1B}[50;1H")
        gutter.refresh(from: view)
        XCTAssertNil(gutter.highlightedRow)
        XCTAssertEqual(lineNumbers(gutter), Array(1...50))
        terminal.resize(cols: 80, rows: 17)
        view.feed(text: "\u{1B}[2J\u{1B}[H\u{1B}[?25h")
        gutter.refresh(from: view)
        XCTAssertEqual(lineNumbers(gutter), Array(1...17))
        XCTAssertEqual(gutter.highlightedRow, 0)
        terminal.resize(cols: 160, rows: 50)
        view.feed(text: "\u{1B}[?1049l")
        gutter.refresh(from: view)
        XCTAssertEqual(gutter.visibleTextForTesting, shell)
        XCTAssertEqual(gutter.highlightedRow, 2)
    }

    func testCursorReturningAboveContentRetainsNumbersWithoutFillingUnusedShellRows() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        view.feed(text: "\u{1B}[8;1Hlower\u{1B}[H")
        gutter.apply(settings: AppSettings(terminalLineNumbersEnabled: true), terminalView: view)
        XCTAssertEqual(lineNumbers(gutter), Array(1...8))
        view.feed(text: "\u{1B}[2J\u{1B}[H$ ")
        gutter.refresh(from: view)
        XCTAssertEqual(lineNumbers(gutter), [1])
    }

    func testGutterHighlightsOnlyTheVisibleCursorWhenScrollingHistory() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        let terminal = view.getTerminal()
        terminal.resize(cols: 60, rows: 10)
        view.feed(text: (1...30).map { "line \($0)" }.joined(separator: "\r\n") + "\u{1B}[4;1H")
        gutter.apply(settings: AppSettings(terminalLineNumbersEnabled: true), terminalView: view)
        XCTAssertEqual(lineNumbers(gutter), Array(21...30))
        XCTAssertEqual(gutter.highlightedRow, 3)
        view.scrollTo(row: 18)
        gutter.refresh(from: view)
        XCTAssertEqual(gutter.highlightedRow, 5)
        view.scrollTo(row: 0)
        gutter.refresh(from: view)
        XCTAssertNil(gutter.highlightedRow)
        view.scrollTo(row: 20)
        gutter.refresh(from: view)
        XCTAssertEqual(gutter.highlightedRow, 3)
    }

    func testEditorMovingCursorKeepsTimestampsAndRespectsDisabledNumbers() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        var settings = AppSettings(
            terminalLineNumbersEnabled: true,
            terminalTimestampsEnabled: true,
            terminalTimestampMillisecondsEnabled: true
        )
        let start = Date(timeIntervalSince1970: 100)
        view.feed(text: "\u{1B}[?1049h\u{1B}[Hfirst\u{1B}[9;1Hlast")
        gutter.apply(settings: settings, terminalView: view, date: start)
        let labels = gutter.visibleTextForTesting
        XCTAssertEqual(gutter.highlightedRow, 8)
        view.feed(text: "\u{1B}[H")
        gutter.refresh(from: view, date: start.addingTimeInterval(30))
        XCTAssertEqual(gutter.highlightedRow, 0)
        XCTAssertEqual(gutter.visibleTextForTesting, labels)
        settings.terminalTimestampsEnabled = false
        gutter.apply(settings: settings, terminalView: view, date: start.addingTimeInterval(31))
        XCTAssertEqual(lineNumbers(gutter), Array(1...view.getTerminal().getDims().rows))
        settings.terminalTimestampsEnabled = true
        gutter.apply(settings: settings, terminalView: view, date: start.addingTimeInterval(32))
        XCTAssertEqual(gutter.visibleTextForTesting, labels)
        settings.terminalLineNumbersEnabled = false
        gutter.apply(settings: settings, terminalView: view)
        XCTAssertNil(gutter.highlightedRow)
        XCTAssertTrue(gutter.visibleTextForTesting.split(separator: "\n").allSatisfy { $0.hasSuffix(".000]") })
        settings.terminalTimestampsEnabled = false
        gutter.apply(settings: settings, terminalView: view)
        XCTAssertNil(gutter.highlightedRow)
        XCTAssertTrue(gutter.isHidden)
        XCTAssertEqual(gutter.visibleTextForTesting, "")
    }

    func testLightTerminalNumbersRemainReadableWhenGutterAppearanceChanges() throws {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        var settings = AppSettings(terminalLineNumbersEnabled: true)
        settings.terminalTheme = .light
        gutter.appearance = NSAppearance(named: .aqua)
        view.feed(text: "\u{1B}[?1049h\u{1B}[H")
        gutter.apply(settings: settings, terminalView: view)
        XCTAssertEqual(gutter.highlightedNumberColor, StacioDesignSystem.resolvedColor(
            StacioDesignSystem.theme.accentColor, for: gutter
        ))

        gutter.appearance = NSAppearance(named: .darkAqua)
        let number = try XCTUnwrap(gutter.lineInfoColorForTesting?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(gutter.highlightedNumberColor, StacioDesignSystem.resolvedColor(
            StacioDesignSystem.theme.accentColor, for: gutter
        ))
        XCTAssertGreaterThan(number.brightnessComponent, 0.45)
    }

    func testGutterWaitsForSynchronizedOutputToCommit() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        let settings = AppSettings(terminalLineNumbersEnabled: true, terminalTimestampsEnabled: true)
        let start = Date(timeIntervalSince1970: 100)
        view.feed(text: "\u{1B}[?1049h\u{1B}[2;1Hbefore")
        gutter.apply(settings: settings, terminalView: view, date: start)
        let before = gutter.visibleTextForTesting
        XCTAssertEqual(gutter.highlightedRow, 1)

        view.feed(text: "\u{1B}[?2026h\u{1B}[9;1Hafter")
        gutter.refresh(from: view, date: start.addingTimeInterval(10))
        XCTAssertEqual(gutter.highlightedRow, 1)
        XCTAssertEqual(gutter.visibleTextForTesting, before)
        view.feed(text: "\u{1B}[?25l")
        gutter.apply(settings: settings, terminalView: view, date: start.addingTimeInterval(11))
        XCTAssertEqual(gutter.highlightedRow, 1)
        view.feed(text: "\u{1B}[?25h\u{1B}[?2026l")
        gutter.refresh(from: view, date: start.addingTimeInterval(20))
        XCTAssertEqual(gutter.highlightedRow, 8)
        XCTAssertNotEqual(gutter.visibleTextForTesting, before)
    }

    func testEditorWithoutAlternateScreenRetainsEmptyBottomRowsUntilExit() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        let terminal = view.getTerminal()
        terminal.resize(cols: 58, rows: 12)
        view.feed(text: (1...30).map { "line \($0)" }.joined(separator: "\r\n"))
        gutter.apply(settings: AppSettings(terminalLineNumbersEnabled: true), terminalView: view)
        XCTAssertEqual(lineNumbers(gutter), Array(19...30))
        // A shell line editor may enable application keys without managing the screen.
        view.feed(text: "\u{1B}[?1h\u{1B}=\u{1B}[H\u{1B}[2J$ ")
        gutter.refresh(from: view)
        XCTAssertEqual(lineNumbers(gutter), [19])
        view.feed(text: "\u{1B}[1;12r\u{1B}[H\u{1B}[2Jfirst\u{1B}[12;1Hmessage\u{1B}[H")
        XCTAssertFalse(terminal.isCurrentBufferAlternate)
        for sequence in ["\u{1B}[8;1H", "\u{1B}[12;1H\u{1B}[K\u{1B}[H", "\u{1B}[2J\u{1B}[H"] {
            view.feed(text: sequence)
            gutter.refresh(from: view)
            XCTAssertEqual(lineNumbers(gutter), Array(1...12))
            XCTAssertEqual(gutter.highlightedRow, terminal.getCursorLocation().y)
        }
        view.scrollTo(row: 0)
        gutter.refresh(from: view)
        XCTAssertEqual(lineNumbers(gutter), Array(1...12))
        XCTAssertNil(gutter.highlightedRow)
        view.scrollTo(row: 18)
        view.feed(text: "\u{1B}[?1l\u{1B}>\u{1B}[H$ ")
        gutter.refresh(from: view)
        XCTAssertEqual(lineNumbers(gutter), [19])
        view.feed(text: "\u{1B}[?1h\u{1B}=")
        gutter.refresh(from: view)
        XCTAssertEqual(lineNumbers(gutter), [19])
    }

    func testClearingTemporaryOutputPreservesOtherTimestampsAndDatesRewrittenRows() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        let start = Date(timeIntervalSince1970: 100)
        view.feed(text: "permanent\r\nkept\r\n$ ")
        gutter.apply(settings: AppSettings(terminalTimestampsEnabled: true), terminalView: view, date: start)
        let original = gutter.visibleTextForTesting
        let hint = "\u{1B}[6;1Hsuggestion\u{1B}[3;3H"
        view.feed(text: hint)
        gutter.refresh(from: view, date: start.addingTimeInterval(10))
        let previous = gutter.visibleTextForTesting.components(separatedBy: "\n").last
        view.feed(text: "\u{1B}[J")
        gutter.refresh(from: view, date: start.addingTimeInterval(20))
        XCTAssertEqual(gutter.visibleTextForTesting, original)
        view.feed(text: hint)
        gutter.refresh(from: view, date: start.addingTimeInterval(30))
        XCTAssertNotEqual(gutter.visibleTextForTesting.components(separatedBy: "\n").last, previous)
        XCTAssertTrue(gutter.visibleTextForTesting.hasPrefix(original))
    }

    func testEmptyEditorRowsHaveNumbersButNoInventedTimestamps() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        var settings = AppSettings(terminalLineNumbersEnabled: false, terminalTimestampsEnabled: true)
        view.getTerminal().resize(cols: 48, rows: 12)
        view.feed(text: "\u{1B}[?1049h\u{1B}[H\u{1B}[2J")
        gutter.apply(settings: settings, terminalView: view)
        XCTAssertEqual(gutter.visibleTextForTesting, "")
        view.feed(text: "\u{1B}[2;1H     \u{1B}[4;1Honly output\u{1B}[H")
        gutter.refresh(from: view)
        XCTAssertEqual(gutter.visibleTextForTesting.split(separator: "\n").count, 1)
        XCTAssertTrue(gutter.visibleTextForTesting.hasPrefix("\n\n\n["))
        settings.terminalLineNumbersEnabled = true
        gutter.apply(settings: settings, terminalView: view)
        let labels = gutter.visibleTextForTesting.components(separatedBy: "\n")
        XCTAssertEqual(labels.count, 12)
        XCTAssertEqual(labels.filter { $0.contains("[") }.count, 1)
        XCTAssertEqual(labels.last, "12")
        XCTAssertTrue(labels[3].hasPrefix("["))
    }

    func testHighlightedNumberUsesStacioAccentForEveryTerminalTheme() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        var settings = AppSettings(terminalLineNumbersEnabled: true)
        view.feed(text: "\u{1B}[?1049h\u{1B}[H")
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            gutter.appearance = NSAppearance(named: appearance)
            for theme in [TerminalThemePreference.system, .light, .dark, .custom] {
                settings.terminalTheme = theme
                settings.customTerminalTheme = .solarizedLight
                gutter.apply(settings: settings, terminalView: view)
                XCTAssertEqual(gutter.highlightedNumberColor, StacioDesignSystem.resolvedColor(
                    StacioDesignSystem.theme.accentColor, for: gutter
                ))
            }
        }
    }

    func testGutterReservesWidthForBoldDigitsWithoutChangingWidthWhenCursorMoves() {
        var settings = AppSettings(terminalLineNumbersEnabled: true)
        settings.terminalFontFamily = .system
        settings.terminalCustomFontName = "Gill Sans"
        settings.terminalFontSize = 16
        let font = TerminalAppearanceApplier.font(for: settings)
        let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        let extraDigitWidth = ("888888" as NSString).size(withAttributes: [.font: bold]).width
        let small = TerminalLineInfoGutterView.preferredWidth(for: settings, rows: 24, maximumLineNumber: 88)
        let large = TerminalLineInfoGutterView.preferredWidth(for: settings, rows: 24, maximumLineNumber: 88_888_888)
        XCTAssertGreaterThanOrEqual(large - small + 1, extraDigitWidth)

        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        settings.terminalTimestampsEnabled = true
        view.feed(text: "\u{1B}[?1049h\u{1B}[8;1Hsample")
        gutter.apply(settings: settings, terminalView: view)
        let width = gutter.preferredWidthForTesting
        view.feed(text: "\u{1B}[10;1H")
        gutter.refresh(from: view)
        XCTAssertEqual(gutter.highlightedRow, 9)
        XCTAssertEqual(gutter.preferredWidthForTesting, width)
    }

    func testLeavingAlternateScreenRestoresShellTimestamps() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        let settings = AppSettings(terminalLineNumbersEnabled: true, terminalTimestampsEnabled: true)
        let start = Date(timeIntervalSince1970: 100)
        view.feed(text: "first\r\nsecond\r\n$ vim sample")
        gutter.apply(settings: settings, terminalView: view, date: start)
        let shell = gutter.visibleTextForTesting
        view.feed(text: "\u{1B}[?1049h\u{1B}[2J\u{1B}[Hfirst")
        gutter.refresh(from: view, date: start.addingTimeInterval(10))
        XCTAssertNotEqual(gutter.visibleTextForTesting.split(separator: "\n").first, shell.split(separator: "\n").first)
        view.feed(text: "\u{1B}[?1049l")
        gutter.refresh(from: view, date: start.addingTimeInterval(20))
        XCTAssertEqual(gutter.visibleTextForTesting, shell)
    }

    func testClearingScrollbackRenumbersSurvivingRowsWithoutReusingOldTimestamps() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        let settings = AppSettings(terminalLineNumbersEnabled: true, terminalTimestampsEnabled: true)
        let start = Date(timeIntervalSince1970: 100)
        view.getTerminal().resize(cols: 58, rows: 12)
        view.feed(text: "same")
        gutter.apply(settings: settings, terminalView: view, date: start)
        let initialWidth = gutter.preferredWidthForTesting
        view.feed(text: String(repeating: "\r\nsame", count: 119))
        gutter.refresh(from: view, date: start.addingTimeInterval(10))
        let before = gutter.visibleTextForTesting.split(separator: "\n").map { $0.prefix(10) }
        XCTAssertGreaterThan(gutter.preferredWidthForTesting, initialWidth)
        view.feed(text: "\u{1B}[3J")
        gutter.refresh(from: view, date: start.addingTimeInterval(20))
        let after = gutter.visibleTextForTesting.split(separator: "\n")
        XCTAssertEqual(after.map { $0.prefix(10) }, before)
        XCTAssertEqual(after.compactMap { $0.split(separator: " ").last.flatMap { Int($0) } }, Array(1...12))
        XCTAssertEqual(gutter.preferredWidthForTesting, initialWidth)
        view.getTerminal().resize(cols: 61, rows: 12)
        gutter.refresh(from: view, date: start.addingTimeInterval(30))
        XCTAssertEqual(gutter.visibleTextForTesting.split(separator: "\n"), after)
    }

    func testGutterSettingsApplyDuringSynchronizedOutputWithoutReadingPendingRows() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        var settings = AppSettings(terminalLineNumbersEnabled: true, terminalTimestampsEnabled: true)
        view.feed(text: "first")
        gutter.apply(settings: settings, terminalView: view)
        let timestamp = String(gutter.visibleTextForTesting.prefix(10))
        view.feed(text: "\u{1B}[?2026h\u{1B}[9;1Hpending")
        settings.terminalLineNumbersEnabled = false
        gutter.apply(settings: settings, terminalView: view)
        XCTAssertNil(gutter.highlightedRow)
        XCTAssertEqual(gutter.visibleTextForTesting, timestamp)
        settings.terminalTimestampsEnabled = false
        gutter.apply(settings: settings, terminalView: view)
        XCTAssertTrue(gutter.isHidden)
        settings.terminalLineNumbersEnabled = true
        gutter.apply(settings: settings, terminalView: view)
        XCTAssertGreaterThan(gutter.preferredWidthForTesting, 0)
        XCTAssertNil(gutter.highlightedRow)
        view.feed(text: "\u{1B}[?2026l")
        gutter.refresh(from: view)
        XCTAssertEqual(gutter.highlightedRow, 8)
        XCTAssertEqual(lineNumbers(gutter), Array(1...9))
    }

    func testHistoryKeepsOutputDatesBeyondThreeThousandRowsAndAcrossEditorSwitches() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        let terminal = view.getTerminal()
        terminal.resize(cols: 50, rows: 12)
        terminal.changeHistorySize(4_000)
        let start = Date(timeIntervalSince1970: 100)
        view.feed(text: (1...12).map { "row \($0)" }.joined(separator: "\r\n"))
        gutter.apply(settings: AppSettings(terminalTimestampsEnabled: true), terminalView: view, date: start)
        let first = gutter.visibleTextForTesting
        for i in 1...270 {
            view.feed(text: String(repeating: "\r\nnext", count: 12))
            gutter.refresh(from: view, date: start.addingTimeInterval(Double(i)))
        }
        let last = gutter.visibleTextForTesting
        view.feed(text: "\u{1B}[?1049h\u{1B}[HVim")
        gutter.refresh(from: view, date: start.addingTimeInterval(280))
        view.feed(text: "\u{1B}[?1049l")
        for top in [0, 36, 24, 12, 0, terminal.screenStartRow] {
            view.scrollTo(row: top)
            gutter.refresh(from: view, date: start.addingTimeInterval(300))
            if top == 0 { XCTAssertEqual(gutter.visibleTextForTesting, first) }
            if top == terminal.screenStartRow { XCTAssertEqual(gutter.visibleTextForTesting, last) }
        }
    }

    func testBatchScrollingPastTheViewportUsesOutputTimeEvenWhenReadingHistoryLater() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        let terminal = view.getTerminal()
        terminal.resize(cols: 50, rows: 10)
        terminal.changeHistorySize(100)
        let start = Date(timeIntervalSince1970: 100)
        gutter.apply(settings: AppSettings(terminalTimestampsEnabled: true), terminalView: view, date: start)
        view.feed(text: (1...40).map { "row \($0)" }.joined(separator: "\r\n"))
        gutter.refresh(from: view, date: start.addingTimeInterval(10))
        let firstBatch = gutter.visibleTextForTesting
        view.scrollTo(row: 0)
        gutter.refresh(from: view, date: start.addingTimeInterval(20))
        XCTAssertEqual(gutter.visibleTextForTesting, firstBatch)
        view.feed(text: String(repeating: "\r\nnext", count: 25))
        gutter.refresh(from: view, date: start.addingTimeInterval(30))
        view.scrollTo(row: terminal.screenStartRow)
        gutter.refresh(from: view, date: start.addingTimeInterval(40))
        let secondBatch = gutter.visibleTextForTesting
        XCTAssertNotEqual(secondBatch, firstBatch)
        view.scrollTo(row: 40)
        gutter.refresh(from: view, date: start.addingTimeInterval(50))
        XCTAssertEqual(gutter.visibleTextForTesting, secondBatch)
        view.scrollTo(row: 10)
        gutter.refresh(from: view, date: start.addingTimeInterval(60))
        XCTAssertEqual(gutter.visibleTextForTesting, firstBatch)
    }

    func testRecyclingIdenticalRowsAssignsFreshTimestampsWithoutChangingSurvivors() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        view.getTerminal().resize(cols: 50, rows: 5)
        view.getTerminal().changeHistorySize(2)
        let start = Date(timeIntervalSince1970: 100)
        gutter.apply(settings: AppSettings(terminalTimestampsEnabled: true), terminalView: view, date: start)
        var previous: [Substring] = []
        for i in 0..<32 {
            view.feed(text: (i == 0 ? "" : "\r\n") + "same")
            gutter.refresh(from: view, date: start.addingTimeInterval(Double(i)))
            let current = gutter.visibleTextForTesting.split(separator: "\n")
            XCTAssertEqual(current.count, min(5, i + 1))
            XCTAssertEqual(current.dropLast(), previous.suffix(4))
            XCTAssertFalse(previous.contains(current.last ?? ""))
            previous = current
        }
    }

    func testAppearanceChangesKeepEditorModeAndRespectHiddenCursor() {
        for alternate in [false, true] {
            let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 780, height: 420))
            let gutter = TerminalLineInfoGutterView(frame: .zero)
            let terminal = view.getTerminal()
            var settings = AppSettings(terminalLineNumbersEnabled: true)
            settings.terminalHardwareAccelerationEnabled = false
            TerminalAppearanceApplier.apply(settings: settings, to: view)
            view.feed(text: (1...150).map { "row \($0)" }.joined(separator: "\r\n"))
            if alternate { view.feed(text: "\u{1B}[?1049h") }
            view.feed(text: "\u{1B}[?1h\u{1B}[1;\(terminal.getDims().rows)r\u{1B}[H\u{1B}[2Jfirst\u{1B}[7;1H\u{1B}[?25l")
            gutter.apply(settings: settings, terminalView: view)
            for size in [settings.terminalFontSize, 21, 15] {
                settings.terminalFontSize = size
                settings.terminalTimestampsEnabled.toggle()
                TerminalAppearanceApplier.apply(settings: settings, to: view)
                gutter.apply(settings: settings, terminalView: view)
                XCTAssertTrue(terminal.applicationCursor)
                XCTAssertTrue(terminal.cursorHidden)
                XCTAssertNil(gutter.highlightedRow)
                XCTAssertEqual(gutter.lineInfoLabelCountForTesting, terminal.getDims().rows)
                XCTAssertEqual(gutter.lineInfoRowHeightForTesting, view.caretFrame.height, accuracy: 0.1)
            }
            view.feed(text: "\u{1B}[?25h\u{1B}[3;1H")
            gutter.refresh(from: view)
            XCTAssertEqual(gutter.highlightedRow, 2)
            terminal.softReset()
            XCTAssertFalse(terminal.applicationCursor)
            if !alternate { XCTAssertFalse(terminal.isFullScreenApplication) }
        }
    }

    func testLegacyEditorWithNoModeSwitchTracksStatusLineRedrawAndReturnToShell() {
        for clear in ["\u{1B}[H\u{1B}[J", "\u{1B}[H\u{1B}[2J"] {
            let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
            let gutter = TerminalLineInfoGutterView(frame: .zero)
            let terminal = view.getTerminal()
            terminal.resize(cols: 58, rows: 12)
            view.feed(text: (1...30).map { "line \($0)" }.joined(separator: "\r\n"))
            gutter.apply(settings: AppSettings(terminalLineNumbersEnabled: true), terminalView: view)
            let bottom = "\u{1B}[12;1H"
            let top = "\u{1B}[H"
            // TERM=ansi and TERM=linux can address a status line without DECCKM or an alternate buffer.
            let status = bottom + "status\u{1B}[2;1H"
            // Without a filename or with shortmess+=F, Vim only probes glyph widths.
            let probe = "\u{1B}[2;1H▽\u{1B}[6n\u{1B}[2;1H  "
            let quit = bottom + ":q!\r" + bottom + "\u{1B}[K" + bottom
            for (entry, exit) in [(status, quit), (status, bottom + bottom), (probe, bottom + bottom)] {
                let start = clear + entry + top + "first\u{1B}[8;1H"
                for sequence in [start, bottom + "\u{1B}[K" + bottom, ":", bottom + "\u{1B}[K" + top, clear + top + "first"] {
                    // Terminal escape sequences may be split across reads.
                    for byte in sequence.utf8 { view.feed(byteArray: [byte]) }
                    gutter.refresh(from: view)
                    XCTAssertEqual(lineNumbers(gutter), Array(1...12))
                    XCTAssertEqual(gutter.highlightedRow, terminal.getCursorLocation().y)
                }
                view.feed(text: exit)
                gutter.refresh(from: view)
                XCTAssertEqual(lineNumbers(gutter), Array(19...30))
                view.feed(text: "$ ")
                gutter.refresh(from: view)
                XCTAssertEqual(lineNumbers(gutter), Array(19...30))
            }
            for sequence in [clear + "$ ", bottom + "prompt" + top, clear + bottom + top,
                             clear + "\u{1B}[8;1Hprogress" + top, clear + "\u{1B}[2;1Hprogress\u{1B}[6n" + top] {
                view.feed(text: sequence)
                gutter.refresh(from: view)
                XCTAssertEqual(lineNumbers(gutter).first, 19)
            }
        }
    }

    func testLocalOutputRefreshesGutterOncePerBatchAndImmediatelyOnManualScroll() {
        let view = StacioLocalTerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let terminal = view.getTerminal()
        terminal.resize(cols: 58, rows: 12)
        terminal.changeHistorySize(1_000)
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        gutter.apply(settings: AppSettings(terminalLineNumbersEnabled: true), terminalView: view)
        var updates = 0
        view.onSearchViewportChanged = { [weak view] in
            guard let view else { return }
            updates += 1
            gutter.refresh(from: view)
        }
        let output = (1...750).map { "line \($0)" }.joined(separator: "\r\n")
        view.dataReceived(slice: ArraySlice(output.utf8))
        XCTAssertTrue(waitUntil { updates > 0 })
        XCTAssertEqual(updates, 1)
        XCTAssertEqual(lineNumbers(gutter), Array(739...750))
        view.scrollTo(row: 0)
        XCTAssertEqual(updates, 2)
        XCTAssertEqual(lineNumbers(gutter), Array(1...12))
        XCTAssertNil(gutter.highlightedRow)
        view.scrollTo(row: 738)
        view.dataReceived(slice: ArraySlice("\u{1B}[?1049h\u{1B}[Hfirst\u{1B}[4;1H".utf8))
        XCTAssertTrue(waitUntil { gutter.highlightedRow == 3 })
        XCTAssertEqual(lineNumbers(gutter), Array(1...12))
    }

    func testResizingKeepsDatesForUnseenHistoryAndRowsThatLeaveTheViewport() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let terminal = view.getTerminal()
        terminal.resize(cols: 50, rows: 10)
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        let start = Date(timeIntervalSince1970: 100)
        view.feed(text: (1...40).map { "row \($0)" }.joined(separator: "\r\n"))
        gutter.apply(settings: AppSettings(terminalTimestampsEnabled: true), terminalView: view, date: start)
        let expected = Array(gutter.visibleTextForTesting.split(separator: "\n").prefix(6))
        XCTAssertEqual(expected.count, 6)
        terminal.resize(cols: 80, rows: 6)
        gutter.refresh(from: view, date: start.addingTimeInterval(30))
        for row in [0, 10, 30, 34] {
            view.scrollTo(row: row)
            gutter.refresh(from: view, date: start.addingTimeInterval(60))
            XCTAssertEqual(gutter.visibleTextForTesting.split(separator: "\n"), expected, "row \(row)")
        }
    }

    func testMetalPresentationTracksVisibleEditorNumbersOnly() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        let settings = AppSettings(terminalLineNumbersEnabled: true)
        do {
            try view.setUseMetal(true)
        } catch MetalError.shaderSourceMissing {
            throw XCTSkip("SwiftTerm Metal shaders are missing from this test bundle")
        }
        let metal = try XCTUnwrap(view.subviews.compactMap { $0 as? MTKView }.first)
        gutter.apply(settings: settings, terminalView: view)
        XCTAssertFalse(metal.presentsWithTransaction)
        view.feed(text: "\u{1B}[?1049h\u{1B}[8;1H")
        gutter.refresh(from: view)
        XCTAssertTrue(metal.presentsWithTransaction)
        gutter.apply(settings: AppSettings(terminalTimestampsEnabled: true), terminalView: view)
        XCTAssertFalse(metal.presentsWithTransaction)
        gutter.apply(settings: settings, terminalView: view)
        XCTAssertTrue(metal.presentsWithTransaction)
        view.feed(text: "\u{1B}[?1049l")
        gutter.refresh(from: view)
        XCTAssertFalse(metal.presentsWithTransaction)
    }

    func testClearingAndRefillingScrollbackInOneBatchRecordsTimeBeforeHistoryIsRead() {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let terminal = view.getTerminal()
        terminal.resize(cols: 50, rows: 10)
        terminal.changeHistorySize(50)
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        let start = Date(timeIntervalSince1970: 100)
        view.feed(text: (1...39).map { "old \($0)" }.joined(separator: "\r\n"))
        gutter.apply(settings: AppSettings(terminalTimestampsEnabled: true), terminalView: view, date: start)
        for batch in [29, 20, 41] {
            let date = start.addingTimeInterval(Double(batch))
            view.feed(text: "\u{1B}[3J" + String(repeating: "\r\nnew", count: batch))
            gutter.refresh(from: view, date: date)
            let output = gutter.visibleTextForTesting
            XCTAssertEqual(output.split(separator: "\n").count, 10)
            view.scrollTo(row: 10)
            gutter.refresh(from: view, date: date.addingTimeInterval(50))
            XCTAssertEqual(gutter.visibleTextForTesting, output)
            view.scrollTo(row: terminal.screenStartRow)
        }
    }

    private func lineNumbers(_ gutter: TerminalLineInfoGutterView) -> [Int] {
        gutter.visibleTextForTesting.split(separator: "\n").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    func testLocalGutterUsesAbsoluteBufferLineAfterViewportScrolls() {
        let suiteName = "StacioAbsoluteLocalGutter-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = AppSettingsStore(defaults: defaults)
        settingsStore.update { settings in
            settings.terminalLineNumbersEnabled = true
            settings.terminalTimestampsEnabled = false
        }
        let controller = TerminalPaneViewController(
            runtimeID: "term_absolute_local",
            shellPath: "/bin/zsh",
            eventSink: AbsoluteLineNoopTerminalEventSink(),
            settingsStore: settingsStore,
            autoStartProcess: false
        )

        controller.loadView()
        controller.view.setFrameSize(NSSize(width: 900, height: 520))
        controller.terminalView.setFrameSize(NSSize(width: 740, height: 420))
        let output = (1...750).map { "line \($0)" }.joined(separator: "\r\n")
        controller.terminalView.dataReceived(slice: ArraySlice(Array(output.utf8)))

        XCTAssertTrue(waitUntil {
            controller.lineInfoGutterVisibleTextForTesting
                .split(separator: "\n")
                .last?
                .trimmingCharacters(in: .whitespaces) == "750"
        })

        let lines = controller.lineInfoGutterVisibleTextForTesting
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(lines.last?.trimmingCharacters(in: .whitespaces), "750")
        XCTAssertGreaterThan(
            controller.lineInfoGutterPreferredWidthForTesting,
            TerminalLineInfoGutterView.preferredWidth(for: settingsStore.snapshot(), rows: 50)
        )
        let widthAtBottom = controller.lineInfoGutterPreferredWidthForTesting

        controller.terminalView.scrollTo(row: 0)
        XCTAssertEqual(controller.terminalView.getTerminal().getTopVisibleRow(), 0)
        XCTAssertTrue(waitUntil {
            controller.lineInfoGutterVisibleTextForTesting
                .split(separator: "\n")
                .first?
                .trimmingCharacters(in: .whitespaces) == "1"
        }, controller.lineInfoGutterVisibleTextForTesting)
        XCTAssertEqual(controller.lineInfoGutterPreferredWidthForTesting, widthAtBottom)
    }

    func testRemoteGutterUsesAbsoluteBufferLineAfterViewportScrolls() {
        let suiteName = "StacioAbsoluteRemoteGutter-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = AppSettingsStore(defaults: defaults)
        settingsStore.update { settings in
            settings.terminalLineNumbersEnabled = true
            settings.terminalTimestampsEnabled = false
        }
        let controller = RemoteTerminalPaneViewController(
            runtimeID: "term_absolute_remote",
            title: "remote",
            eventSink: AbsoluteLineNoopTerminalEventSink(),
            settingsStore: settingsStore,
            startsPollingAutomatically: false
        )

        controller.loadView()
        controller.view.setFrameSize(NSSize(width: 900, height: 520))
        controller.terminalView.setFrameSize(NSSize(width: 740, height: 420))
        let output = (1...750).map { "line \($0)" }.joined(separator: "\r\n")
        controller.feedRemoteOutput(Array(output.utf8))

        XCTAssertTrue(waitUntil {
            controller.lineInfoGutterVisibleTextForTesting
                .split(separator: "\n")
                .last?
                .trimmingCharacters(in: .whitespaces) == "750"
        })

        let lines = controller.lineInfoGutterVisibleTextForTesting
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(lines.last?.trimmingCharacters(in: .whitespaces), "750")
        XCTAssertGreaterThan(
            controller.lineInfoGutterPreferredWidthForTesting,
            TerminalLineInfoGutterView.preferredWidth(for: settingsStore.snapshot(), rows: 50)
        )
        let widthAtBottom = controller.lineInfoGutterPreferredWidthForTesting

        controller.terminalView.scrollTo(row: 0)
        XCTAssertTrue(waitUntil {
            controller.lineInfoGutterVisibleTextForTesting
                .split(separator: "\n")
                .first?
                .trimmingCharacters(in: .whitespaces) == "1"
        })
        XCTAssertEqual(controller.lineInfoGutterPreferredWidthForTesting, widthAtBottom)
    }

    func testGutterIncludesRenderedBlankRowsThroughCursor() {
        let settings = AppSettings(terminalLineNumbersEnabled: true)
        let terminalView = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)

        terminalView.feed(byteArray: ArraySlice("first\r\n\r\n".utf8))
        gutter.apply(settings: settings, terminalView: terminalView)

        XCTAssertEqual(gutter.visibleTextForTesting.components(separatedBy: "\n").count, 3)
        XCTAssertEqual(gutter.visibleTextForTesting.components(separatedBy: "\n").last, " 3")
    }

    func testGutterRemainsVisibleAfterClearingPreviouslyRenderedOutput() {
        let settings = AppSettings(terminalLineNumbersEnabled: true)
        let terminalView = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)

        terminalView.feed(byteArray: ArraySlice("first".utf8))
        gutter.apply(settings: settings, terminalView: terminalView)
        terminalView.feed(byteArray: ArraySlice("\u{1B}[2J\u{1B}[H".utf8))
        gutter.refresh(from: terminalView)

        XCTAssertEqual(gutter.visibleTextForTesting.trimmingCharacters(in: .whitespaces), "1")
    }

    func testGutterLeavesWrappedContinuationRowsUnnumbered() {
        let settings = AppSettings(terminalLineNumbersEnabled: true)
        let terminalView = TerminalView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        let columns = terminalView.getTerminal().getDims().cols

        terminalView.feed(byteArray: ArraySlice(String(repeating: "x", count: columns + 1).utf8))
        gutter.apply(settings: settings, terminalView: terminalView)

        let rows = gutter.visibleTextForTesting.components(separatedBy: "\n")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].trimmingCharacters(in: .whitespaces), "1")
        XCTAssertEqual(rows[1], "")
        XCTAssertEqual(gutter.highlightedRow, 0)

        terminalView.feed(text: "\u{1B}[?1049h\u{1B}[H" + String(repeating: "x", count: columns + 1))
        gutter.refresh(from: terminalView)
        XCTAssertEqual(terminalView.getTerminal().getLine(row: 1)?.isWrapped, true)
        XCTAssertEqual(lineNumbers(gutter), Array(1...terminalView.getTerminal().getDims().rows))
        XCTAssertEqual(gutter.highlightedRow, 1)
    }

    func testGutterUsesAbsoluteLineAfterScrollbackTrims() {
        let settings = AppSettings(terminalLineNumbersEnabled: true)
        let terminalView = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)
        terminalView.getTerminal().changeHistorySize(5)

        let output = (1...100).map { "line \($0)" }.joined(separator: "\r\n")
        terminalView.feed(byteArray: ArraySlice(output.utf8))
        gutter.apply(settings: settings, terminalView: terminalView)

        XCTAssertGreaterThan(terminalView.getTerminal().buffer.totalLinesTrimmed, 0)
        XCTAssertEqual(gutter.highlightedRow, terminalView.getTerminal().getDims().rows - 1)
        XCTAssertEqual(
            gutter.visibleTextForTesting
                .split(separator: "\n")
                .last?
                .trimmingCharacters(in: .whitespaces),
            "100"
        )
    }

    func testGutterResetsAbsoluteLineCacheAcrossAlternateBuffer() {
        let settings = AppSettings(terminalLineNumbersEnabled: true)
        let terminalView = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)

        terminalView.feed(byteArray: ArraySlice((1...120).map { "line \($0)" }.joined(separator: "\r\n").utf8))
        gutter.apply(settings: settings, terminalView: terminalView)
        XCTAssertEqual(
            gutter.visibleTextForTesting.split(separator: "\n").last?.trimmingCharacters(in: .whitespaces),
            "120"
        )

        terminalView.feed(byteArray: ArraySlice("\u{1B}[?1049halt\r\n".utf8))
        gutter.refresh(from: terminalView)
        XCTAssertTrue(terminalView.getTerminal().isCurrentBufferAlternate)
        XCTAssertNotEqual(
            gutter.visibleTextForTesting.split(separator: "\n").last?.trimmingCharacters(in: .whitespaces),
            "120"
        )
        XCTAssertLessThan(
            gutter.preferredWidthForTesting,
            TerminalLineInfoGutterView.preferredWidth(for: settings, rows: 24, maximumLineNumber: 120)
        )

        terminalView.feed(byteArray: ArraySlice("\u{1B}[?1049l".utf8))
        gutter.refresh(from: terminalView)
        XCTAssertFalse(terminalView.getTerminal().isCurrentBufferAlternate)
        XCTAssertEqual(
            gutter.visibleTextForTesting.split(separator: "\n").last?.trimmingCharacters(in: .whitespaces),
            "120"
        )
    }

    func testGutterResetsAbsoluteLineCacheAfterTerminalReset() {
        let settings = AppSettings(terminalLineNumbersEnabled: true)
        let terminalView = TerminalView(frame: NSRect(x: 0, y: 0, width: 740, height: 420))
        let gutter = TerminalLineInfoGutterView(frame: .zero)

        terminalView.feed(byteArray: ArraySlice((1...120).map { "line \($0)" }.joined(separator: "\r\n").utf8))
        gutter.apply(settings: settings, terminalView: terminalView)
        terminalView.feed(byteArray: ArraySlice("\u{1B}cnew".utf8))
        gutter.refresh(from: terminalView)

        XCTAssertEqual(
            gutter.visibleTextForTesting.split(separator: "\n").last?.trimmingCharacters(in: .whitespaces),
            "1"
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 1,
        condition: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while condition() == false && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }
}

private final class AbsoluteLineNoopTerminalEventSink: TerminalEventSink {
    func terminalDidResize(runtimeID: String, cols: Int, rows: Int) throws {}
    func terminalDidProduceOutput(runtimeID: String, bytes: [UInt8]) throws {}
    func terminalDidReceiveInput(runtimeID: String, bytes: [UInt8]) throws {}
    func terminalDidClose(runtimeID: String) throws {}
}
