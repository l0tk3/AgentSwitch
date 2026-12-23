import AgentSwitchKit
import SwiftUI

/// `New` in the Terminals tab (docs/terminal-v0.md §1): the wordmark resolving out of glyph noise as it opens, then an
/// agent (its pixel mark and name; one not installed on the Mac is dithered and cannot be picked; the one picked
/// glitches once), its model (default = the agent's own), the folder (a prompt with a block caret: typed, or one used
/// before), and how it asks (`< > Ask Each` `<x> Auto` `< > Bypass`, bypass confirmed first in a pixel box). The page
/// it opens takes the size.
struct NewTerminalSheet: View {
    let started: (TerminalInfo) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @AppStorage("terminal.agent") private var agent = "claude-code"
    @AppStorage("terminal.mode") private var mode = "manual"
    /// Kept for each Mac (`TerminalFolders`).
    @State private var folder = ""
    /// The Mac the sheet was opened on: its folder, its agents; started there or nowhere (lead #4416).
    @State private var call: MacCall?
    @State private var mac: String?
    /// The profile chosen this time, by its id; "": the one the Mac offers (the one last chosen).
    @State private var profileId = ""
    @State private var modelId = ""
    /// How hard it thinks: one of the levels the chosen model takes, or "" for the agent's own default.
    @State private var effortId = ""
    @State private var starting = false
    @State private var error: String?
    @State private var confirmBypass = false
    @State private var showUninstalled = false
    @State private var trust = FolderTrust()
    @FocusState private var typingFolder: Bool
    @Environment(\.interfaceLook) private var look

    static let agents: [(id: String, name: String)] = [("claude-code", "Claude Code"), ("codex", "Codex"), ("opencode", "OpenCode"), ("pi", "pi"), ("grok", "Grok"), ("agy", "Antigravity")]
    /// `< >` is one of several (§7.2.6).
    static let modes: [(id: String, name: String)] = [("manual", "Ask Each"), ("auto", "Auto"), ("bypass", "Bypass")]

