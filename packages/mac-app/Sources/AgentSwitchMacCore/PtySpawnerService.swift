import CoreServices
import CryptoKit
import Darwin
import Foundation
import Security

/// Connection details for the `launchd`-managed `pty-hold --spawner` background service (#5471).
public struct PtySpawnerEndpoint: Sendable, Equatable {
    public let socket: String
    public let tokenFile: String

    public init(socket: String, tokenFile: String) {
        self.socket = socket
        self.tokenFile = tokenFile
    }
}

/// Manages the macOS `launchd` user LaunchAgent (`pty-spawner`) that spawns `pty-hold` session holders outside
/// `AgentSwitch.app`'s Mach coalition so updates and quits do not leave a duplicate Dock icon (#5471),
/// wrapping `pty-hold` inside the signed background bundle `AgentSwitch Keeper.app` (#5496).
public enum PtySpawnerService {
    public static let defaultLabel = "com.agentswitch.pty-spawner"
    public static let socketEnvironmentKey = "AGENTSWITCH_PTY_SPAWNER"
    public static let tokenFileEnvironmentKey = "AGENTSWITCH_PTY_SPAWNER_TOKEN_FILE"
    public static let maxSocketPathBytes = 100
    public static let filesAndFoldersURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!

    public enum ProtectedFolder: String, CaseIterable, Sendable, Equatable, Hashable {
        case desktop
        case documents
        case downloads

        public var label: String {
            switch self {
            case .desktop: return "Desktop"
            case .documents: return "Documents"
            case .downloads: return "Downloads"
            }
        }
    }

    public enum FolderAccessStatus: Sendable, Equatable {
        case granted
        case denied
        case unavailable
    }

    public typealias CommandExecutor = @Sendable (_ executable: URL, _ arguments: [String], _ timeout: TimeInterval) throws -> CommandResult
    public typealias BundleRegistrar = @Sendable (URL) -> Void

    private static let launchctlURL = URL(fileURLWithPath: "/bin/launchctl")
    private static let dittoURL = URL(fileURLWithPath: "/usr/bin/ditto")
    private static let queue = DispatchQueue(label: "com.agentswitch.pty-spawner")

    private static let defaultExecutor: CommandExecutor = { executable, arguments, timeout in
        try ProcessRunner.runBlocking(executable, arguments, timeout: timeout)
    }

    private static let defaultRegistrar: BundleRegistrar = { url in
        _ = LSRegisterURL(url as CFURL, true)
    }

    public enum SyncError: LocalizedError, Sendable, Equatable {
        case sourceMissing(String)
        case invalidDirectory(String)
        case copyFailed(String)
        case renameFailed(Int32)
        case randomFailed(OSStatus)
        case tokenWriteFailed(String)

        public var errorDescription: String? {
            switch self {
            case .sourceMissing(let path): return "bundled pty-hold not found at \(path)"
            case .invalidDirectory(let path): return "refusing insecure directory at \(path)"
            case .copyFailed(let detail): return "ditto failed: \(detail)"
            case .renameFailed(let code): return "atomic rename failed (errno \(code))"
            case .randomFailed(let status): return "SecRandomCopyBytes failed (\(status))"
            case .tokenWriteFailed(let detail): return "token file write failed: \(detail)"
            }
        }
    }

    // MARK: - Pure planning & Keeper bundle detection

    /// True iff `paths.runtime.keeperApp` exists as a real directory (not symlink) containing a regular executable
    /// `Contents/MacOS/pty-hold` and regular `Contents/Info.plist`.
    public static func hasBundledKeeper(paths: AppPaths, fileManager: FileManager = .default) -> Bool {
        _ = fileManager
        guard let keeper = paths.runtime.keeperApp else { return false }
        return isValidKeeperBundle(at: keeper)
    }

    /// Executable path invoked by the `launchd` LaunchAgent (`AgentSwitch Keeper.app/Contents/MacOS/pty-hold` when
    /// bundled Keeper is available, otherwise bare `<home>/bin/pty-hold` for dev/non-bundled runtimes).
    public static func spawnerExecutableURL(paths: AppPaths, fileManager: FileManager = .default) -> URL {
        hasBundledKeeper(paths: paths, fileManager: fileManager) ? paths.stableKeeperExecutable : paths.stablePtyHold
    }

