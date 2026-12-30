import Foundation
import os

/// Durable per-node outgoing Edge Tools permission entry keyed by normalized lowercase `nodeFingerprint` (`#7191`).
///
/// Security invariants:
/// - Default OFF (fail-closed) for every paired node, including upgrades from legacy global `edgeToolsEnabled`.
/// - Strictly bound to `(nodeFingerprint, deviceId)`; re-pairing with a new `deviceId` stays OFF.
/// - On first successful `/edge/providers/register`, binds `pairingEpoch`; if an already-bound `pairingEpoch`
///   changes on the server (epoch rotation / re-pair), immediately resets `enabled = false` and clears `pairingEpoch`.
public struct EdgeNodePermissionEntry: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let deviceId: String
    public let pairingEpoch: String?
    public let updatedAt: Double

    public init(
        enabled: Bool,
        deviceId: String,
        pairingEpoch: String? = nil,
        updatedAt: Double = Date().timeIntervalSince1970
    ) {
        self.enabled = enabled
        self.deviceId = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEpoch = pairingEpoch?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pairingEpoch = (trimmedEpoch?.isEmpty == false) ? trimmedEpoch : nil
        self.updatedAt = updatedAt
    }
}

/// Outcome of verifying a server-observed `pairingEpoch` against the per-node allow-list (`#7191`).
public enum EdgePairingEpochOutcome: Sendable, Equatable {
    /// Previously unbound (`pairingEpoch == nil`); now durably bound to the observed epoch.
    case bound(String)
    /// Already bound and matches the observed epoch.
    case matched(String)
    /// Previously bound to a different epoch: entry has been reset to `enabled = false, pairingEpoch = nil`.
    case rotated(previous: String, observed: String)
    /// Node is not enabled or `deviceId` does not match.
    case notEnabled
}

/// Backing storage abstraction for `EdgeNodeAllowList` so unit tests stay isolated from `UserDefaults.standard`.
public protocol EdgeNodeAllowListStoring: Sendable {
    func loadEntries() -> [String: EdgeNodePermissionEntry]
    func saveEntries(_ entries: [String: EdgeNodePermissionEntry])
}

/// `UserDefaults`-backed JSON store under `"edgeNodePermissions.v1"`.
/// Intentionally NEVER reads legacy `"edgeToolsEnabled"` so upgrades are 100% fail-closed (`#7191`).
public final class UserDefaultsEdgeNodeAllowListStore: EdgeNodeAllowListStoring, @unchecked Sendable {
    public static let storageKey = "edgeNodePermissions.v1"

    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = UserDefaultsEdgeNodeAllowListStore.storageKey) {
        self.defaults = defaults
        self.key = key
    }

    public func loadEntries() -> [String: EdgeNodePermissionEntry] {
        guard let data = defaults.data(forKey: key),
              let raw = try? JSONDecoder().decode([String: EdgeNodePermissionEntry].self, from: data) else {
            return [:]
        }
        var normalized: [String: EdgeNodePermissionEntry] = [:]
        for (fp, entry) in raw {
            let normFp = EdgeNodeAllowList.normalizeFingerprint(fp)
            guard !normFp.isEmpty, !entry.deviceId.isEmpty else { continue }
            normalized[normFp] = entry
        }
        return normalized
    }

    public func saveEntries(_ entries: [String: EdgeNodePermissionEntry]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: key)
    }
}

/// In-memory store for deterministic unit tests and previews.
public final class MemoryEdgeNodeAllowListStore: EdgeNodeAllowListStoring, Sendable {
    private let box = OSAllocatedUnfairLock<[String: EdgeNodePermissionEntry]>(initialState: [:])

    public init(initial: [String: EdgeNodePermissionEntry] = [:]) {
        var norm: [String: EdgeNodePermissionEntry] = [:]
        for (k, v) in initial {
            let nk = EdgeNodeAllowList.normalizeFingerprint(k)
            if !nk.isEmpty { norm[nk] = v }
        }
        let snapshot = norm
        self.box.withLock { $0 = snapshot }
    }

    public func loadEntries() -> [String: EdgeNodePermissionEntry] {
        box.withLock { $0 }
    }

    public func saveEntries(_ entries: [String: EdgeNodePermissionEntry]) {
        box.withLock { $0 = entries }
    }
}

/// Thread-safe per-node outgoing Edge Tools allow-list (`#7191`).
public final class EdgeNodeAllowList: Sendable {
    private let store: any EdgeNodeAllowListStoring
    private let lock = OSAllocatedUnfairLock<[String: EdgeNodePermissionEntry]>(initialState: [:])
    private let now: @Sendable () -> Double

