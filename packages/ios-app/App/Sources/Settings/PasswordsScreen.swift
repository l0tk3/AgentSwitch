import AgentSwitchKit
import LocalAuthentication
import SwiftUI
import UniformTypeIdentifiers

// 设置 › Passwords (phone-passwords/brief.md; user #233-#235): the password book of the Mac the phone is connected to,
// as the Mac's Passwords window has it (PasswordsPage.swift). The list holds no secret; an entry's password, code and
// note are asked of the Mac (`reveal`) only after Face ID or the passcode, which is good on that entry's page for a
// minute and ends when the page is left or the app goes to the background; what was shown is hidden then too. A
// copied password or code is on this iPhone's clipboard alone, and gone from it after 60 s. Nothing of the book is
// written on the phone, logged, or shown anywhere else (no widget, no notification).

/// The list: searched by name, account, site and tag; `+` for a new one or a CSV.
struct PasswordsView: View {
    @Environment(AppModel.self) private var model
    /// The Mac this page was opened on: all it asks goes there (lead #4402).
    @State private var call: MacCall?
    @State private var entries: [PasswordEntry] = []
    @State private var loaded = false
    @State private var query = ""
    @State private var error: String?
    @State private var said: String?
    @State private var creating = false
    @State private var picking = false
    /// A CSV read and waiting for the user's yes: in memory only, dropped once sent or not.
    @State private var pendingCSV: PendingCSV?

    var body: some View {
        LookForm {
            if let error { Section { ErrorText(message: $error).id(error) } }
            if let said { Section { Text(said).font(.footnote).foregroundStyle(.secondary) } }
            let shown = PasswordSearch.filter(entries, query)
            if !shown.isEmpty {
                Section {
                    ForEach(shown) { e in
                        NavigationLink(value: SettingsRoute.password(e)) { PasswordListRow(entry: e) }
                    }
                } header: {
                    SectionLabel(entries.count == 1 ? "1 Item" : "\(entries.count) Items")
                }
            } else if loaded {
                Section {
                    Text(entries.isEmpty ? "密码本还是空的，点 + 新建一条，或导入浏览器导出的 CSV" : "没有找到「\(query)」")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .searchable(text: $query, prompt: "Search")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { PasswordsTitle(title: "Passwords") }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("New Password", systemImage: "plus") { creating = true }
                    Button("Import CSV…", systemImage: "square.and.arrow.down") { picking = true }
                } label: { LookGlyph(glyph: "+", symbol: "plus", size: 17, weight: .regular, scale: 1) }
                .accessibilityLabel("Add")
            }
        }
        .task { call = call ?? model.macCall; await load() }
        .refreshable { await load() }
        .sheet(isPresented: $creating) {
            PasswordEditor(draft: PasswordDraft(), call: call, reveal: nil) { _ in Task { await load() } }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.commaSeparatedText, .plainText]) { result in
            switch result {
            case .success(let url): read(url)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
        .confirmationDialog("导入「\(pendingCSV?.name ?? "")」？", isPresented: Binding(get: { pendingCSV != nil }, set: { if !$0 { pendingCSV = nil } }),
                            titleVisibility: .visible) {
            Button("Import") { if let csv = pendingCSV { pendingCSV = nil; Task { await send(csv.text) } } }
            Button("Cancel", role: .cancel) { pendingCSV = nil }
        } message: {
            Text("会把文件里的密码发到这台 Mac 的密码本；同名同账号的会被替换")
        }
    }

    private func load() async {
        guard let call else {
            #if DEBUG
            entries = DemoPasswords.entries; loaded = true
            #endif
            return
        }
        switch await call.ask({ try await $0.passwords() }) {
        case .success(let got)?: entries = got; loaded = true; error = nil
        case .failure(let failure)?: model.handle(failure, of: call); error = failure.localizedDescription
        case nil: break
        }
    }

    /// The file's text, held for the user's yes; a copy the system made for this app is removed at once.
    private func read(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
            if Self.isSystemCopy(url) { try? FileManager.default.removeItem(at: url) }
        }
        guard let data = try? Data(contentsOf: url), data.count <= 20_000_000,
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16), !text.isEmpty else {
            error = "读不了这个文件，或者它超过 20 MB、不是文本"
            return
        }
        pendingCSV = PendingCSV(name: url.lastPathComponent, text: text)
    }

    /// A file the system copied in for this app to read (its temporary folder, or an Inbox), not one the user keeps.
    private static func isSystemCopy(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().path
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        return path.hasPrefix(tmp + "/") || (path.hasPrefix(home + "/") && path.contains("/Inbox/"))
    }

    private func send(_ csv: String) async {
        guard let call else { return }
        switch await call.ask({ try await $0.importPasswords(csv: csv) }) {
        case .success(let r)?:
            said = "新增 \(r.added)、替换 \(r.replaced)、跳过 \(r.skipped)"
            await load()
        case .failure(let failure)?: model.handle(failure, of: call); error = failure.localizedDescription
        case nil: break
        }
    }
}