    /// Target revealed in Finder by `Reveal Keeper`: `<home>/bin/AgentSwitch Keeper.app` when bundled or present on disk,
    /// falling back to `<home>/bin/pty-hold`.
    public static func revealTargetURL(paths: AppPaths, fileManager: FileManager = .default) -> URL {
        if hasBundledKeeper(paths: paths, fileManager: fileManager) {
            return paths.stableKeeperApp
        }
        var st = stat()
        if lstat(paths.stableKeeperApp.standardizedFileURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
            return paths.stableKeeperApp
        }
        return paths.stablePtyHold
    }

    static func isValidKeeperBundle(at bundle: URL) -> Bool {
        let base = bundle.standardizedFileURL
        var st = stat()
        guard lstat(base.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        let contents = base.appendingPathComponent("Contents")
        guard lstat(contents.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        let macos = contents.appendingPathComponent("MacOS")
        guard lstat(macos.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        let exe = macos.appendingPathComponent("pty-hold")
        guard lstat(exe.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, (st.st_mode & 0o111) != 0 else { return false }
        let plist = contents.appendingPathComponent("Info.plist")
        guard lstat(plist.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        return true
    }

    /// LaunchAgent label: `com.agentswitch.pty-spawner` for the default home, or a per-home suffixed label for custom `AGENTSWITCH_HOME`.
    public static func label(paths: AppPaths) -> String {
        let defaultHome = paths.userHome.appendingPathComponent("Library/Application Support/AgentSwitch").standardizedFileURL.path
        if paths.agentswitchHome.standardizedFileURL.path == defaultHome {
            return defaultLabel
        }
        let hash = sha256Hex(Data(canonicalHome(paths).utf8)).prefix(12)
        return "\(defaultLabel).\(hash)"
    }

    /// LaunchAgent plist location (`~/Library/LaunchAgents/<label>.plist`).
    public static func plistURL(paths: AppPaths) -> URL {
        paths.userHome
            .appendingPathComponent("Library/LaunchAgents")
            .appendingPathComponent("\(label(paths: paths)).plist")
    }

    /// Whether the LaunchAgent plist currently exists on disk.
    public static func plistExists(paths: AppPaths, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: plistURL(paths: paths).path)
    }

    /// Unix socket path for `pty-spawner`, keeping within macOS's 100-byte `sun_path` budget.
    public static func socketPath(paths: AppPaths, uid: uid_t = geteuid()) -> String {
        let preferred = paths.runDir.appendingPathComponent("pty-spawner.sock").standardizedFileURL.path
        if preferred.utf8.count <= maxSocketPathBytes {
            return preferred
        }
        let hash = sha256Hex(Data(canonicalHome(paths).utf8)).prefix(8)
        return "/tmp/as-spawner-\(uid)-\(hash)/s.sock"
    }

    /// LaunchAgent plist dictionary. Intentionally omits `AssociatedBundleIdentifiers` so macOS 27 does not link
    /// `pty-spawner` back to `AgentSwitch.app`'s Dock "Running in Background" tracking.
    public static func plistDictionary(paths: AppPaths, uid: uid_t = geteuid()) -> [String: Any] {
        let lbl = label(paths: paths)
        let sock = socketPath(paths: paths, uid: uid)
        return [
            "Label": lbl,
            "ProgramArguments": [spawnerExecutableURL(paths: paths).path, "--spawner", sock, paths.ptySpawnerTokenFile.path],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ProcessType": "Interactive",
            "AbandonProcessGroup": true,
            "StandardErrorPath": paths.ptySpawnerLog.path,
        ]
    }

    /// XML plist payload for `~/Library/LaunchAgents/<label>.plist`.
    public static func plistData(paths: AppPaths, uid: uid_t = geteuid()) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: plistDictionary(paths: paths, uid: uid), format: .xml, options: 0)
    }

    static func canonicalHome(_ paths: AppPaths) -> String {
        Leftovers.realPath(paths.agentswitchHome.path) ?? paths.agentswitchHome.standardizedFileURL.path
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(file url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Deterministic SHA-256 fingerprint over all regular files in a bundle (sorted relative paths + file SHA-256s),
    /// rejecting symlinks when `rejectSymlinks` is true.
    static func bundleFingerprint(at bundle: URL, rejectSymlinks: Bool = true) throws -> String {
        var entries: [(String, String)] = []
        try collectBundleEntries(dir: bundle.standardizedFileURL, relative: "", entries: &entries, rejectSymlinks: rejectSymlinks)
        entries.sort { $0.0 < $1.0 }
        var hasher = SHA256()
        for (rel, digest) in entries {
            hasher.update(data: Data(rel.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: Data(digest.utf8))
            hasher.update(data: Data([0x0A]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func collectBundleEntries(dir: URL, relative: String, entries: inout [(String, String)], rejectSymlinks: Bool) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        for name in names {
            let child = dir.appendingPathComponent(name)
            let rel = relative.isEmpty ? name : "\(relative)/\(name)"
            var st = stat()
            guard lstat(child.path, &st) == 0 else { throw SyncError.invalidDirectory(child.path) }
            switch st.st_mode & S_IFMT {
            case S_IFLNK:
                if rejectSymlinks { throw SyncError.invalidDirectory(child.path) }
            case S_IFDIR:
                try collectBundleEntries(dir: child, relative: rel, entries: &entries, rejectSymlinks: rejectSymlinks)
            case S_IFREG:
                entries.append((rel, try sha256Hex(file: child)))
            default:
                throw SyncError.invalidDirectory(child.path)
            }
        }
    }

    // MARK: - Secure filesystem helpers

    /// Creates `dir` (mode `0700`) and verifies via `O_NOFOLLOW` + `fstat` that it is a real directory owned by `uid`,
    /// rejecting symlinks or directories owned by another user.
    public static func ensureSecureDirectory(at dir: URL, uid: uid_t = geteuid()) throws {
        let path = dir.standardizedFileURL.path
        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == uid else {
                throw SyncError.invalidDirectory(path)
            }
        } else {
            let parent = dir.standardizedFileURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: parent.path) {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            if Darwin.mkdir(path, 0o700) != 0 && errno != EEXIST {
                throw SyncError.invalidDirectory(path)
            }
        }
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw SyncError.invalidDirectory(path) }
        defer { Darwin.close(fd) }
        var fst = stat()
        guard fstat(fd, &fst) == 0, (fst.st_mode & S_IFMT) == S_IFDIR, fst.st_uid == uid else {
            throw SyncError.invalidDirectory(path)
        }
        if (fst.st_mode & 0o777) != 0o700 {
            _ = Darwin.fchmod(fd, 0o700)
        }
    }

    /// Ensures the 32-byte (64 lowercase hex char) spawner token file exists with mode `0600`.
    /// Never writes the token into env, argv, or the LaunchAgent plist.
    @discardableResult
    public static func ensureTokenFile(at url: URL, uid: uid_t = geteuid()) throws -> Bool {
        let parent = url.standardizedFileURL.deletingLastPathComponent()
        try ensureSecureDirectory(at: parent, uid: uid)

        let path = url.standardizedFileURL.path
        var st = stat()
        if lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == uid {
            let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
            if fd >= 0 {
                defer { Darwin.close(fd) }
                var fst = stat()
                if fstat(fd, &fst) == 0, (fst.st_mode & S_IFMT) == S_IFREG, fst.st_uid == uid, fst.st_size == 64 {
                    var buf = [UInt8](repeating: 0, count: 64)
                    let n = Darwin.read(fd, &buf, 64)
                    if n == 64 && isValidTokenBytes(buf) {
                        if (fst.st_mode & 0o777) != 0o600 {
                            _ = Darwin.fchmod(fd, 0o600)
                        }
                        return false
                    }
                }
            }
        }

        var raw = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, raw.count, &raw)
        guard status == errSecSuccess else { throw SyncError.randomFailed(status) }
        let hex = Data(raw.map { String(format: "%02x", $0) }.joined().utf8)

        let tmp = parent.appendingPathComponent("pty-spawner.token.tmp.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString.prefix(8))")
        let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw SyncError.tokenWriteFailed("open failed (errno \(errno))") }
        var closed = false
        defer {
            if !closed { Darwin.close(fd) }
            try? FileManager.default.removeItem(at: tmp)
        }
        _ = Darwin.fchmod(fd, 0o600)
        try hex.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < hex.count {
                let n = Darwin.write(fd, base.advanced(by: written), hex.count - written)
                if n <= 0 { throw SyncError.tokenWriteFailed("write failed (errno \(errno))") }
                written += n
            }
        }
        Darwin.close(fd)
        closed = true
        guard Darwin.rename(tmp.path, path) == 0 else { throw SyncError.renameFailed(errno) }
        return true
    }

    private static func readTokenBytes(at url: URL, uid: uid_t) -> [UInt8]? {
        let fd = Darwin.open(url.standardizedFileURL.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == uid, st.st_size == 64 else { return nil }
        var buf = [UInt8](repeating: 0, count: 64)
        var got = 0
        while got < 64 {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!.advanced(by: got), 64 - got)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            got += n
        }
        return isValidTokenBytes(buf) ? buf : nil
    }

    private static func isValidTokenBytes(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 64 else { return false }
        return bytes.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
        }
    }

    /// Atomically syncs `AgentSwitch Keeper.app` to `<home>/bin/AgentSwitch Keeper.app` via `/usr/bin/ditto` and
    /// `renamex_np(..., RENAME_SWAP)` (so there is zero gap where the bundle is missing), registers it with
    /// LaunchServices, and removes any legacy bare `<home>/bin/pty-hold` regular file (#5496).
    /// Returns `true` if the destination was created or updated, `false` if already identical.
    @discardableResult
    public static func syncKeeperApp(from source: URL, to destination: URL, uid: uid_t = geteuid(),
                                     executor: CommandExecutor? = nil,
                                     register: BundleRegistrar? = nil) throws -> Bool {
        let srcURL = source.standardizedFileURL
        guard isValidKeeperBundle(at: srcURL) else {
            throw SyncError.sourceMissing(srcURL.path)
        }
        let dstURL = destination.standardizedFileURL
        let binDir = dstURL.deletingLastPathComponent()
        try ensureSecureDirectory(at: binDir, uid: uid)

        let srcFingerprint = try bundleFingerprint(at: srcURL, rejectSymlinks: true)
        var dstStat = stat()
        let dstExists = lstat(dstURL.path, &dstStat) == 0
        if dstExists {
            guard (dstStat.st_mode & S_IFMT) == S_IFDIR, dstStat.st_uid == uid else {
                throw SyncError.invalidDirectory(dstURL.path)
            }
            if isValidKeeperBundle(at: dstURL),
               (try? bundleFingerprint(at: dstURL, rejectSymlinks: true)) == srcFingerprint {
                return false
            }
        }

        let temp = binDir.appendingPathComponent("AgentSwitch Keeper.app.tmp.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: temp) }
        let run = executor ?? defaultExecutor
        let result = try run(dittoURL, [srcURL.path, temp.path], 15)
        guard result.ok else {
            let detail = result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SyncError.copyFailed(detail.isEmpty ? "exit \(result.status)" : detail)
        }

        var checkStat = stat()
        if lstat(dstURL.path, &checkStat) != 0 {
            guard Darwin.rename(temp.path, dstURL.path) == 0 else {
                throw SyncError.renameFailed(errno)
            }
        } else if (checkStat.st_mode & S_IFMT) == S_IFDIR, checkStat.st_uid == uid {
            if Darwin.renamex_np(temp.path, dstURL.path, UInt32(RENAME_SWAP)) != 0 {
                let err = errno
                if err == ENOTSUP || err == EXDEV {
                    _ = try FileManager.default.replaceItemAt(dstURL, withItemAt: temp)
                } else {
                    throw SyncError.renameFailed(err)
                }
            }
            // Old bundle now resides at `temp`; `defer` removes it.
        } else {
            throw SyncError.invalidDirectory(dstURL.path)
        }

        (register ?? defaultRegistrar)(dstURL)

        let legacy = binDir.appendingPathComponent("pty-hold")
        var legacyStat = stat()
        if lstat(legacy.path, &legacyStat) == 0, (legacyStat.st_mode & S_IFMT) == S_IFREG {
            try? FileManager.default.removeItem(at: legacy)
        }
        return true
    }

    /// Copies the bundled `pty-hold` to `<home>/bin/pty-hold` using `/usr/bin/ditto` (preserving Developer ID
    /// signature and TeamID) via a temp sibling and atomic `rename`, skipping when SHA-256 already matches.
    /// Kept as dev / non-bundled fallback when `hasBundledKeeper` is false.
    @discardableResult
    public static func syncBinary(from source: URL, to destination: URL, uid: uid_t = geteuid(),
                                  executor: CommandExecutor? = nil) throws -> Bool {
        let srcPath = source.standardizedFileURL.path
        var srcStat = stat()
        guard lstat(srcPath, &srcStat) == 0, (srcStat.st_mode & S_IFMT) == S_IFREG else {
            throw SyncError.sourceMissing(srcPath)
        }
        let binDir = destination.standardizedFileURL.deletingLastPathComponent()
        try ensureSecureDirectory(at: binDir, uid: uid)

        let srcHash = try sha256Hex(file: source)
        let dstPath = destination.standardizedFileURL.path
        var dstStat = stat()
        if lstat(dstPath, &dstStat) == 0,
           (dstStat.st_mode & S_IFMT) == S_IFREG,
           dstStat.st_uid == uid,
           (dstStat.st_mode & 0o111) != 0,
           (try? sha256Hex(file: destination)) == srcHash {
            return false
        }

        let temp = binDir.appendingPathComponent("pty-hold.tmp.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: temp) }
        let run = executor ?? defaultExecutor
        let result = try run(dittoURL, [srcPath, temp.path], 10)
        guard result.ok else {
            let detail = result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SyncError.copyFailed(detail.isEmpty ? "exit \(result.status)" : detail)
        }
        guard Darwin.rename(temp.path, dstPath) == 0 else {
            throw SyncError.renameFailed(errno)
        }
        return true
    }

    // MARK: - Spawner socket probes

    /// Probes whether the spawner Unix domain socket is alive and accepting connections.
    public static func canConnect(socketPath: String) -> Bool {
        var st = stat()
        guard lstat(socketPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else { return false }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var nosig: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < maxLen else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, len) == 0
            }
        }
    }

    /// Sends an authenticated `probe-folder:<name>` frame (`u32be + <token>\0probe-folder:<name>\0`) to the
    /// running spawner so macOS presents the least-privilege Files & Folders consent dialog for `AgentSwitch Keeper`
    /// (or returns the recorded decision immediately) (#5546).
    public static func probeSocketFolder(_ folder: ProtectedFolder, socketPath: String, tokenFile: URL,
                                         uid: uid_t = geteuid(), timeout: TimeInterval = 60.0) -> FolderAccessStatus {
        guard let token = readTokenBytes(at: tokenFile, uid: uid) else { return .unavailable }
        var st = stat()
        guard lstat(socketPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else { return .unavailable }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unavailable }
        defer { Darwin.close(fd) }

        var nosig: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sockBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard sockBytes.count < maxLen else { return .unavailable }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in sockBytes.enumerated() { raw[i] = b }
            raw[sockBytes.count] = 0
        }

        let deadline = Date().addingTimeInterval(max(0.1, timeout))
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, addrLen)
            }
        }
        if connected != 0 {
            guard errno == EINPROGRESS || errno == EAGAIN else { return .unavailable }
            guard waitPoll(fd: fd, events: Int16(POLLOUT), deadline: deadline) else { return .unavailable }
            var soErr: Int32 = 0
            var errLen = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &errLen) == 0, soErr == 0 else { return .unavailable }
        }

        // Wire frame: 4-byte big-endian payload length + `<token>\0probe-folder:<name>\0`.
        let command = "probe-folder:\(folder.rawValue)"
        var payload = [UInt8]()
        payload.reserveCapacity(token.count + command.utf8.count + 2)
        payload.append(contentsOf: token)
        payload.append(0)
        payload.append(contentsOf: command.utf8)
        payload.append(0)
        var lengthBE = UInt32(payload.count).bigEndian
        var frame = withUnsafeBytes(of: &lengthBE) { Array($0) }
        frame.append(contentsOf: payload)

        var sent = 0
        while sent < frame.count {
            guard waitPoll(fd: fd, events: Int16(POLLOUT), deadline: deadline) else { return .unavailable }
            let n = frame.withUnsafeBytes { raw in
                Darwin.write(fd, raw.baseAddress!.advanced(by: sent), frame.count - sent)
            }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return .unavailable
            }
            if n == 0 { return .unavailable }
            sent += n
        }

        var reply = [UInt8]()
        reply.reserveCapacity(64)
        var chunk = [UInt8](repeating: 0, count: 128)
        while reply.count < 512 {
            guard waitPoll(fd: fd, events: Int16(POLLIN), deadline: deadline) else { break }
            let remaining = min(chunk.count, 512 - reply.count)
            let n = chunk.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!, remaining)
            }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return .unavailable
            }
            if n == 0 { break }
            reply.append(contentsOf: chunk[0..<n])
            if reply.contains(0x0A) { break }
        }

        let lineBytes: ArraySlice<UInt8> = if let nl = reply.firstIndex(of: 0x0A) {
            reply[..<nl]
        } else {
            reply[...]
        }
        let line = String(decoding: lineBytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        switch line {
        case "folder granted": return .granted
        case "folder denied": return .denied
        default: return .unavailable
        }
    }

    private static func waitPoll(fd: Int32, events: Int16, deadline: Date) -> Bool {
        while true {
            let remMs = Int32(ceil(deadline.timeIntervalSinceNow * 1000))
            if remMs <= 0 { return false }
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let pr = Darwin.poll(&pfd, 1, min(remMs, 500))
            if pr > 0 { return true }
            if pr < 0 && errno == EINTR { continue }
            if pr < 0 { return false }
        }
    }

    // MARK: - Effectful lifecycle

    /// Syncs `AgentSwitch Keeper.app` (and registers it with LaunchServices) or falls back to bare `pty-hold`,
    /// without registering the LaunchAgent (for `Reveal Keeper` / toggle-on prep).
    @discardableResult
    public static func prepareRevealTarget(paths: AppPaths, uid: uid_t = geteuid(),
                                           executor: CommandExecutor? = nil,
                                           register: BundleRegistrar? = nil) async -> URL? {
        await runSerialized {
            prepareRevealTargetSync(paths: paths, uid: uid, executor: executor, register: register)
        }
    }

    public static func prepareRevealTargetSync(paths: AppPaths, uid: uid_t = geteuid(),
                                               executor: CommandExecutor? = nil,
                                               register: BundleRegistrar? = nil) -> URL? {
        if hasBundledKeeper(paths: paths), let bundledKeeper = paths.runtime.keeperApp {
            do {
                let changed = try syncKeeperApp(from: bundledKeeper, to: paths.stableKeeperApp, uid: uid, executor: executor, register: register)
                if !changed { (register ?? defaultRegistrar)(paths.stableKeeperApp) }
                return paths.stableKeeperApp
            } catch {
                LogFiles.appendLine(paths.daemonLog, "app: keeper bundle sync skipped: \(error.localizedDescription)")
                return isValidKeeperBundle(at: paths.stableKeeperApp) ? paths.stableKeeperApp : nil
            }
        }
        return prepareBinaryOnlySync(paths: paths, uid: uid, executor: executor)
    }

    /// Copies bundled `pty-hold` to `<home>/bin/pty-hold` without registering the LaunchAgent (fallback when no Keeper bundle).
    @discardableResult
    public static func prepareBinaryOnly(paths: AppPaths, uid: uid_t = geteuid(),
                                         executor: CommandExecutor? = nil) async -> URL? {
        await prepareRevealTarget(paths: paths, uid: uid, executor: executor)
    }

    public static func prepareBinaryOnlySync(paths: AppPaths, uid: uid_t = geteuid(),
                                             executor: CommandExecutor? = nil) -> URL? {
        do {
            _ = try syncBinary(from: paths.runtime.ptyHold, to: paths.stablePtyHold, uid: uid, executor: executor)
            return paths.stablePtyHold
        } catch {
            LogFiles.appendLine(paths.daemonLog, "app: pty-spawner binary sync skipped: \(error.localizedDescription)")
            return FileManager.default.isExecutableFile(atPath: paths.stablePtyHold.path) ? paths.stablePtyHold : nil
        }
    }

    /// Passively re-checks access for a folder the user ALREADY probed in this session (never starts `launchd`
    /// and never called for untouched folders, so no unsolicited permission dialogs appear) (#5546).
    public static func recheckKnownFolderAccess(_ folder: ProtectedFolder, paths: AppPaths, uid: uid_t = geteuid()) async -> FolderAccessStatus {
        await Task.detached(priority: .utility) {
            let sock = socketPath(paths: paths, uid: uid)
            guard canConnect(socketPath: sock) else { return .unavailable }
            return probeSocketFolder(folder, socketPath: sock, tokenFile: paths.ptySpawnerTokenFile, uid: uid, timeout: 3.0)
        }.value
    }

    /// Ensures `AgentSwitch Keeper.app` is synced, registered, and running under `launchd` on the serialized queue,
    /// then probes the requested protected folder **off the serialized queue** with a 60s timeout so other spawner
    /// lifecycle operations or folder requests are never blocked while the user responds to macOS's consent dialog (#5546).
    public static func requestFolderAccess(_ folder: ProtectedFolder, paths: AppPaths, uid: uid_t = geteuid()) async -> FolderAccessStatus {
        guard let endpoint = await runSerialized({
            ensureRunningSync(paths: paths, uid: uid, forceRegister: true)
        }) else {
            return .unavailable
        }
        return await Task.detached(priority: .userInitiated) {
            probeSocketFolder(folder, socketPath: endpoint.socket, tokenFile: URL(fileURLWithPath: endpoint.tokenFile), uid: uid, timeout: 60.0)
        }.value
    }

    public static func requestFolderAccessSync(_ folder: ProtectedFolder, paths: AppPaths, uid: uid_t = geteuid(),
                                               executor: CommandExecutor? = nil,
                                               register: BundleRegistrar? = nil,
                                               probeSocket: ((String) -> Bool)? = nil,
                                               probeFolder: ((ProtectedFolder, String, URL) -> FolderAccessStatus)? = nil,
                                               pollInterval: TimeInterval = 0.05,
                                               waitAttempts: Int = 30) -> FolderAccessStatus {
        guard let endpoint = ensureRunningSync(paths: paths, uid: uid, executor: executor, register: register,
                                               forceRegister: true, probeSocket: probeSocket,
                                               pollInterval: pollInterval, waitAttempts: waitAttempts) else {
            return .unavailable
        }
        let check = probeFolder ?? { f, sock, token in
            probeSocketFolder(f, socketPath: sock, tokenFile: token, uid: uid, timeout: 60.0)
        }
        return check(folder, endpoint.socket, URL(fileURLWithPath: endpoint.tokenFile))
    }

    /// Ensures the `pty-spawner` LaunchAgent is synced, bootstrapped, and listening.
    /// Returns `nil` when bundled `pty-hold` is missing or bootstrap fails (daemon falls back to direct spawn).
    public static func ensureRunning(paths: AppPaths, uid: uid_t = geteuid()) async -> PtySpawnerEndpoint? {
        await runSerialized {
            ensureRunningSync(paths: paths, uid: uid)
        }
    }

    public static func ensureRunningSync(paths: AppPaths, uid: uid_t = geteuid(),
                                         executor: CommandExecutor? = nil,
                                         register: BundleRegistrar? = nil,
                                         forceRegister: Bool = false,
                                         probeSocket: ((String) -> Bool)? = nil,
                                         pollInterval: TimeInterval = 0.05,
                                         waitAttempts: Int = 30) -> PtySpawnerEndpoint? {
        let run = executor ?? defaultExecutor
        let probe = probeSocket ?? canConnect
        let sock = socketPath(paths: paths, uid: uid)
        let lbl = label(paths: paths)
        let plist = plistURL(paths: paths)
        let domain = "gui/\(uid)"
        let service = "\(domain)/\(lbl)"

        do {
            let binaryChanged: Bool
            if hasBundledKeeper(paths: paths), let bundledKeeper = paths.runtime.keeperApp {
                binaryChanged = try syncKeeperApp(from: bundledKeeper, to: paths.stableKeeperApp, uid: uid, executor: run, register: register)
                if forceRegister && !binaryChanged {
                    (register ?? defaultRegistrar)(paths.stableKeeperApp)
                }
            } else {
                binaryChanged = try syncBinary(from: paths.runtime.ptyHold, to: paths.stablePtyHold, uid: uid, executor: run)
            }
            let tokenChanged = try ensureTokenFile(at: paths.ptySpawnerTokenFile, uid: uid)
            try ensureSecureDirectory(at: URL(fileURLWithPath: sock).deletingLastPathComponent(), uid: uid)
            try ensureSecureDirectory(at: paths.logsDir, uid: uid)

            let xml = try plistData(paths: paths, uid: uid)
            var plistStat = stat()
            let isRegularPlist = lstat(plist.path, &plistStat) == 0 && (plistStat.st_mode & S_IFMT) == S_IFREG
            let existing = isRegularPlist ? (try? Data(contentsOf: plist)) : nil
            let plistChanged = existing != xml
            if plistChanged {
                let agentsDir = plist.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
                try xml.write(to: plist, options: .atomic)
            }

            let loaded = (try? run(launchctlURL, ["print", service], 5).ok) ?? false
            let alive = loaded && probe(sock)
            let needsReload = !loaded || binaryChanged || tokenChanged || plistChanged || !alive

            if needsReload {
                if loaded {
                    _ = try? run(launchctlURL, ["bootout", service], 10)
                    for _ in 0..<10 {
                        if !((try? run(launchctlURL, ["print", service], 3).ok) ?? false) { break }
                        if pollInterval > 0 { Thread.sleep(forTimeInterval: pollInterval) }
                    }
                }
                try? FileManager.default.removeItem(atPath: sock)

                var boot = try run(launchctlURL, ["bootstrap", domain, plist.path], 10)
                if !boot.ok {
                    // Retry once after a brief pause in case launchd is still tearing down the prior job,
                    // or kickstart if launchd reports the job already loaded.
                    if pollInterval > 0 { Thread.sleep(forTimeInterval: min(0.15, pollInterval * 3)) }
                    let retry = try run(launchctlURL, ["bootstrap", domain, plist.path], 10)
                    if retry.ok {
                        boot = retry
                    } else if (try? run(launchctlURL, ["print", service], 5).ok) == true {
                        boot = try run(launchctlURL, ["kickstart", "-k", service], 10)
                    } else {
                        boot = retry
                    }
                }
                guard boot.ok else {
                    let detail = boot.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
                    LogFiles.appendLine(paths.daemonLog, "app: pty-spawner bootstrap failed: \(detail.isEmpty ? "exit \(boot.status)" : detail)")
                    return nil
                }

                for _ in 0..<waitAttempts {
                    if probe(sock) { break }
                    if pollInterval > 0 { Thread.sleep(forTimeInterval: pollInterval) }
                }
            }

            return PtySpawnerEndpoint(socket: sock, tokenFile: paths.ptySpawnerTokenFile.path)
        } catch {
            LogFiles.appendLine(paths.daemonLog, "app: pty-spawner setup failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Unloads the LaunchAgent and removes its plist and stale socket, keeping `<home>/bin/AgentSwitch Keeper.app`
    /// (and `<home>/bin/pty-hold` if any) so any granted Full Disk Access remains intact if turned back on later.
    public static func stopAndRemove(paths: AppPaths, uid: uid_t = geteuid()) async {
        await runSerialized {
            stopAndRemoveSync(paths: paths, uid: uid)
        }
    }

    public static func stopAndRemoveSync(paths: AppPaths, uid: uid_t = geteuid(),
                                         executor: CommandExecutor? = nil) {
        let run = executor ?? defaultExecutor
        let plist = plistURL(paths: paths)
        let sock = socketPath(paths: paths, uid: uid)
        let service = "gui/\(uid)/\(label(paths: paths))"
        let hasPlist = FileManager.default.fileExists(atPath: plist.path)
        let loaded = hasPlist ? true : ((try? run(launchctlURL, ["print", service], 5).ok) ?? false)

        if hasPlist || loaded {
            _ = try? run(launchctlURL, ["bootout", service], 10)
        }
        if hasPlist {
            try? FileManager.default.removeItem(at: plist)
        }
        if FileManager.default.fileExists(atPath: sock) {
            try? FileManager.default.removeItem(atPath: sock)
        }
    }

    private static func runSerialized<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work())
            }
        }
    }
}
