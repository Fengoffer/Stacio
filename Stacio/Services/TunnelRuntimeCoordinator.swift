import Foundation
import StacioCoreBindings

@MainActor
protocol TunnelRuntimeObserving: AnyObject {
    func tunnelProfilesDidChange(database: String)
    func tunnelRuntimeDidChange(_ status: TunnelRuntimeStatus)
}

@MainActor
public final class TunnelRuntimeCoordinator {
    public static let shared = TunnelRuntimeCoordinator()

    private struct Entry {
        let generation = UUID()
        let cancellation = Progress(totalUnitCount: 1)
        let record: TunnelProfileRecord
        let bridge: TunnelRuntimeBridging
        let desktopGatewayFingerprint: String?
        var context: TunnelLiveSessionContext?
        var needsSavedContext: Bool
        var status: TunnelRuntimeStatus
        var connecting = false
        var polling = false
        var retryAttempt = 0
        var retryWorkItem: DispatchWorkItem?
    }

    // Starts and final cleanup for one profile must run in order: a cancelled
    // handshake must never install a listener after its replacement has started.
    @MainActor private final class Lane {
        let queue = DispatchQueue(label: "Stacio.tunnel.connection", qos: .userInitiated)
        var pending = 0
    }
    private var lanes: [String: Lane] = [:]
    private var entries: [String: Entry] = [:]
    private let observers = NSHashTable<AnyObject>.weakObjects()
    private var pollTimer: Timer?
    private let pollInterval: TimeInterval
    private let retryDelay: (Int) -> TimeInterval

    public init(pollInterval: TimeInterval = 1, retryDelay: ((Int) -> TimeInterval)? = nil) {
        self.pollInterval = max(0.1, pollInterval)
        self.retryDelay = retryDelay ?? { RemoteSSHReconnectPolicy.automaticDelaySeconds(forAttempt: $0) }
    }

    func observe(_ observer: TunnelRuntimeObserving) { observers.add(observer) }

    func profilesChanged(database: String, sender: TunnelRuntimeObserving? = nil) {
        for case let observer as TunnelRuntimeObserving in observers.allObjects where observer !== sender {
            observer.tunnelProfilesDidChange(database: database)
        }
    }

    func desktopCatalogChanged(databasePath: String) {
        let desktopEntries = entries.values.filter { entry in
            guard DesktopSessionRoute.manages(entry.record.profile), let owner = entry.record.sessionId else { return false }
            return entry.record.profile.id == DesktopSessionRoute.profileID(sessionID: owner, databasePath: databasePath)
        }
        if !desktopEntries.isEmpty, let catalog = try? DesktopRouteCatalog(databasePath: databasePath) {
            for entry in desktopEntries {
                let id = entry.record.profile.id
                do {
                    let fingerprint = try CoreBridgeTunnelRuntimeBridge.desktopFingerprint(
                        record: entry.record, path: databasePath, resolver: catalog)
                    if fingerprint != entry.desktopGatewayFingerprint { remove(profileID: id) }
                } catch {
                    remove(profileID: id)
                }
            }
        }
        profilesChanged(database: URL(fileURLWithPath: databasePath).standardizedFileURL.path)
    }

    private static func invalidatesDesktopRoute(_ error: Error) -> Bool {
        error is DesktopRouteError || error is SSHProxyJumpConfigError || error is TunnelEndpointSessionResolutionError
    }

    private func publish(_ status: TunnelRuntimeStatus) {
        for case let observer as TunnelRuntimeObserving in observers.allObjects {
            observer.tunnelRuntimeDidChange(status)
        }
    }