private struct PendingCSV: Equatable { let name: String; let text: String }

/// The page's title with the Mac it is of under it: a phone paired with several sees one book at a time.
private struct PasswordsTitle: View {
    let title: String
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.headline).lineLimit(1)
            if let mac = model.profile?.name { Text(mac).mono(11).foregroundStyle(.secondary).lineLimit(1) }
        }
    }
}

private struct PasswordListRow: View {
    let entry: PasswordEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.name).lineLimit(1)
            let under = [entry.account, entry.sites.first ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
            if !under.isEmpty { Text(under).mono(12).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
        }
    }
}

// MARK: - An entry

/// One entry: what the list knows shown as it is; its password, code and note as dots until shown.
struct PasswordDetailView: View {
    @State var entry: PasswordEntry
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    /// The Mac this page was opened on: all it asks goes there (lead #4402).
    @State private var call: MacCall?
    @State private var unlock = PasswordUnlock()
    @State private var secret: PasswordSecret?
    @State private var showing: Set<Field> = []
    @State private var said: String?
    @State private var error: String?
    @State private var editing = false
    @State private var confirmDelete = false
    @State private var busy = false
    /// Hides what was shown once the minute is over.
    @State private var expiry: Task<Void, Never>?

    enum Field: Hashable { case password, code, note }

