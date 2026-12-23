import AgentSwitchMacCore
import AppKit
import SwiftUI

/// Settings › General › Push Notifications (push v2, user #1455 #1460; push-v2-plan.md §0): how this Mac gets the
/// iPhones' lock-screen cards and alerts to them — the phone alone, or through a relay, sealed end to end — and each
/// paired phone's state. `GET|PUT /push/settings`, this Mac's own service.
struct PushSection: View {
    @Environment(AppModel.self) private var model
    @State private var settings: PushSettings?
    @State private var unsupported = false
    /// The mode picked on the page: Relay is only saved with an address.
    @State private var picked: PushSettings.Mode = .phone
    @State private var relay = ""
    /// Counts the user's changes to the address (review #1625): the field follows the service only while it holds
    /// nothing typed since it last showed the service's (`synced`).
    @State private var relayEdits = 0
    @State private var synced = 0
    @State private var busy = false
    /// The service not answered (its settings looked at): a later answer clears it.
    @State private var problem: String?
    /// A change not taken (review #1611): kept through the look at the service that follows, cleared by the next one.
    @State private var saveProblem: String?
    /// Each look at the service; an answer of an older one is dropped, and none taken while a change is on its way.
    @State private var round = 0
    /// Made-up settings for the design preview; the service is not asked then.
    private let staged: Bool

    init() { staged = false }

    /// The design preview's.
    init(staged: PushSettings, picked: PushSettings.Mode? = nil, relay: String? = nil, problem: String? = nil) {
        self.staged = true
        _settings = State(initialValue: staged)
        _picked = State(initialValue: picked ?? staged.mode ?? .phone)
        _relay = State(initialValue: relay ?? staged.relay ?? "")
        _saveProblem = State(initialValue: problem)
    }

    private var saved: PushSettings.Mode? { settings?.mode }
    private var savedRelay: String { settings?.relay ?? "" }
    /// The address typed differs from the one in use.
    private var relayChanged: Bool { PushWords.normalized(relay) != PushWords.normalized(savedRelay) }
    private var canSave: Bool { picked == .relay && !busy && PushWords.relayProblem(relay) == nil && (saved != .relay || relayChanged) }

