import Foundation

/// Identifies macOS app-sandbox, TCC-protected, and ephemeral drag-drop paths that child agent processes
/// (`dispatch` / `claude` / `agy` under `AgentSwitch Keeper.app`) cannot read directly (`EPERM`).
/// Local drag/paste entry points copy files from these roots into AgentSwitch's readable attachment storage while
/// keeping ordinary user folders (`~/Desktop`, `~/Documents`, `~/Downloads`, `~/Projects`, `/tmp`, ...) zero-copy.
public enum AppContainerPath {
    /// Returns `true` when `path` lies inside a protected macOS app-sandbox / TCC / ephemeral drag root
    /// and should be staged into AgentSwitch's readable attachment storage for local agents.
    public static func needsLocalCopy(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        guard !path.isEmpty, path.hasPrefix("/") else { return false }

        let stdPath = canonical(path)
        let resolvedPath = canonical((stdPath as NSString).resolvingSymlinksInPath)

        let stdHome = canonical(home)
        let resolvedHome = canonical((stdHome as NSString).resolvingSymlinksInPath)
        let homes = stdHome == resolvedHome ? [stdHome] : [stdHome, resolvedHome]

        // Check both the lexically standardized path (catches `..` traversal even if non-existent on disk)
        // and the symlink-resolved path (catches symlinks pointing into a protected container).
        let candidates = stdPath == resolvedPath ? [stdPath] : [stdPath, resolvedPath]

        // Exclude AgentSwitch's own readable data directory only when both the lexical path and its
        // symlink-resolved target stay inside it (a symlink into a protected container still needs staging).
        if isAgentSwitchOwnRoot(stdPath, homes: homes) && isAgentSwitchOwnRoot(resolvedPath, homes: homes) {
            return false
        }
        for candidate in candidates {
            if isProtectedLocation(candidate, homes: homes) { return true }
        }
        return false
    }

    private static let agentSwitchRelativeRoot = "Library/Application Support/AgentSwitch"

    private static let protectedHomeRelatives: [String] = [
        "Library/Containers",
        "Library/Group Containers",
        "Library/Application Scripts",
        "Library/Mail",
        "Library/Messages",
        "Library/Calendars",
        "Library/Reminders",
        "Library/Photos",
        "Pictures/Photos Library.photoslibrary",
    ]

    private static let protectedSystemRoots: [String] = [
        "/var/folders",
        "/private/var/folders",
    ]

    private static func isAgentSwitchOwnRoot(_ candidate: String, homes: [String]) -> Bool {
        for base in homes {
            if isUnder(join(base, agentSwitchRelativeRoot), candidate: candidate) { return true }
        }
        return false
    }

    private static func isProtectedLocation(_ candidate: String, homes: [String]) -> Bool {
        for root in protectedSystemRoots {
            if isUnder(root, candidate: candidate) { return true }
        }
        for base in homes {
            for rel in protectedHomeRelatives {
                if isUnder(join(base, rel), candidate: candidate) { return true }
            }
        }
        return false
    }

    private static func canonical(_ path: String) -> String {
        let p = URL(fileURLWithPath: path).standardizedFileURL.path
        if p.count > 1, p.hasSuffix("/") { return String(p.dropLast()) }
        return p
    }

    private static func join(_ base: String, _ rel: String) -> String {
        base == "/" ? "/" + rel : base + "/" + rel
    }

    private static func isUnder(_ root: String, candidate: String) -> Bool {
        let r = root.lowercased()
        let c = candidate.lowercased()
        return c == r || c.hasPrefix(r + "/")
    }
}
