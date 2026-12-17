import AppKit
import StacioCoreBindings
import SwiftTerm
import XCTest
@testable import StacioApp

@MainActor
final class TerminalPromptPresentationTests: XCTestCase {
    private final class Sink: TerminalEventSink {
        var inputs: [[UInt8]] = []
        func terminalDidResize(runtimeID: String, cols: Int, rows: Int) throws {}
        func terminalDidProduceOutput(runtimeID: String, bytes: [UInt8]) throws {}
        func terminalDidReceiveInput(runtimeID: String, bytes: [UInt8]) throws { inputs.append(bytes) }
        func terminalDidClose(runtimeID: String) throws {}
    }

    func testPromptInteriorAndControlSequenceSplitsAcrossAllTransports() {
        let table = "+--------------------------+\r\n| No running processes     |\r\n+--------------------------+\r\n"
        let prompt = "root@fixture:~# "
        for kind: RemoteTerminalConnectionKind in [.ssh, .telnet, .serial, .console] {
            for chunks in [
                [table + prompt],
                [table, "root@", "fixture:~# "],
                [table + "\u{1b}]7;file://fixture/", "root\u{7}" + prompt]
            ] {
                let suiteName = "PromptReview-\(UUID().uuidString)"
                let defaults = UserDefaults(suiteName: suiteName)!
                defer { defaults.removePersistentDomain(forName: suiteName) }
                let settings = AppSettingsStore(defaults: defaults)
                settings.update { $0.terminalHighlightLevel = .commandLineEnhanced }
                let controller = RemoteTerminalPaneViewController(
                    runtimeID: "review_fixture", title: "Fixture", connectionKind: kind,
                    eventSink: Sink(), settingsStore: settings, startsPollingAutomatically: false
                )
                controller.loadView()
                let terminal = controller.terminalView.getTerminal()
                terminal.resize(cols: 80, rows: 24)
                for chunk in chunks { controller.feedRemoteOutput(Array(chunk.utf8)) }
                XCTAssertEqual(terminal.getCharData(col: 0, row: 3)?.attribute.bg,
                               .trueColor(red: 213, green: 236, blue: 255),
                               "kind=\(kind) chunks=\(chunks.count)")
                XCTAssertEqual(terminal.buffer.x, prompt.count)
                XCTAssertEqual(terminal.buffer.y, 3)
            }
        }
    }

    func testBootstrapRedrawAfterWrappedPromptMatchesASinglePrompt() {
        for columns in [24, 80] {
            for rows in [3, 24] {
                let prompt = "[root@fixture /srv/" + String(repeating: "segment/", count: 12) + "]# "
                let single = TerminalView(frame: .zero)
                let redrawn = StacioRemoteTerminalView(frame: .zero)
                single.getTerminal().resize(cols: columns, rows: rows)
                redrawn.getTerminal().resize(cols: columns, rows: rows)
                let prefix = "kept output one\r\nkept output two\r\n"
                single.feed(text: prefix + prompt)
                redrawn.feedRemoteOutput(Array((prefix + prompt + TerminalPromptPresentation.redrawMarker + "\u{1b}]7;file://fixture/root\u{1b}\\" + prompt).utf8), applySemanticHighlighting: false)
                let expected = String(decoding: single.getTerminal().getBufferAsData(kind: .active, encoding: .utf8), as: UTF8.self)
                let actual = String(decoding: redrawn.getTerminal().getBufferAsData(kind: .active, encoding: .utf8), as: UTF8.self)
                XCTAssertEqual(actual, expected, "columns=\(columns)")
                XCTAssertEqual(redrawn.getTerminal().buffer.y, single.getTerminal().buffer.y, "columns=\(columns), rows=\(rows)")
            }
        }
    }

    func testEverySplitAndByteSizedReadsKeepUnicodePromptStyled() {
        let prompt = "[root@fixture /srv/项目]# "
        let raw = Array(("\u{1b}]7;file://fixture/root\u{7}\u{1b}[32m" + prompt + "\u{1b}[0m").utf8)
        for profile: TerminalSemanticHighlightProfile in [.generalPurpose, .networkDeviceConsole] {
            let suite = "PromptSplit-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = AppSettingsStore(defaults: defaults)
            settings.update { $0.terminalHighlightLevel = .ansiOnly }
            var deliveries = (1..<raw.count).map { [Array(raw[..<$0]), Array(raw[$0...])] }
            deliveries.append(raw.map { [$0] })
            for chunks in deliveries {
                let view = StacioRemoteTerminalView(frame: .zero)
                view.fontZoomSettingsStore = settings
                view.semanticHighlightProfile = profile
                view.getTerminal().resize(cols: 24, rows: 6)
                for chunk in chunks { view.feedRemoteOutput(chunk) }
                let baseline = TerminalView(frame: .zero)
                baseline.getTerminal().resize(cols: 24, rows: 6)
                baseline.feed(byteArray: ArraySlice(raw))
                let actual = view.getTerminal()
                let expected = baseline.getTerminal()
                XCTAssertEqual(actual.getBufferAsData(kind: .active, encoding: .utf8), expected.getBufferAsData(kind: .active, encoding: .utf8))
                XCTAssertEqual(actual.buffer.x, expected.buffer.x)
                XCTAssertEqual(actual.buffer.y, expected.buffer.y)
                for row in 0...actual.buffer.y {
                    let length = actual.getLine(row: row)!.getTrimmedLength()
                    for column in 0..<length {
                        XCTAssertEqual(actual.getCharData(col: column, row: row)?.attribute.bg,
                                       .trueColor(red: 213, green: 236, blue: 255), "\(profile), row=\(row), col=\(column)")
                    }
                }
            }
        }
    }

