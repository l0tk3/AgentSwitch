import Foundation
import Security

/// Strict local partition key `(fullNodeFingerprint, deviceId, pairingEpoch)` (§1.1 #4).
/// Switching Mac A → B → A keeps partitions isolated; re-pairing changes `pairingEpoch` so old jobs are never inherited.
public struct EdgePartitionKey: Codable, Sendable, Hashable {
    public let nodeFingerprint: String
    public let deviceId: String
    public let pairingEpoch: String

    public init(nodeFingerprint: String, deviceId: String, pairingEpoch: String) {
        self.nodeFingerprint = nodeFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.deviceId = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pairingEpoch = pairingEpoch.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var storageId: String {
        EdgeCanonical.sha256Hex("\(nodeFingerprint)|\(deviceId)|\(pairingEpoch)")
    }
}

/// Locally persisted approval record saved at foreground approval time so `ExecLease` single-source verification
/// always checks `SHA-256(UTF8(lease.canonicalParamsJson)) == savedApproval.paramsDigest` (#6641 / #6649 / #6661).
public struct EdgeSavedApproval: Codable, Sendable, Equatable {
    public let jobId: String
    public let paramsDigest: String
    public let snapshot: EdgeApprovalSnapshot
    public let approvedAtMs: Int64
    public let allowApprovedPrivate: Bool

    public init(
        jobId: String,
        paramsDigest: String,
        snapshot: EdgeApprovalSnapshot,
        approvedAtMs: Int64,
        allowApprovedPrivate: Bool = false
    ) {
        self.jobId = jobId
        self.paramsDigest = paramsDigest
        self.snapshot = snapshot
        self.approvedAtMs = approvedAtMs
        self.allowApprovedPrivate = allowApprovedPrivate
    }
}

public struct EdgeActiveJobRecord: Codable, Sendable, Equatable {
    public let jobId: String
    public let dispatchEpoch: Int
    public var lastStep: EdgeProgressStep
    public var resumable: Bool
    public var reconciling: Bool
    public let startedAtMs: Int64

    public init(
        jobId: String,
        dispatchEpoch: Int,
        lastStep: EdgeProgressStep = .started,
        resumable: Bool = false,
        reconciling: Bool = false,
        startedAtMs: Int64
    ) {
        self.jobId = jobId
        self.dispatchEpoch = dispatchEpoch
        self.lastStep = lastStep
        self.resumable = resumable
        self.reconciling = reconciling
        self.startedAtMs = startedAtMs
    }
}

public struct EdgeTargetReachableReport: Codable, Sendable, Equatable {
    public let origin: String
    public let status: String // "reachable" | "unreachable"
    public let networkEpoch: String?

    public init(origin: String, status: String, networkEpoch: String?) {
        self.origin = origin
        self.status = status
        self.networkEpoch = networkEpoch
    }
}

/// Terminal result buffered locally until Daemon responds `deliveryAcked: true` (§1.1 #3).
public struct EdgePendingResultRecord: Codable, Sendable, Equatable {
    public let jobId: String
    public let dispatchEpoch: Int
    public let state: EdgeExecutionState
    public let result: [String: EdgeJSONValue]?
    public let errorCode: EdgeErrorCode?
    public let targetReachable: EdgeTargetReachableReport?
    public let recordedAtMs: Int64

    public init(
        jobId: String,
        dispatchEpoch: Int,
        state: EdgeExecutionState,
        result: [String: EdgeJSONValue]? = nil,
        errorCode: EdgeErrorCode? = nil,
        targetReachable: EdgeTargetReachableReport? = nil,
        recordedAtMs: Int64
    ) {
        self.jobId = jobId
        self.dispatchEpoch = dispatchEpoch
        self.state = state
        self.result = result
        self.errorCode = errorCode
        self.targetReachable = targetReachable
        self.recordedAtMs = recordedAtMs
    }
}

/// All durable state belonging strictly to one `(fullNodeFingerprint, deviceId, pairingEpoch)` partition.
public struct EdgePartitionState: Codable, Sendable, Equatable {
    /// Last durable event cursor ONLY advanced after full event parsing & atomic disk write (NEVER `SSEParser.lastId`).
    public var cursor: Int = 0
    /// Persisted pending/queued job notices (sanitized metadata only, NO raw params).
    public var pendingJobs: [String: EdgePendingJob] = [:]
    /// Persisted foreground approvals keyed by `jobId`.
    public var approvedSnapshots: [String: EdgeSavedApproval] = [:]
    /// In-flight claimed/running jobs on this phone.
    public var activeJobs: [String: EdgeActiveJobRecord] = [:]
    /// Terminal job results awaiting Daemon `deliveryAcked: true`.
    public var pendingResults: [String: EdgePendingResultRecord] = [:]
    /// Job IDs already executed & acknowledged (prevents replay double-execution).
    public var completedJobIds: Set<String> = []
    /// Job IDs with known server cancel requests (`cancelRequestedAt != nil` / `job_cancel_requested`): never start execution.
    public var canceledJobIds: Set<String> = []

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case cursor, pendingJobs, approvedSnapshots, activeJobs, pendingResults, completedJobIds, canceledJobIds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cursor = (try? c.decodeIfPresent(Int.self, forKey: .cursor)) ?? 0
        pendingJobs = (try? c.decodeIfPresent([String: EdgePendingJob].self, forKey: .pendingJobs)) ?? [:]
        approvedSnapshots = (try? c.decodeIfPresent([String: EdgeSavedApproval].self, forKey: .approvedSnapshots)) ?? [:]
        activeJobs = (try? c.decodeIfPresent([String: EdgeActiveJobRecord].self, forKey: .activeJobs)) ?? [:]
        pendingResults = (try? c.decodeIfPresent([String: EdgePendingResultRecord].self, forKey: .pendingResults)) ?? [:]
        completedJobIds = (try? c.decodeIfPresent(Set<String>.self, forKey: .completedJobIds)) ?? []
        canceledJobIds = (try? c.decodeIfPresent(Set<String>.self, forKey: .canceledJobIds)) ?? []
    }
}

