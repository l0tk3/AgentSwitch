import Foundation

/// Swapping in a new AgentSwitch.app (assistant-v0 §5). A build is staged next to the running bundle
/// (`<dir>/next/AgentSwitch.app`, where `APP_OUT=build/next/AgentSwitch.app scripts/build-app.sh` puts it). The user
/// confirms in the menu, or on the phone (the daemon then leaves `update-request.json` in its home). The running app
/// stops its children, swaps the bundles, starts the new one and waits, hidden, for its daemon to answer `/healthz`;
/// if it does not in time, the old app stops it, keeps it as `failed-AgentSwitch.app` for a look, puts itself back and
/// starts again. Either way it writes `update-result.json` for the daemon to tell the conversation.
public enum AppUpdate {
    public static let stagedDir = "next"
    public static let bundleName = "AgentSwitch.app"
    public static let bundleIdentifier = "com.agentswitch.mac"
    public static let previousName = "prev-AgentSwitch.app"
    public static let failedName = "failed-AgentSwitch.app"
    public static let requestFile = "update-request.json"
    public static let resultFile = "update-result.json"
    /// Seconds the new bundle has to answer: first start of a new runtime, model discovery included.
    public static let healthWait = 150

    /// Parsed metadata from `/usr/bin/codesign -dv --verbose=2` (H-6).
    public struct BundleSignature: Equatable, Sendable {
        public let identifier: String?
        /// Non-nil when signed with a real Apple Developer team certificate (`TeamIdentifier` != `"not set"`).
        public let teamIdentifier: String?
        public let adhoc: Bool

        public init(identifier: String?, teamIdentifier: String?, adhoc: Bool) {
            self.identifier = identifier
            self.teamIdentifier = teamIdentifier
            self.adhoc = adhoc
        }
    }

    public enum SignatureStatus: Equatable, Sendable {
        case unsigned
        case signed(BundleSignature)
        case error(String)
    }

    /// Pluggable code-signature verifier: production runs `/usr/bin/codesign`, tests can simulate TeamID certs.
    public struct CodeSignVerifier: Sendable {
        public var inspect: @Sendable (URL) -> SignatureStatus
        /// Returns `nil` when `codesign --verify --deep --strict` succeeds, or the failure detail otherwise.
        public var verifyDeepStrict: @Sendable (URL) -> String?

        public init(inspect: @escaping @Sendable (URL) -> SignatureStatus,
                    verifyDeepStrict: @escaping @Sendable (URL) -> String?) {
            self.inspect = inspect
            self.verifyDeepStrict = verifyDeepStrict
        }

        public static let system = CodeSignVerifier(
            inspect: { AppUpdate.inspectCodesign($0) },
            verifyDeepStrict: { AppUpdate.verifyCodesign($0) }
        )
    }

    public static func staged(nextTo app: URL) -> URL {
        app.deletingLastPathComponent().appendingPathComponent(stagedDir).appendingPathComponent(bundleName)
    }

    /// `built=` of a bundle's runtime/VERSIONS (an ISO time from build-app.sh), or nil.
    public static func built(_ app: URL) -> String? {
        let versions = app.appendingPathComponent("Contents/Resources/runtime/VERSIONS")
        guard let text = try? String(contentsOf: versions, encoding: .utf8) else { return nil }
        return text.split(separator: "\n").first { $0.hasPrefix("built=") }.map { String($0.dropFirst("built=".count)) }
    }

    /// The build time of a staged bundle built after the running one, or nil when there is none to offer.
    public static func newerStaged(than app: URL) -> String? {
        guard let next = built(staged(nextTo: app)) else { return nil }
        guard let current = built(app) else { return next }
        return next > current ? next : nil
    }

    /// Seconds to wait for the folder check: longer means macOS is showing a permission prompt nobody answered.
    public static let accessWait: TimeInterval = 15

