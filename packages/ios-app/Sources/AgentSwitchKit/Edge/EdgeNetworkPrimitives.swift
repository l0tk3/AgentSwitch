import CryptoKit
import Darwin
import Foundation
import Network
import Security

// MARK: - RFC 1035 Unicast DNS Wire Encoder & Decoder (§2.4, #7846)

public enum EdgeDNSRecordType: String, Sendable, CaseIterable, Equatable {
    case A
    case AAAA
    case PTR
    case SRV
    case TXT
    case CNAME

    public var qtype: UInt16 {
        switch self {
        case .A: 1
        case .CNAME: 5
        case .PTR: 12
        case .TXT: 16
        case .AAAA: 28
        case .SRV: 33
        }
    }

    public static func from(qtype: UInt16) -> EdgeDNSRecordType? {
        switch qtype {
        case 1: .A
        case 5: .CNAME
        case 12: .PTR
        case 16: .TXT
        case 28: .AAAA
        case 33: .SRV
        default: nil
        }
    }
}

public struct EdgeDNSAnswer: Sendable, Equatable {
    public let name: String
    public let type: String
    public let ttl: Int
    public let value: String

    public init(name: String, type: String, ttl: Int, value: String) {
        self.name = name
        self.type = type
        self.ttl = ttl
        self.value = value
    }

    public var jsonValue: EdgeJSONValue {
        .object([
            "name": .string(name),
            "type": .string(type),
            "ttl": .int(Int64(ttl)),
            "value": .string(value),
        ])
    }
}

public struct EdgeDNSQueryResult: Sendable, Equatable {
    public let type: String
    public let rcode: String
    public let truncated: Bool
    public let answers: [EdgeDNSAnswer]

    public init(type: String, rcode: String, truncated: Bool = false, answers: [EdgeDNSAnswer]) {
        self.type = type
        self.rcode = rcode
        self.truncated = truncated
        self.answers = answers
    }

    public var jsonValue: EdgeJSONValue {
        .object([
            "type": .string(type),
            "rcode": .string(rcode),
            "answers": .array(answers.map(\.jsonValue)),
        ])
    }
}

/// Strict RFC 1035 wire encoder & decoder with compression pointer loop/bounds guards (max 16 hops, max 64 answers).
public enum EdgeDNSCodec {
    public static let maxPointerHops = 16
    public static let maxAnswersPerQuery = 64

    /// Validate and encode a standard recursive unicast DNS query (`RD=1`, `QCLASS=IN`).
    public static func encodeQuery(name rawName: String, type: EdgeDNSRecordType, transactionId: UInt16) throws -> Data {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 253 else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "invalid DNS query name length")
        }
        for scalar in trimmed.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value >= 0x7F {
                throw EdgeFailure(.edgeBadRequest, localDetail: "DNS query name must be printable ASCII")
            }
        }
        var stripped = trimmed
        if stripped.hasSuffix(".") {
            stripped.removeLast()
        }
        guard !stripped.isEmpty else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "empty DNS query name")
        }

        var packet = Data()
        packet.reserveCapacity(12 + stripped.utf8.count + 6)
        // Header: ID, Flags (0x0100 = RD), QDCOUNT=1, ANCOUNT=0, NSCOUNT=0, ARCOUNT=0
        appendUInt16(&packet, transactionId)
        appendUInt16(&packet, 0x0100)
        appendUInt16(&packet, 1)
        appendUInt16(&packet, 0)
        appendUInt16(&packet, 0)
        appendUInt16(&packet, 0)

        let labels = stripped.split(separator: ".", omittingEmptySubsequences: false)
        var wireNameLen = 1 // terminating zero octet
        for label in labels {
            let bytes = Array(label.utf8)
            guard !bytes.isEmpty, bytes.count <= 63 else {
                throw EdgeFailure(.edgeBadRequest, localDetail: "invalid DNS label length")
            }
            wireNameLen += 1 + bytes.count
            guard wireNameLen <= 255 else {
                throw EdgeFailure(.edgeBadRequest, localDetail: "encoded DNS name exceeds 255 octets")
            }
            packet.append(UInt8(bytes.count))
            packet.append(contentsOf: bytes)
        }
        packet.append(0)
        appendUInt16(&packet, type.qtype)
        appendUInt16(&packet, 1) // IN
        return packet
    }

    /// Decode an RFC 1035 DNS response packet with strict bounds & pointer-loop protection.
    public static func decodeResponse(
        _ data: Data,
        expectedTransactionId: UInt16,
        requestedType: EdgeDNSRecordType
    ) throws -> EdgeDNSQueryResult {
        let bytes = [UInt8](data)
        guard bytes.count >= 12 else {
            throw EdgeFailure(.edgeInternalError, localDetail: "DNS response shorter than 12-byte header")
        }
        let respId = readUInt16(bytes, at: 0)
        guard respId == expectedTransactionId else {
            throw EdgeFailure(.edgeInternalError, localDetail: "DNS transaction ID mismatch")
        }
        let flags = readUInt16(bytes, at: 2)
        let isResponse = (flags & 0x8000) != 0
        guard isResponse else {
            throw EdgeFailure(.edgeInternalError, localDetail: "DNS packet is not a response (QR=0)")
        }
        let truncated = (flags & 0x0200) != 0
        let rcodeNum = Int(flags & 0x000F)
        let rcodeStr = rcodeName(rcodeNum)
        let qdCount = Int(readUInt16(bytes, at: 4))
        let anCount = Int(readUInt16(bytes, at: 6))

        var offset = 12
        // Skip questions safely
        for _ in 0..<qdCount {
            let (_, nextOff) = try readName(bytes, start: offset)
            guard nextOff + 4 <= bytes.count else {
                throw EdgeFailure(.edgeInternalError, localDetail: "truncated DNS question section")
            }
            offset = nextOff + 4
        }

        var answers: [EdgeDNSAnswer] = []
        let limit = min(anCount, maxAnswersPerQuery)
        for _ in 0..<anCount {
            if offset >= bytes.count { break }
            let (name, afterName) = try readName(bytes, start: offset)
            guard afterName + 10 <= bytes.count else {
                throw EdgeFailure(.edgeInternalError, localDetail: "truncated DNS answer header")
            }
            let rtype = readUInt16(bytes, at: afterName)
            let rclass = readUInt16(bytes, at: afterName + 2)
            let ttl = Int(readUInt32(bytes, at: afterName + 4))
            let rdLen = Int(readUInt16(bytes, at: afterName + 8))
            let rdataStart = afterName + 10
            guard rdataStart + rdLen <= bytes.count else {
                throw EdgeFailure(.edgeInternalError, localDetail: "truncated DNS answer rdata")
            }
            offset = rdataStart + rdLen

            guard rclass == 1, answers.count < limit else { continue }
            guard let recType = EdgeDNSRecordType.from(qtype: rtype) else { continue }

            let formattedValue: String?
            switch recType {
            case .A:
                guard rdLen == 4 else { formattedValue = nil; break }
                formattedValue = "\(bytes[rdataStart]).\(bytes[rdataStart + 1]).\(bytes[rdataStart + 2]).\(bytes[rdataStart + 3])"
            case .AAAA:
                guard rdLen == 16 else { formattedValue = nil; break }
                var addr6 = in6_addr()
                withUnsafeMutableBytes(of: &addr6) { dst in
                    for i in 0..<16 { dst[i] = bytes[rdataStart + i] }
                }
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                if inet_ntop(AF_INET6, &addr6, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                    formattedValue = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self).lowercased()
                } else {
                    formattedValue = nil
                }
            case .PTR, .CNAME:
                let (target, _) = try readName(bytes, start: rdataStart)
                formattedValue = target
            case .SRV:
                guard rdLen >= 7 else { formattedValue = nil; break }
                let priority = readUInt16(bytes, at: rdataStart)
                let weight = readUInt16(bytes, at: rdataStart + 2)
                let port = readUInt16(bytes, at: rdataStart + 4)
                let (target, _) = try readName(bytes, start: rdataStart + 6)
                formattedValue = "\(priority) \(weight) \(port) \(target)"
            case .TXT:
                var chunks: [String] = []
                var pos = rdataStart
                let end = rdataStart + rdLen
                while pos < end {
                    let segLen = Int(bytes[pos])
                    pos += 1
                    guard pos + segLen <= end else {
                        throw EdgeFailure(.edgeInternalError, localDetail: "truncated DNS TXT string")
                    }
                    let text = String(decoding: bytes[pos..<(pos + segLen)], as: UTF8.self)
                    chunks.append(text)
                    pos += segLen
                }
                formattedValue = chunks.joined()
            }
            if let value = formattedValue {
                answers.append(EdgeDNSAnswer(name: name, type: recType.rawValue, ttl: ttl, value: value))
            }
        }

        return EdgeDNSQueryResult(type: requestedType.rawValue, rcode: rcodeStr, truncated: truncated, answers: answers)
    }

    internal static func readName(_ bytes: [UInt8], start: Int) throws -> (name: String, nextOffset: Int) {
        var labels: [String] = []
        var offset = start
        var nextOffset = start
        var jumped = false
        var hops = 0
        var visited = Set<Int>()
        var totalNameLen = 0

        while true {
            guard offset < bytes.count else {
                throw EdgeFailure(.edgeInternalError, localDetail: "DNS name out of bounds")
            }
            let lenByte = bytes[offset]
            if lenByte == 0 {
                if !jumped { nextOffset = offset + 1 }
                break
            }
            let tag = lenByte & 0xC0
            if tag == 0xC0 {
                guard offset + 1 < bytes.count else {
                    throw EdgeFailure(.edgeInternalError, localDetail: "truncated DNS compression pointer")
                }
                let pointer = Int(((UInt16(lenByte & 0x3F) << 8) | UInt16(bytes[offset + 1])))
                guard pointer < bytes.count else {
                    throw EdgeFailure(.edgeInternalError, localDetail: "DNS compression pointer out of bounds")
                }
                hops += 1
                guard hops <= maxPointerHops, visited.insert(pointer).inserted else {
                    throw EdgeFailure(.edgeInternalError, localDetail: "DNS compression pointer loop or hop limit exceeded")
                }
                if !jumped {
                    nextOffset = offset + 2
                    jumped = true
                }
                offset = pointer
                continue
            }
            guard tag == 0 else {
                throw EdgeFailure(.edgeInternalError, localDetail: "unsupported DNS label type")
            }
            let labelLen = Int(lenByte)
            offset += 1
            guard offset + labelLen <= bytes.count else {
                throw EdgeFailure(.edgeInternalError, localDetail: "truncated DNS label")
            }
            totalNameLen += labelLen + 1
            guard totalNameLen <= 255 else {
                throw EdgeFailure(.edgeInternalError, localDetail: "expanded DNS name exceeds 255 bytes")
            }
            let label = String(decoding: bytes[offset..<(offset + labelLen)], as: UTF8.self)
            labels.append(label)
            offset += labelLen
            if !jumped { nextOffset = offset }
        }
        return (labels.joined(separator: "."), nextOffset)
    }

    private static func rcodeName(_ code: Int) -> String {
        switch code {
        case 0: "NOERROR"
        case 1: "FORMERR"
        case 2: "SERVFAIL"
        case 3: "NXDOMAIN"
        case 4: "NOTIMP"
        case 5: "REFUSED"
        default: "RCODE_\(code)"
        }
    }

    private static func appendUInt16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func readUInt16(_ bytes: [UInt8], at i: Int) -> UInt16 {
        (UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1])
    }

    private static func readUInt32(_ bytes: [UInt8], at i: Int) -> UInt32 {
        (UInt32(bytes[i]) << 24)
            | (UInt32(bytes[i + 1]) << 16)
            | (UInt32(bytes[i + 2]) << 8)
            | UInt32(bytes[i + 3])
    }
}

