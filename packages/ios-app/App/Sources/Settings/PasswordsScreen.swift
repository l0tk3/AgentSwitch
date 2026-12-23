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

/// A standalone modal sheet presenting the global or room-scoped password book (from Terminals bar or Room `⋯` menu, #5045).
struct PasswordsSheet: View {
    var room: String? = nil
    var roomName: String? = nil

    var body: some View {
        NavigationStack {
            PasswordsView(room: room, roomName: roomName, inSheet: true)
                .navigationDestination(for: PasswordEntry.self) { PasswordDetailView(entry: $0) }
        }
    }
}

/// The list: searched by name, account, site and tag; `+` for a new one, import or export.
struct PasswordsView: View {
    var room: String? = nil
    var roomName: String? = nil
    var inSheet: Bool = false
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// The Mac this page was opened on: all it asks goes there (lead #4402).
    @State private var call: MacCall?
    @State private var entries: [PasswordEntry] = []
    @State private var loaded = false
    @State private var query = ""
    @State private var error: String?
    @State private var said: String?
    @State private var busy = false
    @State private var creating = false
    @State private var importKind: ImportKind?
    /// A CSV read and waiting for the user's yes: in memory only, dropped once sent or not.
    @State private var pendingCSV: PendingCSV?
    /// An encrypted book read and waiting for its decryption passphrase: in memory only.
    @State private var pendingSealed: PendingSealed?
    /// Plaintext CSV export risk confirmation.
    @State private var confirmExportCSV = false
    /// Passphrase prompt for encrypted export.
    @State private var askingExportPassphrase = false
    /// Temporary exported file (with `NSFileProtectionComplete`) while the share sheet is up; removed on close.
    @State private var exportedFile: ExportedBook?

    private enum ImportKind { case csv, sealed }
    private var pageTitle: String { roomName.map { "Passwords · \($0)" } ?? "Passwords" }

