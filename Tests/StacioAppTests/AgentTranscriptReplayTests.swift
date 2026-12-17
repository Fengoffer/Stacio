import AppKit
import XCTest
@testable import StacioApp

@MainActor
final class AgentTranscriptReplayTests: XCTestCase {
    func testLiveMarkdownMatchesFinalFormattingAcrossChunkBoundaries() throws {
        let source = "## 检查结果\n\n正文 **重点** 和 `df -h`。\n\n```sh\nfirst line\n\nthird line\n```\n\n| 指标 | 结果 |\n| --- | --- |\n| 磁盘 | 正常 |\n\n结束"
        for size in [1, 3, 13, 40] {
            let renderer = AgentLiveMarkdown(), storage = NSTextStorage()
            var sourceSoFar = "", tail = source[...]
            while !tail.isEmpty {
                let part = tail.prefix(size); tail = tail.dropFirst(part.count); sourceSoFar += part
                renderer.update(sourceSoFar, in: storage, width: 420, final: false)
                XCTAssertFalse(storage.string.contains("```"))
                XCTAssertFalse(storage.string.contains("**"))
                XCTAssertFalse(storage.string.contains("| ---"))
            }
            let before = storage.string
            renderer.update(sourceSoFar, in: storage, width: 420, final: true)
            XCTAssertEqual(before, storage.string)
            XCTAssertEqual(storage.string, AgentMarkdownRenderer.render(source, width: 420).string)
            let ns = storage.string as NSString
            let code = ns.range(of: "df -h"), table = ns.range(of: "指标")
            XCTAssertNotNil(storage.attribute(.backgroundColor, at: code.location, effectiveRange: nil))
            XCTAssertEqual((storage.attribute(.paragraphStyle, at: table.location, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks.count, 1)
        }
    }

    func testStreamTransitionsOutOfTablesFencesAndListsWithoutLosingProse() {
        let cases = ["a | b\n--- | ---\nc | d\n`ps | head` 后继续",
                     "```sh\nx\n```\nhello", "```\n```\n结束", "- item 继续\n1. number 结束"]
        for source in cases {
            for size in [1, 2, 5, 12] {
                let live = AgentLiveMarkdown(), storage = NSTextStorage()
                var prefix = "", rest = source[...]
                while !rest.isEmpty {
                    let part = rest.prefix(size); prefix += part; rest = rest.dropFirst(part.count)
                    live.update(prefix, in: storage, width: 400, final: false)
                    XCTAssertEqual(storage.string, AgentMarkdownRenderer.render(prefix, width: 400, streaming: true).string, prefix)
                }
                live.update(source, in: storage, width: 400, final: true)
                XCTAssertEqual(storage.string, AgentMarkdownRenderer.render(source, width: 400).string)
            }
        }
    }

    func testTableWithoutLeadingPipeKeepsCommittedCellsAndNeverShowsDelimiters() throws {
        let live = AgentLiveMarkdown(), storage = NSTextStorage()
        var source = ""
        func append(_ chunk: String) {
            for c in chunk {
                source.append(c)
                live.update(source, in: storage, width: 400, final: false)
                XCTAssertFalse(storage.string.contains("|"))
            }
        }
        append("资源 | 读数\n--- | ---\n")
        func block(at index: Int) throws -> NSTextTableBlock {
            let p = try XCTUnwrap(storage.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle)
            return try XCTUnwrap(p.textBlocks.first as? NSTextTableBlock)
        }
        let header = try block(at: 0)
        append("磁盘 | **正常**\n")
        let body = try block(at: (storage.string as NSString).range(of: "磁盘").location)
        append("内存 | 充足\n结束")
        XCTAssertTrue(try block(at: 0) === header)
        XCTAssertTrue(body.table === header.table)
        XCTAssertEqual(body.startingRow, 1)
        live.update(source, in: storage, width: 400, final: true)
        XCTAssertEqual(storage.string, AgentMarkdownRenderer.render(source, width: 400).string)
    }

    func testInlineCommandPipeNeverHidesLiveProse() {
        let live = AgentLiveMarkdown(), storage = NSTextStorage()
        var source = ""
        for (chunk, visible) in [("请执行 ", "请执行 "), ("`ps -ef |", "请执行 ps -ef |"),
                                 (" head`", "请执行 ps -ef | head"), (" 查看前几行。", "请执行 ps -ef | head 查看前几行。")] {
            source += chunk
            live.update(source, in: storage, width: 400, final: false)
            XCTAssertEqual(storage.string, visible)
        }
        let command = (storage.string as NSString).range(of: "ps -ef | head")
        guard command.location != NSNotFound else { return XCTFail("Missing inline command") }
        XCTAssertNotNil(storage.attribute(.backgroundColor, at: command.location, effectiveRange: nil))
    }

    func testMixedScriptStreamingKeepsTheMarkdownFontForFollowingText() throws {
        let live = AgentLiveMarkdown(), storage = NSTextStorage()
        var source = ""
        for c in "第一行\n第二行. Test" {
            source.append(c)
            live.update(source, in: storage, width: 400, final: false)
        }
        let reference = NSTextStorage(attributedString: AgentMarkdownRenderer.render(source, width: 400))
        let range = (storage.string as NSString).range(of: ". Test")
        XCTAssertNotEqual(range.location, NSNotFound)
        guard range.location != NSNotFound else { return }
        for i in range.location..<NSMaxRange(range) {
            XCTAssertEqual(storage.attribute(.font, at: i, effectiveRange: nil) as? NSFont,
                           reference.attribute(.font, at: i, effectiveRange: nil) as? NSFont)
        }
    }

    func testIncompleteTableCellRendersInlineFormattingBeforeNewline() {
        let live = AgentLiveMarkdown(), storage = NSTextStorage()
        var source = "指标 | 读数\n--- | ---\n"
        live.update(source, in: storage, width: 400, final: false)
        for chunk in ["CPU | **正", "常*", "*"] {
            source += chunk
            live.update(source, in: storage, width: 400, final: false)
            XCTAssertFalse(storage.string.contains("*"))
            XCTAssertTrue(storage.string.contains("正"))
        }
        live.update(source, in: storage, width: 400, final: true)
        XCTAssertEqual(storage.string, AgentMarkdownRenderer.render(source, width: 400).string)
    }

    func testNonTablePipesOnlyEditTheTailOfLongProse() {
        final class Edits: NSObject {
            var ranges: [NSRange] = []
            @objc func didEdit(_ notification: Notification) {
                if let storage = notification.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) {
                    ranges.append(storage.editedRange)
                }
            }
        }
        for chunks in [["请执行 `ps -ef ", "|", " head` 后查看。"], ["示例：\\", "|", " 然后查看。"]] {
            let renderer = AgentLiveMarkdown(), storage = NSTextStorage(), edits = Edits()
            var source = ""
            for chunk in chunks + [String(repeating: "诊断结果。", count: 3000)] {
                source += chunk
                renderer.update(source, in: storage, width: 400, final: false)
            }
            NotificationCenter.default.addObserver(edits, selector: #selector(Edits.didEdit(_:)),
                                                   name: NSTextStorage.didProcessEditingNotification, object: storage)
            defer { NotificationCenter.default.removeObserver(edits) }
            let start = storage.length
            source += "下一项"
            renderer.update(source, in: storage, width: 400, final: false)
            XCTAssertEqual(edits.ranges, [NSRange(location: start, length: 3)])
            XCTAssertEqual(storage.string, AgentMarkdownRenderer.render(source, width: 400).string)
        }
    }

    func testProseStreamsAcrossLineBreaksAndChangesToAList() {
        let storage = NSTextStorage(), renderer = AgentLiveMarkdown()
        var text = ""
        for chunk in ["第一行", "。\n", "第二行\n第三行", "\n", "1", ". 列表", "\n\n", "#### 结果", "\n\n", "完成"] {
            text += chunk
            renderer.update(text, in: storage, width: 400, final: false)
            XCTAssertEqual(storage.string, AgentMarkdownRenderer.render(text, width: 400, streaming: true).string)
        }
    }

    func testLongAnswerReplayInTranscriptWindow() throws {
        let answer: String
        if let path = ProcessInfo.processInfo.environment["STACIO_TRANSCRIPT_REPLAY_ARCHIVE"] {
            let archive = try Data(contentsOf: URL(fileURLWithPath: path))
            answer = try XCTUnwrap(NSKeyedUnarchiver.unarchivedObject(ofClasses: [NSAttributedString.self,
                NSMutableAttributedString.self, NSString.self, NSDictionary.self, NSArray.self, NSNumber.self,
                NSFont.self, NSColor.self, NSParagraphStyle.self, NSMutableParagraphStyle.self, NSTextTableBlock.self, NSTextTable.self, NSValue.self], from: archive) as? NSAttributedString).string
        } else {
            answer = String(String(repeating: "### 资源检查结果\n\n终端的 **负载** 和 `uptime` 输出一致。\n\n", count: 240).prefix(7260))
        }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 460, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        let view = AgentTranscriptView()
        window.contentView = view
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        var history: [AgentItem] = []
        for i in 0..<100 {
            history.append(.init(kind: .user, text: "检查第 \(i) 项资源"))
            history.append(.init(kind: .assistant, text: String(answer.prefix(650))))
        }
        func settle() {
            view.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.001))
            view.layoutSubtreeIfNeeded()
        }
        let t = ProcessInfo.processInfo.systemUptime
        view.reload(items: history); settle()
        let loaded = ProcessInfo.processInfo.systemUptime
        var item = AgentItem(kind: .assistant, isStreaming: true)
        history.append(item)
        view.reload(items: history, completed: false, turnActive: true); settle()
        var rest = answer[...], samples: [Double] = []
        while !rest.isEmpty {
            let part = rest.prefix(100)
            rest = rest.dropFirst(part.count)
            let tick = ProcessInfo.processInfo.systemUptime
            item.text += part
            view.updateStreaming(item: item); settle()
            samples.append((ProcessInfo.processInfo.systemUptime - tick) * 1000)
        }
        let end = ProcessInfo.processInfo.systemUptime
        samples.sort()
        item.isStreaming = false
        history[history.count - 1] = item
        view.reload(items: history); settle()
        let scroll = try XCTUnwrap(view.subviews.compactMap { $0 as? NSScrollView }.first)
        let stack = try XCTUnwrap(scroll.documentView as? NSStackView)
        let row = try XCTUnwrap(stack.arrangedSubviews.last as? AgentAssistantMessageView)
        XCTAssertEqual(row.copyableText, answer)
        XCTAssertLessThan(stack.arrangedSubviews.count, 50)
        XCTAssertGreaterThan(row.frame.height, 700)
        print("agent-long-replay chars=\(answer.utf16.count) updates=\(samples.count) load_ms=\(Int((loaded-t)*1000)) stream_ms=\(Int((end-loaded)*1000)) p95_ms=\(Int(samples[Int(Double(samples.count-1)*0.95)]))")
    }

    func testLongConversationReplay() throws {
        let view = AgentTranscriptView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        let answer = String(repeating: "### 检查结果\n\n终端返回了 16 项检查结果，已记录采样时间和工作目录。\n\n", count: 12)
        var history: [AgentItem] = []
        for index in 0..<100 {
            history.append(AgentItem(kind: .user, text: "检查第 \(index) 项结果"))
            history.append(AgentItem(kind: .assistant, text: answer))
        }
        let started = ProcessInfo.processInfo.systemUptime
        view.reload(items: history)
        view.layoutSubtreeIfNeeded()
        let loaded = ProcessInfo.processInfo.systemUptime
        var last = AgentItem(kind: .assistant, isStreaming: true)
        history.append(last)
        view.reload(items: history, completed: false, turnActive: true)
        for _ in 0..<50 {
            last.text += "已读取输出。\n"
            view.updateStreaming(item: last)
            view.layoutSubtreeIfNeeded()
        }
        let ended = ProcessInfo.processInfo.systemUptime
        print("agent-replay: initial=\(loaded-started)s append-and-stream=\(ended-loaded)s")
        let scroll = try XCTUnwrap(view.subviews.compactMap { $0 as? NSScrollView }.first)
        let stack = try XCTUnwrap(scroll.documentView as? NSStackView)
        let before = stack.arrangedSubviews.compactMap { $0 as? AgentRowView }
        XCTAssertLessThan(before.count, 50)
        let tail = try XCTUnwrap(before.last as? AgentAssistantMessageView)
        XCTAssertEqual(tail.copyableText, last.text)
        let earlier = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSButton }.first)
        earlier.performClick(nil)
        XCTAssertGreaterThan(stack.arrangedSubviews.count, before.count + 1)
        XCTAssertTrue(stack.arrangedSubviews.last === tail)
        XCTAssertEqual(tail.copyableText, last.text, "Paging back during a stream must not roll back visible output")
        view.reload(items: [.init(kind: .user, text: "other conversation")])
        XCTAssertTrue(earlier.isHidden)
        XCTAssertFalse(stack.arrangedSubviews.contains(tail))
    }
}