// MARK: - Primitive Result Models

public struct EdgeTcpBatchTarget: Sendable, Equatable {
    public let ip: String
    public let port: Int

    public init(ip: String, port: Int) {
        self.ip = ip
        self.port = port
    }
}

public struct EdgeTcpBatchItemResult: Sendable, Equatable {
    public let ip: String
    public let port: Int
    public let status: String // "open" | "refused" | "timeout" | "unreachable" | "perm_denied" | "blocked" | "error"
    public let rttMs: Int?
    public let bannerBase64: String?
    public let tlsIdentity: String?

    public var jsonValue: EdgeJSONValue {
        var obj: [String: EdgeJSONValue] = [
            "ip": .string(ip),
            "port": .int(Int64(port)),
            "status": .string(status),
        ]
        if let rttMs { obj["rttMs"] = .int(Int64(rttMs)) }
        if let bannerBase64 { obj["bannerBase64"] = .string(bannerBase64) }
        if let tlsIdentity { obj["tlsIdentity"] = .string(tlsIdentity) }
        return .object(obj)
    }
}

public struct EdgeTcpExchangeStep: Sendable, Equatable {
    public let sendData: Data
    public let readMaxBytes: Int
    public let readTimeoutMs: Int
    public let delimiter: Data?
    public let idleMs: Int

    public init(sendData: Data, readMaxBytes: Int, readTimeoutMs: Int, delimiter: Data?, idleMs: Int) {
        self.sendData = sendData
        self.readMaxBytes = readMaxBytes
        self.readTimeoutMs = readTimeoutMs
        self.delimiter = delimiter
        self.idleMs = idleMs
    }
}

public struct EdgeTcpExchangeStepResult: Sendable, Equatable {
    public let bytesSent: Int
    public let receivedBase64: String
    public let eof: Bool
    public let stopReason: String
    public let durationMs: Int

    public var jsonValue: EdgeJSONValue {
        .object([
            "bytesSent": .int(Int64(bytesSent)),
            "receivedBase64": .string(receivedBase64),
            "eof": .bool(eof),
            "stopReason": .string(stopReason),
            "durationMs": .int(Int64(durationMs)),
        ])
    }
}

/// Single-consumer buffered reader over one `NWConnection` ensuring AT MOST ONE `conn.receive`
/// is ever queued at a time, so `idleMs` / `readTimeoutMs` expiry on step N NEVER leaves an orphaned
/// `NWConnection.receive` callback that swallows bytes belonging to step N+1 (#7874 I2).
internal final class BufferedTCPReader: @unchecked Sendable {
    private struct State {
        var buffer = Data()
        var eof = false
        var failed = false
        var cancelled = false
        var receiveInFlight = false
        var waiterGen: UInt64 = 0
        var waiter: CheckedContinuation<Void, Error>?
    }

    private let conn: NWConnection
    private let state = LockedBox(State())

    init(conn: NWConnection) {
        self.conn = conn
    }

    func cancel() {
        let waiter: CheckedContinuation<Void, Error>? = state.withLock { s in
            s.cancelled = true
            s.waiterGen &+= 1
            let w = s.waiter
            s.waiter = nil
            return w
        }
        waiter?.resume(throwing: CancellationError())
        conn.cancel()
    }

    func readStep(
        maxBytes: Int,
        delimiter: Data?,
        idleMs: Int,
        readDeadline: ContinuousClock.Instant,
        onFirstByte: (() -> Void)? = nil
    ) async throws -> (data: Data, eof: Bool, stopReason: String) {
        guard maxBytes > 0 else {
            return (Data(), state.withLock { $0.eof }, "max_bytes")
        }
        var collected = Data()
        var notifiedFirst = false

        func takeFromBuffer() -> (stop: String?, eof: Bool) {
            let existing = collected
            let (chunk, stop, isEOF): (Data, String?, Bool) = state.withLock { s in
                var taken = Data()
                if !s.buffer.isEmpty && existing.count < maxBytes {
                    let need = maxBytes - existing.count
                    if let delim = delimiter, !delim.isEmpty {
                        let avail = min(s.buffer.count, need)
                        let candidate = existing + s.buffer.prefix(avail)
                        if let range = candidate.range(of: delim) {
                            let fromBuf = range.upperBound - existing.count
                            if fromBuf > 0 {
                                taken = Data(s.buffer.prefix(fromBuf))
                                s.buffer.removeFirst(fromBuf)
                            }
                            return (taken, "delimiter", s.eof && s.buffer.isEmpty)
                        } else {
                            taken = Data(s.buffer.prefix(avail))
                            s.buffer.removeFirst(avail)
                        }
                    } else {
                        let take = min(s.buffer.count, need)
                        taken = Data(s.buffer.prefix(take))
                        s.buffer.removeFirst(take)
                    }
                }
                if existing.count + taken.count >= maxBytes {
                    return (taken, "max_bytes", s.eof && s.buffer.isEmpty)
                }
                if (s.eof || s.failed) && s.buffer.isEmpty {
                    return (taken, "eof", true)
                }
                return (taken, nil, false)
            }
            if !chunk.isEmpty {
                collected.append(chunk)
                if !notifiedFirst { notifiedFirst = true }
            }
            return (stop, isEOF)
        }

        while true {
            try Task.checkCancellation()
            let wasNotified = notifiedFirst
            let (stop, isEOF) = takeFromBuffer()
            if !wasNotified && notifiedFirst { onFirstByte?() }
            if let stop { return (collected, isEOF, stop) }

            let activeDeadline: ContinuousClock.Instant = collected.isEmpty
                ? readDeadline
                : min(readDeadline, ContinuousClock.now + .milliseconds(idleMs))
            let rem = EdgeFieldClient.remainingSeconds(until: activeDeadline)
            guard rem > 0 else {
                let reason = collected.isEmpty ? "timeout" : (ContinuousClock.now >= readDeadline ? "timeout" : "idle")
                return (collected, false, reason)
            }

            let timedOut = try await waitForDataOrTimeout(timeoutSec: rem)
            if timedOut {
                let wasNotified2 = notifiedFirst
                let (stop2, isEOF2) = takeFromBuffer()
                if !wasNotified2 && notifiedFirst { onFirstByte?() }
                if let stop2 { return (collected, isEOF2, stop2) }
                let reason = collected.isEmpty ? "timeout" : (ContinuousClock.now >= readDeadline ? "timeout" : "idle")
                return (collected, false, reason)
            }
        }
    }

