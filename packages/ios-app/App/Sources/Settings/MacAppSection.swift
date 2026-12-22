import AgentSwitchKit
import SwiftUI

/// The Mac app, seen from the phone (assistant-v0 §5): a newer AgentSwitch.app waiting to be installed (installed only
/// on the user's go-ahead; the previous version comes back by itself if the new one does not start).
struct MacAppSection: View {
    @Environment(AppModel.self) private var model
    @State private var update: AppUpdateInfo?
    /// The install asked about, and the Mac it is of: another chosen meanwhile, it is not asked of that one (lead #4402).
    @State private var confirming: MacCall?
    @State private var error: String?

    /// The Mac shown; an install asked of it is waited on in the model (review #994), so the wait outlives this section,
    /// which goes while the link is down, and is taken up again when it is back.
    private var mac: String? { model.profile?.fingerprint }
    private var wait: InstallWait? { mac.flatMap { model.macInstalls[$0] } }
    private var installing: Bool { wait.map { !$0.unconfirmed } ?? false }

    var body: some View {
        Section {
            if let staged = update?.staged, !installing {
                let call = model.macCall
                Button { confirming = call } label: {
                    LabeledContent("Install New Version") { Text(staged).mono(13) }
                }
            } else if installing {
                Text("正在安装，Mac 上的 AgentSwitch 将重启，结果将显示在对话中")
                    .foregroundStyle(.secondary)
            } else {
                LabeledContent("Version") { Text(update?.running ?? "—").mono(13) }
            }
            if wait?.unconfirmed == true {
                Text("安装结果未确认：3 分钟内未收到 Mac 的结果，请在 Mac 上查看 AgentSwitch 的版本")
                    .font(.footnote).foregroundStyle(Theme.waiting)
            } else if !installing, let last = update?.failure {
                Text(last.reverted ? "上次更新失败，已恢复至上一版本：\(last.reason)" : "上次更新未安装：\(last.reason)")
                    .font(.footnote).foregroundStyle(Theme.waiting)
            }
            if let error { Text(error).font(.footnote).foregroundStyle(Theme.failed) }
        } header: {
            SectionLabel("Mac App")
        } footer: {
            Text("安装时正在进行的任务将中断；新版本无法启动时将自动恢复至上一版本")
        }
        .task(id: mac) { await load() }
        .onChange(of: model.rooms.turn.ticket) { update = nil; confirming = nil; error = nil; Task { await load() } }
        .task(id: Following(mac: mac, installing: installing)) { if installing { await follow() } }
        .confirmationDialog("安装新版本？", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), titleVisibility: .visible) {
            if let call = confirming { Button("Install and Restart") { Task { await install(on: call) } } }
        } message: {
            Text("正在进行的任务将中断")
        }
    }

    private struct Following: Hashable { let mac: String?; let installing: Bool }

    private func load() async {
        guard let api = model.api, let mac else { return }
        let now = try? await api.appUpdate()
        take(now, from: mac)
    }

    private func install(on call: MacCall) async {
        guard call.isNow, let mac else { return }
        do {
            let before = update
            try await call.api.installUpdate()
            // Waited for on that Mac, another chosen since or not.
            model.macInstalls[mac] = InstallWait(before: before)
            if call.isNow { error = nil }
        } catch {
            if call.isNow { self.error = error.localizedDescription }
        }
    }

    /// While it installs (reviews #965, #994): `GET /update` every few seconds — unanswered while the Mac's AgentSwitch
    /// restarts — until the Mac tells the outcome, or another version runs and the old copy has had a moment to write
    /// how the switch went; then the section shows it (a refusal's reason, the button again). After three minutes from
    /// asking it stops and says the outcome is not known.
    private func follow() async {
        guard let mac else { return }
        while model.macInstalls[mac].map({ !$0.unconfirmed }) == true {
            try? await Task.sleep(for: .seconds(3))
            if Task.isCancelled { return }
            guard model.profile?.fingerprint == mac else { return }
            let now = try? await model.api?.appUpdate()
            if Task.isCancelled { return }
            take(now, from: mac)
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
