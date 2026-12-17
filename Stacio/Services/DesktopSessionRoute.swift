import Foundation
import StacioCoreBindings

enum DesktopRouteError: LocalizedError {
    case invalidRoute
    case missingGateway
    case routeChanged
    case stopped
    case connectionFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidRoute: "桌面会话的 SSH 隧道配置无效，请在会话设置中重新选择连接方式。"
        case .missingGateway: "找不到此桌面会话指定的 SSH 网关，请在会话设置中重新选择。"
        case .routeChanged: "桌面目标或 SSH 网关已更改，请重新打开桌面会话。"
        case .stopped: "桌面隧道已停止，请重新启用后连接。"
        case .connectionFailed(let message): message
        }
    }
}

enum DesktopSessionRoute {
    private static let prefix = "desktop-route:"

    static func manages(_ profile: TunnelProfile) -> Bool {
        profile.localPort == 0 && profile.id.hasPrefix(prefix)
    }

    static func record(session: SessionRecord, configJSON: String?, databasePath: String) throws -> TunnelProfileRecord? {
        let kind = session.protocol.lowercased()
        guard (kind == "vnc" || kind == "rdp"), let port = UInt16(exactly: session.port), port > 0,
              let gateway = try gatewayID(from: configJSON)
        else { return nil }
        return TunnelProfileRecord(profile: TunnelProfile(id: profileID(sessionID: session.id, databasePath: databasePath), kind: .local, localHost: "127.0.0.1",
            localPort: 0, remoteHost: session.host, remotePort: port), sessionId: session.id, endpointSessionId: gateway)
    }

    static func records(databasePath: String) throws -> [TunnelProfileRecord] {
        try listDesktopRouteSessions(databasePath: databasePath, includeGateways: false).compactMap {
            try? record(session: $0.session, configJSON: $0.configJson, databasePath: databasePath)
        }
    }

    static func profileID(sessionID: String, databasePath: String) -> String {
        let scope = URL(fileURLWithPath: databasePath).standardizedFileURL.path
        return prefix + CoreBridge.fingerprintHostKey(Array("\(scope)\u{0}\(sessionID)".utf8))
    }

    static func gatewayID(from configJSON: String?) throws -> String? {
        guard let configJSON else { return nil }
        guard let object = try JSONSerialization.jsonObject(with: Data(configJSON.utf8)) as? [String: Any] else {
            throw DesktopRouteError.invalidRoute
        }
        guard let raw = object["desktopGatewayID"] else { return nil }
        guard let value = raw as? String else { throw DesktopRouteError.invalidRoute }
        let id = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.utf8.count <= 256 else { throw DesktopRouteError.invalidRoute }
        return id
    }

}

/// A short-lived snapshot. Never cache it across authentication or automatic retries.
struct DesktopRouteCatalog: TunnelEndpointSessionResolving {
    private let sessions: [String: DesktopRouteSession]

    init(databasePath: String) throws {
        let rows = try listDesktopRouteSessions(databasePath: databasePath, includeGateways: true)
        sessions = Dictionary(uniqueKeysWithValues: rows.map { ($0.session.id, $0) })
    }

    func resolveEndpointSession(id: String) throws -> SessionRecord {
        guard let session = sessions[id] else { throw TunnelEndpointSessionResolutionError.missingSession }
        return session.session
    }

    func configJSON(id: String, databasePath: String) throws -> String? {
        guard let session = sessions[id] else { throw TunnelEndpointSessionResolutionError.missingSession }
        return session.configJson
    }
}

/// Maps a saved desktop route to the core's reserved listener.
final class DesktopForwardRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var forwards: [String: DesktopForward] = [:]

    func forward(for id: String) -> DesktopForward? { lock.withLock { forwards[id] } }

    func reserve(profile: TunnelProfile, cancellation: Progress?) throws -> DesktopForward {
        try lock.withLock {
            guard cancellation?.isCancelled != true else { throw CancellationError() }
            if let forward = forwards[profile.id] { return forward }
            let forward = try StacioCoreBindings.reserveDesktopForward(host: profile.remoteHost, port: profile.remotePort)
            forwards[profile.id] = forward
            return forward
        }
    }

    func remove(_ id: String, matching forward: DesktopForward) {
        lock.withLock {
            if forwards[id]?.runtimeId == forward.runtimeId { forwards.removeValue(forKey: id) }
        }
    }
}
