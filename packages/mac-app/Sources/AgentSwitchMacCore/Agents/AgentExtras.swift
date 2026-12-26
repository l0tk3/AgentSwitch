import CryptoKit
import Foundation

/// The two agents AgentSwitch runs in terminals but keeps no versions of its own for (docs/agents-v0.md §13): Grok
/// (xAI) and Antigravity (Google). Each program says what version it is; Grok also says what the newest is
/// (`update --check --json`), Antigravity only updates; each updates itself, with the PATH a terminal of the user's has.
/// Nothing is installed from here, and no beta or pinned version is kept: what the user installed is what is shown.
public struct AgentExtra: Sendable, Equatable, Identifiable, Codable {
    /// The daemon's name for it.
    public var id: String
    public var title: String
    /// Its name on the command line.
    public var command: String
    /// Where that command is; nil: not installed.
    public var binary: String?
    /// What the program says it is (`--version`), or what `update --check` says it is.
    public var version: String?
    /// The newest version, when the program says; nil: it does not, or it could not be read.
    public var latest: String?
    /// It can be asked what the newest is.
    public var canCheck: Bool
    /// Why the newest was not read, when it was not (the last one it had stays beside it).
    public var problem: String?
    /// When this extra was last successfully checked or updated (nil if never checked/updated).
    public var checkedAt: Date?

    public init(id: String, title: String, command: String, binary: String? = nil, version: String? = nil,
                latest: String? = nil, canCheck: Bool = false, problem: String? = nil, checkedAt: Date? = nil) {
        self.id = id
        self.title = title
        self.command = command
        self.binary = binary
        self.version = version
        self.latest = latest
        self.canCheck = canCheck
        self.problem = problem
        self.checkedAt = checkedAt
    }

    public var installed: Bool { binary != nil }

    /// The version to move to, when what the program says is newer than what is there.
    public var newer: String? {
        guard let latest, let version, AgentVersion(latest) > AgentVersion(version) else { return nil }
        return latest
    }
}

/// One of their programs' own updater at work (one at a time for each).
public struct AgentExtraJob: Sendable, Equatable, Codable {
    public let id: String
    public var phase: AgentStore.Phase
    /// Why it stopped; the row keeps it until it is read.
    public var error: String?
    /// Live human-readable updater stage parsed from stdout/stderr (e.g. `"Downloading 1.7.0…"`).
    public var detail: String?
    /// Determinate progress fraction `0...1` when known; `nil` drives an active indeterminate linear bar.
    public var fraction: Double?

    public init(id: String, phase: AgentStore.Phase = .updating, error: String? = nil,
                detail: String? = nil, fraction: Double? = nil) {
        self.id = id
        self.phase = phase
        self.error = error
        self.detail = detail
        self.fraction = fraction
    }

    public var failed: Bool { error != nil }
}

/// Persists per-extra `checkedAt` timestamps across app restarts (`UserDefaults` key `agents.extraCheckedAt`, `#5817`).
public enum AgentExtraCheckedStore {
    public static let key = "agents.extraCheckedAt"

    public static func load(from defaults: UserDefaults = .standard) -> [String: Date] {
        guard let raw = defaults.dictionary(forKey: key) as? [String: Double] else { return [:] }
        var out: [String: Date] = [:]
        for (id, ts) in raw where ts.isFinite && ts > 0 {
            out[id] = Date(timeIntervalSince1970: ts)
        }
        return out
    }

    public static func record(_ id: String, at date: Date = Date(), defaults: UserDefaults = .standard) {
        var raw = (defaults.dictionary(forKey: key) as? [String: Double]) ?? [:]
        raw[id] = date.timeIntervalSince1970
        defaults.set(raw, forKey: key)
    }
}

public enum AgentExtras {
    public struct Spec: Sendable, Equatable {
        public let id: String
        public let title: String
        public let command: String
        /// The variable AgentSwitch is told its program by (as `CLAUDE_BIN` names Claude Code's).
        public let environmentKey: String
        /// Where its own installer puts the command, under the user's home.
        public let homePath: String
        /// It says what the newest version is.
        public let checksNewest: Bool
        /// Official one-line shell installer URL (`#5867`).
        public let installScript: String
    }

