import Foundation

/// What is stopped after a new copy did not start (AppModel.stopCopy): every process whose program is in the bundle's
/// `Contents/` — its service, the gate, their helpers — by the program's own path, not by anything its arguments
/// name (review #4092: a shell given a file in the bundle is not the bundle's), except the terminals held for the next service
/// (docs/terminal-v0.md §10): a pty-hold and every process under it (the agent, its hooks, a companion's server) carry
/// the same path in their command lines, and the copy put back takes them up again (review #4069).
public enum UpdateCleanup {
    public struct Process: Sendable, Equatable {
        public let pid: Int32
        public let ppid: Int32
        public let command: String
        /// The program's own file (`proc_pidpath`), resolved; nil when it could not be read: then never stopped.
        public let executable: String?

        public init(pid: Int32, ppid: Int32, command: String, executable: String? = nil) {
            self.pid = pid
            self.ppid = ppid
            self.command = command
            self.executable = executable
        }
    }

    /// A holder's command line: `<runtime>/daemon/native/build/pty-hold <socket>`,
    /// `<home>/bin/AgentSwitch Keeper.app/Contents/MacOS/pty-hold ...`, or `<home>/bin/pty-hold <socket>`.
    static let holders = [
        "/native/build/pty-hold",
        "/AgentSwitch Keeper.app/Contents/MacOS/pty-hold",
        "/bin/pty-hold",
    ]

    public static func isHolder(_ command: String) -> Bool {
        for marker in holders {
            let range: Range<String.Index>?
            if let found = command.range(of: marker + " ") {
                range = found
            } else if command.hasSuffix(marker) {
                range = command.index(command.endIndex, offsetBy: -marker.count)..<command.endIndex
            } else {
                range = nil
            }
            guard let range else { continue }
            var prefix = command[..<range.lowerBound]
            if prefix.hasPrefix("/bin/sh /") {
                prefix = prefix.dropFirst("/bin/sh ".count)
            }
            if !prefix.hasSuffix(" ") && !prefix.contains(" /") {
                return true
            }
        }
        return false
    }

    private static func isHolder(_ process: Process) -> Bool {
        if let exe = process.executable, holders.contains(where: { exe.hasSuffix($0) }) {
            return true
        }
        return isHolder(process.command)
    }

    /// The pids to stop: their program in `bundle`'s Contents, not `own`, not a holder nor under one.
    public static func victims(_ table: [Process], bundle: String, own: Int32) -> [Int32] {
        let marker = (Leftovers.realPath(bundle) ?? bundle) + "/Contents/"
        let parent = Dictionary(table.map { ($0.pid, $0.ppid) }, uniquingKeysWith: { first, _ in first })
        let holders = Set(table.filter { isHolder($0) }.map(\.pid))
        func held(_ pid: Int32) -> Bool {
            var at = pid, steps = 0
            while at > 1, steps < 64 {
                if holders.contains(at) { return true }
                guard let up = parent[at] else { return false }
                at = up
                steps += 1
            }
            return false
        }
        return table.filter { ($0.executable?.hasPrefix(marker) ?? false) && $0.pid != own && !held($0.pid) }.map(\.pid)
    }

    /// `ps -axwwo pid=,ppid=,command=`, read; the programs' paths are not in it (`table` adds them).
    public static func parse(_ ps: String) -> [Process] {
        ps.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, let pid = Int32(fields[0]), let ppid = Int32(fields[1]) else { return nil }
            return Process(pid: pid, ppid: ppid, command: String(fields[2]))
        }
    }

    /// This Mac's processes now; empty when `ps` cannot be run.
    public static func table() -> [Process] {
        let ps = Foundation.Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        // -ww: whole command lines, a holder's socket path among them.
        ps.arguments = ["-axwwo", "pid=,ppid=,command="]
        let out = Pipe()
        ps.standardOutput = out
        ps.standardError = FileHandle.nullDevice
        do { try ps.run() } catch { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        return parse(String(decoding: data, as: UTF8.self)).map { p in
            Process(pid: p.pid, ppid: p.ppid, command: p.command,
                    executable: Leftovers.executablePath(of: p.pid).map { Leftovers.realPath($0) ?? $0 })
        }
    }
}