    public func start(record: TunnelProfileRecord, bridge: TunnelRuntimeBridging) throws -> TunnelRuntimeStatus {
        let id = record.profile.id
        let isDesktop = DesktopSessionRoute.manages(record.profile)
        let gateway: String?
        do {
            gateway = isDesktop ? try bridge.desktopGatewayFingerprint(for: record) : nil
        } catch {
            if Self.invalidatesDesktopRoute(error) { remove(profileID: id) }
            throw error
        }
        if isDesktop, let entry = entries[id], entry.record != record || entry.desktopGatewayFingerprint != gateway {
            let status = try stop(record: entry.record, state: entry.status.state, bridge: entry.bridge)
            guard status.state == .stopped else { throw DesktopRouteError.stopped }
        }
        if let entry = entries[id], entry.status.state == .starting || entry.status.state == .running {
            return entry.status
        }
        // The current tab is UI state: snapshot it here. Saved endpoints may
        // probe a host key and are resolved on the worker instead.
        let saved = !(record.endpointSessionId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let context = saved ? nil : try bridge.resolveLiveSessionContext(for: record)
        let status = TunnelRuntimeStatus(profileId: id, state: .starting, message: "starting")
        entries[id] = Entry(record: record, bridge: bridge, desktopGatewayFingerprint: gateway,
                            context: context, needsSavedContext: saved, status: status)
        connect(id)
        publish(status)
        return status
    }

    public func stop(record: TunnelProfileRecord, state: TunnelState, bridge: TunnelRuntimeBridging) throws -> TunnelRuntimeStatus {
        let id = record.profile.id
        let entry = entries[id]
        let owner = entry?.bridge ?? bridge
        entry?.retryWorkItem?.cancel()
        entry?.cancellation.cancel()
        // This invalidates a reserved start in the core immediately. Also close
        // again on the lane if the worker had not reached reservation yet.
        let stopped = try owner.stop(profile: record.profile, state: entry == nil ? state : .starting)
        guard stopped.profileId == id, stopped.state == .stopped else { return stopped }
        entries.removeValue(forKey: id)
        if entry?.connecting == true {
            enqueue(id, work: { try? owner.stop(profile: record.profile, state: .starting) }) { _ in }
        }
        refreshPolling()
        publish(stopped)
        return stopped
    }

    public func remove(profileID: String) {
        guard let entry = entries[profileID] else { return }
        _ = try? stop(record: entry.record, state: entry.status.state, bridge: entry.bridge)
    }

    public func status(profileID: String) -> TunnelRuntimeStatus? { entries[profileID]?.status }

    func desktopPort(profileID: String) -> UInt16? {
        guard let entry = entries[profileID], entry.status.state == .running else { return nil }
        return entry.bridge.desktopPort(profileID: profileID)
    }

    func reservedDesktopPort(profileID: String) -> UInt16? {
        guard let entry = entries[profileID], entry.status.state == .starting || entry.status.state == .running else { return nil }
        return entry.bridge.desktopPort(profileID: profileID)
    }

    func forwardIDForDesktop(record: TunnelProfileRecord, bridge: TunnelRuntimeBridging, cancellation: Progress) async throws -> String {
        let id = record.profile.id
        guard !cancellation.isCancelled else { throw CancellationError() }
        _ = try start(record: record, bridge: bridge)
        guard let generation = entries[id]?.generation else { throw DesktopRouteError.stopped }
        while let entry = entries[id], entry.generation == generation {
            guard !cancellation.isCancelled else { throw CancellationError() }
            switch entry.status.state {
            case .running:
                guard let runtimeID = entry.bridge.desktopForwardID(profileID: id) else { throw DesktopRouteError.invalidRoute }
                return runtimeID
            case .failed: throw DesktopRouteError.connectionFailed(L10n.Tunnels.detail(entry.status.message))
            case .stopped: throw DesktopRouteError.stopped
            case .starting:
                if entry.retryWorkItem != nil { throw DesktopRouteError.connectionFailed(entry.status.message) }
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        throw DesktopRouteError.stopped
    }

    func record(profileID: String) -> TunnelProfileRecord? { entries[profileID]?.record }

    public func endpointIdentity(profileID: String) -> String? {
        guard let config = entries[profileID]?.context?.config else { return nil }
        let username = config.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return nil }
        return (username.isEmpty ? "" : "\(username)@") + "\(host):\(config.port)"
    }

    private func enqueue<Value>(_ id: String, work: @escaping () -> Value, completion: @escaping @MainActor (Value) -> Void) {
        let lane = lanes[id] ?? Lane()
        lanes[id] = lane
        lane.pending += 1
        lane.queue.async {
            let result = work()
            DispatchQueue.main.async {
                lane.pending -= 1
                if lane.pending == 0 { self.lanes.removeValue(forKey: id) }
                completion(result)
            }
        }
    }

    private func connect(_ id: String) {
        guard var entry = entries[id] else { return }
        entry.connecting = true
        entry.retryWorkItem = nil
        entries[id] = entry
        let (bridge, record, generation) = (entry.bridge, entry.record, entry.generation)
        let expectedGateway = entry.desktopGatewayFingerprint
        let (saved, snapshot, cancellation) = (entry.needsSavedContext, entry.context, entry.cancellation)
        enqueue(id, work: {
            func checkRoute() throws {
                guard !cancellation.isCancelled else { throw CancellationError() }
                if DesktopSessionRoute.manages(record.profile),
                   try bridge.desktopGatewayFingerprint(for: record) != expectedGateway {
                    throw DesktopRouteError.routeChanged
                }
            }
            var context = snapshot
            let result = Result { () -> TunnelRuntimeStatus in
                // A retry may run after a catalog edit, and host-key confirmation
                // can leave a previously valid endpoint pending for some time.
                guard !cancellation.isCancelled else { throw CancellationError() }
                if DesktopSessionRoute.manages(record.profile) {
                    context = try bridge.resolveDesktopContext(for: record, expectedGateway: expectedGateway)
                } else if saved {
                    context = try bridge.resolveLiveSessionContext(for: record)
                }
                try checkRoute()
                guard !cancellation.isCancelled else { throw CancellationError() }
                return try bridge.start(record: record, liveSessionContext: context, cancellation: cancellation)
            }
            return (result, context)
        }) { result, context in
            guard var current = self.entries[id], current.generation == generation else { return }
            current.connecting = false
            if let context {
                current.context = context
                current.needsSavedContext = DesktopSessionRoute.manages(record.profile)
            }
            self.entries[id] = current
            self.handle(result, id: id)
        }
    }

    public func pollNow() {
        for id in Array(entries.keys) {
            guard let entry = entries[id], Self.shouldPoll(entry) else { continue }
            entries[id]?.polling = true
            enqueue(id, work: { Result { try entry.bridge.poll(profileID: id) } }) { result in
                guard self.entries[id]?.generation == entry.generation else { return }
                self.entries[id]?.polling = false
                self.handle(result, id: id)
            }
        }
    }

    private static func shouldPoll(_ entry: Entry) -> Bool {
        !entry.connecting && !entry.polling && entry.retryWorkItem == nil && (entry.status.state == .running || entry.status.state == .starting)
    }

    private func handle(_ result: Result<TunnelRuntimeStatus, Error>, id: String) {
        guard var entry = entries[id] else { return }
        let previous = entry.status
        let status: TunnelRuntimeStatus
        var retryReason: String?
        switch result {
        case .success(let received) where received.profileId != id:
            status = TunnelRuntimeStatus(profileId: id, state: .failed, message: "隧道状态与配置不匹配")
        case .success(let received):
            status = received
            if received.state == .running {
                entry.retryAttempt = 0
            } else if received.state == .stopped || received.message.hasPrefix("reconnecting") {
                retryReason = received.message
            }
            // An explicit failure (e.g. missing_live_session_context) needs
            // user action. The core emits a reconnecting status on disconnect.
        case .failure(let error):
            let reason = TunnelDiagnosticRedactor.redact(error)
            status = TunnelRuntimeStatus(profileId: id, state: .failed, message: reason)
            if Self.isPortConflict(error) {
                entry.status = TunnelRuntimeStatus(profileId: id, state: .failed, message: "本地端口已被占用，请释放端口后重新启动隧道。")
                releaseDesktopListenerIfFailed(entry)
                entries[id] = entry
                refreshPolling()
                publish(entry.status)
                return
            }
            if Self.canRetry(error) { retryReason = reason }
        }

        if let retryReason {
            entry.retryAttempt += 1
            let delay = retryDelay(entry.retryAttempt)
            let generation = entry.generation
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.entries[id]?.generation == generation else { return }
                self.connect(id)
            }
            entry.status = TunnelRuntimeStatus(profileId: id, state: .starting,
                message: "重连中（第\(entry.retryAttempt)次，约\(Int(ceil(delay)))秒后）：\(retryReason)")
            entry.retryWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            entry.status = status
            releaseDesktopListenerIfFailed(entry)
        }
        entries[id] = entry
        refreshPolling()
        if previous != entry.status { publish(entry.status) }
    }

    private func releaseDesktopListenerIfFailed(_ entry: Entry) {
        guard entry.status.state == .failed, DesktopSessionRoute.manages(entry.record.profile) else { return }
        _ = try? entry.bridge.stop(profile: entry.record.profile, state: .starting)
    }

    private static func isPortConflict(_ error: Error) -> Bool {
        if error as? TunnelError == .LocalPortInUse { return true }
        if case let SshRuntimeError.Transport(message) = error { return message.contains("TUNNEL_LOCAL_PORT_IN_USE") }
        return false
    }

    private static func canRetry(_ error: Error) -> Bool {
        if let ssh = error as? SshRuntimeError {
            switch ssh {
            case .Timeout: return true
            case .Transport(let message):
                return message != "TUNNEL_LOCAL_BIND_FAILED" && !(message.hasPrefix("SSH_REMOTE_FORWARD_FAILED:") && message.contains("Session(-32)"))
            default: return false
            }
        }
        return error as? TunnelError == .SshFailed
    }

    private func refreshPolling() {
        guard entries.values.contains(where: Self.shouldPoll) else {
            pollTimer?.invalidate()
            pollTimer = nil
            return
        }
        guard pollTimer == nil else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollNow() }
        }
    }
}
