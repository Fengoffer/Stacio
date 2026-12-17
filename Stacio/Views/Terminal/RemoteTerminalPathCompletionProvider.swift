import Foundation
import StacioCoreBindings

public final class RemoteTerminalPathCompletionProvider: TerminalPathCompletionProviding {
    public var onCandidatesUpdated: (() -> Void)?

    private struct CachedCandidates {
        let values: [TerminalPathCompletionCandidate]
        let storedAtUptime: TimeInterval
    }

    private static let defaultCacheLifetime: TimeInterval = 2

    private let bridge: RemoteFilesBridging
    private let liveSessionContextProvider: () -> TunnelLiveSessionContext?
    private let currentDirectoryProvider: () -> String
    private let cacheLifetime: TimeInterval
    private let uptimeProvider: () -> TimeInterval
    private let queue = DispatchQueue(label: "Stacio.RemoteTerminalPathCompletionProvider", qos: .userInitiated)
    private let lock = NSLock()
    private var cachedCandidatesByPath: [String: CachedCandidates] = [:]
    private var inFlightRefreshesByPath: [String: UUID] = [:]

    public convenience init(
        bridge: RemoteFilesBridging = CoreBridgeRemoteFilesBridge(),
        liveSessionContextProvider: @escaping () -> TunnelLiveSessionContext?,
        currentDirectoryProvider: @escaping () -> String
    ) {
        self.init(
            bridge: bridge,
            liveSessionContextProvider: liveSessionContextProvider,
            currentDirectoryProvider: currentDirectoryProvider,
            cacheLifetime: Self.defaultCacheLifetime,
            uptimeProvider: { ProcessInfo.processInfo.systemUptime }
        )
    }

    init(
        bridge: RemoteFilesBridging,
        liveSessionContextProvider: @escaping () -> TunnelLiveSessionContext?,
        currentDirectoryProvider: @escaping () -> String,
        cacheLifetime: TimeInterval,
        uptimeProvider: @escaping () -> TimeInterval
    ) {
        self.bridge = bridge
        self.liveSessionContextProvider = liveSessionContextProvider
        self.currentDirectoryProvider = currentDirectoryProvider
        self.cacheLifetime = max(cacheLifetime, 0)
        self.uptimeProvider = uptimeProvider
    }

    public func candidates(for request: TerminalPathCompletionRequest) throws -> [TerminalPathCompletionCandidate] {
        let remotePath = resolvedRemotePath(for: request.parentPath)
        if let cached = freshCachedCandidates(for: remotePath) {
            return Self.filtered(cached.values, prefix: request.namePrefix)
        }
        refresh(remotePath: remotePath)
        return []
    }

    public func warm(parentPath: String) {
        let remotePath = resolvedRemotePath(for: parentPath)
        invalidateCachedCandidates(for: remotePath)
        refresh(remotePath: remotePath)
    }

    func invalidateAllCachedCandidates() {
        lock.lock()
        cachedCandidatesByPath.removeAll()
        // A late response from an invalidated request must not restore stale entries.
        inFlightRefreshesByPath.removeAll()
        lock.unlock()
    }

    private func refresh(remotePath: String) {
        guard let context = liveSessionContextProvider(),
              let refreshID = beginRefresh(for: remotePath)
        else {
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            let candidates: [TerminalPathCompletionCandidate]
            do {
                let entries = try bridge.listLiveRemoteDirectory(
                    config: context.config,
                    secret: context.secret,
                    expectedFingerprintSHA256: context.expectedFingerprintSHA256,
                    remotePath: remotePath
                )
                candidates = Self.candidates(from: entries)
            } catch {
                candidates = []
            }
            self.store(candidates, for: remotePath, refreshID: refreshID)
            DispatchQueue.main.async { [weak self] in
                self?.onCandidatesUpdated?()
            }
        }
    }

    private func resolvedRemotePath(for parentPath: String) -> String {
        let path = parentPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.isEmpty || path == "." {
            return currentDirectoryProvider()
        }
        if path == "~" || path.hasPrefix("~/") || path.hasPrefix("/") {
            return path
        }
        let base = currentDirectoryProvider()
        if base.isEmpty || base == "~" {
            return "~/\(path)"
        }
        if base.hasSuffix("/") {
            return base + path
        }
        return base + "/" + path
    }

    private func freshCachedCandidates(for remotePath: String) -> CachedCandidates? {
        lock.lock()
        defer { lock.unlock() }
        guard let cached = cachedCandidatesByPath[remotePath] else {
            return nil
        }
        guard uptimeProvider() - cached.storedAtUptime < cacheLifetime else {
            cachedCandidatesByPath.removeValue(forKey: remotePath)
            return nil
        }
        return cached
    }

    private func beginRefresh(for remotePath: String) -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        guard inFlightRefreshesByPath[remotePath] == nil else {
            return nil
        }
        let refreshID = UUID()
        inFlightRefreshesByPath[remotePath] = refreshID
        return refreshID
    }

    private func store(
        _ candidates: [TerminalPathCompletionCandidate],
        for remotePath: String,
        refreshID: UUID
    ) {
        lock.lock()
        guard inFlightRefreshesByPath[remotePath] == refreshID else {
            lock.unlock()
            return
        }
        cachedCandidatesByPath[remotePath] = CachedCandidates(
            values: candidates,
            storedAtUptime: uptimeProvider()
        )
        inFlightRefreshesByPath.removeValue(forKey: remotePath)
        lock.unlock()
    }

    private func invalidateCachedCandidates(for remotePath: String) {
        lock.lock()
        cachedCandidatesByPath.removeValue(forKey: remotePath)
        inFlightRefreshesByPath.removeValue(forKey: remotePath)
        lock.unlock()
    }

    private static func candidates(from entries: [RemoteFileEntry]) -> [TerminalPathCompletionCandidate] {
        entries.compactMap { entry in
            let name = lastPathComponent(entry.path)
            guard name.isEmpty == false,
                  name != ".",
                  name != ".."
            else {
                return nil
            }
            return TerminalPathCompletionCandidate(
                name: name,
                isDirectory: entry.kind == .directory
            )
        }
        .sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private static func filtered(
        _ candidates: [TerminalPathCompletionCandidate],
        prefix: String
    ) -> [TerminalPathCompletionCandidate] {
        candidates.filter {
            $0.name.range(of: prefix, options: [.caseInsensitive, .anchored]) != nil
                && $0.name.caseInsensitiveCompare(prefix) != .orderedSame
        }
    }

    private static func lastPathComponent(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard trimmed.isEmpty == false else {
            return path == "/" ? "/" : ""
        }
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }
}
