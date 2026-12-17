import XCTest
@testable import StacioApp

@MainActor
final class AgentRequestBudgetTests: XCTestCase {
    private typealias Row = [String: Any]
    private let question: Row = ["role": "user", "content": "user-marker"]
    private let schemas = AgentToolCatalog.toolSchemas(for: .dangerFullAccess) + [AgentToolCatalog.connectSavedSchema]

    private func batch(_ ids: [String], reasoning: Int, output: Int, status: AgentToolStatus = .success) -> [Row] {
        let calls: [Row] = ids.map { id in
            ["id": id, "type": "function", "function": ["name": AgentToolCatalog.terminalCommand,
                "arguments": "{\"command\":\"marker-\(id)\",\"purpose_zh\":\"test\"}"]]
        }
        let request: Row = ["role": "assistant", "content": NSNull(), "tool_calls": calls,
                            "reasoning_content": String(repeating: "理", count: reasoning)]
        return [request] + ids.map { id in
            ["role": "tool", "tool_call_id": id, AgentRequestBudget.statusKey: status,
             "content": "start-\(id)" + String(repeating: "测", count: output) + "end-\(id)"]
        }
    }

    private func check(_ input: AgentRequestBudget.Input, limit: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(input.messages.allSatisfy { $0[AgentRequestBudget.statusKey] == nil }, file: file, line: line)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(input.messages), file: file, line: line)
        let cost = input.messages.reduce(0) { $0 + AgentSession.historyCost($1) }
        let tools = input.tools.isEmpty ? 0 : String(decoding: try JSONSerialization.data(withJSONObject: input.tools), as: UTF8.self).count
        XCTAssertLessThanOrEqual(cost + tools, limit, file: file, line: line)
        let ids = input.messages.flatMap { ($0["tool_calls"] as? [Row] ?? []).compactMap { $0["id"] as? String } }
        XCTAssertEqual(ids, input.messages.compactMap { $0["tool_call_id"] as? String }, file: file, line: line)
        XCTAssertTrue(input.messages.contains { $0["role"] as? String == "user" && $0["content"] as? String == "user-marker" }, file: file, line: line)
        for reply in input.messages where reply["role"] as? String == "tool" {
            let text = try XCTUnwrap(reply["content"] as? String)
            XCTAssertTrue(text.hasPrefix("start-") && text.contains("end-"), file: file, line: line)
        }
    }

    func testModelBudgetHonorsExplicitAndCatalogLimitsBeforeFallback() {
        XCTAssertEqual(AIModelCapabilityConfiguration().effectiveContextCharacterLimit, 32_000)
        XCTAssertEqual(AIModelCapabilityConfiguration(contextWindowTokens: 1024).effectiveContextCharacterLimit, 4096)
        XCTAssertEqual(AIModelCapabilityConfiguration(contextCharacterLimit: 12_000).effectiveContextCharacterLimit, 12_000)
        var manual = AIModelCapabilityConfiguration(contextCharacterLimit: 5000, contextCharacterLimitSource: .manual)
        manual.applyCatalogCapabilities(.init(contextWindowTokens: 8192))
        XCTAssertEqual(manual.effectiveContextCharacterLimit, 5000)
    }

    func testSummaryRetryFitsWhenTheOriginalSummaryHadNoSlack() throws {
        let history = [question] + batch(["x"], reasoning: 3500, output: 200)
        for mode in [AgentRequestBudget.Mode.summary, .budgetSummary] {
            let full = try AgentRequestBudget.plan(history: history, limit: 12_000, system: "sys", tools: schemas, mode: mode)
            let cost = full.messages.reduce(0) { $0 + AgentSession.historyCost($1) }
            let limit = cost - (try XCTUnwrap(history.last?["content"] as? String)).count + 20
            let first = try AgentRequestBudget.plan(history: history, limit: limit, system: "sys", tools: schemas, mode: mode)
            let retry = try AgentRequestBudget.plan(history: history, limit: limit, system: "sys", tools: schemas,
                                                   mode: first.mode, retryHint: "retry with tools")
            try check(retry, limit: limit)
            XCTAssertEqual(retry.mode, mode)
            XCTAssertTrue(retry.tools.isEmpty)
            let prompt = try XCTUnwrap(retry.messages.first?["content"] as? String)
            XCTAssertTrue(prompt.contains("禁止继续调用工具"))
            XCTAssertEqual(prompt.contains("请求预算不足"), mode == .budgetSummary)
            XCTAssertFalse(prompt.contains("retry with tools"))
        }
    }

    func testClippedImageTurnKeepsItsQuestionWithTheAnswerAndExcludesImageData() throws {
        let image: Row = ["type": "image_url", "image_url": ["url": "data:image/png;base64,private-image"]]
        var chip = AgentContextChip(kind: .file, label: "图1", uri: "file:///private-image")
        chip.imageNumber = 1
        let previous: [Row] = [
            ["role": "user", "content": [["type": "text", "text": "compare charts"], image]],
            ["role": "user", "content": "compare charts", "_localImages": [chip]]
        ]
        for user in previous {
            let history: [Row] = [user, ["role": "assistant", "content": "previous answer"], question]
            let input = try AgentRequestBudget.plan(history: history, limit: 540, system: "sys", tools: [])
            try check(input, limit: 540)
            XCTAssertEqual(input.messages.compactMap { $0["role"] as? String }, ["system", "user", "assistant", "user"])
            let text = try XCTUnwrap(input.messages[1]["content"] as? String)
            XCTAssertTrue(text.contains("compare charts"))
            XCTAssertTrue(text.contains("图片已省略"))
            XCTAssertFalse(text.contains("private-image"))
            XCTAssertTrue((input.messages[2]["content"] as? String)?.contains("previous answer") == true)
        }
    }

    func testNineBatchesWithSeventeenResultsKeepReasoningAndEvidence() throws {
        var history = [question]
        let sizes = [997, 276, 339, 601, 341, 505, 541, 1656, 1681]
        let limit = AIModelCapabilityConfiguration().effectiveContextCharacterLimit
        for (index, size) in sizes.enumerated() {
            let ids = index == 0 ? ["first"] : ["a-\(index)", "b-\(index)"]
            history += batch(ids, reasoning: size, output: 460)
            let input = try AgentRequestBudget.plan(history: history, limit: limit, system: AgentPrompt.systemPrompt, tools: schemas)
            try check(input, limit: limit)
            XCTAssertFalse(input.summaryOnly)
            XCTAssertFalse(input.tools.isEmpty)
            XCTAssertEqual(input.messages.compactMap { ($0["reasoning_content"] as? String)?.count }, Array(sizes.prefix(index + 1)))
            XCTAssertEqual(input.messages.dropFirst().compactMap { $0["content"] as? String }, history.compactMap { $0["content"] as? String })
        }
    }

    func testExactBudgetDoesNotClipResultsToReserveAnExtraHistoryRow() throws {
        let prior: [Row] = [["role": "user", "content": "previous"], ["role": "assistant", "content": "answered"]]
        let history = prior + [question] + batch(["result"], reasoning: 2000, output: 800)
        let schema = String(decoding: try JSONSerialization.data(withJSONObject: schemas), as: UTF8.self).count
        let limit = history.reduce(schema + AgentSession.historyCost(["content": "sys"])) { $0 + AgentSession.historyCost($1) }
        for slack in [0, 1, 23, 24] {
            let request = try AgentRequestBudget.plan(history: history, limit: limit + slack, system: "sys", tools: schemas)
            try check(request, limit: limit + slack)
            let texts = request.messages.dropFirst().compactMap { $0["content"] as? String }
            XCTAssertEqual(texts.map(\.count), history.compactMap { ($0["content"] as? String)?.count })
        }
    }

    func testOldConversationCannotDisplaceLatestToolEvidence() throws {
        var history: [Row] = [["role": "user", "content": "previous"],
                              ["role": "assistant", "content": String(repeating: "old", count: 600)], question]
        history += batch(["a"], reasoning: 250, output: 3000)
        history += batch(["b", "c"], reasoning: 400, output: 3000)
        let input = try AgentRequestBudget.plan(history: history, limit: 3000, system: "sys", tools: schemas)
        try check(input, limit: 3000)
        XCTAssertFalse(input.summaryOnly)
        let sizes = input.messages.filter { $0["role"] as? String == "tool" }.compactMap { ($0["content"] as? String)?.count }
        XCTAssertEqual(sizes.count, 3)
        XCTAssertGreaterThanOrEqual(sizes.min() ?? 0, 128)
        XCTAssertTrue(sizes.suffix(2).allSatisfy { $0 >= 256 })
    }

    func testPressureSummarizesWholeBatchesAndRetryCannotReenableTools() throws {
        let older = batch(["a", "b"], reasoning: 9000, output: 100)
        let latest = batch(["c", "d"], reasoning: 3200, output: 5000)
        let history = [question] + older + latest
        let log = BudgetLog()
        let input = try AgentRequestBudget.plan(history: history, limit: 12_000, system: "system-marker", tools: schemas, log: log)
        let retry = try AgentRequestBudget.plan(history: history, limit: 12_000, system: "system-marker", tools: schemas,
                                                mode: input.mode, retryHint: "retry with tools")
        let scheduled = try AgentRequestBudget.plan(history: history, limit: 12_000, system: "system-marker", tools: schemas,
                                                    mode: .summary)
        let complete = try AgentRequestBudget.plan(history: history, limit: 32_000, system: "system-marker", tools: schemas,
                                                   mode: .summary)
        XCTAssertEqual(complete.mode, .summary)
        for request in [input, retry, scheduled] {
            try check(request, limit: 12_000)
            XCTAssertTrue(request.summaryOnly)
            XCTAssertEqual(request.mode, .budgetSummary)
            XCTAssertTrue((request.messages.first?["content"] as? String)?.contains("请求预算不足") == true)
            XCTAssertTrue(request.tools.isEmpty)
            XCTAssertEqual(request.messages.compactMap { $0["tool_call_id"] as? String }, ["c", "d"])
            let kept = try XCTUnwrap(request.messages.first { $0["tool_calls"] != nil })
            XCTAssertEqual(kept["reasoning_content"] as? String, latest[0]["reasoning_content"] as? String)
            XCTAssertEqual(kept["tool_calls"] as? NSArray, latest[0]["tool_calls"] as? NSArray)
            XCTAssertThrowsError(try AgentSession.validateSummaryResponse(summaryOnly: request.summaryOnly, hasToolCalls: true))
        }
        XCTAssertTrue(log.message.contains("mode=summary"))
        for marker in ["marker", "start-", "理", "测"] { XCTAssertFalse(log.message.contains(marker)) }
    }

    func testFortyCallsKeepNewestBatchAndRespectRequestBudget() throws {
        var history = [question]
        for index in 1...20 {
            history += batch(["a-\(index)", "b-\(index)"], reasoning: 1800, output: 900)
        }
        for limit in [5000, 12_000, 32_000, 96_000] {
            let input = try AgentRequestBudget.plan(history: history, limit: limit, system: "sys", tools: schemas)
            try check(input, limit: limit)
            let ids = input.messages.compactMap { $0["tool_call_id"] as? String }
            XCTAssertEqual(Array(ids.suffix(2)), ["a-20", "b-20"])
            XCTAssertEqual(ids.count % 2, 0)
            XCTAssertEqual(input.summaryOnly, limit < 96_000)
            XCTAssertEqual(input.summaryOnly, input.tools.isEmpty)
            if !input.summaryOnly { XCTAssertEqual(ids.count, 40) }
        }
    }

    func testSummaryCanRecoverByReleasingSchemaAlone() throws {
        let history = [question] + batch(["latest"], reasoning: 900, output: 500)
        let input = try AgentRequestBudget.plan(history: history, limit: 2000, system: "sys", tools: schemas)
        try check(input, limit: 2000)
        XCTAssertTrue(input.summaryOnly)
        XCTAssertTrue(input.tools.isEmpty)
        XCTAssertEqual(input.messages.last?["content"] as? String, history.last?["content"] as? String)
    }

    func testTwelveParallelResultsAdaptToAvailableSpaceBeforeAndDuringSummary() throws {
        let ids = (1...12).map { "id-\($0)" }
        let history = [question] + batch(ids, reasoning: 5600, output: 1000)
        for (mode, share) in [(AgentRequestBudget.Mode.standard, 128), (.budgetSummary, 213), (.budgetSummary, 72)] {
            let full = try AgentRequestBudget.plan(history: history, limit: 32_000, system: "sys", tools: schemas, mode: mode)
            let schema = full.tools.isEmpty ? 0 : String(decoding: try JSONSerialization.data(withJSONObject: full.tools), as: UTF8.self).count
            let limit = full.messages.reduce(schema) { total, row in
                let output = row["role"] as? String == "tool" ? (row["content"] as? String)?.count ?? 0 : 0
                return total + AgentSession.historyCost(row) - output
            } + ids.count * share
            let input = try AgentRequestBudget.plan(history: history, limit: limit, system: "sys", tools: schemas)
            try check(input, limit: limit)
            XCTAssertEqual(input.mode, mode)
            XCTAssertEqual(input.messages.compactMap { $0["tool_call_id"] as? String }, ids)
            XCTAssertEqual(input.messages.suffix(ids.count).compactMap { ($0["content"] as? String)?.count },
                           Array(repeating: share, count: ids.count))
            if share < 128 {
                let failed = batch(["old"], reasoning: 510, output: 2000, status: .failure)
                let limited = try AgentRequestBudget.plan(history: [question] + failed + history.dropFirst(),
                                                          limit: limit, system: "sys", tools: schemas)
                XCTAssertEqual(limited.messages.compactMap { $0["tool_call_id"] as? String }, ids)
                XCTAssertEqual(limited.messages.suffix(ids.count).compactMap { ($0["content"] as? String)?.count },
                               Array(repeating: share, count: ids.count))
            }
        }
    }

    func testConfigurationReceiptIsAtomicEvenWhenLargerThanPreferredExcerpt() throws {
        let receipt = "{\"path\":\"/sample.conf\",\"source\":\"" + String(repeating: "abc", count: 100) + "\"}\n"
        var history = [question] + batch(["config"], reasoning: 240, output: 0)
        history[2] = AgentSession.toolMessage(callID: "config", content: String(repeating: "x", count: 2000),
                                              status: .success, header: .init(text: receipt, compact: "配置回执已省略"))
        let fixed = history.reduce(0) { $0 + AgentSession.historyCost($1) } - 2000 - receipt.count
        let schema = String(decoding: try JSONSerialization.data(withJSONObject: schemas), as: UTF8.self).count
        let limit = fixed + AgentSession.historyCost(["content": "sys"]) + schema + receipt.count + 30
        for cap in [limit, limit - 35] {
            let plan = try AgentRequestBudget.plan(history: history, limit: cap, system: "sys", tools: schemas)
            XCTAssertEqual(plan.summaryOnly, cap < limit)
            let text = try XCTUnwrap(plan.messages.last?["content"] as? String)
            XCTAssertTrue(text.hasPrefix(receipt))
            XCTAssertTrue(JSONSerialization.isValidJSONObject(plan.messages))
            XCTAssertNil(plan.messages.last?[AgentRequestBudget.headerKey])
            XCTAssertLessThanOrEqual(plan.messages.reduce(plan.summaryOnly ? 0 : schema) { $0 + AgentSession.historyCost($1) }, cap)
        }
        let tiny = try AgentRequestBudget.plan(history: history, limit: fixed + 160, system: "sys", tools: schemas)
        XCTAssertTrue(tiny.tools.isEmpty)
        XCTAssertEqual(tiny.messages.last?["content"] as? String, "配置回执已省略")
    }

    func testTightSummaryPreservesToolOutcomesInsteadOfAmbiguousFragments() throws {
        let calls = batch(["denied", "failed", "unknown"], reasoning: 250, output: 1)
        let history = [question, calls[0],
            AgentSession.toolMessage(callID: "denied", content: "调用被拒绝：不可用。", status: .rejected),
            AgentSession.toolMessage(callID: "failed", content: "done", header: .init(text: "命令退出码：17\n", compact: "失败")),
            AgentSession.toolMessage(callID: "unknown", content: "123", status: .success,
                                     header: .init(text: "终端已返回，未报告退出码。\n", compact: "未确认"))]
        let full = try AgentRequestBudget.plan(history: history, limit: 3000, system: "sys", tools: schemas, mode: .budgetSummary)
        let fixed = full.messages.reduce(0) { $0 + AgentSession.historyCost($1) }
            - history.suffix(3).reduce(0) { $0 + (($1["content"] as? String)?.count ?? 0) }
        for space in 9...21 {
            let plan = try AgentRequestBudget.plan(history: history, limit: fixed + space, system: "sys", tools: schemas)
            XCTAssertEqual(plan.messages.suffix(3).compactMap { $0["content"] as? String }, ["未执行", "失败", "未确认"])
            XCTAssertTrue(plan.tools.isEmpty)
            XCTAssertLessThanOrEqual(plan.messages.reduce(0) { $0 + AgentSession.historyCost($1) }, fixed + space)
        }
    }

    func testUnconfirmedToolKeepsShortOutputWhenVerboseGuidanceWouldDisplaceIt() throws {
        let header = AgentRequestBudget.ToolHeader.unconfirmedExit
        let output = "sample=42"
        var history = [question] + batch(["sample"], reasoning: 750, output: 0)
        history[2] = AgentSession.toolMessage(callID: "sample", content: output, status: .success, header: header)
        let full = try AgentRequestBudget.plan(history: history, limit: 4000, system: "sys", tools: schemas, mode: .budgetSummary)
        let fixed = full.messages.reduce(0) { $0 + AgentSession.historyCost($1) } - header.text.count - output.count
        for allowance in [24, header.text.count, header.text.count + 1] {
            let input = try AgentRequestBudget.plan(history: history, limit: fixed + allowance, system: "sys", tools: schemas)
            let result = try XCTUnwrap(input.messages.last?["content"] as? String)
            XCTAssertTrue(result.contains("未报告退出码"))
            XCTAssertTrue(result.contains(output))
            XCTAssertLessThanOrEqual(result.count, allowance)
            XCTAssertTrue(input.tools.isEmpty)
        }
    }

    func testSummarySkipsOversizedBatchAndRetainsEvidenceBeforeRejections() throws {
        let useful = batch(["evidence"], reasoning: 500, output: 45)
        let middle = batch(["blocked"], reasoning: 7400, output: 20, status: .rejected)
        let last = batch(["denied"], reasoning: 3100, output: 30, status: .rejected)
        let input = try AgentRequestBudget.plan(history: [question] + useful + middle + last, limit: 12_000,
                                                system: AgentPrompt.systemPrompt, tools: schemas)
        try check(input, limit: 12_000)
        XCTAssertEqual(input.mode, .budgetSummary)
        XCTAssertEqual(input.messages.compactMap { $0["tool_call_id"] as? String }, ["evidence", "denied"])
        XCTAssertEqual(input.messages.compactMap { ($0["reasoning_content"] as? String)?.count }, [500, 3100])
    }

    func testAReportedResultWithUnknownExitStillCountsAsEvidenceAfterRejection() throws {
        var observed = batch(["observed"], reasoning: 200, output: 50, status: .returned)
        observed[1][AgentRequestBudget.headerKey] = AgentRequestBudget.ToolHeader(
            text: "未报告退出码\n", compact: "未知", isExecution: true)
        observed[1]["content"] = "未报告退出码\nactual-observation"
        let denied = batch(["denied"], reasoning: 6000, output: 20, status: .rejected)
        let input = try AgentRequestBudget.plan(history: [question] + observed + denied,
            limit: 1500, system: "system", tools: [], mode: .budgetSummary)
        XCTAssertEqual(input.messages.compactMap { $0["tool_call_id"] as? String }, ["observed"])
        XCTAssertTrue((input.messages.last?["content"] as? String)?.contains("actual-observation") == true)
    }

    func testFirstReportCannotOmitExecutionsEvenAtTightBudget() throws {
        let system = AgentPrompt.systemPrompt
        let ids = ["first", "second", "third"]
        let assistant = batch(ids, reasoning: 850, output: 0)[0]
        let previous = batch(["old"], reasoning: 700, output: 1000)
        let results = ids.enumerated().map { index, id in
            AgentSession.toolMessage(callID: id, content: "start-\(id)" + String(repeating: "中", count: 12000) + "end-\(id)",
                status: index == 0 ? .failure : .success,
                header: .init(text: "start-status-\(id)\n", compact: "short", isExecution: true))
        }
        let history = [question] + previous + [assistant] + results
        var limit = 0
        var upper = 12000
        while limit < upper {
            let middle = (limit + upper) / 2
            if AgentRequestBudget.canReport(user: question, assistant: assistant, system: system, limit: middle) {
                upper = middle
            } else {
                limit = middle + 1
            }
        }
        XCTAssertLessThan(limit, 12000)
        for mode: AgentRequestBudget.Mode in [.standard, .summary, .budgetSummary] {
            for retry in ["", "retry"] {
                let input = try AgentRequestBudget.plan(history: history, limit: limit, system: system,
                                                        tools: schemas, mode: mode, retryHint: retry)
                try check(input, limit: limit)
                try AgentRequestBudget.validateReports(Set(ids), in: input.messages)
                for (id, row) in zip(ids, input.messages.suffix(ids.count)) {
                    let result = try XCTUnwrap(row["content"] as? String)
                    XCTAssertTrue(result.hasPrefix("start-status-\(id)\nstart-\(id)"))
                    XCTAssertTrue(result.hasSuffix("end-\(id)"))
                }
            }
        }
        XCTAssertThrowsError(try AgentRequestBudget.plan(history: history, limit: limit - 100,
                                                        system: system, tools: schemas))
        XCTAssertThrowsError(try AgentRequestBudget.validateReports(Set(ids), in: Array(history.dropLast())))
        XCTAssertThrowsError(try AgentRequestBudget.validateReports(Set(ids), in: [question] + previous))
        var swapped = history
        swapped.swapAt(swapped.count - 1, swapped.count - 2)
        XCTAssertThrowsError(try AgentRequestBudget.validateReports(Set(ids), in: swapped))
        swapped = history
        swapped[swapped.count - 1]["content"] = ""
        XCTAssertThrowsError(try AgentRequestBudget.validateReports(Set(ids), in: swapped))
    }

    func testUnsendableLatestBatchStillAllowsExplicitlyPartialSummary() throws {
        let useful = batch(["early"], reasoning: 600, output: 120)
        let prior = [question] + useful
        let first = try AgentRequestBudget.plan(history: prior, limit: 5000, system: "sys", tools: schemas)
        XCTAssertFalse(first.summaryOnly)
        for status in [AgentToolStatus.success, .failure] {
            let history = prior + batch(["big", "pair"], reasoning: 6000, output: 50, status: status)
            let limited = try AgentRequestBudget.plan(history: history, limit: 5000, system: "sys", tools: schemas)
            let retry = try AgentRequestBudget.plan(history: history, limit: 5000, system: "sys", tools: schemas,
                                                    mode: limited.mode, retryHint: "retry")
            for input in [limited, retry] {
                try check(input, limit: 5000)
                XCTAssertEqual(input.mode, .budgetSummary)
                XCTAssertTrue(input.tools.isEmpty)
                XCTAssertEqual(input.messages.compactMap { $0["tool_call_id"] as? String }, ["early"])
                XCTAssertTrue((input.messages[0]["content"] as? String)?.contains("最后一批记录已省略") == true)
            }
        }
    }

    func testAllRejectedLatestBatchCannotDisplaceOnlySuccessButMixedBatchIsPreserved() throws {
        let useful = batch(["evidence"], reasoning: 5500, output: 60)
        var last = batch(["a", "b"], reasoning: 6600, output: 20, status: .rejected)
        for mixed in [false, true] {
            if mixed { last[2][AgentRequestBudget.statusKey] = AgentToolStatus.success }
            let input = try AgentRequestBudget.plan(history: [question] + useful + last, limit: 12_000,
                                                    system: AgentPrompt.systemPrompt, tools: schemas)
            try check(input, limit: 12_000)
            XCTAssertEqual(input.mode, .budgetSummary)
            XCTAssertEqual(input.messages.compactMap { $0["tool_call_id"] as? String }, mixed ? ["a", "b"] : ["evidence"])
            XCTAssertEqual((input.messages.first?["content"] as? String)?.contains("最后一批工具调用均未执行"), !mixed)
        }
    }

    func testRetryReportsActualCostOfSystemInstructionsAndToolDefinitions() throws {
        let system = "system"
        let hint = String(repeating: "重", count: 88)
        let schema = String(decoding: try JSONSerialization.data(withJSONObject: schemas), as: UTF8.self).count
        let count = 11_990 - schema - AgentSession.historyCost(["content": system]) - AgentSession.historyCost(["content": ""])
        let history: [Row] = [["role": "user", "content": String(repeating: "测", count: count)]]
        XCTAssertNoThrow(try AgentRequestBudget.plan(history: history, limit: 12_000, system: system, tools: schemas))
        XCTAssertThrowsError(try AgentRequestBudget.plan(history: history, limit: 12_000, system: system, tools: schemas, retryHint: hint)) { error in
            XCTAssertTrue(error.localizedDescription.contains("12079"))
            XCTAssertTrue(error.localizedDescription.contains("12000"))
        }
        XCTAssertNoThrow(try AgentRequestBudget.plan(history: history, limit: 12_079, system: system, tools: schemas, retryHint: hint))
    }

    func testOversizedUserAndSingleCallFailWithoutSendingIncompleteMessages() {
        let photo: [Row] = [["type": "image_url", "image_url": ["url": "image-marker"]]]
        let history = [question] + batch(["old"], reasoning: 20, output: 40) + [["role": "user", "content": photo]]
        XCTAssertThrowsError(try AgentRequestBudget.plan(history: history, limit: 1900, system: "sys", tools: schemas)) { error in
            XCTAssertTrue(error.localizedDescription.contains("1900"))
            XCTAssertFalse(error.localizedDescription.contains("image-marker"))
        }
        let large = [question] + batch(["tool"], reasoning: 3000, output: 20)
        XCTAssertThrowsError(try AgentRequestBudget.plan(history: large, limit: 2000, system: "sys", tools: schemas)) { error in
            XCTAssertTrue(error.localizedDescription.contains("1 条工具记录"))
        }
    }
}

private final class BudgetLog: StacioLogWriting {
    var message = ""
    func append(level: StacioLogLevel, category: String, message: String, sensitiveValues: [String]) {
        self.message = message
    }
}
