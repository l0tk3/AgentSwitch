import AgentSwitchMacCore
import SwiftUI

/// 设置 › Storage (docs/files-v0.md §17, user #1031, #1034; storage-cleanup brief): what a node keeps — each room's
/// shared folder, its caches, what nobody owns any more — this Mac's or a paired node's, and what this Mac's app keeps
/// of its own. Said in the app's language (user #1752, lead #1759): each place by its key, no note under it; nothing
/// is read but sizes and names.
struct StorageSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var node: String
    /// `node`: the one shown first (the design preview's); empty: this Mac.
    init(node: String = "") { _node = State(initialValue: node) }

    var body: some View {
        VStack(spacing: 0) {
            if !model.nodes.nodes.isEmpty {
                HStack {
                    Picker("Node", selection: $node) {
                        Text("This Mac").tag("")
                        ForEach(model.nodes.nodes) { peer in
                            Text(peer.name + (peer.state == .online ? "" : " · Offline")).tag(peer.id)
                        }
                    }
                    .fixedSize()
                    Spacer()
                }.padding()
            }
            StorageView(node: node.isEmpty ? nil : node)
                .id(node)
        }
        .task { await model.nodes.refresh(model) }
    }
}

/// What this Mac's app keeps of its own (brief §3), counted and let go by the app.
enum MacKept: String, CaseIterable, Identifiable {
    /// Pictures fetched from other nodes' rooms, in memory.
    case pictures
    /// Copies fetched to preview and open (the Files column's, a room's), in the temporary folder.
    case copies

    var id: String { rawValue }

    func name(zh: Bool) -> String {
        switch self {
        case .pictures: zh ? "其他节点的群图片" : "Images from Other Nodes"
        case .copies: zh ? "预览副本" : "Preview Copies"
        }
    }

    /// The copies are walked off the main thread.
    @MainActor func measure() async -> (bytes: Int64, items: Int) {
        switch self {
        case .pictures: let p = RoomsModel.fetchedPictures; return (p.bytes, p.count)
        case .copies:
            // The folders in use (an open Files column's, a room's file fetched or shown) are claimed: left out.
            let c = await Task.detached(priority: .userInitiated) { MacFetchedCopies.measure() }.value
            return (c.bytes, c.files)
        }
    }

    /// What it freed.
    @MainActor func clear() async -> Int64 {
        switch self {
        case .pictures:
            let had = RoomsModel.fetchedPictures.bytes
            RoomsModel.forgetFetchedPictures()
            return had
        case .copies:
            return await Task.detached(priority: .userInitiated) { MacFetchedCopies.clear() }.value.bytes
        }
    }
}

struct StorageView: View {
    /// The node shown; nil: this Mac.
    let node: String?
    @Environment(AppModel.self) private var model
    @State private var report: StorageReport?
    @State private var problem: String?
    /// The service has no `/storage` (an older one).
    @State private var older = false
    @State private var loading = false
    @State private var clearing = false
    /// What the last clearing came to: `已释放 X`, and what could not go.
    @State private var said: [String] = []
    @State private var asking: Ask?
    @State private var room: StorageReport.Room?
    @State private var kept: [MacKept: (bytes: Int64, items: Int)] = [:]
    /// The design preview's: shown as given, nothing asked, nothing measured.
    var staged: StorageReport?
    var stagedKept: [MacKept: (bytes: Int64, items: Int)]?
    /// Chinese, or English (`AppLanguage`; the design preview's both).
    let zh: Bool

    init(node: String?, staged: StorageReport? = nil, stagedKept: [MacKept: (bytes: Int64, items: Int)]? = nil, said: [String] = [], zh: Bool = AppLanguage.chinese) {
        self.node = node
        self.zh = zh
        self.staged = staged
        self.stagedKept = stagedKept
        _said = State(initialValue: said)
    }

    private var client: DaemonClient { model.client(on: node) }

    enum Ask: Identifiable {
        case places([StorageReport.Place])
        case mac([MacKept])
        var id: String {
            switch self {
            case .places(let p): "p:" + p.map(\.key).joined(separator: ",")
            case .mac(let k): "m:" + k.map(\.rawValue).joined(separator: ",")
            }
        }
    }

