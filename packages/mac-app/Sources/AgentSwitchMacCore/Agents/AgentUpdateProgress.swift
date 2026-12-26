import Foundation

/// Live progress parsed from a vendor CLI updater/installer's streaming stdout/stderr (`#5816`).
public struct AgentUpdateSnapshot: Sendable, Equatable {
    public var detail: String?
    public var fraction: Double?

    public init(detail: String? = nil, fraction: Double? = nil) {
        self.detail = detail
        self.fraction = fraction
    }
}

/// Streaming parser that splits stdout/stderr chunks on `\n`, `\r`, and cursor-rewrite ANSI codes, strips ANSI
/// escapes, and extracts human-readable stages and optional determinate fractions (`0...1`) for `agy`, `opencode`,
/// `claude`, `codex`, `grok`, and `pi` updaters.
public struct AgentUpdateProgress: Sendable {
    public private(set) var targetVersion: String?
    public private(set) var current = AgentUpdateSnapshot()
    private var pending = Data()

    public init() {}

    /// Feeds raw bytes from stdout/stderr and returns all parsed progress transitions in order.
    public mutating func feed(_ data: Data) -> [AgentUpdateSnapshot] {
        guard !data.isEmpty else { return [] }
        pending.append(data)
        var updates: [AgentUpdateSnapshot] = []
        var segmentStart = pending.startIndex
        var idx = pending.startIndex
        while idx < pending.endIndex {
            let byte = pending[idx]
            if byte == 0x0A || byte == 0x0D { // \n or \r
                if idx > segmentStart {
                    let slice = pending[segmentStart..<idx]
                    updates.append(contentsOf: processRawSegment(String(decoding: slice, as: UTF8.self)))
                }
                idx = pending.index(after: idx)
                segmentStart = idx
            } else {
                idx = pending.index(after: idx)
            }
        }
        if segmentStart > pending.startIndex {
            pending.removeSubrange(pending.startIndex..<segmentStart)
        }
        return updates
    }

    /// Flushes any remaining buffered bytes after the process exits.
    public mutating func finish() -> [AgentUpdateSnapshot] {
        guard !pending.isEmpty else { return [] }
        let tail = String(decoding: pending, as: UTF8.self)
        pending.removeAll(keepingCapacity: false)
        return processRawSegment(tail)
    }

    /// Parses one already-split line (useful for direct unit testing).
    public mutating func parseLine(_ raw: String) -> AgentUpdateSnapshot? {
        processRawSegment(raw).last
    }

