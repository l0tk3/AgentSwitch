import AgentSwitchMacCore
import AppKit
import SwiftUI

/// 替换词 (2026-11-25, user #318-#332): what the model never sees. Terminals started from AgentSwitch talk to their
/// model through the gateway, which puts a placeholder in place of each word on the way out and the word back on the
/// way in; the user's own configuration is untouched. One list for everything, one more per room; the logs of both
/// sides, and their cleaning.
struct RedactionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    /// Another node's settings (2026-11-28, user #89-#91: the paired nodes' too); nil: this Mac's. Its logs stay there:
    /// they hold the text as it was before the words were replaced, and are not shown here.
    var node: String? = nil
    private var client: DaemonClient { model.client(on: node) }
    @State private var state: RedactionState?
    @State private var problem: String?
    @State private var said: String?
    @State private var value = ""
    @State private var replace = ""
    @State private var regex = false
    @State private var logs: [RedactLog] = []
    /// The terminals running now, to pick which are written down.
    @State private var terminals: [TerminalInfo] = []
    @State private var pickingTerminals = false
    @State private var logDir = ""
    @State private var cleanDays = 3

    var body: some View {
        Form {
            if let state {
                settings(state)
                // Off: nothing of it is there to use (user #343), the rooms' words neither.
                if state.settings.enabled {
                    words(state)
                    if node == nil { logSection(state) }
                }
            } else if let problem {
                Text(problem).foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .settingsForm()
        .pixelSettingsRefresh(help: "Refresh") { Task { await load() } }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { Task { await load() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }.help("Refresh")
            }
        }
        .task {
            if let d = RedactionDemo.current { state = d.state; logs = d.logs; terminals = d.terminals; logDir = "/demo"; said = d.said; return }
            await load()
        }
    }

    // MARK: settings

    private func settings(_ s: RedactionState) -> some View {
        Section {
            Toggle("Replace Words in Model Traffic", isOn: bind(\.enabled, "enabled"))
            if s.settings.enabled {
                Toggle("Replace My User Name", isOn: bind(\.username, "username"))
                Toggle("Replace This Computer's Name", isOn: bind(\.host, "host"))
            }
            if !s.gateway && s.settings.enabled {
                Text(node == nil ? "Gateway binary not found on this Mac. New terminals will launch without redaction." : "Gateway binary not found on this node. Its terminals will launch without redaction.").foregroundStyle(.orange)
            }
        } header: {
            SectionLabel("Model Traffic")
        } footer: {
            if !s.settings.enabled { Footer("Disabled: new terminals bypass the gateway and word replacement is inactive") }
        }
    }

    private func bind(_ key: WritableKeyPath<RedactSettings, Bool>, _ name: String) -> Binding<Bool> {
        Binding(get: { state?.settings[keyPath: key] ?? false }, set: { on in
            Task { await patch([name: on]) }
        })
    }

    // MARK: words

    private func words(_ s: RedactionState) -> some View {
        Section {
            ForEach(s.words) { w in wordRow(w) { Task { await remove(w, room: nil) } } }
            HStack(spacing: 8) {
                TextField("", text: $value, prompt: Text(regex ? "Pattern" : "Word"))
                    .font(regex ? .body.monospaced() : .body)
                // The row hides its controls' own labels: the word stands beside the box, and a click on it ticks it too.
                HStack(spacing: 4) {
                    Toggle("Regex", isOn: $regex).toggleStyle(.checkbox).labelsHidden()
                    Text("Regex").font(.callout).onTapGesture { regex.toggle() }
                }
                .fixedSize().help("Regular Expression")
                LookGlyph(icon: .arrowRight, symbol: "arrow.right", size: 11).foregroundStyle(.tertiary)
                TextField("", text: $replace, prompt: Text("Replacement (Empty: Hash)"))
                Button("Add") { Task { await add(value, replace, room: nil) } }
                    .disabled(value.trimmingCharacters(in: .whitespaces).count < 3)
            }
            .labelsHidden()
            if let said { Text(said).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
        } header: {
            SectionLabel("Words")
        }
    }

    private func wordRow(_ w: RedactWord, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Text(w.shown).font(.body.monospaced()).lineLimit(1).truncationMode(.middle)
            LookGlyph(icon: .arrowRight, symbol: "arrow.right", size: 11).foregroundStyle(.tertiary)
            Text(w.replace ?? "Hash").foregroundStyle(w.replace == nil ? .secondary : .primary).lineLimit(1)
            if w.isRegex { Text("Regex").font(.caption).foregroundStyle(.secondary) }
            if !w.restore { Text("Replace Only").font(.caption).foregroundStyle(.orange) }
            Spacer()
            Button("Remove", action: remove).buttonStyle(.borderless)
        }
    }

    // MARK: logs

    private func logSection(_ s: RedactionState) -> some View {
        Section {
            Toggle("Keep Logs", isOn: bind(\.log, "log"))
            if s.settings.log { LabeledContent("Terminals") { logPicker(s.settings.logTerminals) } }
            Stepper(s.settings.keepDays == 1 ? "Keep for 1 Day" : "Keep for \(s.settings.keepDays) Days", value: Binding(get: { s.settings.keepDays }, set: { d in Task { await patch(["keepDays": d]) } }), in: 0...365)
            ForEach(logs) { l in
                HStack(spacing: 10) {
                    Text(l.day).monospacedDigit()
                    Text("Terminal \(l.terminal)").foregroundStyle(.secondary)
                    Spacer()
                    Button("Before (\(size(l.before)))") { openLog(l, side: "before") }.buttonStyle(.borderless).disabled(l.before == 0)
                    Button("After (\(size(l.after)))") { openLog(l, side: "after") }.buttonStyle(.borderless).disabled(l.after == 0)
                }
            }
            HStack(spacing: 10) {
                Button("Clean All") { Task { await clean(nil) } }.disabled(logs.isEmpty).fixedSize()
                Spacer()
                Text(cleanDays == 1 ? "Older Than 1 Day" : "Older Than \(cleanDays) Days").monospacedDigit()
                Stepper("", value: $cleanDays, in: 1...365).labelsHidden().fixedSize()
                Button("Clean Older") { Task { await clean(cleanDays) } }.disabled(logs.isEmpty).fixedSize()
            }
        } header: {
            SectionLabel("Logs")
        }
    }

    /// Which terminals are written down: all, or the ones ticked (user #595, #5201). Opens a non-auto-closing
    /// multi-select popover showing Agent + terminal name + folder/status so users can pick several at once.
    private func logPicker(_ picked: [String]) -> some View {
        let label = RedactionTerminalSelection.summary(picked: picked, terminals: terminals)
        return Button {
            pickingTerminals.toggle()
        } label: {
            HStack(spacing: 6) {
                Text(label)
                    .font(look.isClassic ? .body : .system(size: 11.5, design: .monospaced))
                    .foregroundStyle(look.isClassic ? Color.accentColor : Look.ink)
                    .lineLimit(1).truncationMode(.tail)
                LookGlyph(icon: .chevronDown, symbol: "chevron.down", size: 10)
                    .foregroundStyle(look.isClassic ? Color.accentColor : Look.ink2)
            }
            .padding(.horizontal, look.isClassic ? 0 : 8)
            .frame(minHeight: look.isClassic ? nil : 24)
            .background(look.isClassic ? Color.clear : Look.ground)
            .overlay {
                if !look.isClassic { Rectangle().strokeBorder(Look.line, lineWidth: 1) }
            }
            .frame(maxWidth: 260, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $pickingTerminals, arrowEdge: .bottom) {
            RedactionTerminalPopover(
                picked: picked,
                terminals: terminals,
                selectAll: { Task { await patch(["logTerminals": [String]()]) } },
                toggle: { id in
                    let next = RedactionTerminalSelection.toggling(id, in: picked)
                    Task { await patch(["logTerminals": next]) }
                },
                dismiss: { pickingTerminals = false }
            )
        }
        .task {
            if RedactionDemo.current == nil { terminals = (try? await client.terminals().terminals) ?? [] }
        }
        .onChange(of: pickingTerminals) { _, open in
            guard open, RedactionDemo.current == nil else { return }
            Task { terminals = (try? await client.terminals().terminals) ?? [] }
        }
    }

    private func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    // MARK: calls

    private func load() async {
        do {
            let s = try await client.redaction()
            state = s
            problem = nil
            guard node == nil else { return }
            let l = try await client.redactLogs()
            logs = l.logs
            logDir = l.dir
        } catch {
            problem = explain(error)
        }
    }

    /// What went wrong, in the page's words: on another node, one too old for these routes is said so.
    private func explain(_ error: Error) -> String {
        if node != nil, let tooOld = RedactionRemote.problem(error) { return tooOld }
        return (error as? CommandError)?.message ?? (error as? DaemonError)?.reason ?? error.localizedDescription
    }

    private func patch(_ p: [String: Any]) async {
        do { _ = try await client.setRedaction(try JSONSerialization.data(withJSONObject: p)); await load() } catch { said = explain(error) }
    }

    private func add(_ v: String, _ r: String, room: String?) async {
        do {
            let (_, warning) = try await client.addRedactWord(v.trimmingCharacters(in: .whitespaces), replace: r.trimmingCharacters(in: .whitespaces), regex: regex, room: room)
            said = warning
            value = ""; replace = ""; regex = false
            await load()
        } catch {
            said = explain(error)
        }
    }

    private func remove(_ w: RedactWord, room: String?) async {
        do { try await client.removeRedactWord(w.id, room: room); await load() } catch { said = explain(error) }
    }

    private func clean(_ days: Int?) async {
        do { let n = try await client.cleanRedactLogs(olderThan: days); said = n == 1 ? "Deleted 1 log file" : "Deleted \(n) log files"; await load() } catch { said = explain(error) }
    }

    /// A day's log shown where it is kept, in the Finder (user #398: 点击打开存储位置 而不是点击直接打开日志).
    private func openLog(_ l: RedactLog, side: String) {
        let url = URL(fileURLWithPath: logDir).appendingPathComponent(l.terminal).appendingPathComponent("\(l.day).\(side).jsonl")
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

/// Non-auto-closing multi-select popover for Redaction › Logs › Terminals (#5201): shows Agent, terminal name,
/// workdir, and status for every terminal plus `All Terminals` at top.
private struct RedactionTerminalPopover: View {
    let picked: [String]
    let terminals: [TerminalInfo]
    let selectAll: () -> Void
    let toggle: (String) -> Void
    let dismiss: () -> Void
    @Environment(\.interfaceLook) private var look

    private var pickedSet: Set<String> { Set(picked) }
    private var others: [String] { picked.filter { id in !terminals.contains { $0.id == id } } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Log Terminals").mono(12.5, weight: .semibold).foregroundStyle(Look.ink)
                Spacer()
                Text(picked.isEmpty ? "All" : "\(picked.count) Selected")
                    .font(.system(size: 11.5)).foregroundStyle(Look.ink2)
                Button("Done", action: dismiss).buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.signal)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            HairRule(color: Look.line)
            Button(action: selectAll) {
                HStack(spacing: 8) {
                    LookChoice(on: picked.isEmpty, multi: true, size: 12)
                        .foregroundStyle(picked.isEmpty ? Color.signal : Look.ink2)
                    Text("All Terminals").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Look.ink)
                    Spacer()
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            HairRule(color: Look.line)
            if terminals.isEmpty, others.isEmpty {
                Text("No running terminals").font(.system(size: 12)).foregroundStyle(Look.ink2)
                    .padding(.horizontal, 12).padding(.vertical, 14)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(terminals, id: \.id) { t in
                            let on = pickedSet.contains(t.id)
                            Button { toggle(t.id) } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    LookChoice(on: on, multi: true, size: 12)
                                        .foregroundStyle(on ? Color.signal : Look.ink2)
                                        .padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            AgentSprite(harness: t.harness)
                                            Text(t.name.isEmpty ? t.id : t.name)
                                                .font(.system(size: 12.5, weight: .medium))
                                                .foregroundStyle(Look.ink)
                                                .lineLimit(1).truncationMode(.tail)
                                            Spacer(minLength: 6)
                                            Text(TerminalListText.agentName(t.harness))
                                                .font(.system(size: 11)).foregroundStyle(Look.ink2).fixedSize()
                                            Text(RedactionTerminalSelection.statusLabel(t.status))
                                                .font(.system(size: 10.5, weight: .medium))
                                                .foregroundStyle(statusColor(t.status))
                                                .fixedSize()
                                        }
                                        Text(DisplayPath.short(t.workdir, home: NSHomeDirectory()))
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(Look.faint)
                                            .lineLimit(1).truncationMode(.middle)
                                    }
                                }
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(on ? Color.signal.opacity(look.isClassic ? 0.08 : 0.12) : Color.clear)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        ForEach(others, id: \.self) { id in
                            Button { toggle(id) } label: {
                                HStack(spacing: 8) {
                                    LookChoice(on: true, multi: true, size: 12).foregroundStyle(Color.signal)
                                    Text(id).font(.system(size: 12, design: .monospaced)).foregroundStyle(Look.ink).lineLimit(1)
                                    Spacer()
                                    Text("Ended").font(.system(size: 11)).foregroundStyle(Look.faint)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .frame(width: 360)
        .background(Look.panel)
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "working": return Color.busy
        case "waiting": return Color.waiting
        case "exited": return Look.faint
        default: return Color.ok
        }
    }
}

extension RedactionState {
    /// The same, switched off (the design preview's second picture).
    var turnedOff: RedactionState {
        let json = (try? JSONEncoder().encode(Shadow(self, enabled: false))) ?? Data()
        return (try? JSONDecoder().decode(RedactionState.self, from: json)) ?? self
    }
    private struct Shadow: Encodable {
        let settings: RedactSettings; let words: [W]; let gateway: Bool; let logDir: String
        struct W: Encodable { let id: String; let value: String; let replace: String?; let restore: Bool; let addedAt: Int64 }
        init(_ s: RedactionState, enabled: Bool) {
            var set = s.settings; set.enabled = enabled
            settings = set; words = s.words.map { W(id: $0.id, value: $0.value, replace: $0.replace, restore: $0.restore, addedAt: $0.addedAt) }; gateway = s.gateway; logDir = s.logDir
        }
    }
}

/// Sample data for the design preview (`-designPreviewOnly redaction`): no service is asked.
enum RedactionDemo {
    struct Data { let state: RedactionState; let logs: [RedactLog]; let rooms: [RoomSummary]; let roomWords: [RedactWord]; let said: String?; var terminals: [TerminalInfo] = [] }
    nonisolated(unsafe) static var current: Data?

    static func make() -> Data? {
        func decode<T: Decodable>(_ t: T.Type, _ json: String) -> T? { try? JSONDecoder().decode(t, from: Foundation.Data(json.utf8)) }
        guard let state = decode(RedactionState.self, """
            {"settings":{"enabled":true,"username":true,"host":false,"log":true,"keepDays":3,"hosts":[]},
             "words":[{"id":"a1","value":"sk-live-51Hx••••9fQ","restore":true,"addedAt":0},
                      {"id":"a2","value":"张三丰","replace":"PERSON_A","restore":true,"addedAt":0},
                      {"id":"a3","value":"13800138000","replace":"A","restore":false,"addedAt":0},
                      {"id":"a4","value":"ghp_[A-Za-z0-9]{36}","restore":true,"regex":true,"addedAt":0},
                      {"id":"a5","value":"acct-\\\\d{6}","replace":"ACCOUNT_ID","restore":false,"regex":true,"addedAt":0}],
             "gateway":true,"logDir":"/demo"}
            """),
              let logs = decode([RedactLog].self, """
            [{"terminal":"3f9a2c1b","day":"2026-11-25","before":1843200,"after":1839104},
             {"terminal":"7d01e4aa","day":"2026-11-25","before":524288,"after":522240},
             {"terminal":"3f9a2c1b","day":"2026-11-24","before":9437184,"after":9420800}]
            """),
              let rooms = decode([RoomSummary].self, """
            [{"id":"df8433f731","name":"聊天室功能设计探讨","topic":"","paused":false,"members":3,"last":null,"unread":0,"forYou":false,"rounds":null,"terminals":[]}]
            """),
              let roomWords = decode([RedactWord].self, """
            [{"id":"r1","value":"project-falcon","restore":true,"addedAt":0},
             {"id":"r2","value":"falcon-[0-9]{4,}","restore":true,"regex":true,"addedAt":0}]
            """)
        else { return nil }
        let demoTerminals = [
            TerminalInfo(id: "3f9a2c1b", harness: "claude-code", cwd: "/Users/me/Projects/AgentSwitch", name: "Fix Login Redirect", status: "working"),
            TerminalInfo(id: "7d01e4aa", harness: "codex", cwd: "/Users/me/Projects/demo-app", name: "API Schema Update", status: "idle"),
            TerminalInfo(id: "9c12ab04", harness: "agy", cwd: "/Users/me/AgentSwitch/Dispatch", name: "Dispatch", status: "waiting"),
        ]
        return Data(state: state, logs: logs, rooms: rooms, roomWords: roomWords, said: "“A” is shorter than 6 characters and cannot be distinguished when restoring: replace only.", terminals: demoTerminals)
    }
}