    var body: some View {
        let store = model.terminals
        let installed = Set(store.list?.agents ?? [])
        // Codex: the models that run as its new sessions start (its Daybreak switch, docs/simple-view-v0.md §5.8).
        // Per-profile models (audit #4): a keyed profile (including Default with an API Key) offers its own model list.
        let models = TerminalDaybreak.offered(store.list?.offeredModels(for: agent, profile: effectiveProfile) ?? [], on: store.list?.daybreak[agent])
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.l) {
                    agentSection(installed: installed)
                    // Whose sign-in it runs under, where the agent has more than the Mac's own (docs/profiles-v0.md §3.3).
                    if let choices = store.profiles[agent], choices.several { profileSection(choices) }
                    modelSection(models)
                    // How hard it thinks, under the agent's own word for it and with the levels the chosen model takes
                    // (terminal-v0 §1 思考强度). Not shown where there is nothing to choose: a model with no levels, or
                    // OpenCode before a model is chosen (a variant is a model's).
                    if !levels.isEmpty {
                        // On a line, the model's stops lowest first; none chosen is the model's own default (the
                        // knob resting there hollow), and `Default` puts a choice back.
                        EffortPicker(levels: levels, level: effortId.isEmpty ? nil : effortId,
                                     fallback: EffortDisplay.defaultLevel(model.terminals.list, harness: agent, model: modelId, profile: effectiveProfile),
                                     choose: { effortId = $0 }, reset: { effortId = "" }) { SectionLabel(EffortDisplay.word(agent)) }
                    }
                    folderSection(recents: store.recentFolders.map(MacPath.tilde))
                    permissionsSection
                }
                .padding(Theme.Space.l)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { startBar(installed: installed) }
            .background(Theme.base)
            .navigationTitle("New Terminal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear {
                call = model.macCall
                mac = model.profile?.fingerprint
                folder = TerminalFolders().folder(of: mac)
                if folder.isEmpty, let first = store.recentFolders.first { folder = MacPath.tilde(first) }
                if !installed.contains(agent), let first = Self.agents.first(where: { installed.contains($0.id) }) { agent = first.id }
                if !Self.modes.contains(where: { $0.id == mode }) { mode = "manual" }
                #if DEBUG
                if UserDefaults.standard.string(forKey: "uiDemoScreen") == "newterminalbypass" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { confirmBypass = true }
                }
                // `newterminalfolder`: a folder half typed, the strip offering where it goes on (path-completion/brief.md).
                if UserDefaults.standard.string(forKey: "uiDemoScreen") == "newterminalfolder" {
                    folder = "~/Projects/AgentSwitch/d"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { typingFolder = true }
                }
                #endif
            }
            .onChange(of: folder) { TerminalFolders().keep(folder, of: mac) }
            .onChange(of: model.rooms.turn.ticket) { dismiss() }
            .onChange(of: agent) { profileId = ""; modelId = ""; effortId = "" }
            .onChange(of: profileId) { modelId = ""; effortId = "" }
            // Another model may not take the level chosen: then its own default.
            .onChange(of: modelId) { effortId = EffortDisplay.kept(effortId, in: levels) }
            .pixelBox(isPresented: $confirmBypass) {
                PixelBox(head: "Bypass", tone: .amber, message: "跳过全部权限确认？\(Self.bypassNote)",
                         actions: [.init(label: "Use Bypass", role: .primary) { mode = "bypass" }])
            }
        }
    }

    private func agentSection(installed: Set<String>) -> some View {
        let installedAgents = Self.agents.filter { installed.contains($0.id) }
        let uninstalledAgents = Self.agents.filter { !installed.contains($0.id) }
        let primaryAgents = installedAgents.isEmpty ? Self.agents : installedAgents
        return VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionLabel("Agent")
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(primaryAgents, id: \.id) { a in
                    agentTile(a.id, a.name, installed: installed.contains(a.id))
                }
            }
            if !installedAgents.isEmpty && !uninstalledAgents.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { showUninstalled.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        LookGlyph(glyph: showUninstalled ? "▾" : "▸", symbol: showUninstalled ? "chevron.down" : "chevron.right", size: 11)
                        Text("Not Installed (\(uninstalledAgents.count))").mono(12)
                    }
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 36, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showUninstalled {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                        ForEach(uninstalledAgents, id: \.id) { a in
                            agentTile(a.id, a.name, installed: false)
                        }
                    }
                }
            }
        }
    }

    private func profileSection(_ choices: ProfileChoices) -> some View {
        let picked = choices.profiles.first { $0.id == profileId } ?? choices.offered
        return VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionLabel("Profile")
            Menu {
                Picker("Profile", selection: Binding(get: { picked?.id ?? "default" }, set: { profileId = $0 })) {
                    ForEach(choices.profiles) { p in Text("\(p.name) — \(p.who)").tag(p.id) }
                }
            } label: {
                HStack(spacing: 8) {
                    if let color = picked?.color { ProfileDot(color: color) }
                    Text(picked?.name ?? "Default").mono(14)
                    Text(picked?.who ?? "").mono(12).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    LookGlyph(glyph: "▾", symbol: "chevron.down").foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .grounded(look.isClassic ? Theme.panel : Color.clear, radius: 10)
                .framed(look.isClassic ? Color.clear : Theme.line, radius: 10)
            }
            .tint(Theme.ink)
        }
    }

    private func modelSection(_ models: [TerminalModelOption]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionLabel("Model")
            // The agent's own list: its current models, then those a newer one superseded under `Older`.
            Menu {
                Button(defaultLabel) { modelId = "" }
                ForEach(models.filter { !$0.older }) { m in Button(m.name) { modelId = m.id } }
                let older = models.filter(\.older)
                if !older.isEmpty {
                    Menu("Older", systemImage: "clock") { ForEach(older) { m in Button(m.name) { modelId = m.id } } }
                }
            } label: {
                HStack {
                    Text(models.first { $0.id == modelId }?.name ?? defaultLabel).mono(14)
                    Spacer()
                    LookGlyph(glyph: "▾", symbol: "chevron.down").foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .grounded(look.isClassic ? Theme.panel : Color.clear, radius: 10)
                .framed(look.isClassic ? Color.clear : Theme.line, radius: 10)
            }
            .tint(Theme.ink)
            .disabled(models.isEmpty)
        }
    }

    private func folderSection(recents: [String]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionLabel("Folder")
            HStack(spacing: 8) {
                if look.isClassic {
                    Image(systemName: "folder").font(.system(size: 14)).foregroundStyle(Theme.inkDim)
                } else {
                    Text("❯").mono(14).foregroundStyle(Theme.signal)
                }
                // A folder is a path: code in both looks.
                TextField("~/project", text: $folder)
                    .code(14)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($typingFolder)
                    // The prompt's block caret after the text while it is not being typed in (the system's
                    // caret then takes over).
                    .overlay(alignment: .leading) {
                        if !typingFolder && !look.isClassic {
                            HStack(spacing: 1) {
                                Text(folder.isEmpty ? "" : folder).code(14).hidden()
                                BlockCaret(width: 8, height: 17)
                            }
                            .allowsHitTesting(false)
                        }
                    }
                    .clipped()
            }
            .padding(.vertical, look.isClassic ? 10 : 8)
            .padding(.horizontal, look.isClassic ? 12 : 0)
            // A prompt line with a rule under it; a round field in the classic look.
            .grounded(look.isClassic ? Theme.panel : Color.clear, radius: 10)
            .overlay(alignment: .bottom) { if !look.isClassic { Theme.line.frame(height: 1) } }
            // The folders it may go on into, as zsh offers them (path-completion/brief.md).
            FolderSuggestions(text: $folder, active: typingFolder)
            TrustLine(trust: $trust, asked: asked, call: call)
            if !recents.isEmpty { recentFoldersList(recents) }
        }
    }

    private func recentFoldersList(_ recents: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(recents.enumerated()), id: \.element) { index, f in
                let picked = folder == f
                Button { folder = f } label: {
                    HStack(spacing: 8) {
                        if look.isClassic {
                            Image(systemName: picked ? "checkmark" : "clock")
                                .font(.system(size: 12, weight: picked ? .semibold : .regular))
                                .foregroundStyle(picked ? Theme.signal : .secondary)
                                .frame(width: 16)
                        } else {
                            Text(picked ? "▸" : "·").mono(13).foregroundStyle(picked ? Theme.signal : .secondary).frame(width: 14)
                        }
                        Text(f).code(13).foregroundStyle(picked ? Theme.ink : .secondary).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, look.isClassic ? 10 : 4)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .background(picked && look.isClassic ? Theme.panel : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if !look.isClassic && index < recents.count - 1 {
                    Theme.line.opacity(0.45).frame(height: 1)
                }
            }
        }
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionLabel("Permissions")
            // One of three: `< >` / `<x>`; a segmented control's look in the classic one.
            HStack(spacing: look.isClassic ? 0 : Theme.Space.l) {
                ForEach(Self.modes, id: \.id) { m in
                    Button { if m.id == "bypass" && mode != "bypass" { confirmBypass = true } else { mode = m.id } } label: {
                        if look.isClassic {
                            Text(m.name).font(.system(size: 14, weight: mode == m.id ? .semibold : .regular))
                                .foregroundStyle(mode == m.id ? Theme.ink : .secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(mode == m.id ? Theme.panel : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        } else {
                            Text("\(mode == m.id ? "<x>" : "< >") \(m.name)").mono(14)
                                .foregroundStyle(mode == m.id ? Theme.ink : .secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(look.isClassic ? 2 : 0)
            .grounded(look.isClassic ? Theme.raised : Color.clear, radius: 10)
            if mode == "bypass" {
                Text("agent 的任何操作都不再询问你；禁区和凭据网关仍然生效。").font(.footnote).foregroundStyle(Theme.waiting)
            }
        }
    }

    private func startBar(installed: Set<String>) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HairRule()
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.failed) }
                Button(action: start) {
                    if starting && look.isClassic {
                        HStack(spacing: 6) { Text("Starting"); BrailleSpinner(color: Theme.onFill) }
                    } else if starting {
                        HStack(spacing: 6) { Text("[ Starting"); BrailleSpinner(color: Theme.base); Text("]") }
                    } else {
                        ButtonWord("Start")
                    }
                }
                .buttonStyle(SquareButtonStyle(prominent: true))
                .disabled(starting || !installed.contains(agent) || folder.trimmingCharacters(in: .whitespaces).isEmpty || model.api == nil || trust.blocks(asked))
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.top, Theme.Space.m)
            .padding(.bottom, Theme.Space.m)
        }
        .background(Theme.base)
    }

    /// `Default`, and what it is today when the Mac knows (`Default · Opus 5.5`).
    private var defaultLabel: String {
        model.terminals.list?.offeredDefault(for: agent, profile: effectiveProfile).map { "Default · \($0)" } ?? "Default"
    }

    /// The levels the chosen model takes (none chosen: the agent's default model's).
    private var levels: [String] { EffortDisplay.levels(model.terminals.list, harness: agent, model: modelId, profile: effectiveProfile) }


    /// What bypass leaves in force, said before it is chosen (here and when a bypass session is continued).
    static let bypassNote = "agent 的任何操作都不再询问你，包括删除文件和执行命令。仍然生效的：凭据网关（密钥不可读）。"

    private func agentTile(_ id: String, _ name: String, installed: Bool) -> some View {
        let on = agent == id
        return Button {
            guard agent != id else { return }
            UISelectionFeedbackGenerator().selectionChanged()
            agent = id
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                // The agent's own logo as its program draws it (user #590), in its colours; fainter where it is not on
                // this Mac. The tile's frame says which is chosen.
                AgentLogo(harness: id, size: 28).opacity(installed ? 1 : 0.4)
                Text(name).mono(13).foregroundStyle(installed ? Theme.ink : Theme.inkDim)
                if !installed { Text("Not Installed").mono(10).foregroundStyle(.tertiary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .glitch(on: on)
        }
        .buttonStyle(AgentTileStyle(on: on))
        // Not on this Mac: half of it dithered away (the desktop's), not faded.
        .dithered(!installed)
        .disabled(!installed)
        .accessibilityLabel(name)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// The profile to start under: the one picked, else the one offered; nil where the agent has only the Mac's own.
    private var chosenProfile: String? {
        guard let choices = model.terminals.profiles[agent], choices.several else { return nil }
        return (choices.profiles.first { $0.id == profileId } ?? choices.offered)?.id
    }

    /// The effective profile id for looking up per-profile models (`"default"` when only Default exists).
    private var effectiveProfile: String { chosenProfile ?? "default" }

    private var asked: FolderTrust.Asked { .init(agent: agent, folder: folder) }

    private func start() {
        // As the fields are at this tap, not as they were last drawn, nor as they are once the task runs (review #4584).
        guard let call, !starting, !trust.blocks(asked) else { return }
        let request = NewTerminalRequest(harness: agent, cwd: folder.trimmingCharacters(in: .whitespaces), model: modelId.isEmpty ? nil : modelId,
                                         effort: effortId.isEmpty ? nil : effortId, mode: mode, profile: chosenProfile, trust: trust.request(asked))
        starting = true
        Task {
            defer { starting = false }
            switch await call.ask({ try await $0.createTerminal(request) }) {
            case .success(let terminal)?:
                dismiss()
                started(terminal)
            case .failure(let error)?: self.error = error.localizedDescription
            // Another Mac chosen: not asked, or its terminal is not opened on that one.
            case nil: dismiss()
            }
        }
    }
}

/// `Trust This Folder` under a new session's folder: greyed where there is nothing to choose, why under it
/// (`NewSessionTrust`). Asked of the Mac a moment after typing stops.
struct TrustLine: View {
    @Binding var trust: FolderTrust
    let asked: FolderTrust.Asked
    let call: MacCall?
    @Environment(\.interfaceLook) private var look

    private struct Question: Hashable { let asked: FolderTrust.Asked, call: MacCall? }

    var body: some View {
        let box = trust.box(asked)
        if box != .hidden {
            let on = NewSessionTrust.shownTicked(box, ticked: trust.ticked)
            let mine = NewSessionTrust.mayToggle(box, ticked: trust.ticked)
            Button { trust.ticked.toggle() } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        if look.isClassic {
                            Image(systemName: on ? "checkmark.square.fill" : "square").font(.system(size: 17)).foregroundStyle(on ? Theme.signal : Color.secondary)
                            Text(NewSessionTrust.title).font(.system(size: 15))
                        } else {
                            Text("\(on ? "[x]" : "[ ]") \(NewSessionTrust.title)").mono(13)
                        }
                    }
                    .foregroundStyle(Theme.ink)
                    .opacity(mine ? 1 : 0.5)
                    if let note = NewSessionTrust.note(box) { Text(note).font(.footnote).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!mine)
            .accessibilityLabel(NewSessionTrust.title)
            .accessibilityValue(on ? "On" : "Off")
            .accessibilityHint(NewSessionTrust.note(box) ?? "")
            .accessibilityAddTraits(.isToggle)
            .task(id: Question(asked: asked, call: call)) { await ask() }
        }
    }

    private func ask() async {
        guard let call, (try? await Task.sleep(for: .milliseconds(250))) != nil else { return }
        let asked = asked
        guard let got = await call.ask({ try await $0.trustCheck(cwd: asked.folder, harness: asked.agent) }), !Task.isCancelled else { return }
        trust.took(try? got.get(), of: asked)
    }
}

/// An agent's tile: a 2 pt ink frame once picked; while a finger is on it, raised at once (the tap answers before the
/// scroll view decides it was not a drag).
private struct AgentTileStyle: ButtonStyle {
    let on: Bool
    @Environment(\.interfaceLook) private var look

    func makeBody(configuration: Configuration) -> some View {
        if look.isClassic {
            // A round tile on its own ground; the one chosen ringed in the accent.
            configuration.label
                .background(configuration.isPressed ? Theme.raised : Theme.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(on ? Theme.signal : Color.clear, lineWidth: 2))
                .contentShape(Rectangle())
        } else {
            configuration.label
                .background(configuration.isPressed ? Theme.raised : Color.clear)
                .overlay(Rectangle().strokeBorder(on || configuration.isPressed ? Theme.ink : Theme.line, lineWidth: on ? 2 : 1))
                .contentShape(Rectangle())
        }
    }
}