    private func waitForDataOrTimeout(timeoutSec: TimeInterval) async throws -> Bool {
        let timerFired = LockedBox<Bool>(false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                enum Action {
                    case resumeNow
                    case failCancel
                    case wait(gen: UInt64, startReceive: Bool)
                }
                let action: Action = state.withLock { s in
                    if s.cancelled || Task.isCancelled {
                        return .failCancel
                    }
                    if !s.buffer.isEmpty || s.eof || s.failed {
                        return .resumeNow
                    }
                    s.waiterGen &+= 1
                    let gen = s.waiterGen
                    s.waiter = cont
                    let shouldStart = !s.receiveInFlight
                    if shouldStart { s.receiveInFlight = true }
                    return .wait(gen: gen, startReceive: shouldStart)
                }

                switch action {
                case .resumeNow:
                    cont.resume()
                case .failCancel:
                    cont.resume(throwing: CancellationError())
                case .wait(let myGen, let startReceive):
                    if startReceive {
                        pumpReceive()
                    }
                    let q = DispatchQueue(label: "com.agentswitch.edge.tcp.wait")
                    q.asyncAfter(deadline: .now() + timeoutSec) { [weak self] in
                        guard let self else { return }
                        let w: CheckedContinuation<Void, Error>? = self.state.withLock { s in
                            // Only wake if this exact waiter generation is still waiting; keep single receiveInFlight intact!
                            guard s.waiterGen == myGen, let cur = s.waiter else { return nil }
                            s.waiter = nil
                            timerFired.withLock { $0 = true }
                            return cur
                        }
                        w?.resume()
                    }
                }
            }
        } onCancel: { [weak self] in
            self?.cancel()
        }
        return timerFired.withLock { $0 }
    }

    private func pumpReceive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, err in
            guard let self else { return }
            let (waiter, cancelled): (CheckedContinuation<Void, Error>?, Bool) = self.state.withLock { s in
                s.receiveInFlight = false
                if let data, !data.isEmpty {
                    s.buffer.append(data)
                }
                if isComplete {
                    s.eof = true
                }
                if let err {
                    if case .posix(let code) = err, code == .ECANCELED {
                        s.cancelled = true
                    } else {
                        s.failed = true
                        s.eof = true
                    }
                }
                let w = s.waiter
                s.waiter = nil
                return (w, s.cancelled)
            }
            if let waiter {
                if cancelled {
                    waiter.resume(throwing: CancellationError())
                } else {
                    waiter.resume()
                }
            }
        }
    }
}

// MARK: - EdgeFieldClient v1a Composable Primitives (`tcp_batch`, `tcp`, `dns`, `udp`)

extension EdgeFieldClient {
    internal enum ConnectOutcome: Sendable {
        case ready
        case failed(status: String, policyDenied: Bool, trustError: EdgeFailure?)
    }

    internal static func classifyConnectNWError(_ err: NWError) -> (status: String, policyDenied: Bool) {
        if isPolicyDenied(err) {
            return ("perm_denied", true)
        }
        if case .posix(let code) = err {
            switch code {
            case .ECONNREFUSED:
                return ("refused", false)
            case .ENETUNREACH, .EHOSTUNREACH, .ENETDOWN, .EHOSTDOWN, .EADDRNOTAVAIL:
                return ("unreachable", false)
            case .ETIMEDOUT:
                return ("timeout", false)
            case .EACCES, .EPERM:
                return ("perm_denied", false)
            default:
                return ("error", false)
            }
        }
        return ("error", false)
    }