    /// Whether this app may do what the switch does, nil when it may: write in the folder its bundle is in (on the
    /// Desktop, in Documents or Downloads macOS asks first: "Files and Folders"), and move app bundles (macOS asks
    /// first: "App Management"). Until someone answers on the Mac, macOS just holds the file operation: found on
    /// 2026-09-25, when the switch hung in `rm -rf prev-AgentSwitch.app` with the services already stopped. So each
    /// bundle involved is renamed and renamed back here, off the main thread, while everything still runs; a missing
    /// permission leaves the app as it is and says why.
    public static func folderAccessProblem(app: URL, wait: TimeInterval = accessWait) async -> String? {
        let dir = app.deletingLastPathComponent()
        let bundles = [dir.appendingPathComponent(previousName), staged(nextTo: app), app]
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        let answer = await offMain(wait: wait) {
            let probe = dir.appendingPathComponent(".agentswitch-update-probe")
            try Data().write(to: probe)
            try FileManager.default.removeItem(at: probe)
            for bundle in bundles {
                let aside = bundle.deletingLastPathComponent().appendingPathComponent(".probe-" + bundle.lastPathComponent)
                try FileManager.default.moveItem(at: bundle, to: aside)
                try FileManager.default.moveItem(at: aside, to: bundle)
            }
        }
        switch answer {
        case .done: return nil
        case .failed(let error):
            return "AgentSwitch 无法修改 \(dir.path) 中的 App：\(error.localizedDescription)，请在「系统设置 › 隐私与安全性」的「App 管理」和「文件和文件夹」中允许 AgentSwitch"
        case .timedOut:
            return "macOS 正在等待授权，AgentSwitch 暂时无法修改 App，请在 Mac 上允许（「系统设置 › 隐私与安全性 › App 管理」；App 位于桌面、文稿或下载文件夹时，还需允许「文件和文件夹」），然后重新安装"
        }
    }

    public enum Answer: Sendable { case done, failed(Error), timedOut }