public protocol EdgePartitionStoring: Sendable {
    func load(for key: EdgePartitionKey) throws -> EdgePartitionState
    func save(_ state: EdgePartitionState, for key: EdgePartitionKey) throws
    func delete(for key: EdgePartitionKey) throws
    func clearNode(fingerprint: String) throws
}

/// File-backed atomic partition store under `<Application Support>/AgentSwitch/edge/`.
/// Written with `.atomic` + `.completeFileProtection` on iOS so pending approvals/results are inaccessible while locked.
public struct FileEdgePartitionStore: EdgePartitionStoring {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public static func standard() throws -> FileEdgePartitionStore {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw StoreError.io("no Application Support directory")
        }
        return FileEdgePartitionStore(directory: base.appendingPathComponent("AgentSwitch/edge", isDirectory: true))
    }

    private func fileURL(for key: EdgePartitionKey) -> URL {
        let fpPrefix = String(key.nodeFingerprint.prefix(16))
        return directory.appendingPathComponent("\(fpPrefix)-\(key.storageId).json")
    }

    public func load(for key: EdgePartitionKey) throws -> EdgePartitionState {
        let url = fileURL(for: key)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return EdgePartitionState()
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(EdgePartitionState.self, from: data)
    }

    public func save(_ state: EdgePartitionState, for key: EdgePartitionKey) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try data.write(to: fileURL(for: key), options: options)
    }

    public func delete(for key: EdgePartitionKey) throws {
        let url = fileURL(for: key)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public func clearNode(fingerprint: String) throws {
        let prefix = String(fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix(16)) + "-"
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for url in files where url.lastPathComponent.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// In-memory partition store for deterministic unit tests.
public final class MemoryEdgePartitionStore: EdgePartitionStoring {
    private let box = LockedBox<[EdgePartitionKey: EdgePartitionState]>([:])

    public init() {}

    public func load(for key: EdgePartitionKey) throws -> EdgePartitionState {
        box.withLock { $0[key] ?? EdgePartitionState() }
    }

    public func save(_ state: EdgePartitionState, for key: EdgePartitionKey) throws {
        box.withLock { $0[key] = state }
    }

    public func delete(for key: EdgePartitionKey) throws {
        _ = box.withLock { $0.removeValue(forKey: key) }
    }

    public func clearNode(fingerprint: String) throws {
        let fp = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        box.withLock { dict in
            for k in dict.keys where k.nodeFingerprint == fp {
                dict.removeValue(forKey: k)
            }
        }
    }

    public var allKeys: Set<EdgePartitionKey> {
        box.withLock { Set($0.keys) }
    }
}

// MARK: - Device-Local Field Credential Vault (kSecAttrAccessibleWhenUnlockedThisDeviceOnly)

public struct EdgeLocalSecretRecord: Codable, Sendable, Equatable {
    public let ref: String
    public let version: String
    public let value: String
    public let account: String?

    public init(ref: String, version: String, value: String, account: String? = nil) {
        self.ref = ref
        self.version = version
        self.value = value
        self.account = account
    }
}

public protocol EdgeCredentialVault: Sendable {
    func load(ref: String) throws -> EdgeLocalSecretRecord?
    func save(_ record: EdgeLocalSecretRecord) throws
    func delete(ref: String) throws
}

/// Isolated Keychain vault for phone-local field credentials (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, §2.4).
public struct KeychainEdgeCredentialVault: EdgeCredentialVault {
    public static let defaultService = "com.agentswitch.ios.edge-field-cred"
    public let service: String

    public init(service: String = KeychainEdgeCredentialVault.defaultService) {
        self.service = service
    }

    public func save(_ record: EdgeLocalSecretRecord) throws {
        try delete(ref: record.ref)
        let data = try JSONEncoder().encode(record)
        var query = baseQuery(ref: record.ref)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw VaultError.keychain(status) }
    }

    public func load(ref: String) throws -> EdgeLocalSecretRecord? {
        var query = baseQuery(ref: ref)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw VaultError.keychain(status) }
        guard let data = item as? Data else { throw VaultError.corrupt }
        return try JSONDecoder().decode(EdgeLocalSecretRecord.self, from: data)
    }

    public func delete(ref: String) throws {
        let status = SecItemDelete(baseQuery(ref: ref) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw VaultError.keychain(status) }
    }

    private func baseQuery(ref: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: ref,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}

public final class MemoryEdgeCredentialVault: EdgeCredentialVault {
    private let items = LockedBox<[String: EdgeLocalSecretRecord]>([:])

    public init() {}

    public func load(ref: String) throws -> EdgeLocalSecretRecord? { items.withLock { $0[ref] } }
    public func save(_ record: EdgeLocalSecretRecord) throws { items.withLock { $0[record.ref] = record } }
    public func delete(ref: String) throws { _ = items.withLock { $0.removeValue(forKey: ref) } }
}