    var body: some View {
        Form {
            if older {
                Section {
                    Text(StorageView.olderWords(thisMac: node == nil, zh: zh)).foregroundStyle(.secondary)
                }
            } else if let problem {
                Section { Text(problem).foregroundStyle(Color.failed) }
            }
            if !said.isEmpty {
                Section { ForEach(said, id: \.self) { Text($0) } }
            }
            if let report {
                Section {
                    if report.rooms.isEmpty {
                        Text(zh ? "没有群" : "No channels.").foregroundStyle(.secondary)
                    }
                    ForEach(report.roomsBySize) { r in
                        Button { room = r } label: {
                            LabeledContent {
                                HStack(spacing: 6) {
                                    Text(StorageWords.room(r, zh: zh)).monospacedDigit()
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                }
                            } label: { Text(r.name) }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    SectionLabel("Channels")
                }
                places("Caches", report.caches)
                places("Orphaned", report.orphans)
            } else if loading, !older {
                Section { HStack { ProgressView().controlSize(.small); Text(zh ? "正在统计…" : "Counting…").foregroundStyle(.secondary) } }
            }
            if node == nil { macSection }
        }
        .settingsForm()
        .disabled(clearing)
        .task {
            if let staged { report = staged; kept = stagedKept ?? [:]; return }
            await load()
        }
        .confirmationDialog(asking.map(question(for:))?.title ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), titleVisibility: .visible, presenting: asking) { ask in
            Button(goWord(for: ask), role: .destructive) { Task { await clear(ask) } }
        } message: { ask in
            Text(question(for: ask).message)
        }
        .sheet(item: $room) { r in
            RoomStorageSheet(client: client, room: r, zh: zh, changed: { Task { await load() } })
        }
    }

    // MARK: the service's places

    @ViewBuilder
    private func places(_ title: String, _ list: [StorageReport.Place]) -> some View {
        if !list.isEmpty {
            Section {
                ForEach(list) { place in
                    row(label: place.name(zh: zh), bytes: place.bytes, busy: place.busyWords(zh: zh),
                        empty: place.items == 0 && place.bytes == 0) { asking = .places([place]) }
                }
            } header: {
                HStack {
                    SectionLabel(title)
                    Spacer()
                    let open = list.filter { $0.busy == nil && ($0.items > 0 || $0.bytes > 0) }
                    Button("Clear All") { asking = .places(open) }.controlSize(.small).disabled(open.isEmpty)
                }
            }
        }
    }

    private func row(label: String, bytes: Int64, busy: String?, empty: Bool, clear: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                if let busy { Text(busy).font(.caption).foregroundStyle(Color.waiting) }
            }
            Spacer(minLength: 8)
            Text(FilesText.size(bytes, short: false)).monospacedDigit().foregroundStyle(.secondary)
            Button("Clear", action: clear).disabled(busy != nil || empty)
        }
    }

    // MARK: this Mac's own

    private var macSection: some View {
        Section {
            ForEach(MacKept.allCases) { k in
                let m = kept[k] ?? (0, 0)
                row(label: k.name(zh: zh), bytes: m.bytes, busy: nil, empty: m.items == 0 && m.bytes == 0) { asking = .mac([k]) }
            }
        } header: {
            HStack {
                SectionLabel("This Mac")
                Spacer()
                let open = MacKept.allCases.filter { (kept[$0]?.items ?? 0) > 0 || (kept[$0]?.bytes ?? 0) > 0 }
                Button("Clear All") { asking = .mac(open) }.controlSize(.small).disabled(open.isEmpty)
            }
        }
    }

    private func measureMac() async {
        var now: [MacKept: (bytes: Int64, items: Int)] = [:]
        for k in MacKept.allCases { now[k] = await k.measure() }
        kept = now
    }

    // MARK: asking, clearing

    private func question(for ask: Ask) -> (title: String, message: String) {
        switch ask {
        case .places(let p): StorageWords.clearQuestion(p, zh: zh)
        case .mac(let k):
            StorageView.macQuestion(k, bytes: FilesText.size(k.reduce(0) { $0 + (kept[$1]?.bytes ?? 0) }, short: false), zh: zh)
        }
    }

    /// `Move to Trash` when all that goes is the shared folders of deleted rooms.
    private func goWord(for ask: Ask) -> String {
        if case .places(let p) = ask, !p.isEmpty, p.allSatisfy({ $0.key == "room-folders" }) { return "Move to Trash" }
        return "Clear"
    }

    private func load() async {
        await measureMac()
        loading = true
        defer { loading = false }
        do {
            report = try await client.storage()
            problem = nil
            older = false
        } catch DaemonError.notSupported {
            older = true
        } catch {
            problem = (zh ? "读不到存储统计：" : "Could not read the storage figures: ") + error.localizedDescription
        }
    }

    private func clear(_ ask: Ask) async {
        clearing = true
        defer { clearing = false }
        switch ask {
        case .places(let places):
            do {
                let done = try await client.clearStorage(places.map(\.key))
                report = done.report
                let names = Dictionary(uniqueKeysWithValues: places.map { ($0.key, $0.name(zh: zh)) })
                said = [StorageWords.freed(done.freed, zh: zh)] + done.problems(names: names, zh: zh)
            } catch DaemonError.http(let status, let message) {
                // One clearing at a time: the second is refused with 409 (`clearing`).
                said = [status == 409 ? StorageWords.refused("clearing", zh: zh) ?? message : message]
            } catch {
                said = [(zh ? "没清理：" : "Not cleared: ") + error.localizedDescription]
            }
        case .mac(let kinds):
            var freed: Int64 = 0
            for k in kinds { freed += await k.clear() }
            await measureMac()
            said = [StorageWords.freed(freed, zh: zh)]
        }
    }

    static func olderWords(thisMac: Bool, zh: Bool) -> String {
        switch (thisMac, zh) {
        case (true, true): "这台 Mac 的服务没有存储统计，请先更新 AgentSwitch"
        case (true, false): "This Mac's service does not count its storage. Update AgentSwitch first."
        case (false, true): "那台节点需要更新到新版本，才能在这里查看和清理它的存储"
        case (false, false): "Update that node to see and clear its storage here."
        }
    }

    static func macQuestion(_ k: [MacKept], bytes: String, zh: Bool) -> (title: String, message: String) {
        zh ? (k.count == 1 ? "清理“\(k[0].name(zh: true))”？" : "清理这 \(k.count) 项？", "将释放约 \(bytes)，再用到时会重新取回")
           : (k.count == 1 ? "Clear \(k[0].name(zh: false))?" : "Clear These \(k.count) Items?", "About \(bytes) will be freed. They are fetched again when needed.")
    }
}

