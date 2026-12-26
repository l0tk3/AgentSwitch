import AgentSwitchKit
import SwiftUI

/// Presentation payload for `ReleaseChangelogSheet`, hosted at the page level outside `List`/`Section`.
struct ReleaseChangelog: Identifiable, Equatable {
    let version: String
    let notes: String?
    let publishedDate: String?
    let releaseURL: URL?

    var id: String { version }

    init(release: ReleaseUpdateInfo, version: String) {
        self.version = version
        notes = release.notes
        publishedDate = release.publishedDateText
        releaseURL = release.validatedReleaseURL
    }
}

/// The Mac app, seen from the phone (assistant-v0 §5; `#5920`):
/// - Shows running version, online GitHub release check (`GET/POST /update/release`), borderless `Changelog` modal,
///   and staged/verified install controls (installed only on the user's go-ahead; auto-reverts on startup failure).
struct MacAppSection: View {
    var onShowChangelog: ((ReleaseChangelog) -> Void)? = nil
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    @State private var update: AppUpdateInfo?
    @State private var release: ReleaseUpdateInfo?
    @State private var checking = false
    @State private var preparing = false
    /// The install asked about, and the Mac it is of: another chosen meanwhile, it is not asked of that one (lead #4402).
    @State private var confirming: InstallConfirm?
    @State private var error: String?

    private struct InstallConfirm {
        let call: MacCall
        /// Non-nil for online release install (`POST /update/release/install`); nil for local staged `/update/install`.
        let releaseVersion: String?
    }

    private var mac: String? { model.profile?.fingerprint }
    private var wait: InstallWait? { mac.flatMap { model.macInstalls[$0] } }
    private var installing: Bool { wait.map { !$0.unconfirmed } ?? false || release?.phase == "installing" }
    private var downloading: Bool { release?.phase == "downloading" }

    private var currentVersion: String {
        if let v = release?.current, !v.isEmpty { return "v\(v)" }
        return update?.running ?? "—"
    }

