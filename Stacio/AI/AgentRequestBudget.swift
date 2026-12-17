import Foundation

/// Plans a request without changing the conversation or executing any tools.
@MainActor
enum AgentRequestBudget {
    typealias Row = [String: Any]
    enum Mode {
        case standard, summary, budgetSummary
        var summaryOnly: Bool { self != .standard }
    }

    // Local result metadata. Never infer execution status from terminal text.
    static let statusKey = "_toolStatus"
    static let headerKey = "_toolHeader"
    struct ToolHeader {
        let text: String
        let compact: String
        var shortPrefix: String?
        // The newest batch has never been presented to the model. Its command
        // results must survive even when tools are disabled for a final answer.
        var isExecution = false

        static let unconfirmedExit = ToolHeader(
            text: "终端已返回，未报告退出码。以下是本次命令的实际输出；若其中已有回答所需指标，直接作答，无需再读取终端或重复采样。\n",
            compact: "未确认", shortPrefix: "未报告退出码。\n"
        )
    }

    static let resultReserve = 256

    /// Last check on the messages the client will actually serialize. A prior
    /// turn with the same provider ID cannot satisfy a missing current result.
    static func validateReports(_ pending: Set<String>, in messages: [Row]) throws {
        guard !pending.isEmpty else { return }
        let missing = AgentRunError.transport("模型请求中缺少匹配的命令结果，已停止后续操作。")
        guard let assistant = messages.lastIndex(where: { $0["role"] as? String == "assistant" }),
              let calls = messages[assistant]["tool_calls"] as? [Row] else { throw missing }
        let ids = calls.compactMap { $0["id"] as? String }
        let replies = messages[(assistant + 1)...]
        guard ids.count == calls.count, Set(ids).count == ids.count,
              pending.isSubset(of: ids), replies.count == ids.count else { throw missing }
        for (id, reply) in zip(ids, replies) {
            guard reply["role"] as? String == "tool", reply["tool_call_id"] as? String == id else { throw missing }
            if pending.contains(id) {
                guard let body = reply["content"] as? String, !body.isEmpty else { throw missing }
            }
        }
    }

    // Reserve the next tool-free request before starting any side effects.
    // Account for the actual arguments, reasoning, user images and call IDs.
    static func canReport(user: Row, assistant: Row, system: String, limit: Int) -> Bool {
        guard let calls = assistant["tool_calls"] as? [Row] else { return false }
        let instruction: Row = ["role": "system", "content": system + summaryInstruction(.budgetSummary, retry: false)]
        var available = limit - AgentSession.historyCost(instruction) - AgentSession.historyCost(user) - AgentSession.historyCost(assistant)
        for call in calls {
            guard let id = call["id"] as? String else { return false }
            var reserve = resultReserve
            if let fn = call["function"] as? Row, let name = fn["name"] as? String,
               [AgentToolCatalog.configurationPrepare, AgentToolCatalog.configurationWrite].contains(name),
               let arguments = fn["arguments"] as? String {
                // A complete receipt can contain the path twice (backup_path).
                // Allow for both JSON-escaped copies and the digest/draft fields.
                let receipt = AgentConfigurationWrite.receipt(arguments: arguments, output: "")
                if let path = receipt["path"], let encoded = try? JSONEncoder().encode(path) {
                    reserve += 2 * encoded.count + 128
                }
            }
            available -= AgentSession.historyCost(["role": "tool", "tool_call_id": id]) + reserve
        }
        return available >= 0
    }

    private static func summaryInstruction(_ mode: Mode, retry: Bool) -> String {
        let start = retry ? "\n上次无正文，请总结。" : "\n本轮终端操作已结束。"
        let task = mode == .budgetSummary
            ? "告知用户因请求预算不足提前结束，仅凭已有结果说明未决事项。"
            : "只根据已有工具结果答复用户，区分已有结论与尚未取得的数据。"
        return start + task + "部分调用或输出可能已省略，不能据此推断操作成功。禁止继续调用工具。"
    }

    private static func allRejected(_ replies: ArraySlice<Row>) -> Bool {
        !replies.isEmpty && replies.allSatisfy { $0[statusKey] as? AgentToolStatus == .rejected }
    }

    struct Input {
        var messages: [Row]
        let tools: [Row]
        let mode: Mode
        var summaryOnly: Bool { mode.summaryOnly }
    }