    /// `work` on a thread of its own, waited for at most `wait` s. A file operation macOS holds for a permission
    /// cannot be cancelled: past the wait it is left to finish whenever someone answers.
    public static func offMain(wait: TimeInterval, _ work: @escaping @Sendable () throws -> Void) async -> Answer {
        let answer = OnceAnswer()
        return await withCheckedContinuation { continuation in
            answer.set(continuation)
            Thread.detachNewThread {
                do { try work(); answer.resume(.done) } catch { answer.resume(.failed(error)) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + wait) { answer.resume(.timedOut) }
        }
    }

    /// Validates `next/AgentSwitch.app` before swapping it in (H-6): must be a real directory (no symlink) with
    /// `CFBundleIdentifier == com.agentswitch.mac`, and when the current app is signed, the staged bundle must pass
    /// `codesign --verify --deep --strict`, carry the signed identifier `com.agentswitch.mac`, and match the current
    /// app's signing trust (`TeamIdentifier` and non-adhoc status; signed builds reject unsigned/mismatched builds).
    /// Returns `nil` when valid, or a user-facing rejection reason.
    public static func stagedProblem(nextTo app: URL, verifier: CodeSignVerifier = .system) -> String? {
        let fm = FileManager.default
        let staged = staged(nextTo: app)
        let stagedParent = staged.deletingLastPathComponent()
        guard let parentAttrs = try? fm.attributesOfItem(atPath: stagedParent.path) else {
            return "待安装的更新包不存在：\(staged.path)"
        }
        guard (parentAttrs[.type] as? FileAttributeType) == .typeDirectory else {
            return "待安装的更新目录无效（拒绝符号链接或非目录）"
        }
        guard let attrs = try? fm.attributesOfItem(atPath: staged.path) else {
            return "待安装的更新包不存在：\(staged.path)"
        }
        guard (attrs[.type] as? FileAttributeType) == .typeDirectory else {
            return "待安装的更新包不是有效的应用目录（拒绝符号链接或非目录）"
        }
        guard isOurs(staged) else {
            return "待安装的更新包不是 AgentSwitch（Bundle ID 不匹配）"
        }

        let currentStatus = verifier.inspect(app)
        let stagedStatus = verifier.inspect(staged)

        if case .error(let detail) = currentStatus {
            return "无法校验当前应用代码签名：\(detail)"
        }
        if case .error(let detail) = stagedStatus {
            return "无法校验更新包代码签名：\(detail)"
        }

        switch (currentStatus, stagedStatus) {
        case (.signed(let cur), .unsigned):
            _ = cur
            return "当前应用已签名，拒绝安装未签名的更新包"
        case (.signed(let cur), .signed(let next)):
            if let verifyError = verifier.verifyDeepStrict(staged) {
                return "更新包代码签名校验未通过：\(verifyError)"
            }
            guard next.identifier == bundleIdentifier else {
                return "更新包签名标识（\(next.identifier ?? "空")）与 \(bundleIdentifier) 不一致"
            }
            if cur.adhoc {
                guard next.adhoc else {
                    let got = next.teamIdentifier ?? "未设置"
                    return "更新包签名团队（\(got)）与当前应用（ad-hoc）不一致"
                }
            } else {
                guard let expectedTeam = cur.teamIdentifier, !expectedTeam.isEmpty else {
                    return "无法校验当前应用签名团队（TeamIdentifier 缺失）"
                }
                guard !next.adhoc, next.teamIdentifier == expectedTeam else {
                    let got = next.teamIdentifier ?? (next.adhoc ? "ad-hoc" : "未设置")
                    return "更新包签名团队（\(got)）与当前应用（\(expectedTeam)）不一致"
                }
            }
            return nil
        case (.unsigned, .signed(let next)):
            if let verifyError = verifier.verifyDeepStrict(staged) {
                return "更新包代码签名校验未通过：\(verifyError)"
            }
            guard next.identifier == bundleIdentifier else {
                return "更新包签名标识（\(next.identifier ?? "空")）与 \(bundleIdentifier) 不一致"
            }
            return nil
        case (.unsigned, .unsigned):
            return nil
        case (.error, _), (_, .error):
            return "代码签名校验失败"
        }
    }

    static func parseCodesignDisplay(status: Int32, output: String) -> SignatureStatus {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard status == 0 else {
            if trimmed.localizedCaseInsensitiveContains("code object is not signed at all") {
                return .unsigned
            }
            return .error(trimmed.isEmpty ? "codesign exited with \(status)" : trimmed)
        }
        var identifier: String?
        var teamIdentifier: String?
        var adhoc = false
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Identifier=") {
                let value = String(line.dropFirst("Identifier=".count))
                identifier = value.isEmpty ? nil : value
            } else if line.hasPrefix("TeamIdentifier=") {
                let value = String(line.dropFirst("TeamIdentifier=".count))
                teamIdentifier = (value.isEmpty || value == "not set") ? nil : value
            } else if line == "Signature=adhoc" {
                adhoc = true
            }
        }
        return .signed(BundleSignature(identifier: identifier, teamIdentifier: teamIdentifier, adhoc: adhoc))
    }

    private static func runCodesign(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func inspectCodesign(_ bundle: URL) -> SignatureStatus {
        let (status, output) = runCodesign(["-dv", "--verbose=2", "--", bundle.path])
        return parseCodesignDisplay(status: status, output: output)
    }

    static func verifyCodesign(_ bundle: URL) -> String? {
        let (status, output) = runCodesign(["--verify", "--deep", "--strict", "--", bundle.path])
        guard status != 0 else { return nil }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "codesign verify exited with \(status)" : trimmed
    }

    /// Moves the staged bundle in; the running one becomes prev-AgentSwitch.app (an older one there goes). Done by the
    /// running app itself: macOS lets it touch its folder, while a helper script left behind after the app quit was
    /// held by the privacy checks (2026-09-25). A failure half-way puts the running bundle back where it was.
    /// `proceed` is asked before each move: a step macOS held past the deadline must not go on to move bundles once the
    /// app has given up and started the old copy again.
    public static func swapIn(app: URL, running: [URL], verifier: CodeSignVerifier = .system, proceed: @Sendable () -> Bool = { true }) throws {
        if let problem = stagedProblem(nextTo: app, verifier: verifier) {
            throw CocoaError(.fileReadNoPermission, userInfo: [NSLocalizedDescriptionKey: problem])
        }
        let fm = FileManager.default
        let dir = app.deletingLastPathComponent()
        let previous = dir.appendingPathComponent(previousName)
        let staged = staged(nextTo: app)
        if fm.fileExists(atPath: previous.path) {
            // Only an AgentSwitch bundle nothing runs from (review #965): anything else there is left, and the swap with it.
            if let problem = previousProblem(nextTo: app, running: running) { throw CocoaError(.fileWriteFileExists, userInfo: [NSLocalizedDescriptionKey: problem]) }
            guard proceed() else { throw CocoaError(.userCancelled) }
            try fm.removeItem(at: previous)
        }
        guard proceed() else { throw CocoaError(.userCancelled) }
        try fm.moveItem(at: app, to: previous)
        do {
            try fm.moveItem(at: staged, to: app)
        } catch {
            try putBack(previous, to: app, other: staged, after: error)
        }
        removeIfEmpty(staged.deletingLastPathComponent())
        refreshIcon(app)
    }

    /// A bundle moved aside put back where it was, after `error` stopped a step; when that fails too, the error says
    /// where both bundles are, for the user to put one back by hand (review #1077).
    static func putBack(_ bundle: URL, to app: URL, other: URL, after error: Error) throws -> Never {
        do {
            try FileManager.default.moveItem(at: bundle, to: app)
        } catch {
            // Said as the disk has it now, not as it should be (review #1109).
            let fm = FileManager.default
            let places = [bundle, other].filter { fm.fileExists(atPath: $0.path) }.map(\.path)
            let there = fm.fileExists(atPath: app.path) ? "\(app.path) 处现在的不一定是能用的版本" : "\(app.path) 现在是空的"
            let found = places.isEmpty ? "另外两个版本都没找到" : "能用来恢复的在：\(places.joined(separator: "、"))"
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey:
                "\(there)；\(found)，请把其中一个改名为 \(app.lastPathComponent) 放回原处"])
        }
        throw error
    }

    /// The staging folder, once the bundle has gone from it, if nothing else is in it (review #1053: it was removed
    /// whole, and whatever else was kept there with it). Finder's `.DS_Store` file does not count; a folder of that
    /// name does, and stays (review #1077). Nothing is removed recursively.
    static func removeIfEmpty(_ folder: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path), names.allSatisfy({ $0 == ".DS_Store" }) else { return }
        for name in names {
            let path = folder.appendingPathComponent(name)
            guard let type = try? FileManager.default.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType, type == .typeRegular else { return }
            _ = path.withUnsafeFileSystemRepresentation { $0.map { Darwin.unlink($0) } }
        }
        // rmdir: refused if something came in meanwhile.
        _ = folder.withUnsafeFileSystemRepresentation { $0.map { Darwin.rmdir($0) } }
    }

    /// The Dock and Finder keep the old bundle's icon for the same path (2026-09-29: the new icon did not show after an
    /// update): the bundle is marked changed and registered again, so the icon is read afresh.
    static func refreshIcon(_ app: URL) {
        let now = Date()
        for url in [app, app.appendingPathComponent("Contents"), app.appendingPathComponent("Contents/Info.plist")] {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        }
        _ = LSRegisterURL(app as CFURL, true)
    }

    /// The previous bundle once nothing runs from it: it is only there for the switch to go back to, and left in place
    /// it showed in Spotlight and Launchpad as a second app, "prev-AgentSwitch" (user #926). `running` are the bundles
    /// apps run from now (the old copy quits once the new one's daemon answers). True when it was removed.
    /// `identity`: the bundle decided on (`identity(_:)`); another one under the name since stays.
    @discardableResult
    public static func removePrevious(nextTo app: URL, running: [URL], identity: String?) throws -> Bool {
        let previous = app.deletingLastPathComponent().appendingPathComponent(previousName)
        guard FileManager.default.fileExists(atPath: previous.path) else { return false }
        // Not known which file it was decided on: nothing is taken.
        guard let identity, self.identity(previous) == identity else { return false }
        // AgentSwitch's own bundle only, not whatever else bears the name (review #950).
        guard isOurs(previous) else { return false }
        let path = previous.standardizedFileURL.resolvingSymlinksInPath().path
        if running.contains(where: { $0.standardizedFileURL.resolvingSymlinksInPath().path == path }) { return false }
        try FileManager.default.removeItem(at: previous)
        return true
    }

    /// Why what is at the set-aside name may not be replaced, nil when it may (or nothing is there): another app's
    /// bundle or folder under the name, or a copy still running from it (review #965, #967).
    public static func previousProblem(nextTo app: URL, running: [URL]) -> String? {
        let previous = app.deletingLastPathComponent().appendingPathComponent(previousName)
        guard FileManager.default.fileExists(atPath: previous.path) else { return nil }
        if !isOurs(previous) { return "\(previous.path) 不是 AgentSwitch 的旧版本，请先移走它再安装" }
        let path = previous.standardizedFileURL.resolvingSymlinksInPath().path
        if running.contains(where: { $0.standardizedFileURL.resolvingSymlinksInPath().path == path }) { return "上一次更新留下的旧版本还在运行，请稍后再安装" }
        return nil
    }

    /// An AgentSwitch bundle by its Info.plist (read afresh: `Bundle` keeps what it read of a path; symlink rejected).
    static func isOurs(_ bundle: URL) -> Bool {
        let fm = FileManager.default
        guard (try? fm.attributesOfItem(atPath: bundle.path)[.type] as? FileAttributeType) == .typeDirectory else { return false }
        let contents = bundle.appendingPathComponent("Contents")
        guard (try? fm.attributesOfItem(atPath: contents.path)[.type] as? FileAttributeType) == .typeDirectory else { return false }
        let plist = contents.appendingPathComponent("Info.plist")
        guard (try? fm.attributesOfItem(atPath: plist.path)[.type] as? FileAttributeType) == .typeRegular,
              let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = info["CFBundleIdentifier"] as? String else { return false }
        return id == bundleIdentifier
    }

    /// Which file a path is now (its device and inode), nil when there is none: a bundle moved in under a name is told
    /// from the one there before.
    public static func identity(_ url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let inode = attributes[.systemFileNumber] as? NSNumber, let device = attributes[.systemNumber] as? NSNumber else { return nil }
        return "\(device)/\(inode)"
    }

    /// The previous bundle back in place; the one that did not start is kept as failed-AgentSwitch.app for a look, and
    /// where it was kept is returned. Nothing is touched until the previous bundle is found to be AgentSwitch's and
    /// `proceed` says go on; `proceed` is asked again before each move. If the previous one cannot be moved in, the one
    /// that did not start goes back: the app's own path is never left empty (review #1053).
    @discardableResult
    public static func swapBack(app: URL, proceed: @Sendable () -> Bool = { true }) throws -> URL {
        let fm = FileManager.default
        let dir = app.deletingLastPathComponent()
        let previous = dir.appendingPathComponent(previousName)
        guard isOurs(previous) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "\(previous.path) 不是可以恢复的 AgentSwitch 旧版本"])
        }
        guard proceed() else { throw CocoaError(.userCancelled) }
        let failed = failedPlace(in: dir)
        guard proceed() else { throw CocoaError(.userCancelled) }
        try fm.moveItem(at: app, to: failed)
        do {
            guard proceed() else { throw CocoaError(.userCancelled) }
            try fm.moveItem(at: previous, to: app)
        } catch {
            try putBack(failed, to: app, other: previous, after: error)
        }
        return failed
    }

    /// Where the bundle that did not start is kept: failed-AgentSwitch.app, or the next free failed-AgentSwitch-2.app,
    /// -3… — whatever is under those names stays, an older failed copy too (it may still be running; review #1077).
    static func failedPlace(in dir: URL) -> URL {
        let fm = FileManager.default
        let failed = dir.appendingPathComponent(failedName)
        guard fm.fileExists(atPath: failed.path) else { return failed }
        let stem = (failedName as NSString).deletingPathExtension
        var n = 2
        while fm.fileExists(atPath: dir.appendingPathComponent("\(stem)-\(n).app").path) { n += 1 }
        return dir.appendingPathComponent("\(stem)-\(n).app")
    }

    /// `update-result.json` for the daemon, which tells the conversation how the switch went.
    public static func result(ok: Bool, reverted: Bool, from: String?, to: String?, reason: String, at: Date = Date()) -> Data {
        let object: [String: Any] = ["ok": ok, "reverted": reverted, "from": from ?? "", "to": to ?? "", "at": Int(at.timeIntervalSince1970 * 1000), "reason": reason]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }
}