    var body: some View {
        let _ = paletteSignature
        Section {
            if let staged = update?.staged, !installing {
                let call = model.macCall
                Button { confirming = call.map { InstallConfirm(call: $0, releaseVersion: nil) } } label: {
                    LabeledContent("Install New Version") { Text(staged).mono(13) }
                }
            } else if installing {
                Text("正在安装，Mac 上的 AgentSwitch 将重启，结果将显示在对话中")
                    .foregroundStyle(.secondary)
            } else {
                LabeledContent("Version") { Text(currentVersion).mono(13) }
            }

            if let release, let available = release.available, !installing {
                availableRow(release: release, version: available)
                if downloading {
                    downloadProgressRow(release.progress)
                } else if release.phase == "ready", release.staged == available, release.supported {
                    let call = model.macCall
                    Button {
                        if let call { confirming = InstallConfirm(call: call, releaseVersion: available) }
                    } label: {
                        LabeledContent("Install v\(available)") {
                            Text(look.isClassic ? "Ready" : "[ READY ]").mono(12).foregroundStyle(Theme.done)
                        }
                    }
                } else if release.supported {
                    Button { Task { await prepare(version: available) } } label: {
                        HStack(spacing: 8) {
                            Text("Download v\(available)")
                            Spacer(minLength: 0)
                            if preparing { BrailleSpinner(color: Theme.secondaryInk) }
                        }
                    }
                    .disabled(preparing)
                } else if let reason = release.reason {
                    Text(reason).font(.footnote).foregroundStyle(Theme.secondaryInk)
                }
            }

            if !installing && !downloading {
                Button { Task { await checkForUpdates() } } label: {
                    HStack(spacing: 8) {
                        Text("Check for Updates")
                        Spacer(minLength: 0)
                        if checking {
                            BrailleSpinner(color: Theme.secondaryInk)
                        } else if release?.phase == "checked", release?.available == nil {
                            Text("Up to Date").mono(12).foregroundStyle(Theme.inkDim)
                        }
                    }
                }
                .disabled(checking)
            }

            if wait?.unconfirmed == true {
                Text("安装结果未确认：3 分钟内未收到 Mac 的结果，请在 Mac 上查看 AgentSwitch 的版本")
                    .font(.footnote).foregroundStyle(Theme.waiting)
            } else if !installing, let last = update?.failure {
                Text(last.reverted ? "上次更新失败，已恢复至上一版本：\(last.reason)" : "上次更新未安装：\(last.reason)")
                    .font(.footnote).foregroundStyle(Theme.waiting)
            } else if !installing, let last = release?.last, !last.ok {
                let reason = last.error ?? "未知原因"
                Text(last.reverted ? "上次更新失败，已恢复至上一版本：\(reason)" : "上次更新未安装：\(reason)")
                    .font(.footnote).foregroundStyle(Theme.waiting)
            }

            if let releaseError = release?.error {
                Text(releaseError).font(.footnote).foregroundStyle(Theme.failed)
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(Theme.failed)
            }
        } header: {
            SectionLabel("Mac App")
        } footer: {
            Text("安装时正在进行的任务将中断；新版本无法启动时将自动恢复至上一版本")
        }
        .task(id: mac) { await load() }
        .onChange(of: model.rooms.turn.ticket) {
            update = nil
            release = nil
            checking = false
            preparing = false
            confirming = nil
            error = nil
            Task { await load() }
        }
        .task(id: Following(mac: mac, installing: installing, downloading: downloading)) {
            if downloading { await followDownload() }
            else if installing { await follow() }
        }
        .confirmationDialog(
            "安装新版本？",
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            titleVisibility: .visible
        ) {
            if let target = confirming {
                Button("Install and Restart") { Task { await install(target) } }
            }
        } message: {
            Text("正在进行的任务将中断")
        }
        #if DEBUG
        .onAppear {
            let demo = UserDefaults.standard.string(forKey: "uiDemoScreen")
            if demo == "macappupdate" || demo == "macappchangelog" {
                release = DemoData.releaseUpdate
                if demo == "macappchangelog", let available = DemoData.releaseUpdate.available {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        onShowChangelog?(ReleaseChangelog(release: DemoData.releaseUpdate, version: available))
                    }
                }
            }
        }
        #endif
    }

    /// Available version row with restrained borderless `Changelog` plain-text trigger (`#5920`).
    private func availableRow(release: ReleaseUpdateInfo, version: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text("Available")
                .foregroundStyle(Theme.ink)
            Spacer(minLength: 4)
            Text("v\(version)")
                .mono(13, weight: .medium)
                .foregroundStyle(Theme.ink)
            if release.hasChangelog {
                Text("·").mono(12).foregroundStyle(Theme.inkDim)
                Button { onShowChangelog?(ReleaseChangelog(release: release, version: version)) } label: {
                    Text(look.isClassic ? "Changelog" : "[ Changelog ]")
                        .mono(12.5, weight: .medium)
                        .foregroundStyle(Theme.secondaryInk)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Changelog")
            }
        }
    }

    private func downloadProgressRow(_ progress: ReleaseUpdateInfo.Progress?) -> some View {
        HStack(spacing: 8) {
            BrailleSpinner(color: Theme.secondaryInk)
            if progress?.isVerifying == true {
                Text("Verifying…").mono(12).foregroundStyle(Theme.secondaryInk)
            } else if let pct = progress?.percent {
                Text("Downloading… \(pct)%").mono(12).foregroundStyle(Theme.secondaryInk).monospacedDigit()
            } else {
                Text("Downloading…").mono(12).foregroundStyle(Theme.secondaryInk)
            }
            Spacer(minLength: 0)
        }
    }

    private struct Following: Hashable {
        let mac: String?
        let installing: Bool
        let downloading: Bool
    }

    private func load() async {
        guard let api = model.api, let mac else {
            #if DEBUG
            if UserDefaults.standard.string(forKey: "uiDemoScreen") == "macappupdate" || UserDefaults.standard.string(forKey: "uiDemoScreen") == "macappchangelog" {
                release = DemoData.releaseUpdate
            }
            #endif
            return
        }
        async let localUpdate = try? api.appUpdate()
        async let onlineRelease = try? api.releaseUpdate()
        let (now, rel) = await (localUpdate, onlineRelease)
        take(now, from: mac)
        if model.profile?.fingerprint == mac, let rel { release = rel }
    }

    private func checkForUpdates() async {
        guard !checking, let call = model.macCall, let mac else { return }
        checking = true
        error = nil
        defer { checking = false }
        do {
            let rel = try await call.api.checkReleaseUpdate()
            guard call.isNow, model.profile?.fingerprint == mac else { return }
            release = rel
        } catch {
            if call.isNow { self.error = error.localizedDescription }
        }
    }

    private func prepare(version: String) async {
        guard !preparing, let call = model.macCall, let mac else { return }
        preparing = true
        error = nil
        defer { preparing = false }
        do {
            let rel = try await call.api.prepareReleaseUpdate(version: version)
            guard call.isNow, model.profile?.fingerprint == mac else { return }
            release = rel
        } catch {
            if call.isNow { self.error = error.localizedDescription }
        }
    }

    private func install(_ target: InstallConfirm) async {
        let call = target.call
        guard call.isNow, let mac else { return }
        do {
            let before = update
            if let version = target.releaseVersion {
                let rel = try await call.api.installReleaseUpdate(version: version)
                if call.isNow, model.profile?.fingerprint == mac { release = rel }
            } else {
                try await call.api.installUpdate()
            }
            // Waited for on that Mac, another chosen since or not.
            model.macInstalls[mac] = InstallWait(before: before)
            if call.isNow { error = nil }
        } catch {
            if call.isNow { self.error = error.localizedDescription }
        }
    }

    private func followDownload() async {
        guard let mac else { return }
        while release?.phase == "downloading" {
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled { return }
            guard model.profile?.fingerprint == mac else { return }
            if let rel = try? await model.api?.releaseUpdate(), model.profile?.fingerprint == mac {
                release = rel
            }
        }
    }

    /// While it installs (reviews #965, #994): `GET /update` every few seconds — unanswered while the Mac's AgentSwitch
    /// restarts — until the Mac tells the outcome, or another version runs and the old copy has had a moment to write
    /// how the switch went; then the section shows it (a refusal's reason, the button again). After three minutes from
    /// asking it stops and says the outcome is not known.
    private func follow() async {
        guard let mac else { return }
        while model.macInstalls[mac].map({ !$0.unconfirmed }) == true || release?.phase == "installing" {
            try? await Task.sleep(for: .seconds(3))
            if Task.isCancelled { return }
            guard model.profile?.fingerprint == mac else { return }
            let now = try? await model.api?.appUpdate()
            if Task.isCancelled { return }
            take(now, from: mac)
            if let rel = try? await model.api?.releaseUpdate(), model.profile?.fingerprint == mac {
                release = rel
            }
        }
    }

    /// One answer from `mac` (nil: none): shown, and a step of the wait on it, if any.
    private func take(_ now: AppUpdateInfo?, from mac: String) {
        guard model.profile?.fingerprint == mac else { return }
        if let now { update = now }
        guard var wait = model.macInstalls[mac] else { return }
        model.macInstalls[mac] = wait.step(now) == .done ? nil : wait
    }
}