/// A room's shared folder (brief §1): its files, the largest pick made easy — `All Pictures`, `Older Than 30 Days` —
/// several deleted at once, each one's outcome shown.
struct RoomStorageSheet: View {
    let client: DaemonClient
    let room: StorageReport.Room
    let zh: Bool
    /// Something was deleted: the page measures again.
    let changed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var files: RoomFiles?
    /// Why the list could not be read (cleared when it is read again).
    @State private var problem: String?
    /// Why the last Delete failed: stays until the next Delete, whatever the list's reading does (review #1132).
    @State private var refused: String?
    @State private var picked: Set<String> = []
    @State private var asking = false
    @State private var working = false
    @State private var results: RoomFilesRemoved?
    /// The design preview's files, and what is picked: nothing asked.
    var staged: RoomFiles?
    var stagedPicked: Set<String> = []

    init(client: DaemonClient, room: StorageReport.Room, zh: Bool = AppLanguage.chinese, staged: RoomFiles? = nil, stagedPicked: Set<String> = [], changed: @escaping () -> Void) {
        self.client = client
        self.room = room
        self.zh = zh
        self.staged = staged
        self.stagedPicked = stagedPicked
        self.changed = changed
    }

    private var pickedBytes: Int64 { (files?.files ?? []).filter { picked.contains($0.path) }.reduce(0) { $0 + $1.size } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(room.name).font(.headline)
                Spacer()
                Button("All Pictures") { picked = StorageWords.pictures(files?.files ?? []) }.disabled(files == nil)
                Button("Older Than 30 Days") { picked = StorageWords.older(files?.files ?? []) }.disabled(files == nil)
            }
            if let refused { Text(refused).font(.caption).foregroundStyle(Color.failed) }
            if let problem { Text(problem).font(.caption).foregroundStyle(Color.failed) }
            List {
                ForEach(files?.files ?? []) { file in
                    Toggle(isOn: Binding(get: { picked.contains(file.path) }, set: { on in if on { picked.insert(file.path) } else { picked.remove(file.path) } })) {
                        HStack {
                            Text(file.path).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(file.date, format: .dateTime.year().month().day()).foregroundStyle(.secondary).monospacedDigit()
                            Text(FilesText.size(file.size, short: false)).foregroundStyle(.secondary).monospacedDigit().frame(minWidth: 70, alignment: .trailing)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                // review #1787: only some listed — deleting them does not bring older ones into this list; the quick
                // picks act on what it shows.
                if files?.more == true {
                    Text(zh ? "只列出了部分文件，快捷选择只作用于这些文件" : "Only some files are listed. Quick picks apply to this list.").font(.caption).foregroundStyle(.secondary)
                } else if files?.files.isEmpty == true {
                    Text(zh ? "共享文件夹是空的" : "The shared folder is empty.").foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 260)
            if let results {
                VStack(alignment: .leading, spacing: 2) {
                    Text(StorageWords.freed(results.freed, zh: zh)).font(.caption)
                    ForEach(results.results.filter { $0.error != nil }) { r in
                        Text(r.problem(zh: zh) ?? "").font(.caption).foregroundStyle(Color.failed)
                    }
                }
            }
            HStack {
                Text(picked.isEmpty ? "" : (zh ? "已选 \(picked.count) 个" : "\(picked.count) Selected") + " · \(FilesText.size(pickedBytes, short: false))").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Delete…", role: .destructive) { asking = true }.disabled(picked.isEmpty || working)
            }
        }
        .padding(16)
        .frame(width: 600, height: 480)
        .task {
            if let staged { files = staged; picked = stagedPicked; return }
            await load()
        }
        .confirmationDialog(StorageWords.removeQuestion(count: picked.count, bytes: pickedBytes, zh: zh).title, isPresented: $asking, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Task { await remove() } }
        } message: {
            Text(StorageWords.removeQuestion(count: picked.count, bytes: pickedBytes, zh: zh).message)
        }
    }

    private func load() async {
        do { files = try await client.roomFiles(room.id); problem = nil } catch { problem = (zh ? "读不到共享文件夹：" : "Could not read the shared folder: ") + error.localizedDescription }
        picked = picked.filter { p in files?.files.contains { $0.path == p } ?? false }
    }

    private func remove() async {
        working = true
        defer { working = false }
        refused = nil
        do {
            results = try await client.removeRoomFiles(Array(picked).sorted(), in: room.id)
            picked = []
            changed()
        } catch DaemonError.notSupported {
            refused = zh ? "那台节点需要更新到新版本，才能在这里删除群文件" : "Update that node to delete channel files here."
        } catch {
            refused = (zh ? "没删除：" : "Not deleted: ") + error.localizedDescription
        }
        await load()
    }
}

#if DEBUG
/// `-designPreview <dir> -designPreviewOnly storage`: the page and a room's sheet over made-up figures, in light and
/// dark — nothing asked of a service, nothing measured on this Mac.
@MainActor
enum StoragePreview {
    static let report = StorageReport(
        rooms: [.init(id: "r1", name: "AgentSwitch 开发组", bytes: 412_000_000, files: 318), .init(id: "r2", name: "lumen", bytes: 8_400_000, files: 12),
                .init(id: "r3", name: "周报", bytes: 0, files: 0)],
        places: [
            .init(key: "release-update", group: "cache", label: "下载的更新包", note: "安装完成后就用不到了；下次更新会重新下载", bytes: 182_000_000, items: 3, busy: "更新正在下载或等待安装"),
            .init(key: "kept-pictures", group: "cache", label: "会话图片的副本", note: "原图已经不在的旧会话，里面的图片会显示不出来", bytes: 64_300_000, items: 220),
            .init(key: "attachments", group: "orphan", label: "已结束终端收到的附件", note: "终端已经不在了，发给它的图片和文件没人再用", bytes: 23_100_000, items: 41),
            .init(key: "uploads", group: "orphan", label: "没发出去的上传", note: "选了文件但一天内没有发出去", bytes: 0, items: 0),
            .init(key: "terminal-files", group: "orphan", label: "已结束终端的设置文件", note: "终端已经不在了", bytes: 1_200_000, items: 57),
            .init(key: "room-folders", group: "orphan", label: "已删除群留下的共享文件夹", note: "移到废纸篓，需要时还能从那里找回", bytes: 96_000_000, items: 4),
        ])