/// Resumes a continuation once, from whichever thread answers first.
private final class OnceAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<AppUpdate.Answer, Never>?

    func set(_ c: CheckedContinuation<AppUpdate.Answer, Never>) {
        lock.lock(); continuation = c; lock.unlock()
    }

    func resume(_ value: AppUpdate.Answer) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}

/// Set once when the app stops waiting for a step; the step reads it before going on.
/// Work on a thread of its own still going: on from when it is started until the thread itself is done, which may be
/// long after a wait for it gave up (a removal macOS holds for a permission).
public final class StillGoing: @unchecked Sendable {
    private let lock = NSLock()
    private var going = false

    public init() {}

    public func start() { lock.lock(); going = true; lock.unlock() }
    public func done() { lock.lock(); going = false; lock.unlock() }
    public var isOn: Bool { lock.lock(); defer { lock.unlock() }; return going }
}

/// A path a step on a thread of its own found (where `swapBack` kept the bundle that did not start), read once it is done.
public final class FoundPath: @unchecked Sendable {
    private let lock = NSLock()
    private var url: URL?

    public init() {}

    public func set(_ found: URL) { lock.lock(); url = found; lock.unlock() }
    public var value: URL? { lock.lock(); defer { lock.unlock() }; return url }
}

public final class GiveUp: @unchecked Sendable {
    private let lock = NSLock()
    private var given = false

    public init() {}

    public func now() { lock.lock(); given = true; lock.unlock() }
    public var proceed: Bool { lock.lock(); defer { lock.unlock() }; return !given }
}