    public static let all: [Spec] = [
        Spec(id: "grok", title: "Grok", command: "grok", environmentKey: "GROK_BIN", homePath: ".grok/bin/grok", checksNewest: true,
             installScript: "https://x.ai/cli/install.sh"),
        Spec(id: "agy", title: "Antigravity", command: "agy", environmentKey: "AGY_BIN", homePath: ".local/bin/agy", checksNewest: false,
             installScript: "https://antigravity.google/cli/install.sh"),
    ]

    public static func spec(_ id: String) -> Spec? { all.first { $0.id == id } }

    /// Where its command is: the variable naming it, the PATH a terminal of the user's has, then the place its own
    /// installer puts it.
    public static func binary(_ spec: Spec, home: String, path: String, environment: [String: String],
                              fileManager fm: FileManager = .default) -> String? {
        if let named = environment[spec.environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !named.isEmpty, fm.isExecutableFile(atPath: named) { return named }
        for folder in path.split(separator: ":").map(String.init) where !folder.isEmpty {
            let candidate = "\(folder)/\(spec.command)"
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        let own = "\(home)/\(spec.homePath)"
        return fm.isExecutableFile(atPath: own) ? own : nil
    }

    /// What is there now: where each command is and the version it says (`--version`, never a model call). `latest` and
    /// `problem` are kept from `before` — the newest takes a call of its own (`check`).
    public static func scan(home: String, path: String, environment: [String: String], before: [AgentExtra] = [],
                            fileManager fm: FileManager = .default) async -> [AgentExtra] {
        let env = environment.merging(["PATH": path]) { _, new in new }
        var out: [AgentExtra] = []
        for spec in all {
            let found = binary(spec, home: home, path: path, environment: environment, fileManager: fm)
            let had = before.first { $0.id == spec.id }
            var version: String?
            if let found {
                let result = try? await ProcessRunner.run(URL(fileURLWithPath: found), ["--version"], environment: env, timeout: 15)
                version = result.flatMap { HarnessEvaluator.parseVersion($0.stdoutText + $0.stderrText) }
            }
            out.append(AgentExtra(id: spec.id, title: spec.title, command: spec.command, binary: found, version: version,
                                  latest: had?.latest, canCheck: spec.checksNewest, problem: had?.problem, checkedAt: had?.checkedAt))
        }
        return out
    }

    /// What the newest is, where the program says it: Grok's `update --check --json`
    /// (`{"currentVersion":"1.0.92","latestVersion":"1.0.93","updateAvailable":true,…}`). What it had is kept when the
    /// program does not answer; `problem` says why.
    public static func check(_ extra: AgentExtra, environment: [String: String], path: String, now: Date = Date()) async -> AgentExtra {
        guard extra.canCheck, let binary = extra.binary else { return extra }
        var extra = extra
        let env = environment.merging(["PATH": path]) { _, new in new }
        let result = try? await ProcessRunner.run(URL(fileURLWithPath: binary), ["update", "--check", "--json"], environment: env, timeout: 40)
        if let result, result.ok, let object = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
           let latest = object["latestVersion"] as? String, AgentVersion.isWellFormed(latest) {
            extra.latest = latest
            extra.problem = nil
            extra.checkedAt = now
            if let current = object["currentVersion"] as? String, AgentVersion.isWellFormed(current) { extra.version = current }
            return extra
        }
        extra.problem = "没有读到最新版本"
        return extra
    }

    /// Runs the program's own updater (`grok update` / `agy update`), with the PATH a terminal of the user's has.
    public static func update(_ extra: AgentExtra, environment: [String: String], path: String,
                              log: @escaping @Sendable (String) -> Void = { _ in },
                              report: @escaping @Sendable (AgentStore.Phase) -> Void = { _ in },
                              onProgress: (@Sendable (AgentUpdateSnapshot) -> Void)? = nil) async throws {
        guard let binary = extra.binary else { throw AgentError("\(extra.title) 没有安装") }
        let env = environment.merging(["PATH": path]) { _, new in new }
        report(.updating)
        log("$ \(binary) update")
        let stream = onProgress.map { AgentUpdateStream(emit: $0) }
        let onOutput: (@Sendable (Data) -> Void)? = stream.map { s in { @Sendable data in s.feed(data) } }
        let result: CommandResult
        do {
            result = try await ProcessRunner.run(URL(fileURLWithPath: binary), ["update"], environment: env, timeout: 600,
                                                 onOutput: onOutput)
        } catch {
            log("could not start: \(error.localizedDescription)")
            throw error
        }
        stream?.finish()
        for line in AgentExtras.lastLines(result.stdoutText) { log("  \(line)") }
        for line in AgentExtras.lastLines(result.stderrText) { log("  \(line)") }
        log(result.timedOut ? "timed out" : "exit \(result.status)")
        guard result.ok else {
            if result.timedOut { throw AgentError("更新超时") }
            let said = AgentNative.lastWords(result.stderrText + "\n" + result.stdoutText, lines: 1, limit: 160)
            let reason = said.isEmpty ? "" : "：\(said)"
            throw AgentError("更新失败（退出码 \(result.status)）\(reason)")
        }
    }

    /// Installs Grok or Antigravity via its official shell installer (`#5867`): enforces `AgentReleases.allowed`,
    /// checks `#!` shebang + minimum size, logs SHA256, runs via `/bin/bash` with streaming progress, and verifies the
    /// installed binary is present before returning.
    public static func install(_ spec: Spec, home: String, environment: [String: String], path: String,
                               fetch: AgentReleases.Fetch = AgentReleases.fetch,
                               scriptURL: String? = nil,
                               log: @escaping @Sendable (String) -> Void = { _ in },
                               report: @escaping @Sendable (AgentStore.Phase) -> Void = { _ in },
                               onProgress: (@Sendable (AgentUpdateSnapshot) -> Void)? = nil,
                               fileManager fm: FileManager = .default) async throws {
        guard binary(spec, home: home, path: path, environment: environment, fileManager: fm) == nil else {
            throw AgentError("\(spec.title) 已经安装")
        }
        let address = scriptURL ?? spec.installScript
        guard let url = URL(string: address), AgentReleases.allowed(url) else {
            throw AgentError("不在允许的发布地址之内：\(address)")
        }
        report(.resolving)
        let data: Data
        do {
            data = try await fetch(url)
        } catch {
            log("fetch failed: \(error.localizedDescription)")
            throw AgentError("未能取得官方安装脚本：\(error.localizedDescription)")
        }
        guard data.count > 100, data.prefix(2) == Data("#!".utf8) else {
            throw AgentError("\(url.host ?? "") 给出的不是安装脚本")
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        log("installer \(address) sha256:\(digest) \(data.count) bytes")

        let jobDir = fm.temporaryDirectory.appendingPathComponent("agentswitch-extra-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: jobDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: jobDir) }
        let scriptPath = jobDir.appendingPathComponent("install.sh").path
        guard fm.createFile(atPath: scriptPath, contents: data, attributes: [.posixPermissions: 0o700]) else {
            throw AgentError("无法保存安装脚本")
        }

        var env = environment.merging(["PATH": path]) { _, new in new }
        if env["HOME"] == nil { env["HOME"] = home }
        report(.installing)
        log("$ /bin/bash \(scriptPath)")
        let stream = onProgress.map { AgentUpdateStream(emit: $0) }
        let onOutput: (@Sendable (Data) -> Void)? = stream.map { s in { @Sendable chunk in s.feed(chunk) } }
        let result: CommandResult
        do {
            result = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/bash"), [scriptPath], environment: env,
                                                 timeout: AgentNative.installTimeout, onOutput: onOutput)
        } catch {
            log("could not start: \(error.localizedDescription)")
            throw AgentError("安装未能开始：\(error.localizedDescription)")
        }
        stream?.finish()
        for line in AgentNative.plainLines(result.stdoutText + "\n" + result.stderrText).suffix(80) { log("  \(line)") }
        log(result.timedOut ? "timed out" : "exit \(result.status)")
        guard result.ok else {
            if result.timedOut { throw AgentError("安装超时，已停止") }
            let said = AgentNative.lastWords(result.stderrText + "\n" + result.stdoutText, lines: 1, limit: 160)
            let reason = said.isEmpty ? "" : "：\(said)"
            throw AgentError("安装未完成（退出码 \(result.status)）\(reason)")
        }
        report(.checking)
        guard binary(spec, home: home, path: path, environment: env, fileManager: fm) != nil else {
            throw AgentError("安装程序已运行，但没有找到 \(spec.title) 的安装")
        }
    }

    /// The last lines of what a program printed, for the log (the same bound the vendors' own updaters are kept to).
    static func lastLines(_ text: String, limit: Int = 80) -> [String] {
        text.split(whereSeparator: \.isNewline).suffix(limit).map(String.init)
    }
}