    var body: some View {
        LookForm {
            if let error { Section { ErrorText(message: $error).id(error) } }
            Section {
                LabeledContent("Name") { Text(entry.name).foregroundStyle(.primary).textSelection(.enabled) }
                if !entry.sites.isEmpty {
                    LabeledContent("Website") {
                        Text(entry.sites.joined(separator: "\n")).multilineTextAlignment(.trailing).foregroundStyle(.primary).textSelection(.enabled)
                    }
                }
                LabeledContent("Account") {
                    HStack(spacing: Theme.Space.m) {
                        Text(entry.account.isEmpty ? "—" : entry.account).foregroundStyle(entry.account.isEmpty ? .secondary : .primary).lineLimit(1).textSelection(.enabled)
                        if !entry.account.isEmpty { action("Copy") { UIPasteboard.general.string = entry.account; said = "账号已复制" } }
                    }
                }
                if !entry.tags.isEmpty {
                    LabeledContent("Tags") { Text(entry.tags.joined(separator: ", ")).foregroundStyle(.primary) }
                }
            }
            Section {
                secretRow("Password", field: .password, hidden: String(repeating: "•", count: min(max(entry.length, 8), 20)), value: secret?.password, copy: true)
                if entry.hasTotp {
                    LabeledContent("Code") {
                        HStack(spacing: Theme.Space.m) {
                            if showing.contains(.code), let code = secret?.totp {
                                Text(PasswordSearch.spaced(code.code)).mono(15, weight: .medium).foregroundStyle(.primary)
                                Text("\(code.left)s").mono(12).monospacedDigit().foregroundStyle(code.left <= 5 ? Theme.waiting : .secondary)
                            } else {
                                Text("••• •••").mono(15).foregroundStyle(.secondary)
                            }
                            action(showing.contains(.code) ? "Hide" : "Show") { toggle(.code) }
                            action("Copy") { copy(.code) }
                        }
                    }
                }
                if entry.hasNote { secretRow("Note", field: .note, hidden: "••••••", value: secret?.note, copy: false) }
            } footer: {
                if let said { Text(said) }
            }
            Section {
                Button("Edit") { editing = true }.disabled(busy)
                Button("Delete", role: .destructive) { confirmDelete = true }.disabled(busy)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .principal) { PasswordsTitle(title: entry.name) } }
        .confirmationDialog("删除「\(entry.name)」？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Task { await remove() } }
        } message: { Text("删除后无法恢复") }
        .sheet(isPresented: $editing) {
            PasswordEditor(draft: PasswordDraft(editing: entry), call: call, reveal: { await fetch("显示原来的密码") }) { saved in entry = saved; forget() }
        }
        .onAppear { call = call ?? model.macCall }
        // The code's countdown; at 0 a new one is asked while the minute lasts, else it is hidden.
        .task(id: showing.contains(.code)) {
            while showing.contains(.code), !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let code = secret?.totp, showing.contains(.code) else { break }
                if code.left > 1 {
                    secret = PasswordSecret(password: secret!.password, note: secret!.note, totp: .init(code: code.code, left: code.left - 1))
                } else if unlock.isValid() {
                    await refresh()
                } else {
                    showing.remove(.code)
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .background { forget() } }
        .onDisappear { forget() }
        #if DEBUG
        .task {
            if let demo = DemoPasswords.shownOnOpen { secret = demo; showing = [.password, .code, .note]; unlock.proved() }
            if DemoPasswords.editOnOpen { editing = true }
        }
        #endif
    }

    /// Dots beside the label; shown, the value on a line of its own under it, as long as it is.
    private func secretRow(_ label: String, field: Field, hidden: String, value: String?, copy: Bool) -> some View {
        let shown = showing.contains(field) ? value : nil
        return VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.m) {
                Text(label)
                Spacer(minLength: Theme.Space.s)
                if shown == nil { Text(hidden).mono(14).foregroundStyle(.secondary).lineLimit(1) }
                action(shown == nil ? "Show" : "Hide") { toggle(field) }
                if copy { action("Copy") { self.copy(.password) } }
            }
            if let shown {
                Text(shown).mono(14).foregroundStyle(.primary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func action(_ word: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { Text(word).font(.subheadline.weight(.medium)) }
            .buttonStyle(.borderless).foregroundStyle(Color.accentColor).disabled(busy)
    }

    private func toggle(_ field: Field) {
        if showing.contains(field) { showing.remove(field); return }
        Task {
            guard await fetch(field == .password ? "显示密码" : field == .code ? "显示两步验证码" : "显示备注") != nil else { return }
            showing.insert(field)
        }
    }

    private func copy(_ field: Field) {
        Task {
            guard let s = await fetch(field == .code ? "复制两步验证码" : "复制密码", fresh: field == .code) else { return }
            guard let text = field == .code ? s.totp?.code : s.password else { return }
            SecretClipboard.copy(text)
            said = (field == .code ? "验证码" : "密码") + "已复制，60 秒后从剪贴板清掉"
        }
    }

    /// Face ID or the passcode (not again within the minute), then the entry's secrets from the Mac.
    /// `fresh`: asked again even when held (a code that is about to change).
    private func fetch(_ why: String, fresh: Bool = false) async -> PasswordSecret? {
        if !unlock.isValid() {
            guard await PasswordProof.prove(why) else { return nil }
            unlock.proved()
            expiry?.cancel()
            expiry = Task {
                try? await Task.sleep(for: .seconds(PasswordUnlock.grace))
                if !Task.isCancelled { forget() }
            }
        }
        if let secret, !fresh { return secret }
        await refresh()
        // Another Mac chosen while it was asked: nothing of the one before is shown or copied.
        return call.map(\.isNow) ?? true ? secret : nil
    }

    private func refresh() async {
        guard let call else {
            #if DEBUG
            secret = DemoPasswords.secret
            #endif
            return
        }
        busy = true
        defer { busy = false }
        let id = entry.id
        switch await call.ask({ try await $0.revealPassword(id) }) {
        case .success(let got)?: secret = got
        case .failure(let failure)?: model.handle(failure, of: call); error = failure.localizedDescription; showing = []
        case nil: forget()
        }
    }

    /// The minute over, the page left or the app in the background: nothing shown, nothing held, Face ID asked again.
    private func forget() {
        expiry?.cancel(); expiry = nil
        unlock.forget()
        secret = nil
        showing = []
    }

    private func remove() async {
        guard let call else { dismiss(); return }
        busy = true
        defer { busy = false }
        let id = entry.id
        switch await call.ask({ try await $0.deletePassword(id) }) {
        case .success?: dismiss()
        case .failure(let failure)?: model.handle(failure, of: call); error = failure.localizedDescription
        case nil: break
        }
    }
}

// MARK: - New, or Edit

/// The form: an entry's password, 2FA key and note left empty are left as they were (or, once its own are shown in it,
/// left as they are); `Generate` asks the Mac for a new password.
private struct PasswordEditor: View {
    @State var draft: PasswordDraft
    /// The Mac of the page it was opened from: what is typed here goes to that one.
    let call: MacCall?
    /// The entry's own secrets, after Face ID; nil for a new one.
    let reveal: (() async -> PasswordSecret?)?
    let saved: (PasswordEntry) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var plain = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            LookForm {
                if let error { Section { ErrorText(message: $error).id(error) } }
                Section {
                    TextField("Name", text: $draft.name, prompt: Text("Example"))
                    TextField("Account", text: $draft.account, prompt: Text("demo@example.com"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.emailAddress)
                }
                Section {
                    ForEach(draft.sites.indices, id: \.self) { i in
                        TextField("Website", text: $draft.sites[i], prompt: Text("example.com"))
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    }
                    .onDelete { draft.sites.remove(atOffsets: $0); if draft.sites.isEmpty { draft.sites = [""] } }
                    Button("Add Website") { draft.sites.append("") }
                } header: { SectionLabel("Websites") }
                Section {
                    HStack(spacing: Theme.Space.m) {
                        Group {
                            if plain { TextField("Password", text: $draft.password, prompt: Text(draft.isNew ? "Password" : "Unchanged")) }
                            else { SecureField("Password", text: $draft.password, prompt: Text(draft.isNew ? "Password" : "Unchanged")) }
                        }
                        .font(.system(.body, design: .monospaced)).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Generate") { Task { await generate() } }.buttonStyle(.borderless).disabled(busy)
                    }
                    if let reveal, draft.shownPassword == nil {
                        Button("Show Current Password") {
                            Task { if let s = await reveal() { draft.fill(with: s); plain = true } }
                        }
                    }
                    SecureField("Code Key", text: $draft.totp, prompt: Text(draft.isNew ? "Code Key (Optional)" : "Code Key (Unchanged)"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Note", text: $draft.note, prompt: Text(draft.isNew || draft.shownNote != nil ? "Note (Optional)" : "Note (Unchanged)"), axis: .vertical)
                        .lineLimit(1...6)
                } header: { SectionLabel("Password") }
                Section {
                    TextField("Tags", text: $draft.tags, prompt: Text("work, personal"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { SectionLabel("Tags") }
            }
            .navigationTitle(draft.isNew ? "New Password" : "Edit Password")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }.disabled(busy || !draft.canSave)
                }
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private func generate() async {
        guard let call else {
            #if DEBUG
            draft.password = "Demo-9fK2#xLq7!wPz4"; plain = true
            #endif
            return
        }
        switch await call.ask({ try await $0.generatePassword() }) {
        case .success(let made)?: draft.password = made; plain = true
        case .failure(let failure)?: model.handle(failure, of: call); error = failure.localizedDescription
        case nil: break
        }
    }

    private func save() async {
        guard let call else { dismiss(); return }
        busy = true
        defer { busy = false }
        let (id, change) = (draft.original?.id, draft.change)
        switch await call.ask({ api in if let id { try await api.updatePassword(id, change) } else { try await api.addPassword(change) } }) {
        case .success(let entry)?: saved(entry); dismiss()
        case .failure(let failure)?: model.handle(failure, of: call); error = failure.localizedDescription
        case nil: break
        }
    }
}

// MARK: - Face ID and the clipboard

enum PasswordProof {
    /// Face ID (or Touch ID), falling back to the passcode. The sample screens ask nothing.
    @MainActor static func prove(_ why: String) async -> Bool {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "uiDemo") { return true }
        #endif
        return (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: why)) ?? false
    }
}

enum SecretClipboard {
    static let lasts: TimeInterval = 60

    /// On this iPhone's clipboard alone (not Handoff's), and gone from it after a minute — the system clears only this
    /// item, so whatever was copied after it stays.
    static func copy(_ text: String) {
        UIPasteboard.general.setItems([[UTType.plainText.identifier: text]],
                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(lasts)])
    }
}