    static func render(model: AppModel, into directory: URL) async throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let day: Int64 = 86_400_000
        let files = try JSONDecoder().decode(RoomFiles.self, from: Data("""
        {"folder":"/Users/you/Library/Application Support/AgentSwitch/room-files/r1","more":false,"files":[
         {"path":"pasted-20261214-131802.png","size":412000,"modifiedAt":\(now - day / 2)},
         {"path":"mac-files-1015-brief.md","size":3100,"modifiedAt":\(now - day)},
         {"path":"acp/opencode.md","size":18400,"modifiedAt":\(now - 18 * day)},
         {"path":"screens/onboarding.png","size":2300000,"modifiedAt":\(now - 41 * day)},
         {"path":"build-log.txt","size":96000,"modifiedAt":\(now - 52 * day)}]}
        """.utf8))
        let kept: [MacKept: (bytes: Int64, items: Int)] = [.pictures: (38_000_000, 24), .copies: (5_600_000, 7)]
        // What a clearing came to: two terminals' attachments kept, one folder the Trash would not take.
        let cleared = try JSONDecoder().decode(StorageCleared.self, from: Data(#"{"results":[{"key":"attachments","bytes":0,"items":0,"left":"x","held":[{"code":"no-copies","count":2}]},{"key":"room-folders","bytes":0,"items":0,"left":"y","held":[{"code":"trash","count":1}]}],"report":{"rooms":[],"places":[]}}"#.utf8))
        for (name, appearance, zh) in [("storage", NSAppearance(named: .darkAqua), false), ("storage-light", NSAppearance(named: .aqua), false), ("storage-zh", NSAppearance(named: .darkAqua), true)] {
            let said = [StorageWords.freed(24_300_000, zh: zh)] + cleared.problems(names: [:], zh: zh)
            try await DesignPreview.renderSheet(StorageView(node: nil, staged: report, stagedKept: kept, said: said, zh: zh).frame(width: 640, height: 900),
                                                model: model, appearance: appearance, to: directory.appendingPathComponent("\(name).png"))
            try await DesignPreview.renderSheet(RoomStorageSheet(client: DaemonClient(port: 1), room: report.rooms[0], zh: zh, staged: files,
                                                                 stagedPicked: StorageWords.older(files.files), changed: {}),
                                                model: model, appearance: appearance, to: directory.appendingPathComponent("\(name)-room.png"))
        }
        // Another node that has no /storage yet.
        try await DesignPreview.renderSheet(StorageOlderPreview().frame(width: 640, height: 200), model: model, appearance: NSAppearance(named: .darkAqua),
                                            to: directory.appendingPathComponent("storage-older.png"))
    }
}

/// The line an older node gets, as the page draws it.
private struct StorageOlderPreview: View {
    var body: some View {
        Form { Section { Text(StorageView.olderWords(thisMac: false, zh: false)).foregroundStyle(.secondary) } }.formStyle(.grouped)
    }
}
#endif
