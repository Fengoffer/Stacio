import Foundation

/// Local metadata only. No account, credential reference, private key or
/// connection configuration is exposed to the model.
struct AgentSavedDestination: Equatable {
    let id: String
    let name: String
    let host: String
    let port: UInt32
    let kind: String
    let tags: [String]
    // Used only for a user-qualified address; never include it in discovery results sent to the model.
    var username: String? = nil

    // Only unambiguous references may reopen an earlier target. A word like
    // "continue" inside a fresh request does not authorize the last machine.
    static func refersOnlyToPreviousTarget(_ text: String) -> Bool {
        let patterns = [
            #"^(?:请)?(?:继续|重试|再试(?:一次|一下)?|再试试|重连|重新连接|继续(?:检查|查看|查询)(?:磁盘|日志|负载|内存|状态|输出))$"#,
            #"^(?:please )?(?:retry|try again|continue|reconnect)$"#,
            #"^(?:请)?(?:继续)?(?:检查|查看|查询|查|连接|重连)?(?:刚才那台|之前那台|那台|这台|同一台)(?:主机|服务器|终端|会话)?(?:的?(?:磁盘|日志|负载|内存|状态|输出))?$"#,
            #"^(?:(?:reconnect to|connect to|continue on|check) )?(?:the same host|same host|that server)$"#
        ]
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "。！？!?."))).lowercased()
        return patterns.contains { request.range(of: $0, options: .regularExpression) != nil }
    }

    // Treat a host:port written by the user as one identifier. In particular,
    // a model-supplied profile name must not discard an unknown host or port.
    private static let endpointPattern = try! NSRegularExpression(pattern:
        #"(?i)(?<![a-z0-9_.:\-])(?:\[([0-9a-f:.%\w-]+)\]|([a-z0-9_][a-z0-9_.-]*)):([0-9]+)(?![a-z0-9_-]|\.[a-z0-9])"#)

    private static func mentions(_ value: String, in text: String) -> Bool {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let first = key.first, let last = key.last else { return false }
        // Han text has no spaces between words. Accept explicit delimiters and
        // common request grammar, but never a suffix of an unknown name (预生产).
        let han = #"\p{Han}"#
        func isHan(_ c: Character) -> Bool { String(c).range(of: han, options: .regularExpression) != nil }
        let left = isHan(first)
            ? #"(?:(?<![\p{L}\p{N}_.-])|(?<=连接)|(?<=检查)|(?<=查看)|(?<=登录)|(?<=打开)|(?<=比较)|(?<=对比)|(?<=切换到)|(?<=会话))"#
            : #"(?<![a-z0-9_.:-])"#
        let right = isHan(last)
            ? #"(?![a-z0-9_-]|\.[a-z0-9])(?:(?![\p{L}\p{N}])|(?=的|并检查|并查看|并执行|上执行))"#
            : #"(?![a-z0-9_-]|\.[a-z0-9])"#
        let pattern = left + NSRegularExpression.escapedPattern(for: key) + right + #"(?!\]?:[0-9])"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func normalized(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: "：", with: ":")
    }

    func accepts(selector: String?) -> Bool {
        guard let selector else { return true }
        if let at = selector.lastIndex(of: "@") {
            guard let username, String(selector[..<at]) == username else { return false }
            let address = Self.normalized(String(selector[selector.index(after: at)...]))
            return address == Self.normalized(host) || address == addressHost || address == endpoint
        }
        return [id, name, host, endpoint].contains { Self.normalized($0) == Self.normalized(selector) }
    }

    // Separate changes of instruction, keeping qualifications like
    // "NAS，ID one" or "QA（qa.lab:2222）" attached to the target.
    private static let negation = #"(?:不要|不用|无需|禁止|(?<!分)别(?=\s*(?:再|去)?\s*(?:连接|登录|打开|访问|重连|切换))|不再|不准|不许|不(?=连接|登录|打开|要)|排除|\b(?:do not|don't|don’t|never|except|excluding|not)\b)"#
    private static let connectionVerb = #"(?:连接|重连|登录|打开|切换到|比较|对比|\b(?:connect|reconnect|open|compare|switch to)\b)"#
    private static let taskVerb = #"(?:检查|查看|查询|确认|执行|运行|读取|\b(?:check|inspect|verify|run|read)\b)"#
    private static let instructionBoundary = try! NSRegularExpression(pattern:
        #"(?:[,，。;；\n]+\s*(?:然后|再|并)?|(?:然后|并且|随后|改为|而是|并)|\s+(?:then|and|but|instead)\s+)\s*(?="#
        + negation + "|" + connectionVerb + "|" + taskVerb + ")", options: .caseInsensitive)

    static func matches(in request: String, among records: [Self], selector: String? = nil) -> [Self] {
        let text = request.replacingOccurrences(of: "：", with: ":")
        let clauses = instructionBoundary.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                                   withTemplate: "\u{0}").components(separatedBy: "\u{0}")
        var allowed = Set<String>(), excluded = Set<String>()
        var hasTarget = false
        for clause in clauses {
            // A negative mention can remove a positive one, never authorize
            // a selector. Process it even if both occur in the same clause.
            let negative = clause.range(of: negation, options: [.regularExpression, .caseInsensitive])
            let positive = String(clause[..<(negative?.lowerBound ?? clause.endIndex)])
            if let negative {
                let excludedText = String(clause[negative.upperBound...])
                excluded.formUnion(matchesList(excludedText, among: records, selector: nil, requireCompleteList: false).map(\.id))
            }
            if hasTarget && positive.trimmingCharacters(in: .whitespaces).range(of: "^" + taskVerb, options: [.regularExpression, .caseInsensitive]) != nil { continue }
            if positive.range(of: connectionVerb, options: [.regularExpression, .caseInsensitive]) != nil { hasTarget = true }
            allowed.formUnion(matchesList(positive, among: records, selector: selector).map(\.id))
        }
        return records.filter { allowed.contains($0.id) && !excluded.contains($0.id) }
    }

    private static func matchesList(_ text: String, among records: [Self], selector: String?, requireCompleteList: Bool = true) -> [Self] {
        let divider = #"(?:\s+(?:and|与|和|以及)\s+|、|(?<=[a-z0-9)\]）])\s*(?:和|与|以及)\s*|(?:和|与|以及)\s*(?=[a-z0-9\[]))"#
        let clauses = text.replacingOccurrences(of: divider, with: "\u{0}", options: [.regularExpression, .caseInsensitive])
            .components(separatedBy: "\u{0}")
        if clauses.count == 1 { return matchesClause(text, among: records, selector: selector) }
        var ids = Set<String>()
        for clause in clauses {
            let matches = matchesClause(clause, among: records, selector: selector)
            // An unnamed tool call may not silently resolve a partial list.
            if requireCompleteList && selector == nil && matches.isEmpty { return [] }
            ids.formUnion(matches.map(\.id))
        }
        return records.filter { ids.contains($0.id) }
    }

    private static let loginAddress = try! NSRegularExpression(pattern:
        #"(?<![A-Za-z0-9_.+@-])([A-Za-z0-9_.+-]+)@(\[[A-Za-z0-9:.%_-]+\]|[A-Za-z0-9_][A-Za-z0-9_.-]*)(?::([0-9]+))?(?![A-Za-z0-9_:@-]|\.[A-Za-z0-9])"#)

    private static func matchesClause(_ original: String, among records: [Self], selector: String?) -> [Self] {
        let text = normalized(original)
        // Preserve account case even though DNS names are case insensitive.
        // A malformed or unsupported login address must not degrade to a bare host.
        let source = original as NSString
        var eligible = records
        if original.contains("@") {
            let logins = loginAddress.matches(in: original, range: NSRange(location: 0, length: source.length))
            guard logins.count == 1, original.filter({ $0 == "@" }).count == 1, let login = logins.first else { return [] }
            let qualified = source.substring(with: login.range)
            eligible = records.filter { $0.accepts(selector: qualified) }
            if let selector, selector.contains("@") {
                guard eligible.contains(where: { $0.accepts(selector: selector) }), normalized(selector) == normalized(qualified) else { return [] }
            }
        }
        let range = NSRange(text.startIndex..., in: text)
        let endpoints = endpointPattern.matches(in: text, range: range)
        let unqualified = loginAddress.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
        let namesOnly = endpointPattern.stringByReplacingMatches(in: unqualified, range: NSRange(unqualified.startIndex..., in: unqualified), withTemplate: " ")
        let ids = records.filter { mentions($0.id, in: namesOnly) }
        // A bare token may be both a display name and another profile's ID.
        // Only a labelled ID disambiguates that collision by itself.
        let labelled = ids.filter { record in
            let key = NSRegularExpression.escapedPattern(for: record.id.lowercased())
            return namesOnly.range(of: #"(?<![a-z0-9_])id[\s:：=]+"# + key + #"(?![a-z0-9_.-])"#,
                                   options: .regularExpression) != nil
        }
        let idKeys = Set(ids.map { $0.id.lowercased() })
        var candidates = labelled
        if candidates.isEmpty {
            candidates = records.filter { record in
                if !idKeys.isEmpty {
                    return idKeys.contains(record.id.lowercased()) || idKeys.contains(record.name.lowercased())
                        || idKeys.contains(record.host.lowercased())
                }
                return mentions(record.name, in: namesOnly) || mentions(record.host, in: namesOnly)
            }
        }
        if !endpoints.isEmpty {
            let ns = text as NSString
            let addresses = Set(endpoints.map { ns.substring(with: $0.range) })
            // Multiple endpoints in one clause can only be narrowed by an
            // explicit selector. An unknown endpoint must not resolve another.
            if selector == nil, addresses.count > 1,
               !addresses.isSubset(of: Set(records.map(\.endpoint))) { return [] }
            let matched = records.filter { addresses.contains($0.endpoint) }
            candidates = candidates.isEmpty ? matched : candidates.filter { matched.contains($0) }
        }
        if original.contains("@") {
            candidates = eligible.filter { candidates.contains($0) || candidates.isEmpty && endpoints.isEmpty }
        }
        guard let selector else { return candidates }
        let key = normalized(selector)
        guard mentions(key, in: text) else { return [] }
        return candidates.filter { $0.accepts(selector: selector) }
    }

    private var addressHost: String {
        let host = host.lowercased()
        return host.contains(":") && !host.hasPrefix("[") ? "[" + host + "]" : host
    }

    private var endpoint: String { addressHost + ":" + String(port) }
}

@MainActor
struct AgentSavedSessionConnection {
    var destinations: () throws -> [AgentSavedDestination]
    var open: (AgentSavedDestination) async throws -> AgentTerminalSessionSummary
}