    var body: some View {
        Section {
            if unsupported {
                Text("内置服务版本较旧，不支持此设置").foregroundStyle(.secondary)
            } else if let settings {
                Picker("Delivery", selection: Binding(get: { picked }, set: { pick($0) })) {
                    Text("Phone Only").tag(PushSettings.Mode.phone)
                    Text("Relay").tag(PushSettings.Mode.relay)
                }
                .pickerStyle(.segmented)
                .disabled(busy || settings.mode == nil)
                if picked == .relay {
                    LabeledContent("Relay Server") {
                        HStack(spacing: 8) {
                            TextField("", text: Binding(get: { relay }, set: { if $0 != relay { relay = $0; relayEdits += 1 } }), prompt: Text("https://push.example.com"))
                                .labelsHidden().textFieldStyle(.roundedBorder).frame(minWidth: 260)
                                .onSubmit { if canSave { save() } }
                            if busy { ProgressView().controlSize(.small) }
                            Button("Save") { save() }.disabled(!canSave)
                        }
                    }
                    // The saved relay's certificate, to be checked against the server's (lead #1808): not beside an
                    // address typed and not saved.
                    if saved == .relay, !relayChanged, let pin = settings.pin {
                        LabeledContent("Certificate") {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(PushWords.fingerprint(pin)).mono(11).foregroundStyle(.secondary).textSelection(.enabled)
                                    .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                                Button("Copy") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(pin, forType: .string)
                                }
                            }
                        }
                    }
                    if relayChanged, let why = PushWords.relayProblem(relay), !relay.isEmpty {
                        Text(why).foregroundStyle(.secondary)
                    } else if relayChanged, saved == .relay {
                        Text("更换地址后，各手机需在打开 App 时重新登记，之前收不到推送").foregroundStyle(.secondary)
                    }
                }
                ForEach(settings.phones) { phone in phoneRow(phone, mode: settings.mode) }
                if settings.phones.isEmpty {
                    LabeledContent("iPhones") { Text("None").foregroundStyle(.secondary) }
                }
            } else {
                Text(model.daemonReady ? "Loading" : "Service Not Ready").foregroundStyle(.secondary)
            }
            if let problem = saveProblem ?? problem {
                Text(problem).foregroundStyle(.red).textSelection(.enabled)
            }
        } header: {
            SectionLabel("Push Notifications")
        }
        .task(id: model.daemonReady) {
            guard !staged, model.daemonReady else { return }
            // The phones' rows move on their own (registered, pushed, failed): looked at again while the page is open.
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    private func phoneRow(_ phone: PushSettings.Phone, mode: PushSettings.Mode?) -> some View {
        let status = PushWords.status(phone, mode: mode)
        return LabeledContent {
            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 6) {
                    StatusDot(level: status.on ? .ok : .off)
                    Text(status.word).mono(12).foregroundStyle(.secondary)
                    if mode == .relay, let at = phone.lastPushAt {
                        Text("· Last " + TimeText.moment(at)).mono(12).foregroundStyle(.secondary)
                    }
                }
                if mode == .relay, let error = phone.lastError {
                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(2).multilineTextAlignment(.trailing).textSelection(.enabled)
                }
            }
        } label: {
            Text(phone.name.isEmpty ? "iPhone" : phone.name).lineLimit(1)
        }
    }

    /// A refusal in the service's own words: a 400 says why the address was not taken, a 502 that the relay could not
    /// be reached (nothing saved), a 409 that another save came over it (lead #1808).
    private static func said(_ error: Error) -> String {
        if case .http(let status, let message)? = error as? DaemonError, status == 502, !message.isEmpty { return message }
        return (error as? DaemonError)?.reason ?? error.localizedDescription
    }

    /// The service's settings looked at; the answer taken, nil when none was (failed, or come after a newer look).
    @discardableResult
    private func refresh() async -> PushSettings? {
        guard !staged, model.daemonReady, !busy else { return nil }
        round += 1
        let mine = round
        do {
            let answer = try await model.client.pushSettings()
            guard mine == round, !busy else { return nil }
            take(answer)
            unsupported = false
            return answer
        } catch DaemonError.notSupported {
            guard mine == round else { return nil }
            unsupported = true
        } catch {
            guard mine == round, !busy else { return nil }
            problem = Self.said(error)
        }
        return nil
    }

    /// The service's settings shown; the address typed kept, unless nothing was typed since the service's was shown.
    private func take(_ answer: PushSettings) {
        let before = settings
        settings = answer
        problem = nil
        // The picker follows the service, but a Relay picked and not yet saved stays picked.
        if !(picked == .relay && before?.mode != .relay && answer.mode != .relay) { picked = answer.mode ?? picked }
        if before == nil || relayEdits == synced { relay = answer.relay ?? relay; synced = relayEdits }
        // What is typed is the service's own: the field follows it again.
        else if PushWords.normalized(relay) == PushWords.normalized(answer.relay ?? "") { synced = relayEdits }
    }

    private func pick(_ mode: PushSettings.Mode) {
        guard mode != picked else { return }
        picked = mode
        saveProblem = nil
        // Relay waits for its address (Save); back to Phone Only is saved at once.
        if mode == .phone, saved == .relay { send(PushSettingsUpdate(mode: .phone)) }
        if mode == .relay, relay.isEmpty { relay = savedRelay; synced = relayEdits }
    }

    private func save() {
        guard canSave else { return }
        send(PushSettingsUpdate(mode: .relay, relay: PushWords.normalized(relay)))
    }

    private func send(_ update: PushSettingsUpdate) {
        guard !staged else { return }
        busy = true
        saveProblem = nil
        round += 1
        let client = model.client
        // The address as it stood when saved: one typed meanwhile, even back to the old, is the user's (review #1625).
        let edits = relayEdits
        Task {
            do {
                try await client.savePushSettings(update)
                busy = false
                let answer = await refresh()
                // Saved: the field holds the service's address, unless typed in since. As the service keeps it (its host
                // in lower case, no default port) when the look after told it; not a look's older settings.
                if update.relay != nil, relayEdits == edits {
                    synced = relayEdits
                    if let kept = answer?.relay { relay = kept }
                }
            } catch {
                busy = false
                saveProblem = Self.said(error)
                // What the service has, not what was asked for.
                await refresh()
            }
        }
    }
}

#if DEBUG
/// `-designPreviewOnly push`: debug builds only, as DesignPreview, which it draws with.
@MainActor enum PushPreview {
    static func render(model: AppModel, into directory: URL) async throws {
        let now = Date()
        let phones = [
            PushSettings.Phone(device: "d1", name: "My iPhone", pushing: true, lastPushAt: now.addingTimeInterval(-180)),
            PushSettings.Phone(device: "d2", name: "iPhone 17", pushing: false),
            PushSettings.Phone(device: "d3", name: "Test iPhone", pushing: true, lastPushAt: now.addingTimeInterval(-3_900), lastError: "中转服务器暂时不可用（503），稍后重试"),
        ]
        // A fingerprint for the picture.
        let pin = "8227d3286a1964b7dbb0a353485a9298bc82d4c1aba50d59458be9b5d03ada76"
        let scenes: [(String, PushSection)] = [
            ("push-phone", PushSection(staged: PushSettings(mode: .phone, phones: Array(phones.prefix(2))))),
            ("push-relay-new", PushSection(staged: PushSettings(mode: .phone, phones: Array(phones.prefix(2))), picked: .relay, relay: "http://push.example.com")),
            ("push-relay", PushSection(staged: PushSettings(mode: .relay, relay: "https://push.example.com", pin: pin, phones: phones))),
            ("push-relay-refused", PushSection(staged: PushSettings(mode: .relay, relay: "https://push.example.com", phones: phones), relay: "https://push2.example.com", problem: "无法连接中转服务器：push2.example.com")),
        ]
        for (name, section) in scenes {
            for (suffix, appearance) in [("", NSAppearance(named: .darkAqua)), ("-light", NSAppearance(named: .aqua))] {
                try await DesignPreview.renderSheet(Form { section }.formStyle(.grouped).frame(width: 640), model: model, appearance: appearance,
                                                    to: directory.appendingPathComponent("\(name)\(suffix).png"))
            }
        }
    }
}
#endif