    public init(
        store: any EdgeNodeAllowListStoring = UserDefaultsEdgeNodeAllowListStore(),
        now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }
    ) {
        self.store = store
        self.now = now
        let loaded = store.loadEntries()
        self.lock.withLock { $0 = loaded }
    }

    public static func normalizeFingerprint(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public func allEntries() -> [String: EdgeNodePermissionEntry] {
        lock.withLock { $0 }
    }

    public func entry(for fingerprint: String) -> EdgeNodePermissionEntry? {
        let norm = Self.normalizeFingerprint(fingerprint)
        guard !norm.isEmpty else { return nil }
        return lock.withLock { $0[norm] }
    }

    /// Strict pre-register and runtime check: enabled ONLY iff `entry.enabled == true && entry.deviceId == deviceId`.
    public func isEnabled(fingerprint: String, deviceId: String) -> Bool {
        let norm = Self.normalizeFingerprint(fingerprint)
        let cleanDev = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !norm.isEmpty, !cleanDev.isEmpty else { return false }
        return lock.withLock { entries in
            guard let entry = entries[norm] else { return false }
            return entry.enabled && entry.deviceId == cleanDev
        }
    }

    /// Updates a node's allow-list toggle. Turning OFF clears any bound `pairingEpoch`.
    public func setEnabled(_ enabled: Bool, fingerprint: String, deviceId: String) {
        let norm = Self.normalizeFingerprint(fingerprint)
        let cleanDev = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !norm.isEmpty, !cleanDev.isEmpty else { return }
        let ts = now()
        lock.withLock { entries in
            let existing = entries[norm]
            let preservedEpoch: String? = (enabled && existing?.enabled == true && existing?.deviceId == cleanDev)
                ? existing?.pairingEpoch
                : nil
            entries[norm] = EdgeNodePermissionEntry(
                enabled: enabled,
                deviceId: cleanDev,
                pairingEpoch: preservedEpoch,
                updatedAt: ts
            )
            store.saveEntries(entries)
        }
    }

    /// Binds `pairingEpoch` on first registration or resets `enabled = false` + clears `pairingEpoch` on rotation.
    @discardableResult
    public func reconcilePairingEpoch(
        _ observedEpoch: String,
        fingerprint: String,
        deviceId: String
    ) -> EdgePairingEpochOutcome {
        let norm = Self.normalizeFingerprint(fingerprint)
        let cleanDev = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanEpoch = observedEpoch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !norm.isEmpty, !cleanDev.isEmpty, !cleanEpoch.isEmpty else { return .notEnabled }
        let ts = now()
        return lock.withLock { entries in
            guard let entry = entries[norm], entry.enabled, entry.deviceId == cleanDev else {
                return .notEnabled
            }
            guard let bound = entry.pairingEpoch, !bound.isEmpty else {
                entries[norm] = EdgeNodePermissionEntry(
                    enabled: true,
                    deviceId: cleanDev,
                    pairingEpoch: cleanEpoch,
                    updatedAt: ts
                )
                store.saveEntries(entries)
                return .bound(cleanEpoch)
            }
            if bound == cleanEpoch {
                return .matched(cleanEpoch)
            }
            // Pairing epoch rotated: immediately fail closed and clear bound epoch.
            entries[norm] = EdgeNodePermissionEntry(
                enabled: false,
                deviceId: cleanDev,
                pairingEpoch: nil,
                updatedAt: ts
            )
            store.saveEntries(entries)
            return .rotated(previous: bound, observed: cleanEpoch)
        }
    }

    /// Removes a node's entry completely (called on `AppModel.forget()`).
    public func remove(fingerprint: String) {
        let norm = Self.normalizeFingerprint(fingerprint)
        guard !norm.isEmpty else { return }
        lock.withLock { entries in
            guard entries.removeValue(forKey: norm) != nil else { return }
            store.saveEntries(entries)
        }
    }

    /// Counts how many currently paired servers are enabled with matching `(fingerprint, deviceId)`.
    public func enabledCount(among servers: [ServerProfile]) -> Int {
        lock.withLock { entries in
            servers.reduce(into: 0) { count, server in
                let norm = Self.normalizeFingerprint(server.fingerprint)
                if let entry = entries[norm], entry.enabled, entry.deviceId == server.deviceId {
                    count += 1
                }
            }
        }
    }
}