    func testSplitPromptCompletingBeforeLongOutputIsStyledInHistory() {
        let view = StacioRemoteTerminalView(frame: .zero)
        let suite = "PromptHistory-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        view.fontZoomSettingsStore = AppSettingsStore(defaults: defaults)
        view.fontZoomSettingsStore.update { $0.terminalHighlightLevel = .ansiOnly }
        view.getTerminal().resize(cols: 80, rows: 24)
        view.feedRemoteOutput(Array("root@".utf8))
        view.feedRemoteOutput(Array(("fixture:~# ls\r\n" + String(repeating: "output\r\n", count: 150) + "root@fixture:~# ").utf8))
        let deadline = Date().addingTimeInterval(3)
        while view.getTerminal().screenStartRow < 128 && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertGreaterThanOrEqual(view.getTerminal().screenStartRow, 128)
        XCTAssertEqual(view.getTerminal().getScrollInvariantLine(row: 0)?[0].attribute.bg,
                       .trueColor(red: 213, green: 236, blue: 255))
    }

    func testDisabledHighlightingAndBypassPreserveNativeAttributesAcrossChunks() {
        for bypass in [false, true] {
            let suite = "PromptDisabled-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let view = StacioRemoteTerminalView(frame: .zero)
            view.fontZoomSettingsStore = AppSettingsStore(defaults: defaults)
            view.fontZoomSettingsStore.update { $0.terminalHighlightLevel = bypass ? .commandLineEnhanced : .off }
            let baseline = TerminalView(frame: .zero)
            for chunk in ["\u{1b}[38;2;17;", "34;51mroot@", "fixture:~# ", "\u{1b}[0m"] {
                view.feedRemoteOutput(Array(chunk.utf8), applySemanticHighlighting: !bypass)
                baseline.feed(text: chunk)
            }
            for column in 0..<"root@fixture:~# ".count {
                XCTAssertEqual(view.getTerminal().getCharData(col: column, row: 0)?.attribute,
                               baseline.getTerminal().getCharData(col: column, row: 0)?.attribute)
            }
        }
    }

    func testAlternateBufferIgnoresRedrawMarkerAndPromptRepair() {
        let view = StacioRemoteTerminalView(frame: .zero)
        view.feedRemoteOutput(Array("\u{1b}[?1049hroot@".utf8))
        view.feedRemoteOutput(Array("fixture:~# ".utf8))
        let terminal = view.getTerminal()
        let before = terminal.getBufferAsData(kind: .active, encoding: .utf8)
        let x = terminal.buffer.x
        view.feedRemoteOutput(Array(TerminalPromptPresentation.redrawMarker.utf8))
        XCTAssertEqual(terminal.getBufferAsData(kind: .active, encoding: .utf8), before)
        XCTAssertEqual(terminal.buffer.x, x)
        XCTAssertNotEqual(terminal.getCharData(col: 0, row: 0)?.attribute.bg, .trueColor(red: 213, green: 236, blue: 255))
    }

    func testRedrawMarkerSurvivesResetAndEverySplitWithoutSendingInput() {
        let marker = Array(TerminalPromptPresentation.redrawMarker.utf8)
        for split in 1..<marker.count {
            let view = StacioRemoteTerminalView(frame: .zero)
            view.getTerminal().resize(cols: 24, rows: 5)
            view.getTerminal().resetToInitialState()
            let oldPrompt = "[root@fixture /srv/a/long/path/to/old]# "
            let newPrompt = "root@fixture:~# "
            view.feedRemoteOutput(Array(("kept output\r\n" + oldPrompt).utf8), applySemanticHighlighting: false)
            view.feedRemoteOutput(Array(marker[..<split]), applySemanticHighlighting: false)
            view.feedRemoteOutput(Array(marker[split...]) + Array((newPrompt + "\r\nnext line").utf8), applySemanticHighlighting: false)
            let expected = TerminalView(frame: .zero)
            expected.getTerminal().resize(cols: 24, rows: 5)
            expected.feed(text: "kept output\r\n" + newPrompt + "\r\nnext line")
            XCTAssertEqual(view.getTerminal().getBufferAsData(kind: .active, encoding: .utf8), expected.getTerminal().getBufferAsData(kind: .active, encoding: .utf8))
            XCTAssertEqual(view.getTerminal().buffer.x, expected.getTerminal().buffer.x)
            XCTAssertEqual(view.getTerminal().buffer.y, expected.getTerminal().buffer.y)
        }
    }