    /// Connect `NWConnection` with structured status classification, zero leaked sockets on cancel/timeout.
    internal static func waitForConnectOutcome(
        conn: NWConnection,
        queue: DispatchQueue,
        deadline: ContinuousClock.Instant,
        trustFailure: LockedBox<EdgeFailure?>? = nil
    ) async throws -> ConnectOutcome {
        let rem = remainingSeconds(until: deadline)
        guard rem > 0 else {
            return .failed(status: "timeout", policyDenied: false, trustError: nil)
        }
        let shot = SingleShotContinuation<ConnectOutcome>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ConnectOutcome, Error>) in
                shot.install(cont)
                if Task.isCancelled {
                    shot.finish(.failure(CancellationError()))
                    conn.cancel()
                    return
                }
                queue.asyncAfter(deadline: .now() + rem) {
                    if shot.finish(.success(.failed(status: "timeout", policyDenied: false, trustError: nil))) {
                        conn.cancel()
                    }
                }
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        shot.finish(.success(.ready))
                    case .waiting(let err):
                        let cls = classifyConnectNWError(err)
                        if cls.policyDenied || cls.status == "unreachable" || cls.status == "refused" {
                            if shot.finish(.success(.failed(status: cls.status, policyDenied: cls.policyDenied, trustError: nil))) {
                                conn.cancel()
                            }
                        }
                    case .failed(let err):
                        if let tf = trustFailure?.withLock({ $0 }) {
                            shot.finish(.success(.failed(status: "error", policyDenied: false, trustError: tf)))
                        } else {
                            let cls = classifyConnectNWError(err)
                            shot.finish(.success(.failed(status: cls.status, policyDenied: cls.policyDenied, trustError: nil)))
                        }
                    case .cancelled:
                        shot.finish(.failure(CancellationError()))
                    default:
                        break
                    }
                }
                conn.start(queue: queue)
            }
        } onCancel: {
            if shot.finish(.failure(CancellationError())) {
                conn.cancel()
            }
        }
    }

    /// Receive up to `maxLength` bytes on TCP with cancellation & deadline safety.
    /// Returns `(data, isEOF, timedOut)`.
    internal static func receiveChunk(
        conn: NWConnection,
        maxLength: Int,
        deadline: ContinuousClock.Instant
    ) async throws -> (data: Data, isEOF: Bool, timedOut: Bool) {
        let rem = remainingSeconds(until: deadline)
        guard rem > 0 else {
            return (Data(), false, true)
        }
        let shot = SingleShotContinuation<(Data, Bool, Bool)>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, Bool, Bool), Error>) in
                shot.install(cont)
                if Task.isCancelled {
                    shot.finish(.failure(CancellationError()))
                    conn.cancel()
                    return
                }
                let q = DispatchQueue(label: "com.agentswitch.edge.prim.recv")
                q.asyncAfter(deadline: .now() + rem) {
                    shot.finish(.success((Data(), false, true)))
                }
                conn.receive(minimumIncompleteLength: 1, maximumLength: max(1, maxLength)) { data, _, isComplete, err in
                    if let data, !data.isEmpty {
                        shot.finish(.success((data, isComplete, false)))
                    } else if isComplete {
                        shot.finish(.success((Data(), true, false)))
                    } else if let err {
                        if case .posix(let code) = err, code == .ECANCELED {
                            shot.finish(.failure(CancellationError()))
                        } else {
                            shot.finish(.success((Data(), true, false)))
                        }
                    } else {
                        shot.finish(.success((Data(), true, false)))
                    }
                }
            }
        } onCancel: {
            if shot.finish(.failure(CancellationError())) {
                conn.cancel()
            }
        }
    }

    /// Receive a single UDP datagram with deadline & cancellation safety.
    internal static func receiveDatagram(
        conn: NWConnection,
        deadline: ContinuousClock.Instant
    ) async throws -> (data: Data?, timedOut: Bool, errorStatus: String?) {
        let rem = remainingSeconds(until: deadline)
        guard rem > 0 else {
            return (nil, true, nil)
        }
        let shot = SingleShotContinuation<(Data?, Bool, String?)>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data?, Bool, String?), Error>) in
                shot.install(cont)
                if Task.isCancelled {
                    shot.finish(.failure(CancellationError()))
                    conn.cancel()
                    return
                }
                let q = DispatchQueue(label: "com.agentswitch.edge.udp.recv")
                q.asyncAfter(deadline: .now() + rem) {
                    if shot.finish(.success((nil, true, nil))) {
                        conn.cancel()
                    }
                }
                conn.receiveMessage { data, _, _, err in
                    if let data, !data.isEmpty {
                        shot.finish(.success((data, false, nil)))
                    } else if let err {
                        let cls = classifyConnectNWError(err)
                        shot.finish(.success((nil, false, cls.status)))
                    } else {
                        shot.finish(.success((Data(), false, nil)))
                    }
                }
            }
        } onCancel: {
            if shot.finish(.failure(CancellationError())) {
                conn.cancel()
            }
        }
    }

    /// Redact valid UTF-8 text via `EdgeRedactor` before base64-encoding; preserve raw binary protocol frames cleanly.
    internal static func redactAndBase64(_ data: Data, maxBytes: Int) -> String {
        guard !data.isEmpty else { return "" }
        let slice = data.count > maxBytes ? data.prefix(maxBytes) : data
        let redactor = EdgeRedactor(secrets: [], maxBytes: max(1, maxBytes))
        if !slice.contains(0), let utf8 = String(bytes: slice, encoding: .utf8),
           case .ok(let clean, _) = redactor.redactText(utf8) {
            return Data(clean.utf8).base64EncodedString()
        }
        return Data(slice).base64EncodedString()
    }

    /// Fingerprint leaf TLS certificate SHA-256 on an already-open port without sending application bytes (§2.2 `probeTls`).
    /// Returns `nil` when peer is non-TLS or handshake fails.
    internal func probeLeafTlsIdentity(
        ip: String,
        port: Int,
        binding: EdgeFieldDialBinding,
        isPublic: Bool = false,
        expectedPublicEpoch: Int = 0,
        publicEgressController: EdgePublicEgressController? = nil,
        deadline: ContinuousClock.Instant
    ) async throws -> String? {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return nil }
        let rem = Self.remainingSeconds(until: deadline)
        guard rem > 0 else { return nil }
        let queue = DispatchQueue(label: "com.agentswitch.edge.batch.tls")
        let observed = LockedBox<String?>(nil)
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, trustRef, completion in
            let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
            if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first {
                let der = SecCertificateCopyData(leaf) as Data
                observed.withLock { $0 = "tls_sha256:" + EdgeCanonical.sha256Hex(der) }
            }
            // Fingerprint-only handshake (zero application bytes written); accept leaf to complete handshake cleanly
            completion(true)
        }, queue)

        let params = try Self.makeFieldTLSParameters(tlsOptions: tlsOptions, binding: binding)
        let conn = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: params)
        defer { conn.cancel() }

        let revokedBox = LockedBox(false)
        let unregister: @Sendable () -> Void
        if isPublic, let ctrl = publicEgressController {
            unregister = ctrl.registerPublicCancelHandler(expectedEpoch: expectedPublicEpoch) {
                revokedBox.withLock { $0 = true }
                conn.cancel()
            }
        } else {
            unregister = {}
        }
        defer { unregister() }
        if revokedBox.withLock({ $0 }) { return nil }

        let outcome: ConnectOutcome
        do {
            outcome = try await Self.waitForConnectOutcome(conn: conn, queue: queue, deadline: deadline)
        } catch is CancellationError {
            let publicStillValid = !isPublic || (publicEgressController.map { $0.snapshot.enabled && $0.snapshot.epoch == expectedPublicEpoch } ?? true)
            if isPublic && !Task.isCancelled && (revokedBox.withLock({ $0 }) || !publicStillValid) { return nil }
            throw CancellationError()
        }
        guard !revokedBox.withLock({ $0 }),
              (!isPublic || publicEgressController.map({ $0.snapshot.enabled && $0.snapshot.epoch == expectedPublicEpoch }) ?? true),
              case .ready = outcome else { return nil }
        guard (try? EdgeSSRF.verifyConnectedPeer(connection: conn, expectedIp: ip, expectedPort: port)) != nil else {
            return nil
        }
        return observed.withLock { $0 }
    }

    // MARK: - 1. `mobile.net.tcp_batch` (§2.2, `#8485`, `#8517 ②`, `#8533 ②`)

    internal enum TcpBatchTargetRoute: Sendable, Equatable {
        case dial(EdgeFieldDialBinding)
        case blocked
    }

    internal static func classifyTcpBatchTarget(
        _ target: EdgeTcpBatchTarget,
        wifi: EdgeWifiInterfaceInfo?,
        hotspot: EdgeHotspotInterfaceInfo?,
        localIps: Set<String>,
        forbiddenPorts: Set<Int>,
        allowPublicTargets: Bool,
        testAllowLoopbackHosts: Set<String>
    ) -> (route: TcpBatchTargetRoute, isPublic: Bool, hitWifiVpnLockdown: Bool) {
        guard (1...65_535).contains(target.port), !forbiddenPorts.contains(target.port) else {
            return (.blocked, false, false)
        }
        let rawIp = target.ip
        guard !rawIp.contains("%"), !EdgeSSRF.hasAmbiguousIpSpelling(rawIp), let norm = EdgeSSRF.normalizeIp(rawIp) else {
            return (.blocked, false, false)
        }
        if rawIp.contains(":") && norm.family != 6 {
            return (.blocked, false, false)
        }
        if testAllowLoopbackHosts.contains("\(norm.ip):\(target.port)") {
            return (.dial(.defaultRoute), false, false)
        }
        if localIps.contains(norm.ip) || EdgeSSRF.isFakeIp(norm.ip) || EdgeSSRF.isCgnat(norm.ip) {
            return (.blocked, false, false)
        }
        switch EdgeSSRF.classifyIp(norm.ip, localIps: localIps) {
        case .forbidden:
            return (.blocked, false, false)
        case .privateLAN:
            guard EdgeSSRF.isPrivateRfc1918OrUlaIp(norm.ip),
                  !EdgeSSRF.isDirectedBroadcastOrNetworkOnAnyLan(norm.ip, wifi: wifi, hotspot: hotspot) else {
                return (.blocked, false, false)
            }
            if let wifi, wifi.available,
               EdgeSSRF.isAllowedTcpBatchLanIp(norm.ip, lanIpv4: wifi.ipv4, lanPrefixLength: wifi.prefixLength, lanIpv6s: wifi.ipv6, localIps: localIps) {
                if wifi.vpnLockdown {
                    return (.blocked, false, true)
                }
                let localIp = EdgeSSRF.matchingLocalIp(targetIp: norm.ip, family: norm.family, lanIpv4: wifi.ipv4, lanIpv6s: wifi.ipv6)
                return (.dial(.wifi(localIp: localIp)), false, false)
            }
            if let hotspot, hotspot.available,
               EdgeSSRF.isAllowedTcpBatchLanIp(norm.ip, lanIpv4: hotspot.ipv4, lanPrefixLength: hotspot.prefixLength, lanIpv6s: hotspot.ipv6, localIps: localIps),
               let hsLocalIp = EdgeSSRF.matchingLocalIp(targetIp: norm.ip, family: norm.family, lanIpv4: hotspot.ipv4, lanIpv6s: hotspot.ipv6) {
                return (.dial(.hotspot(localIp: hsLocalIp)), false, false)
            }
            return (.blocked, false, false)
        case .public:
            if norm.ip == "255.255.255.255" {
                return (.blocked, false, false)
            }
            if allowPublicTargets {
                return (.dial(.defaultRoute), true, false)
            }
            return (.blocked, true, false)
        }
    }

    private static func resolveLanCidrString(ipv4: String?, prefixLength: Int?, cidr: String?, ipv6: [String]) -> String? {
        if let v4 = ipv4, let pfx = prefixLength, (1...30).contains(pfx),
           EdgeSSRF.isPrivateRfc1918OrUlaIp(v4), !EdgeSSRF.isFakeIp(v4), !EdgeSSRF.isCgnat(v4) {
            if let cidr, !cidr.isEmpty { return cidr }
            if let range = EdgeSSRF.ipv4SubnetRange(ip: v4, prefixLength: pfx) {
                return "\(EdgeSSRF.uint32ToIpv4(range.network))/\(pfx)"
            }
        }
        if let v6 = ipv6.first(where: EdgeSSRF.isPrivateRfc1918OrUlaIp),
           let norm = EdgeSSRF.normalizeIp(v6), norm.family == 6 {
            let groups = norm.ip.split(separator: ":")
            if groups.count == 8 {
                return "\(groups[0..<4].joined(separator: ":"))::/64"
            }
        }
        return cidr
    }

    /// Resolves per-target `tcp_batch` timeout (`#8583 ②`):
    /// - Omitted `timeoutMs` with any hotspot target defaults to `1500ms` (clears iOS's 1000ms first SYN retransmit on `bridge*`).
    /// - Omitted `timeoutMs` without hotspot targets keeps `800ms`.
    /// - Always clamped to `150...3000ms`.
    internal static func resolveTcpBatchTimeoutMs(
        requestedTimeoutMs: Int?,
        hasHotspotTarget: Bool
    ) -> Int {
        let raw = requestedTimeoutMs ?? (hasHotspotTarget ? 1500 : 800)
        return min(max(raw, 150), 3000)
    }

    public func tcpBatch(
        targets: [EdgeTcpBatchTarget],
        wifi: EdgeWifiInterfaceInfo?,
        hotspot: EdgeHotspotInterfaceInfo? = nil,
        vpnLockdown: Bool = false,
        isVpnOnlyUpstream: Bool = false,
        hasVerifiedNonVpnUpstream: Bool = true,
        allowPublicTargets: Bool = false,
        publicEgressController: EdgePublicEgressController? = nil,
        networkEpoch: String?,
        localIps: Set<String>,
        forbiddenPorts: Set<Int>,
        timeoutMs: Int? = nil,
        concurrency: Int,
        grabBannerBytes: Int,
        probeTls: Bool,
        totalBudgetSec: TimeInterval,
        testAllowLoopbackHosts: Set<String> = [],
        onPolicyDenied: (@Sendable () -> Void)? = nil
    ) async throws -> [String: EdgeJSONValue] {
        let start = ContinuousClock.now
        let overallDeadline = start + .milliseconds(max(1, Int((min(totalBudgetSec, 20.0) * 1000).rounded())))
        // iOS hard concurrency cap: <= 20 (§2.2)
        let clampedConcurrency = min(max(concurrency, 1), 20)
        let clampedBanner = min(max(grabBannerBytes, 0), 512)

        let egressAtStart = publicEgressController?.snapshot ?? EdgePublicEgressSnapshot(enabled: allowPublicTargets, epoch: 0)
        let effectiveAllowPublic = egressAtStart.enabled
        let expectedPublicEpoch = egressAtStart.epoch
        let isPublicStillAuthorized: @Sendable () -> Bool = {
            guard effectiveAllowPublic else { return false }
            guard let ctrl = publicEgressController else { return true }
            let cur = ctrl.snapshot
            return cur.enabled && cur.epoch == expectedPublicEpoch
        }

        let activeWifi = wifi?.available == true ? wifi : nil
        let activeHotspot = hotspot?.available == true ? hotspot : nil
        let effectiveVpnLockdown = vpnLockdown || (activeWifi?.vpnLockdown == true)
        let allLocalIps = EdgeSSRF.collectAllLocalIps(base: localIps, wifi: activeWifi, hotspot: activeHotspot)
        let hasPrivateWifi = activeWifi != nil && !effectiveVpnLockdown && EdgeSSRF.hasValidPrivateWifi(activeWifi)
        let hasPrivateHotspot = EdgeSSRF.hasValidPrivateHotspot(activeHotspot)
        let hasAnyLan = hasPrivateWifi || hasPrivateHotspot

        var orderedResults = [EdgeTcpBatchItemResult?](repeating: nil, count: targets.count)
        var dialItems: [(index: Int, binding: EdgeFieldDialBinding, isPublic: Bool)] = []
        dialItems.reserveCapacity(targets.count)
        var publicTargetCount = 0
        var wifiVpnLockdownNeeded = false
        var hasHotspotDialTarget = false
        var hasWifiDialTarget = false
        var hasHotspotSubnetTarget = false
        var hasWifiSubnetTarget = false

        for (idx, t) in targets.enumerated() {
            if !t.ip.contains("%"),
               !EdgeSSRF.hasAmbiguousIpSpelling(t.ip),
               let norm = EdgeSSRF.normalizeIp(t.ip),
               !(t.ip.contains(":") && norm.family != 6) {
                if hasPrivateWifi, let activeWifi,
                   EdgeSSRF.isInActualPrivateSubnet(norm.ip, lanIpv4: activeWifi.ipv4, lanPrefixLength: activeWifi.prefixLength, lanIpv6s: activeWifi.ipv6) {
                    hasWifiSubnetTarget = true
                }
                if hasPrivateHotspot, let activeHotspot,
                   EdgeSSRF.isInActualPrivateSubnet(norm.ip, lanIpv4: activeHotspot.ipv4, lanPrefixLength: activeHotspot.prefixLength, lanIpv6s: activeHotspot.ipv6) {
                    hasHotspotSubnetTarget = true
                }
            }
            let classified = Self.classifyTcpBatchTarget(
                t,
                wifi: activeWifi,
                hotspot: activeHotspot,
                localIps: allLocalIps,
                forbiddenPorts: forbiddenPorts,
                allowPublicTargets: effectiveAllowPublic,
                testAllowLoopbackHosts: testAllowLoopbackHosts
            )
            if classified.isPublic { publicTargetCount += 1 }
            if classified.hitWifiVpnLockdown { wifiVpnLockdownNeeded = true }
            switch classified.route {
            case .blocked:
                orderedResults[idx] = EdgeTcpBatchItemResult(
                    ip: t.ip,
                    port: t.port,
                    status: "blocked",
                    rttMs: nil,
                    bannerBase64: nil,
                    tlsIdentity: nil
                )
            case .dial(let binding):
                if case .hotspot = binding { hasHotspotDialTarget = true }
                if case .wifi = binding { hasWifiDialTarget = true }
                dialItems.append((idx, binding, classified.isPublic))
            }
        }

        let clampedTimeoutMs = Self.resolveTcpBatchTimeoutMs(
            requestedTimeoutMs: timeoutMs,
            hasHotspotTarget: hasHotspotDialTarget || hasHotspotSubnetTarget
        )

        if testAllowLoopbackHosts.isEmpty {
            // VPN lockdown MUST refuse Wi-Fi AND public targets even when hotspot + public switch are ON (#8535 ④, #8536 ②, #8537 ②).
            // VPN-only upstream (+ hotspot) MUST NOT expose VPN as a public egress route (#8535 ②, #8537 ②).
            if wifiVpnLockdownNeeded
                || (effectiveVpnLockdown && ((effectiveAllowPublic && publicTargetCount > 0) || !hasPrivateHotspot))
                || (isVpnOnlyUpstream && effectiveAllowPublic && publicTargetCount > 0) {
                throw EdgeFailure(.edgeVpnLockdown, localDetail: "VPN lockdown or VPN-only upstream blocks non-hotspot probing")
            }
            if effectiveAllowPublic && publicTargetCount > 0 && !hasVerifiedNonVpnUpstream {
                throw EdgeFailure(.edgeWifiUnavailable, localDetail: "no verified non-VPN upstream available for public probing")
            }
            if effectiveAllowPublic && publicTargetCount > EdgeMobileCapabilities.tcpBatchMaxPublicTargets {
                throw EdgeFailure(
                    .edgeBadRequest,
                    localDetail: "public targets in mobile.net.tcp_batch cannot exceed \(EdgeMobileCapabilities.tcpBatchMaxPublicTargets)"
                )
            }
            if !hasAnyLan && (!effectiveAllowPublic || publicTargetCount == 0) {
                throw EdgeFailure(
                    .edgeWifiUnavailable,
                    localDetail: "active Wi-Fi or personal hotspot LAN required for mobile.net.tcp_batch"
                )
            }
        }

        let resolvedWifiCidr: String? = (hasPrivateWifi ? activeWifi : nil).flatMap {
            Self.resolveLanCidrString(ipv4: $0.ipv4, prefixLength: $0.prefixLength, cidr: $0.cidr, ipv6: $0.ipv6)
        }
        let resolvedHotspotCidr: String? = (hasPrivateHotspot ? activeHotspot : nil).flatMap {
            Self.resolveLanCidrString(ipv4: $0.ipv4, prefixLength: $0.prefixLength, cidr: $0.cidr, ipv6: $0.ipv6)
        }
        let isPureHotspotTargetBatch = resolvedHotspotCidr != nil
            && (hasHotspotDialTarget || hasHotspotSubnetTarget)
            && !hasWifiDialTarget
            && !hasWifiSubnetTarget
        let effectiveCidr: String?
        if isPureHotspotTargetBatch {
            // Pure hotspot targets: report hotspot CIDR instead of an unrelated/stale Wi-Fi CIDR (`#8583 ②`).
            effectiveCidr = resolvedHotspotCidr
        } else if let resolvedWifiCidr {
            effectiveCidr = resolvedWifiCidr
        } else if let resolvedHotspotCidr {
            effectiveCidr = resolvedHotspotCidr
        } else if !testAllowLoopbackHosts.isEmpty {
            effectiveCidr = wifi?.cidr ?? hotspot?.cidr ?? "127.0.0.0/24"
        } else {
            effectiveCidr = "public"
        }

        var budgetExceeded = false
        try await withThrowingTaskGroup(of: (Int, EdgeTcpBatchItemResult)?.self) { group in
            var nextCursor = 0
            var inFlight = 0

            func launchNext() {
                while inFlight < clampedConcurrency && nextCursor < dialItems.count {
                    if Task.isCancelled || ContinuousClock.now >= overallDeadline {
                        if !Task.isCancelled { budgetExceeded = true }
                        return
                    }
                    let work = dialItems[nextCursor]
                    nextCursor += 1
                    let target = targets[work.index]
                    let binding = work.binding
                    let idx = work.index
                    let isPublic = work.isPublic

                    // Re-verify `publicEgressEpoch` BEFORE dequeuing/launching every queued public target (#8536 ①, #8538 ①).
                    // OFF -> ON increments epoch so old batches NEVER resume public probing; private LAN targets are untouched.
                    if isPublic && !isPublicStillAuthorized() {
                        orderedResults[idx] = EdgeTcpBatchItemResult(
                            ip: target.ip,
                            port: target.port,
                            status: "blocked",
                            rttMs: nil,
                            bannerBase64: nil,
                            tlsIdentity: nil
                        )
                        continue
                    }

                    inFlight += 1
                    group.addTask { [self] in
                        if Task.isCancelled || ContinuousClock.now >= overallDeadline {
                            return nil
                        }
                        if isPublic && !isPublicStillAuthorized() {
                            return (idx, EdgeTcpBatchItemResult(
                                ip: target.ip,
                                port: target.port,
                                status: "blocked",
                                rttMs: nil,
                                bannerBase64: nil,
                                tlsIdentity: nil
                            ))
                        }
                        let res = try await self.probeOneBatchTarget(
                            target: target,
                            binding: binding,
                            isPublic: isPublic,
                            expectedPublicEpoch: expectedPublicEpoch,
                            publicEgressController: publicEgressController,
                            isPublicStillAuthorized: isPublicStillAuthorized,
                            perTargetTimeoutMs: clampedTimeoutMs,
                            grabBannerBytes: clampedBanner,
                            probeTls: probeTls,
                            overallDeadline: overallDeadline,
                            onPolicyDenied: onPolicyDenied
                        )
                        return (idx, res)
                    }
                }
            }

            launchNext()

            while inFlight > 0 {
                if Task.isCancelled {
                    group.cancelAll()
                    while (try? await group.next()) != nil {}
                    throw CancellationError()
                }
                do {
                    if let pair = try await group.next() {
                        inFlight -= 1
                        if let (idx, item) = pair {
                            orderedResults[idx] = item
                        }
                    } else {
                        break
                    }
                } catch is CancellationError {
                    inFlight -= 1
                    if Task.isCancelled {
                        group.cancelAll()
                        while (try? await group.next()) != nil {}
                        throw CancellationError()
                    }
                }
                if ContinuousClock.now >= overallDeadline && nextCursor < dialItems.count {
                    budgetExceeded = true
                    group.cancelAll()
                    while (try? await group.next()) != nil {}
                    break
                }
                launchNext()
            }
        }

        if Task.isCancelled {
            throw CancellationError()
        }

        let completedResults = orderedResults.compactMap { $0 }
        let truncated = budgetExceeded || completedResults.count < targets.count
        var out: [String: EdgeJSONValue] = [
            "networkEpoch": networkEpoch.map { .string($0) } ?? .null,
            "wifiCidr": effectiveCidr.map { .string($0) } ?? .null,
            "hotspotCidr": resolvedHotspotCidr.map { .string($0) } ?? .null,
            "durationMs": .int(Int64(Self.elapsedMs(since: start))),
            "completedCount": .int(Int64(completedResults.count)),
            "totalCount": .int(Int64(targets.count)),
            "truncated": .bool(truncated),
            "results": .array(completedResults.map(\.jsonValue)),
        ]
        if truncated {
            out["truncationReason"] = .string("budget_exceeded")
        }
        return out
    }

    internal func probeOneBatchTarget(
        target: EdgeTcpBatchTarget,
        binding: EdgeFieldDialBinding,
        isPublic: Bool,
        expectedPublicEpoch: Int,
        publicEgressController: EdgePublicEgressController?,
        isPublicStillAuthorized: @escaping @Sendable () -> Bool,
        perTargetTimeoutMs: Int,
        grabBannerBytes: Int,
        probeTls: Bool,
        overallDeadline: ContinuousClock.Instant,
        onPolicyDenied: (@Sendable () -> Void)? = nil
    ) async throws -> EdgeTcpBatchItemResult {
        guard let norm = EdgeSSRF.normalizeIp(target.ip),
              let nwPort = NWEndpoint.Port(rawValue: UInt16(target.port)) else {
            return EdgeTcpBatchItemResult(ip: target.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
        }
        if isPublic && !isPublicStillAuthorized() {
            return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
        }
        let dialStart = ContinuousClock.now
        let perTargetDeadline = min(overallDeadline, dialStart + .milliseconds(perTargetTimeoutMs))

        // Test-only virtual socket probe hook (zero real network traffic, still enforces register-before-launch epoch cancel & late-callback recheck, #8536 ①, #8543)
        if let override = testTcpBatchProbeOverride {
            if isPublic, let ctrl = publicEgressController {
                let stateBox = LockedBox<(revoked: Bool, task: Task<EdgeTcpBatchItemResult, Error>?)>((false, nil))
                let unregister = ctrl.registerPublicCancelHandler(expectedEpoch: expectedPublicEpoch) {
                    let t: Task<EdgeTcpBatchItemResult, Error>? = stateBox.withLock { s in
                        s.revoked = true
                        return s.task
                    }
                    t?.cancel()
                }
                defer { unregister() }
                if stateBox.withLock({ $0.revoked }) || !isPublicStillAuthorized() {
                    return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
                }
                let probeTask = Task<EdgeTcpBatchItemResult, Error> {
                    try await override(target, binding, perTargetDeadline)
                }
                let alreadyRevoked: Bool = stateBox.withLock { s in
                    if s.revoked { return true }
                    s.task = probeTask
                    return false
                }
                if alreadyRevoked {
                    probeTask.cancel()
                    return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
                }
                do {
                    let result = try await probeTask.value
                    if stateBox.withLock({ $0.revoked }) || !isPublicStillAuthorized() {
                        return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
                    }
                    return result
                } catch is CancellationError {
                    if !Task.isCancelled && (stateBox.withLock({ $0.revoked }) || !isPublicStillAuthorized()) {
                        return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
                    }
                    throw CancellationError()
                }
            } else {
                let result = try await override(target, binding, perTargetDeadline)
                if isPublic && !isPublicStillAuthorized() {
                    return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
                }
                return result
            }
        }

        let queue = DispatchQueue(label: "com.agentswitch.edge.batch.tcp")
        let params: NWParameters
        do {
            params = try Self.makeFieldTCPParameters(binding: binding)
        } catch {
            return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "unreachable", rttMs: Self.elapsedMs(since: dialStart), bannerBase64: nil, tlsIdentity: nil)
        }
        let conn = NWConnection(host: NWEndpoint.Host(norm.ip), port: nwPort, using: params)
        defer { conn.cancel() }

        let revokedBox = LockedBox(false)
        let unregisterCancel: @Sendable () -> Void
        if isPublic, let ctrl = publicEgressController {
            unregisterCancel = ctrl.registerPublicCancelHandler(expectedEpoch: expectedPublicEpoch) {
                revokedBox.withLock { $0 = true }
                conn.cancel()
            }
        } else {
            unregisterCancel = {}
        }
        defer { unregisterCancel() }

        if isPublic && (revokedBox.withLock({ $0 }) || !isPublicStillAuthorized()) {
            return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
        }

        let outcome: ConnectOutcome
        do {
            outcome = try await Self.waitForConnectOutcome(conn: conn, queue: queue, deadline: perTargetDeadline)
        } catch is CancellationError {
            if isPublic && !Task.isCancelled && (revokedBox.withLock({ $0 }) || !isPublicStillAuthorized()) {
                return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
            }
            throw CancellationError()
        }
        // Late callback re-verification (#8536 ①, #8538 ①): never surface open/banner/TLS after OFF or OFF->ON
        if isPublic && (revokedBox.withLock({ $0 }) || !isPublicStillAuthorized()) {
            return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
        }

        let rttMs = Self.elapsedMs(since: dialStart)
        switch outcome {
        case .failed(let status, let policyDenied, _):
            if policyDenied { onPolicyDenied?() }
            return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: status, rttMs: rttMs, bannerBase64: nil, tlsIdentity: nil)
        case .ready:
            break
        }

        guard (try? EdgeSSRF.verifyConnectedPeer(connection: conn, expectedIp: norm.ip, expectedPort: target.port)) != nil else {
            return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: rttMs, bannerBase64: nil, tlsIdentity: nil)
        }

        var bannerBase64: String? = nil
        if grabBannerBytes > 0 && ContinuousClock.now < perTargetDeadline {
            if isPublic && (revokedBox.withLock({ $0 }) || !isPublicStillAuthorized()) {
                return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
            }
            let bannerDeadline = min(perTargetDeadline, ContinuousClock.now + .milliseconds(300))
            do {
                let (chunk, _, _) = try await Self.receiveChunk(conn: conn, maxLength: grabBannerBytes, deadline: bannerDeadline)
                if isPublic && (revokedBox.withLock({ $0 }) || !isPublicStillAuthorized()) {
                    return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
                }
                if !chunk.isEmpty {
                    bannerBase64 = Self.redactAndBase64(chunk, maxBytes: grabBannerBytes)
                }
            } catch is CancellationError {
                if isPublic && !Task.isCancelled && (revokedBox.withLock({ $0 }) || !isPublicStillAuthorized()) {
                    return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
                }
                throw CancellationError()
            }
        }
        conn.cancel()

        var tlsIdentity: String? = nil
        if probeTls && ContinuousClock.now < perTargetDeadline {
            if isPublic && (revokedBox.withLock({ $0 }) || !isPublicStillAuthorized()) {
                return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
            }
            do {
                tlsIdentity = try await probeLeafTlsIdentity(
                    ip: norm.ip,
                    port: target.port,
                    binding: binding,
                    isPublic: isPublic,
                    expectedPublicEpoch: expectedPublicEpoch,
                    publicEgressController: publicEgressController,
                    deadline: perTargetDeadline
                )
            } catch is CancellationError {
                if isPublic && !Task.isCancelled && (revokedBox.withLock({ $0 }) || !isPublicStillAuthorized()) {
                    return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
                }
                throw CancellationError()
            }
        }

        if isPublic && (revokedBox.withLock({ $0 }) || !isPublicStillAuthorized()) {
            return EdgeTcpBatchItemResult(ip: norm.ip, port: target.port, status: "blocked", rttMs: nil, bannerBase64: nil, tlsIdentity: nil)
        }

        return EdgeTcpBatchItemResult(
            ip: norm.ip,
            port: target.port,
            status: "open",
            rttMs: rttMs,
            bannerBase64: bannerBase64,
            tlsIdentity: tlsIdentity
        )
    }

    // MARK: - 2. `mobile.net.tcp` (§2.3)

    public func tcpExchange(
        plan: EdgeVerifiedHostPortPlan,
        useTLS: Bool,
        sni: String?,
        expectedTlsIdentity: String?,
        connectTimeoutMs: Int,
        exchanges: [EdgeTcpExchangeStep],
        totalBudgetSec: TimeInterval,
        binding: EdgeFieldDialBinding? = nil,
        preWriteCheck: (@Sendable () async throws -> Void)? = nil,
        onStep: (@Sendable (EdgeProgressStep) -> Void)? = nil,
        onPolicyDenied: (@Sendable () -> Void)? = nil
    ) async throws -> [String: EdgeJSONValue] {
        let start = ContinuousClock.now
        let overallDeadline = start + .milliseconds(max(1, Int((min(totalBudgetSec, 15.0) * 1000).rounded())))
        let connectDeadline = min(overallDeadline, start + .milliseconds(min(max(connectTimeoutMs, 150), 10_000)))

        let normalizedPin = expectedTlsIdentity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if useTLS, let pin = normalizedPin, !pin.isEmpty {
            guard pin.hasPrefix("tls_sha256:") else {
                throw EdgeFailure(.edgeDenied, localDetail: "unsupported expectedTlsIdentity scheme")
            }
        }
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(plan.target.port)) else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid port")
        }

        let effectiveBinding: EdgeFieldDialBinding = binding ?? (EdgeSSRF.isPrivateRfc1918OrUlaIp(plan.pinnedIp) ? .wifi() : .defaultRoute)
        let queue = DispatchQueue(label: "com.agentswitch.edge.tcp.exchange")
        let observedIdentity = LockedBox<String?>(nil)
        let trustFailure = LockedBox<EdgeFailure?>(nil)

        let params: NWParameters
        if useTLS {
            let sniHost = (sni?.isEmpty == false ? sni! : plan.target.host)
            // On private LAN destinations (Wi-Fi or Hotspot) where caller explicitly pins leaf `tls_sha256:`, trust exact pin match
            // so self-signed LAN routers/NAS/printers/hotspot devices work while public or unpinned targets still require full CA trust (#7874 I3, #8485).
            let allowPinnedLanSelfSigned = testAllowSelfSignedTls || (effectiveBinding.isPrivateLan && (normalizedPin?.hasPrefix("tls_sha256:") == true))
            let tlsOptions = Self.makeTLSOptions(
                sniHost: sniHost,
                expectedPin: normalizedPin,
                allowSelfSignedForTests: allowPinnedLanSelfSigned,
                observedIdentity: observedIdentity,
                trustFailure: trustFailure,
                verifyQueue: queue
            )
            params = try Self.makeFieldTLSParameters(tlsOptions: tlsOptions, binding: effectiveBinding)
        } else {
            params = try Self.makeFieldTCPParameters(binding: effectiveBinding)
        }

        let conn = NWConnection(host: NWEndpoint.Host(plan.pinnedIp), port: nwPort, using: params)
        let reader = BufferedTCPReader(conn: conn)
        defer { reader.cancel() }

        let outcome = try await Self.waitForConnectOutcome(
            conn: conn,
            queue: queue,
            deadline: connectDeadline,
            trustFailure: trustFailure
        )
        let connectMs = Self.elapsedMs(since: start)

        switch outcome {
        case .failed(let status, let policyDenied, let trustErr):
            if let trustErr { throw trustErr }
            if policyDenied {
                onPolicyDenied?()
                return [
                    "connected": .bool(false),
                    "status": .string("perm_denied"),
                    "connectedIp": .string(plan.pinnedIp),
                    "port": .int(Int64(plan.target.port)),
                    "connectMs": .int(Int64(connectMs)),
                    "tlsMs": .null,
                    "tlsIdentity": .null,
                    "exchanges": .array([]),
                ]
            }
            return [
                "connected": .bool(false),
                "status": .string(status),
                "connectedIp": .string(plan.pinnedIp),
                "port": .int(Int64(plan.target.port)),
                "connectMs": .int(Int64(connectMs)),
                "tlsMs": .null,
                "tlsIdentity": .null,
                "exchanges": .array([]),
            ]
        case .ready:
            break
        }

        onStep?(useTLS ? .tlsVerified : .tcpConnected)

        // Verify peer IP & port AND expected TLS pin BEFORE writing any byte (§2.3)
        let verifiedIp = try EdgeSSRF.verifyConnectedPeer(connection: conn, expectedIp: plan.pinnedIp, expectedPort: plan.target.port)
        if let tf = trustFailure.withLock({ $0 }) {
            throw tf
        }
        let observedTls = observedIdentity.withLock { $0 }
        if useTLS, let pin = normalizedPin, !pin.isEmpty, observedTls != pin {
            throw EdgeFailure(.edgeDenied, localDetail: "TLS certificate pin mismatch")
        }

        var stepResults: [EdgeTcpExchangeStepResult] = []
        var totalReceivedBytes = 0
        let globalMaxReceive = 65_536

        for step in exchanges {
            try Task.checkCancellation()
            guard ContinuousClock.now < overallDeadline else { break }
            let stepStart = ContinuousClock.now
            var bytesSent = 0
            if !step.sendData.isEmpty {
                try await preWriteCheck?()
                onStep?(.requestSent)
                try await Self.sendAll(conn: conn, data: step.sendData, deadline: overallDeadline)
                bytesSent = step.sendData.count
            }

            let allowedRead = min(step.readMaxBytes, max(0, globalMaxReceive - totalReceivedBytes))
            let readDeadline = min(overallDeadline, ContinuousClock.now + .milliseconds(step.readTimeoutMs))
            let (received, isEOF, stopReason) = try await reader.readStep(
                maxBytes: allowedRead,
                delimiter: step.delimiter,
                idleMs: step.idleMs,
                readDeadline: readDeadline,
                onFirstByte: { onStep?(.responseReceived) }
            )

            totalReceivedBytes += received.count
            let b64 = Self.redactAndBase64(received, maxBytes: globalMaxReceive)
            stepResults.append(EdgeTcpExchangeStepResult(
                bytesSent: bytesSent,
                receivedBase64: b64,
                eof: isEOF,
                stopReason: stopReason,
                durationMs: Self.elapsedMs(since: stepStart)
            ))
            if isEOF { break }
        }

        return [
            "connected": .bool(true),
            "status": .string("open"),
            "connectedIp": .string(verifiedIp),
            "port": .int(Int64(plan.target.port)),
            "connectMs": .int(Int64(connectMs)),
            "tlsMs": useTLS ? .int(Int64(connectMs)) : .null,
            "tlsIdentity": observedTls.map { .string($0) } ?? .null,
            "exchanges": .array(stepResults.map(\.jsonValue)),
        ]
    }

    // MARK: - 3. `mobile.net.dns` (§2.4)

    public func dnsQuery(
        name: String,
        recordTypes: [EdgeDNSRecordType],
        serverIp: String,
        serverPort: Int = 53,
        transport: String,
        perQueryTimeoutMs: Int,
        totalBudgetSec: TimeInterval,
        binding: EdgeFieldDialBinding? = nil
    ) async throws -> [String: EdgeJSONValue] {
        let start = ContinuousClock.now
        let overallDeadline = start + .milliseconds(max(1, Int((min(totalBudgetSec, 10.0) * 1000).rounded())))
        let clampedTimeoutMs = min(max(perQueryTimeoutMs, 200), 5000)
        let effectiveBinding: EdgeFieldDialBinding = binding ?? (EdgeSSRF.isPrivateRfc1918OrUlaIp(serverIp) ? .wifi() : .defaultRoute)
        var effectiveTransport = transport
        var results: [EdgeDNSQueryResult] = []

        for qtype in recordTypes {
            try Task.checkCancellation()
            let queryDeadline = min(overallDeadline, ContinuousClock.now + .milliseconds(clampedTimeoutMs))
            guard Self.remainingSeconds(until: queryDeadline) > 0 else {
                throw EdgeFailure(.edgeExpired, localDetail: "DNS query budget exceeded", targetUnreachable: true)
            }
            let txId = UInt16.random(in: 1...UInt16.max)
            let packet = try EdgeDNSCodec.encodeQuery(name: name, type: qtype, transactionId: txId)

            if transport == "tcp" {
                let respData = try await sendDNSTcp(packet: packet, serverIp: serverIp, serverPort: serverPort, binding: effectiveBinding, deadline: queryDeadline)
                let decoded = try EdgeDNSCodec.decodeResponse(respData, expectedTransactionId: txId, requestedType: qtype)
                results.append(decoded)
            } else {
                let respData = try await sendDNSUdp(packet: packet, serverIp: serverIp, serverPort: serverPort, binding: effectiveBinding, deadline: queryDeadline)
                let decoded = try EdgeDNSCodec.decodeResponse(respData, expectedTransactionId: txId, requestedType: qtype)
                if decoded.truncated {
                    // RFC 1035 TC=1 automatic TCP fallback (§2.4)
                    effectiveTransport = "tcp"
                    let tcpTxId = UInt16.random(in: 1...UInt16.max)
                    let tcpPacket = try EdgeDNSCodec.encodeQuery(name: name, type: qtype, transactionId: tcpTxId)
                    let tcpResp = try await sendDNSTcp(packet: tcpPacket, serverIp: serverIp, serverPort: serverPort, binding: effectiveBinding, deadline: queryDeadline)
                    let tcpDecoded = try EdgeDNSCodec.decodeResponse(tcpResp, expectedTransactionId: tcpTxId, requestedType: qtype)
                    results.append(tcpDecoded)
                } else {
                    results.append(decoded)
                }
            }
        }

        return [
            "server": .string(serverIp),
            "transport": .string(effectiveTransport),
            "name": .string(name),
            "durationMs": .int(Int64(Self.elapsedMs(since: start))),
            "queries": .array(results.map(\.jsonValue)),
        ]
    }

    private func sendDNSUdp(
        packet: Data,
        serverIp: String,
        serverPort: Int,
        binding: EdgeFieldDialBinding,
        deadline: ContinuousClock.Instant
    ) async throws -> Data {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(serverPort)) else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid DNS port")
        }
        let queue = DispatchQueue(label: "com.agentswitch.edge.dns.udp")
        let params = try Self.makeFieldUDPParameters(binding: binding)
        let conn = NWConnection(host: NWEndpoint.Host(serverIp), port: nwPort, using: params)
        defer { conn.cancel() }

        let outcome = try await Self.waitForConnectOutcome(conn: conn, queue: queue, deadline: deadline)
        switch outcome {
        case .ready: break
        case .failed(_, true, _):
            throw EdgeFailure(.edgePermissionDenied, localDetail: "local network permission denied for DNS", localNetworkPolicyDenied: true)
        case .failed("timeout", _, _):
            throw EdgeFailure(.edgeExpired, localDetail: "DNS UDP connect timed out", targetUnreachable: true)
        case .failed(let status, _, _):
            throw EdgeFailure(.edgeInternalError, localDetail: "DNS UDP connect failed: \(status)", targetUnreachable: true)
        }
        _ = try EdgeSSRF.verifyConnectedPeer(connection: conn, expectedIp: serverIp, expectedPort: serverPort)
        try await Self.sendAll(conn: conn, data: packet, deadline: deadline)
        let (resp, timedOut, errStatus) = try await Self.receiveDatagram(conn: conn, deadline: deadline)
        if timedOut {
            throw EdgeFailure(.edgeExpired, localDetail: "DNS UDP response timed out", targetUnreachable: true)
        }
        if let errStatus {
            throw EdgeFailure(.edgeInternalError, localDetail: "DNS UDP receive failed: \(errStatus)", targetUnreachable: true)
        }
        guard let resp, !resp.isEmpty else {
            throw EdgeFailure(.edgeInternalError, localDetail: "empty DNS UDP response")
        }
        return resp
    }

    private func sendDNSTcp(
        packet: Data,
        serverIp: String,
        serverPort: Int,
        binding: EdgeFieldDialBinding,
        deadline: ContinuousClock.Instant
    ) async throws -> Data {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(serverPort)) else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid DNS port")
        }
        let queue = DispatchQueue(label: "com.agentswitch.edge.dns.tcp")
        let params = try Self.makeFieldTCPParameters(binding: binding)
        let conn = NWConnection(host: NWEndpoint.Host(serverIp), port: nwPort, using: params)
        defer { conn.cancel() }

        let outcome = try await Self.waitForConnectOutcome(conn: conn, queue: queue, deadline: deadline)
        switch outcome {
        case .ready: break
        case .failed(_, true, _):
            throw EdgeFailure(.edgePermissionDenied, localDetail: "local network permission denied for DNS", localNetworkPolicyDenied: true)
        case .failed("timeout", _, _):
            throw EdgeFailure(.edgeExpired, localDetail: "DNS TCP connect timed out", targetUnreachable: true)
        case .failed(let status, _, _):
            throw EdgeFailure(.edgeInternalError, localDetail: "DNS TCP connect failed: \(status)", targetUnreachable: true)
        }
        _ = try EdgeSSRF.verifyConnectedPeer(connection: conn, expectedIp: serverIp, expectedPort: serverPort)

        var framed = Data()
        framed.reserveCapacity(2 + packet.count)
        let len = UInt16(packet.count)
        framed.append(UInt8((len >> 8) & 0xFF))
        framed.append(UInt8(len & 0xFF))
        framed.append(packet)
        try await Self.sendAll(conn: conn, data: framed, deadline: deadline)

        var buf = Data()
        var expectedLen: Int? = nil
        while buf.count < 32_768 {
            let need = expectedLen.map { max(1, (2 + $0) - buf.count) } ?? 4096
            let (chunk, eof, timedOut) = try await Self.receiveChunk(conn: conn, maxLength: need, deadline: deadline)
            if !chunk.isEmpty {
                buf.append(chunk)
                if expectedLen == nil && buf.count >= 2 {
                    expectedLen = Int((UInt16(buf[0]) << 8) | UInt16(buf[1]))
                    if expectedLen! == 0 || expectedLen! > 32_766 {
                        throw EdgeFailure(.edgeInternalError, localDetail: "invalid DNS TCP message length")
                    }
                }
                if let exp = expectedLen, buf.count >= 2 + exp {
                    return Data(buf.subdata(in: 2..<(2 + exp)))
                }
            }
            if timedOut {
                throw EdgeFailure(.edgeExpired, localDetail: "DNS TCP response timed out", targetUnreachable: true)
            }
            if eof {
                throw EdgeFailure(.edgeInternalError, localDetail: "truncated DNS TCP response")
            }
        }
        throw EdgeFailure(.edgeWithheld, localDetail: "DNS TCP response exceeded cap")
    }

    // MARK: - 4. `mobile.net.udp` (§2.5)

    public func udpExchange(
        plan: EdgeVerifiedHostPortPlan,
        payload: Data,
        readTimeoutMs: Int,
        maxResponseBytes: Int,
        totalBudgetSec: TimeInterval,
        binding: EdgeFieldDialBinding? = nil,
        preWriteCheck: (@Sendable () async throws -> Void)? = nil,
        onStep: (@Sendable (EdgeProgressStep) -> Void)? = nil,
        onPolicyDenied: (@Sendable () -> Void)? = nil
    ) async throws -> [String: EdgeJSONValue] {
        guard payload.count >= 1 && payload.count <= 1400 else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "UDP payload must be 1..1400 bytes")
        }
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(plan.target.port)) else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid UDP port")
        }

        let start = ContinuousClock.now
        let overallDeadline = start + .milliseconds(max(1, Int((min(totalBudgetSec, 10.0) * 1000).rounded())))
        let clampedReadMs = min(max(readTimeoutMs, 100), 5000)
        let clampedMaxResp = min(max(maxResponseBytes, 0), 8192)
        let effectiveBinding: EdgeFieldDialBinding = binding ?? (EdgeSSRF.isPrivateRfc1918OrUlaIp(plan.pinnedIp) ? .wifi() : .defaultRoute)

        let queue = DispatchQueue(label: "com.agentswitch.edge.udp.exchange")
        let params = try Self.makeFieldUDPParameters(binding: effectiveBinding)
        let conn = NWConnection(host: NWEndpoint.Host(plan.pinnedIp), port: nwPort, using: params)
        defer { conn.cancel() }

        let outcome = try await Self.waitForConnectOutcome(conn: conn, queue: queue, deadline: overallDeadline)
        switch outcome {
        case .failed(let status, let policyDenied, _):
            if policyDenied { onPolicyDenied?() }
            return [
                "status": .string(policyDenied ? "perm_denied" : status),
                "connectedIp": .string(plan.pinnedIp),
                "port": .int(Int64(plan.target.port)),
                "rttMs": .int(Int64(Self.elapsedMs(since: start))),
                "receivedBase64": .null,
                "peerIp": .null,
                "peerPort": .null,
            ]
        case .ready:
            break
        }

        let verifiedIp = try EdgeSSRF.verifyConnectedPeer(connection: conn, expectedIp: plan.pinnedIp, expectedPort: plan.target.port)
        try await preWriteCheck?()
        onStep?(.requestSent)
        try await Self.sendAll(conn: conn, data: payload, deadline: overallDeadline)

        guard clampedMaxResp > 0 else {
            return [
                "status": .string("sent"),
                "connectedIp": .string(verifiedIp),
                "port": .int(Int64(plan.target.port)),
                "rttMs": .int(Int64(Self.elapsedMs(since: start))),
                "receivedBase64": .null,
                "peerIp": .string(verifiedIp),
                "peerPort": .int(Int64(plan.target.port)),
            ]
        }

        let recvDeadline = min(overallDeadline, ContinuousClock.now + .milliseconds(clampedReadMs))
        let (resp, timedOut, errStatus) = try await Self.receiveDatagram(conn: conn, deadline: recvDeadline)
        let rttMs = Self.elapsedMs(since: start)
        if timedOut {
            return [
                "status": .string("timeout"),
                "connectedIp": .string(verifiedIp),
                "port": .int(Int64(plan.target.port)),
                "rttMs": .int(Int64(rttMs)),
                "receivedBase64": .null,
                "peerIp": .null,
                "peerPort": .null,
            ]
        }
        if let errStatus {
            if errStatus == "perm_denied" { onPolicyDenied?() }
            return [
                "status": .string(errStatus == "perm_denied" ? "perm_denied" : "unreachable"),
                "connectedIp": .string(verifiedIp),
                "port": .int(Int64(plan.target.port)),
                "rttMs": .int(Int64(rttMs)),
                "receivedBase64": .null,
                "peerIp": .null,
                "peerPort": .null,
            ]
        }
        onStep?(.responseReceived)
        let peer = EdgeSSRF.extractRemoteEndpoint(connection: conn)
        let b64 = resp.map { Self.redactAndBase64($0, maxBytes: clampedMaxResp) } ?? ""
        return [
            "status": .string("received"),
            "connectedIp": .string(verifiedIp),
            "port": .int(Int64(plan.target.port)),
            "rttMs": .int(Int64(rttMs)),
            "receivedBase64": .string(b64),
            "peerIp": .string(peer?.ip ?? verifiedIp),
            "peerPort": .int(Int64(peer?.port ?? plan.target.port)),
        ]
    }
}