    static func plan(history: [Row], limit: Int, system: String, tools: [Row],
                     mode: Mode = .standard, retryHint: String = "", log: StacioLogWriting? = nil) throws -> Input {
        guard let user = history.lastIndex(where: { $0["role"] as? String == "user" }) else {
            throw AgentRunError.transport("缺少本轮用户消息，请重新发送。")
        }
        let turn = history[user...]
        let results = turn.filter { $0["role"] as? String == "tool" }
        let schemaCost = mode.summaryOnly || tools.isEmpty ? 0 : String(
            decoding: try JSONSerialization.data(withJSONObject: tools), as: UTF8.self
        ).count
        func prefix(for mode: Mode, omittedLatest: Bool = false) -> Row {
            var instructions = system
            if mode.summaryOnly {
                // Replace the opening on retry. A retry must not displace the
                // last evidence or exceed a budget that fit the first summary.
                instructions += summaryInstruction(mode, retry: !retryHint.isEmpty)
                if let last = turn.lastIndex(where: { $0["role"] as? String == "assistant" }),
                   allRejected(turn[(last + 1)...]) {
                    instructions += "\n原始记录中最后一批工具调用均未执行，该批记录可能已省略。"
                } else if omittedLatest {
                    instructions += "\n最后一批记录已省略，请明确说明无法确认其结果，勿把先前结果当作最终状态。"
                }
            } else if !retryHint.isEmpty {
                instructions += "\n" + retryHint
            }
            return ["role": "system", "content": instructions]
        }
        func prepare(_ mode: Mode) -> Input? {
            var effectiveMode = mode
            var instructions = prefix(for: mode)
            let available = limit - (mode.summaryOnly ? 0 : schemaCost) - AgentSession.historyCost(instructions)
            var rows = AgentSession.recentHistory(history, budget: available, summaryOnly: mode.summaryOnly)
            if rows.isEmpty, mode.summaryOnly, !results.isEmpty {
                // An indivisible final call may be larger than the entire budget.
                // Never resume tools or present older observations as final state.
                effectiveMode = .budgetSummary
                instructions = prefix(for: effectiveMode, omittedLatest: true)
                rows = Array(turn)
                guard fitCurrentTurn(&rows, budget: limit - AgentSession.historyCost(instructions),
                                     priorReserve: 0, summaryOnly: true, omitLatest: true) != nil else { return nil }
            } else if mode == .summary, !rows.isEmpty, rows.count < turn.count {
                // A scheduled summary can also lose entire batches. Replan with
                // the explicit budget notice before marking the turn complete.
                return prepare(.budgetSummary)
            }
            guard !rows.isEmpty else { return nil }
            for i in rows.indices where rows[i]["role"] as? String == "tool" {
                rows[i].removeValue(forKey: statusKey)
                rows[i].removeValue(forKey: headerKey)
            }
            return Input(messages: [instructions] + rows, tools: effectiveMode.summaryOnly ? [] : tools, mode: effectiveMode)
        }

        // Replan locally before streaming. Never silently disable tools for a new user prompt.
        var input = prepare(mode)
        if input == nil, !mode.summaryOnly, !results.isEmpty { input = prepare(.budgetSummary) }
        if let log, input == nil || !results.isEmpty {
            let kept = (input?.messages ?? []).reversed().prefix { $0["role"] as? String != "user" }
                .filter { $0["role"] as? String == "tool" }
            let trimmed = results.count != kept.count || zip(results, kept.reversed()).contains {
                ($0.0["content"] as? String) != ($0.1["content"] as? String)
            }
            if input == nil || trimmed || input?.mode != mode {
                let mode = input.map { $0.summaryOnly ? "summary" : "trim" } ?? "blocked"
                let reasoning = turn.reduce(0) { $0 + (($1["reasoning_content"] as? String)?.count ?? 0) }
                let arguments = turn.flatMap { $0["tool_calls"] as? [Row] ?? [] }.reduce(0) {
                    $0 + ((($1["function"] as? Row)?["arguments"] as? String)?.count ?? 0)
                }
                let output = results.reduce(0) { $0 + (($1["content"] as? String)?.count ?? 0) }
                let retained = kept.reduce(0) { $0 + (($1["content"] as? String)?.count ?? 0) }
                log.append(level: input == nil ? .warning : .info, category: "AI",
                           message: "agent.request.budget mode=\(mode) limit=\(limit) schema=\(schemaCost) user=\(AgentSession.historyCost(history[user])) reasoning=\(reasoning) arguments=\(arguments) results=\(results.count) output=\(output) kept=\(retained)")
            }
        }
        guard let input else {
            if !results.isEmpty {
                throw AgentRunError.transport("已取得 \(results.count) 条工具记录。最新一组调用和推理无法在 \(limit) 字符内完整回传，已停止继续执行。请查看上方结果，或在模型设置中提高请求预算。")
            }
            let required = AgentSession.historyCost(history[user]) + AgentSession.historyCost(prefix(for: mode)) + schemaCost
            throw AgentRunError.transport("本轮输入、附件、系统指令和工具定义至少需要 \(required) 字符，当前请求预算为 \(limit) 字符。请缩短输入或在模型设置中提高请求预算。")
        }
        return input
    }

    private struct Observation {
        let index: Int
        let text: String
        let count: Int
        let header: ToolHeader?
        var share: Int