    func testLocalTerminalRepairsSplitPromptAndPreservesPlainOutput() {
        let suite = "LocalPromptSplit-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = StacioLocalTerminalView(frame: .zero)
        view.fontZoomSettingsStore = AppSettingsStore(defaults: defaults)
        view.fontZoomSettingsStore.update { $0.terminalHighlightLevel = .ansiOnly }
        for chunk in ["root@", "fixture:~# ", "echo plain\r\n", "plain\r\n", "root@", "fixture:~# "] {
            view.dataReceived(slice: ArraySlice(chunk.utf8))
        }
        XCTAssertEqual(view.getTerminal().getCharData(col: 0, row: 0)?.attribute.bg, .trueColor(red: 213, green: 236, blue: 255))
        XCTAssertEqual(view.getTerminal().getCharData(col: 0, row: 2)?.attribute.bg, .trueColor(red: 213, green: 236, blue: 255))
        XCTAssertNotEqual(view.getTerminal().getCharData(col: 0, row: 1)?.attribute.bg, .trueColor(red: 213, green: 236, blue: 255))
        XCTAssertEqual(view.getTerminal().buffer.y, 2)
        XCTAssertEqual(view.getTerminal().buffer.x, "root@fixture:~# ".count)
    }

    func testCapturedBootstrapStreamsRenderExactlyOnePrompt() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixtures = try String(contentsOf: root.appendingPathComponent("StacioCore/tests/fixtures/ssh-bootstrap/readline-zle.hex"), encoding: .utf8)
        for line in fixtures.split(separator: "\n") {
            let fields = line.split(separator: "\t")
            let columns = Int(fields[0].split(separator: "_")[1])!
            let hex = Array(fields[2])
            let bytes = stride(from: 0, to: hex.count, by: 2).map { UInt8(String(hex[$0...($0 + 1)]), radix: 16)! }
            XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains(TerminalPromptPresentation.redrawMarker))
            for size in [1, 7, 128, 16_384] {
                let view = StacioRemoteTerminalView(frame: .zero)
                view.getTerminal().resize(cols: columns, rows: 24)
                for offset in stride(from: 0, to: bytes.count, by: size) {
                    view.feedRemoteOutput(Array(bytes[offset..<min(bytes.count, offset + size)]), applySemanticHighlighting: false)
                }
                let deadline = Date().addingTimeInterval(3)
                while Date() < deadline {
                    let text = String(decoding: view.getTerminal().getBufferAsData(kind: .active, encoding: .utf8), as: UTF8.self)
                    if text.contains("STACIO_PROBE> ") { break }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                }
                let text = String(decoding: view.getTerminal().getBufferAsData(kind: .active, encoding: .utf8), as: UTF8.self)
                XCTAssertEqual(text.components(separatedBy: "STACIO_PROBE> ").count - 1, 1, "\(fields[0]), chunk=\(size)")
                XCTAssertEqual(view.getTerminal().buffer.x, "STACIO_PROBE> ".count)
            }
        }
    }

    func testSilentPostConnectEchoDoesNotAppendSecondPrompt() {
        let longPrompt = "[root@fixture /srv/" + String(repeating: "segment/", count: 12) + "]# "
        for (columns, rows) in [(24, 3), (24, 24), (80, 3), (80, 24)] {
            for oldPrompt in ["root@fixture:~# ", longPrompt] {
                for commandOutput in ["", "READY\r\n"] {
                    let sink = Sink()
                    let controller = RemoteTerminalPaneViewController(
                        runtimeID: "pending_review", title: "Fixture", connectionKind: .ssh,
                        eventSink: sink, automationPolicy: SessionAutomationPolicy(postConnectScript: "cd /srv/app"),
                        startsPollingAutomatically: false
                    )
                    controller.loadView()
                    controller.attachConnectedRuntime(status: LiveShellStatus(runtimeId: "review_fixture", status: "running", diagnostic: "running"))
                    let terminal = controller.terminalView.getTerminal()
                    terminal.resize(cols: columns, rows: rows)
                    let prefix = String(repeating: "kept output\r\n", count: rows - 2)
                    let newPrompt = "root@fixture:/srv/app# "
                    controller.feedRemoteOutput(Array((prefix + oldPrompt).utf8))
                    controller.feedRemoteOutput(Array(("cd /srv/app\r\n" + commandOutput + newPrompt).utf8))
                    let expected = TerminalView(frame: .zero)
                    expected.getTerminal().resize(cols: columns, rows: rows)
                    expected.feed(text: prefix + commandOutput + newPrompt)
                    XCTAssertEqual(terminal.getBufferAsData(kind: .active, encoding: .utf8), expected.getTerminal().getBufferAsData(kind: .active, encoding: .utf8))
                    XCTAssertEqual(terminal.buffer.x, expected.getTerminal().buffer.x)
                    XCTAssertEqual(terminal.buffer.y, expected.getTerminal().buffer.y)
                    XCTAssertEqual(sink.inputs, [Array("cd /srv/app\n".utf8)], "Display repair must not send additional input")
                }
            }
        }
    }
}