    var body: some View {
        LookForm {
            if let error { Section { ErrorText(message: $error).id(error) } }
            if let said { Section { Text(said).font(.footnote).foregroundStyle(.secondary) } }
            let shown = PasswordSearch.filter(entries, query)
            if !shown.isEmpty {
                Section {
                    ForEach(shown) { e in
                        if inSheet {
                            NavigationLink(value: e) { PasswordListRow(entry: e) }
                        } else {
                            NavigationLink(value: SettingsRoute.password(e)) { PasswordListRow(entry: e) }
                        }
                    }
                } header: {
                    SectionLabel(entries.count == 1 ? "1 Item" : "\(entries.count) Items")
                }
            } else if loaded {
                Section {
                    Text(entries.isEmpty
                         ? (room != nil ? "这个房间的密码本还是空的，点 + 新建一条，或导入密码本" : "密码本还是空的，点 + 新建一条，或导入浏览器导出的 CSV / 加密密码本")
                         : "没有找到「\(query)」")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .searchable(text: $query, prompt: "Search")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if inSheet {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            ToolbarItem(placement: .principal) { PasswordsTitle(title: pageTitle) }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("New Password", systemImage: "plus") { creating = true }
                    Button("Import CSV…", systemImage: "square.and.arrow.down") { importKind = .csv }
                    Button("Import Encrypted…", systemImage: "lock.doc") { importKind = .sealed }
                    Section {
                        Button("Export CSV…", systemImage: "square.and.arrow.up") { confirmExportCSV = true }.disabled(entries.isEmpty || busy)
                        Button("Export Encrypted…", systemImage: "lock.shield") { askingExportPassphrase = true }.disabled(entries.isEmpty || busy)
                    }
                } label: { LookGlyph(glyph: "+", symbol: "plus", size: 17, weight: .regular, scale: 1) }
                .disabled(busy)
                .accessibilityLabel("Add")
            }
        }
        .task { call = call ?? model.macCall; await load() }
        .refreshable { await load() }
        .onDisappear { endExport() }
        .sheet(isPresented: $creating) {
            PasswordEditor(draft: PasswordDraft(), room: room, call: call, reveal: nil) { _ in Task { await load() } }
        }
        .sheet(isPresented: $askingExportPassphrase) {
            PassphraseSheet(title: "Export Encrypted",
                            message: "给导出的密码本设一个口令，在另一个节点导入时要输入它；忘了就打不开，AgentSwitch 不保存口令",
                            action: "Export", confirm: true) { passphrase in
                Task { await exportBook(sealed: true, passphrase: passphrase) }
            }
            .followsLook()
        }
        .sheet(item: $pendingSealed) { sealed in
            PassphraseSheet(title: "Import Encrypted",
                            message: "输入口令解密「\(sealed.name)」并导入到这台 Mac 的密码本；同名同账号的会被替换",
                            action: "Import", confirm: false) { passphrase in
                Task { await sendSealed(sealed.data, passphrase: passphrase) }
            }
            .followsLook()
        }
        .sheet(item: $exportedFile, onDismiss: endExport) { book in
            ActivitySheet(items: [book.file]) { endExport() }
        }
        .fileImporter(isPresented: Binding(get: { importKind != nil }, set: { if !$0 { importKind = nil } }),
                      allowedContentTypes: importKind == .csv ? [.commaSeparatedText, .plainText] : [.data, .item]) { result in
            let kind = importKind
            importKind = nil
            switch result {
            case .success(let url):
                if kind == .sealed { readSealed(url) } else { read(url) }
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
        .confirmationDialog("导出为明文 CSV？", isPresented: $confirmExportCSV, titleVisibility: .visible) {
            Button("Export CSV", role: .destructive) { Task { await exportBook(sealed: false, passphrase: nil) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("CSV 里的密码是明文，任何拿到文件的人都能直接看到，导入别处后请立刻删掉。")
        }
    }

    private func load() async {
        guard let call else {
            #if DEBUG
            entries = DemoPasswords.entries; loaded = true
            #endif
            return
        }
        let room = room
        switch await call.ask({ try await $0.passwords(room: room) }) {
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

    /// An encrypted `.agentswitch-passwords` file held in memory for its passphrase; a system copy is removed at once.
    private func readSealed(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
            if Self.isSystemCopy(url) { try? FileManager.default.removeItem(at: url) }
        }
        guard let data = try? Data(contentsOf: url), !data.isEmpty, data.count <= 20_000_000 else {
            error = "读不了这个文件，或者它超过 20 MB"
            return
        }
        pendingSealed = PendingSealed(name: url.lastPathComponent, data: data)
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
        busy = true
        defer { busy = false }
        let room = room
        switch await call.ask({ try await $0.importPasswords(csv: csv, room: room) }) {
        case .success(let r)?:
            said = "新增 \(r.added)、替换 \(r.replaced)、跳过 \(r.skipped)"
            await load()
        case .failure(let failure)?: model.handle(failure, of: call); error = failure.localizedDescription
        case nil: break
        }
    }

    private func sendSealed(_ data: Data, passphrase: String) async {
        guard let call else { return }
        busy = true
        defer { busy = false }
        let room = room
        switch await call.ask({ try await $0.importPasswords(sealed: data, passphrase: passphrase, room: room) }) {
        case .success(let r)?:
            error = nil
            said = "新增 \(r.added)、替换 \(r.replaced)、跳过 \(r.skipped)"
            await load()
        case .failure(let failure)?: model.handle(failure, of: call); error = failure.localizedDescription
        case nil: break
        }
    }

    /// Export global or room book: ALWAYS requires fresh biometric authentication (never reuses 60s grace) and protects
    /// the temporary file with `NSFileProtectionComplete`, deleting it as soon as sharing finishes (#5045).
    private func exportBook(sealed: Bool, passphrase: String?) async {
        guard let call else { return }
        guard await PasswordProof.prove(sealed ? "导出加密的密码本" : "把密码本导出成明文 CSV") else { return }
        busy = true
        defer { busy = false }
        let room = room
        switch await call.ask({ try await $0.exportPasswords(sealed: sealed, passphrase: passphrase, room: room) }) {
        case .success(let out)?:
            endExport()
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("as-pw-\(UUID().uuidString)", isDirectory: true)
            let safeName = (out.name as NSString).lastPathComponent
            let fileURL = dir.appendingPathComponent(safeName.isEmpty ? (sealed ? "AgentSwitch Passwords.\(PasswordExport.sealedExtension)" : "AgentSwitch Passwords.csv") : safeName)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
                try out.data.write(to: fileURL, options: [.atomic, .completeFileProtection])
                error = nil
                said = sealed ? "已导出 \(out.count) 条，加密保存。" : "已导出 \(out.count) 条。这个 CSV 是明文，导入别处之后把它删掉。"
                exportedFile = ExportedBook(dir: dir, file: fileURL)
            } catch {
                try? FileManager.default.removeItem(at: dir)
                self.error = error.localizedDescription
            }
        case .failure(let failure)?: model.handle(failure, of: call); error = failure.localizedDescription
        case nil: break
        }
    }

    private func endExport() {
        if let dir = exportedFile?.dir { try? FileManager.default.removeItem(at: dir) }
        exportedFile = nil
    }
}

private struct PendingCSV: Equatable { let name: String; let text: String }
private struct PendingSealed: Identifiable { let id = UUID(); let name: String; let data: Data }
private struct ExportedBook: Identifiable { let id = UUID(); let dir: URL; let file: URL }

/// Passphrase sheet for encrypted password export (confirmed twice, >=8 chars) or encrypted import (#5045).
private struct PassphraseSheet: View {
    let title: String
    let message: String
    let action: String
    let confirm: Bool
    let done: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var first = ""
    @State private var second = ""
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            LookForm {
                Section {
                    SecureField("口令（至少 \(Passphrase.minimum) 位）", text: $first)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    if confirm {
                        SecureField("再输一遍口令", text: $second)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    if let problem { Text(problem).font(.footnote).foregroundStyle(Theme.failed) }
                } footer: {
                    Text(message)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(action) { submit() } }
            }
        }
        .onChange(of: first) { problem = nil }
        .onChange(of: second) { problem = nil }
    }

    private func submit() {
        if let why = Passphrase.problem(first, again: confirm ? second : nil) {
            problem = why
            return
        }
        let chosen = first
        first = ""; second = ""
        dismiss()
        done(chosen)
    }
}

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
    var room: String? = nil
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
        let (id, change, room) = (draft.original?.id, draft.change, room)
        switch await call.ask({ api in if let id { try await api.updatePassword(id, change) } else { try await api.addPassword(change, room: room) } }) {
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