        @MainActor func clipped(status: AgentToolStatus?) -> String {
            if let header {
                // Never send a partial JSON receipt or split an exit code. Only
                // a tool-free summary may replace a header with a short status.
                let length = header.text.count
                if let prefix = header.shortPrefix, share < 128, share >= prefix.count + 3 {
                    return prefix + AgentSession.excerpt(text.dropFirst(length), limit: share - prefix.count)
                }
                if length > share { return header.compact.count <= share ? header.compact : "已省略" }
                return header.text + AgentSession.excerpt(text.dropFirst(length), limit: share - length,
                    omission: header.isExecution ? AgentCommandResult.outputOmission : "…")
            }
            if share < 32 {
                if status == .rejected { return "未执行" }
                if status == .failure { return "失败" }
                if status == .cancelled { return "已取消" }
            }
            return AgentSession.excerpt(text, limit: share)
        }
    }

    /// Only a tool-free summary may omit batches. Retain actual observations
    /// before a final batch of rejections, even without an exit code.
    static func fitCurrentTurn(_ rows: inout [Row], budget: Int, priorReserve: Int,
                               summaryOnly: Bool, omitLatest: Bool = false) -> Int? {
        var remaining = budget - AgentSession.historyCost(rows[0])
        guard remaining >= 0 else { return nil }
        let starts = rows.indices.filter { rows[$0]["role"] as? String == "assistant" }
        guard starts.first == 1 else { return rows.count == 1 ? remaining : nil }
        let ranges = zip(starts, starts.dropFirst() + [rows.count]).map { $0..<$1 }
        let newest = ranges[ranges.count - 1]
        let mustReport = newest.contains { (rows[$0][headerKey] as? ToolHeader)?.isExecution == true }
        guard !(omitLatest && mustReport) else { return nil }
        var kept = IndexSet(integer: 0)
        var outputs: [Observation] = []
        var needsAllRemainingSpace = false

        // Admit only whole batches. Try smaller excerpts if the first batch
        // would otherwise block a summary, keeping both ends of each result.
        func retain(_ range: Range<Int>) -> Bool {
            guard !needsAllRemainingSpace else { return false }
            var batch: [Observation] = []
            var fixed = 0
            for i in range {
                if rows[i]["role"] as? String == "tool", let text = rows[i]["content"] as? String {
                    fixed += AgentSession.historyCost(rows[i], excludingContent: true)
                    let count = text.count
                    let header = rows[i][headerKey] as? ToolHeader
                    let protected = range == newest && header?.isExecution == true
                    let share = min(count, max(protected ? resultReserve : 128, header?.text.count ?? 0))
                    batch.append(Observation(index: i, text: text, count: count, header: header, share: share))
                } else {
                    fixed += AgentSession.historyCost(rows[i])
                }
                guard fixed <= remaining else { return false }
            }
            let preferred = batch.reduce(fixed) { $0 + $1.share }
            var cost = preferred
            if cost > remaining && summaryOnly && kept.count == 1 {
                cost = fixed
                for i in batch.indices {
                    if !mustReport || batch[i].header?.isExecution != true {
                        batch[i].share = min(batch[i].count, 3)
                    }
                    cost += batch[i].share
                }
            }
            guard cost <= remaining else { return false }
            // If the preferred batch cannot get its usual minimum, spend the
            // remainder on its observations before admitting any older calls.
            needsAllRemainingSpace = cost < preferred
            remaining -= cost
            kept.insert(integersIn: range)
            outputs += batch
            return true
        }

        if summaryOnly {
            let older = ranges.dropLast().reversed()
            func hasEvidence(_ range: Range<Int>) -> Bool {
                range.contains {
                    let status = rows[$0][statusKey] as? AgentToolStatus
                    return status == .success || status == .returned || (rows[$0][headerKey] as? ToolHeader)?.isExecution == true
                }
            }
            let observations = older.filter(hasEvidence)
            if omitLatest {
                for range in observations { _ = retain(range) }
                guard kept.count > 1 else { return nil }
            } else if allRejected(rows[newest].dropFirst()), let useful = observations.first(where: retain) {
                _ = retain(newest)
                for range in observations where range != useful { _ = retain(range) }
            } else {
                guard retain(newest) else { return nil }
                for range in observations { _ = retain(range) }
            }
            for range in older where !hasEvidence(range) { _ = retain(range) }
        } else {
            for range in ranges where !retain(range) { return nil }
        }

        // Short results donate their excess. Give recent observations up to 256
        // characters before reserving prior context, then share any remainder.
        func distribute(_ indices: [Int], target: Int, reserve: Int) {
            let order = indices.sorted { outputs[$0].count - outputs[$0].share < outputs[$1].count - outputs[$1].share }
            for (offset, i) in order.enumerated() {
                let extra = min(max(0, min(target, outputs[i].count) - outputs[i].share),
                                max(0, remaining - reserve) / (order.count - offset))
                outputs[i].share += extra
                remaining -= extra
            }
        }
        distribute(outputs.indices.filter { newest.contains(outputs[$0].index) }, target: 256, reserve: 0)
        distribute(Array(outputs.indices), target: .max, reserve: kept.count == rows.count ? priorReserve : 0)
        for output in outputs where output.share < output.count {
            rows[output.index]["content"] = output.clipped(status: rows[output.index][statusKey] as? AgentToolStatus)
        }
        if kept.count < rows.count { rows = kept.map { rows[$0] } }
        return remaining
    }
}