    private mutating func processRawSegment(_ raw: String) -> [AgentUpdateSnapshot] {
        // Cursor move/erase codes act as visual line rewrites in spinners/progress bars.
        let split = raw
            .replacingOccurrences(of: #"\x1B\[[0-9;]*[DGJK]"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\x1B\[[0-9;?]*[A-Za-z]"#, with: "", options: .regularExpression)

        var updates: [AgentUpdateSnapshot] = []
        for piece in split.split(whereSeparator: \.isNewline) {
            let cleaned = Self.cleanLine(String(piece))
            guard !cleaned.isEmpty, let next = interpret(cleaned) else { continue }
            if next != current {
                current = next
                updates.append(next)
            }
        }
        return updates
    }

    private mutating func interpret(_ line: String) -> AgentUpdateSnapshot? {
        let lower = line.lowercased()

        // 1. "Found new version <v>" (agy) or "Upgrading/Updating to <v>".
        if let found = Self.captureVersion(in: line, pattern: #"(?i)\bfound(?:\s+new)?\s+version\s+v?([0-9]+\.[0-9]+[^\s,;)]*)"#) {
            targetVersion = found
            return AgentUpdateSnapshot(detail: "Found \(found)…", fraction: nil)
        }
        if let toVersion = Self.captureVersion(in: line, pattern: #"(?i)\b(?:upgrading|updating)\s+(?:[^\s]+\s+)?to\s+v?([0-9]+\.[0-9]+[^\s,;)]*)"#) {
            targetVersion = toVersion
        }

        // 2. Explicit percentage (e.g. curl `### 45.2%`, `Downloading 45%`, `45%`).
        if let percent = Self.capturePercent(in: line) {
            let fraction = min(1.0, max(0.0, percent / 100.0))
            let rounded = Int((fraction * 100).rounded())
            if lower.contains("extract") || lower.contains("unpack") {
                return AgentUpdateSnapshot(detail: "Extracting \(rounded)%", fraction: fraction)
            }
            if lower.contains("install") {
                return AgentUpdateSnapshot(detail: "Installing \(rounded)%", fraction: fraction)
            }
            if lower.contains("verify") || lower.contains("verifying") {
                return AgentUpdateSnapshot(detail: "Verifying \(rounded)%", fraction: fraction)
            }
            if lower.contains("download") || lower.contains("upgrad") || lower.contains("updat") || lower.contains("fetch")
                || Self.isMeterLine(line) {
                return AgentUpdateSnapshot(detail: "Downloading \(rounded)%", fraction: fraction)
            }
            return nil
        }

        // 3. Stage keywords (agy 7 stages + claude/codex/grok/pi/opencode).
        if lower.contains("already up to date") || lower.contains("already up-to-date")
            || lower.contains("up to date") || lower.contains("up-to-date") {
            return AgentUpdateSnapshot(detail: "Up to Date", fraction: nil)
        }
        if lower.contains("checking for update") || lower.hasPrefix("checking") {
            return AgentUpdateSnapshot(detail: "Checking for updates…", fraction: nil)
        }
        if lower.contains("downloading") || lower.contains("fetching") {
            let label = targetVersion.map { "Downloading \($0)…" } ?? "Downloading…"
            return AgentUpdateSnapshot(detail: label, fraction: nil)
        }
        if lower.contains("extracting") || lower.contains("unpacking") {
            return AgentUpdateSnapshot(detail: "Extracting…", fraction: 0.85)
        }
        if lower.contains("verification successful") || lower.contains("verifying") || lower.contains("verified") {
            return AgentUpdateSnapshot(detail: "Verifying…", fraction: 0.92)
        }
        if lower.contains("installing") {
            return AgentUpdateSnapshot(detail: "Installing…", fraction: 0.96)
        }
        if lower.contains("updating") || lower.contains("upgrading") {
            let label = targetVersion.map { "Updating to \($0)…" } ?? "Updating…"
            return AgentUpdateSnapshot(detail: label, fraction: nil)
        }
        return nil
    }

    private static func cleanLine(_ raw: String) -> String {
        let leadingNoise = CharacterSet.whitespaces.union(.symbols)
        let trimmed = String(String.UnicodeScalarView(raw.unicodeScalars.drop(while: leadingNoise.contains)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed
    }

    private static func isMeterLine(_ line: String) -> Bool {
        let withoutUnits = line
            .replacingOccurrences(of: #"(?i)\b(?:eta|kib|mib|gib|tib|kb|mb|gb|tb|bytes?|sec|ms)\b"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)/s\b"#, with: "", options: .regularExpression)
        let stripped = withoutUnits.replacingOccurrences(of: #"[#=\->\[\]\(\)\|\s0-9\.%/:~,_•·─━╸╺█▉▊▋▌▍▎▏░▒▓]+"#, with: "", options: .regularExpression)
        return stripped.isEmpty
    }

    private static func captureVersion(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let candidate = String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return AgentVersion.isWellFormed(candidate) ? candidate : nil
    }

    private static func capturePercent(in text: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![0-9.])(100(?:\.0+)?|[0-9]{1,2}(?:\.[0-9]+)?)\s*%"#),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text),
              let value = Double(text[range]),
              value >= 0, value <= 100 else { return nil }
        return value
    }
}

/// Throttles high-frequency determinate percentage updates (~0.15s) while immediately passing every stage label change
/// and completion (`100%`) so the UI feels instant without choking on curl progress spam (`#5816`).
public final class AgentUpdateGate: @unchecked Sendable {
    private let lock = NSLock()
    private let interval: TimeInterval
    private var lastStageKey: String?
    private var lastSnapshot: AgentUpdateSnapshot?
    private var lastAt: Date?

    public init(interval: TimeInterval = 0.15) {
        self.interval = interval
    }

    public func pass(_ snapshot: AgentUpdateSnapshot, now: Date = Date()) -> Bool {
        let stageKey = Self.stageKey(for: snapshot)
        let isComplete = (snapshot.fraction ?? -1) >= 1.0
        lock.lock()
        defer { lock.unlock() }
        if snapshot == lastSnapshot { return false }
        if let lastStageKey, lastStageKey == stageKey, !isComplete,
           let lastAt, now.timeIntervalSince(lastAt) < interval {
            return false
        }
        self.lastStageKey = stageKey
        self.lastSnapshot = snapshot
        self.lastAt = now
        return true
    }

    private static func stageKey(for snapshot: AgentUpdateSnapshot) -> String {
        guard let detail = snapshot.detail else { return snapshot.fraction == nil ? "indeterminate" : "pct" }
        // Group consecutive percentage updates of the same stage (e.g. "Downloading 45%" -> "Downloading 46%").
        if snapshot.fraction != nil, detail.hasSuffix("%"), let space = detail.lastIndex(of: " ") {
            return String(detail[..<space]) + " %"
        }
        return detail
    }
}

/// Thread-safe bridge connecting concurrent stdout/stderr `ProcessRunner` chunk callbacks to `AgentUpdateProgress` +
/// `AgentUpdateGate`.
final class AgentUpdateStream: @unchecked Sendable {
    private let lock = NSLock()
    private var parser = AgentUpdateProgress()
    private let gate: AgentUpdateGate
    private let emit: @Sendable (AgentUpdateSnapshot) -> Void

    init(interval: TimeInterval = 0.15, emit: @escaping @Sendable (AgentUpdateSnapshot) -> Void) {
        self.gate = AgentUpdateGate(interval: interval)
        self.emit = emit
    }

    func feed(_ data: Data) {
        lock.lock()
        let updates = parser.feed(data)
        lock.unlock()
        for update in updates where gate.pass(update) {
            emit(update)
        }
    }

    func finish() {
        lock.lock()
        let updates = parser.finish()
        lock.unlock()
        for update in updates where gate.pass(update) {
            emit(update)
        }
    }
}