// MARK: - Release Changelog Sheet (#5920)

/// Clean borderless bottom sheet showing concise release changelog notes and optional `View on GitHub` link.
struct ReleaseChangelogSheet: View {
    let version: String
    let notes: String?
    let publishedDate: String?
    let releaseURL: URL?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Changelog · v\(version)")
                        .font(look.isClassic ? .headline : .system(size: 15, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    if let publishedDate {
                        Text(publishedDate)
                            .mono(11)
                            .foregroundStyle(Theme.inkDim)
                    }
                }
                Spacer(minLength: 8)
                Button { dismiss() } label: {
                    Group {
                        if look.isClassic {
                            Image(systemName: "xmark")
                                .font(.system(size: 13.5, weight: .semibold))
                        } else {
                            Text("[×]").mono(12, weight: .medium)
                        }
                    }
                    .foregroundStyle(Theme.secondaryInk)
                    .frame(width: 44, height: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            .padding(.leading, Theme.Space.l)
            .padding(.trailing, 6)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Theme.line.opacity(0.75).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    if let notes, !notes.isEmpty {
                        MarkdownView(text: notes)
                            .textSelection(.enabled)
                    } else {
                        Text("暂无更新说明，可前往 GitHub 查看完整发布记录。")
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondaryInk)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Space.l)
                .padding(.vertical, Theme.Space.m)
            }

            if let releaseURL {
                Theme.line.opacity(0.75).frame(height: 1)
                HStack {
                    Link(destination: releaseURL) {
                        HStack(spacing: 4) {
                            Text(look.isClassic ? "View on GitHub" : "[ View on GitHub ]")
                                .mono(12.5, weight: .medium)
                            if look.isClassic {
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 11, weight: .medium))
                            }
                        }
                        .foregroundStyle(Theme.secondaryInk)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Theme.Space.l)
            }
        }
        .background(Theme.base.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
