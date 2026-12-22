import AgentSwitchKit
import QuickLook
import SwiftUI

// A room's work (docs/chatroom-v0.md §9), over its page as the pinned notes are: the board of its topics with a status
// (user #837: no tasks, only topics), the shared folder members hand each other files in, and — on a member's row and
// card — which files it says it is changing.

/// What a topic's status can be changed to, and to whom it can be given, as menus (the board's rows, a topic's page).
enum RoomStatusMenus {
    static let order: [RoomTaskState] = [.todo, .doing, .blocked, .done]

    static func word(_ state: RoomTaskState) -> String { RoomTopicStatus(n: 0, title: "", state: state).says }

    /// Who may be given one: nobody, the user, the sessions sitting in the room.
    static func owners(_ detail: RoomDetail) -> [String] { [RoomSeat.you] + detail.sessions.map(\.handle) }

    static func ownerWord(_ handle: String?) -> String {
        guard let handle else { return "没人负责" }
        return handle == RoomSeat.you ? RoomSeat.youWord : "@" + handle
    }
}

/// The board (user #837): the room's topics with a status, by state — to do, doing, stuck, done — each with whose it
/// is and what it is stuck on; one tapped opens its topic. A new one is begun at the top: its words, whose it is.
struct RoomBoardSheet: View {
    let model: RoomPageModel
    /// A topic opened on its page, the sheet gone first.
    var openTopic: (Int) -> Void = { _ in }
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var owner: String?
    @State private var adding = false
    @State private var dropping: RoomTask?

    var body: some View {
        let detail = model.detail
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let detail { add(detail) }
                    if let error = model.error {
                        Text(error).font(.footnote).foregroundStyle(Theme.failed).padding(.horizontal, Theme.Space.l).padding(.top, Theme.Space.s)
                    }
                    if let detail {
                        if detail.tasks.isEmpty {
                            Text("还没有带状态的话题。在上面写一件要做的事；或者打开一个话题，点「设状态」。").font(.subheadline).foregroundStyle(.secondary).padding(Theme.Space.l)
                        }
                        ForEach(RoomStatusMenus.order, id: \.self) { state in
                            let items = detail.board(state)
                            if !items.isEmpty {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    PixelDot(color: RoomStatusTag.colour(state), size: 7)
                                    SectionLabel(RoomStatusMenus.word(state))
                                    Spacer(minLength: 6)
                                    Text("\(items.count)").mono(11.5).foregroundStyle(Theme.inkDim)
                                }
                                .padding(.horizontal, Theme.Space.l).padding(.top, Theme.Space.l).padding(.bottom, 6)
                                ForEach(items) { task in
                                    RoomBoardRow(task: task, detail: detail, toggle: { set(task, state: task.state == .done ? .todo : .done) },
                                                 open: task.topic.map { n in { dismiss(); openTopic(n) } }) { actions(task, in: detail) }
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, Theme.Space.l)
            }
            .scrollDismissesKeyboard(.interactively)
            .background { Theme.base.ignoresSafeArea() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text("Board").font(.headline)
                        Text("带状态的话题，按状态排").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { if look.isClassic { Text("Done") } else { Text("Done").mono(15) } }
                        .tint(look.isClassic ? Theme.signal : Theme.ink)
                }
            }
            .confirmationDialog("去掉「\(dropping?.title ?? "")」的状态？", isPresented: Binding(get: { dropping != nil }, set: { if !$0 { dropping = nil } }), titleVisibility: .visible, presenting: dropping) { task in
                Button("去掉状态", role: .destructive) { Task { await model.run(app.api) { try await $0.deleteRoomTask(task.n, in: model.id) } } }
            } message: { _ in
                Text("它会从看板上拿掉；话题本身和里面的消息都还在。")
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// A new topic with a status: what is to be done, and whose it is.
    private func add(_ detail: RoomDetail) -> some View {
        let empty = title.trimmingCharacters(in: .whitespaces).isEmpty
        return HStack(spacing: 8) {
            TextField("新话题：要做的事", text: $title)
                .font(.system(size: 15))
                .submitLabel(.done)
                .onSubmit { Task { await add() } }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(Theme.raised.opacity(look.isClassic ? 0.8 : 1), in: RoundedRectangle(cornerRadius: look.isClassic ? 9 : 0, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: look.isClassic ? 9 : 0, style: .continuous).strokeBorder(Theme.line, lineWidth: look.isClassic ? 0 : 1))
            Menu {
                Button("没人负责") { owner = nil }
                ForEach(RoomStatusMenus.owners(detail), id: \.self) { h in Button(RoomStatusMenus.ownerWord(h)) { owner = h } }
            } label: {
                HStack(spacing: 4) {
                    Text(RoomStatusMenus.ownerWord(owner)).lineLimit(1)
                    LookGlyph(icon: .chevronDown, symbol: "chevron.down", size: 9, weight: .bold, tier: .micro)
                }
                .font(.system(size: 13.5, design: look.isClassic ? .default : .monospaced))
                .foregroundStyle(Theme.signal)
                .fixedSize()
            }
            Button { Task { await add() } } label: {
                if adding { PixelSpinner(color: Theme.signal, classicSmall: true) } else { Text("Add").font(.system(size: 14.5, weight: .semibold, design: look.isClassic ? .default : .monospaced)) }
            }
            .buttonStyle(.plain)
            .foregroundStyle(empty ? Theme.inkDim : Theme.signal)
            .disabled(empty || adding)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.top, Theme.Space.m)
    }

    private func add() async {
        let words = title.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty, !adding else { return }
        adding = true
        defer { adding = false }
        if await model.run(app.api, { try await $0.addRoomTask(model.id, title: words, owner: owner) }) { title = "" }
    }

    private func set(_ task: RoomTask, state: RoomTaskState) {
        guard state != task.state else { return }
        Task { await model.run(app.api) { try await $0.setRoomTask(task.n, in: model.id, state: state) } }
    }

    private func owner(_ task: RoomTask, _ owner: RoomTaskOwner) {
        guard owner != task.owner.map(RoomTaskOwner.seat) else { return }
        Task { await model.run(app.api) { try await $0.setRoomTask(task.n, in: model.id, owner: owner) } }
    }

    @ViewBuilder private func actions(_ task: RoomTask, in detail: RoomDetail) -> some View {
        if let n = task.topic { Button("打开话题", systemImage: "bubble.left.and.text.bubble.right") { dismiss(); openTopic(n) } }
        Menu {
            ForEach(RoomStatusMenus.order, id: \.self) { state in
                Button { set(task, state: state) } label: {
                    if task.state == state { Label(RoomStatusMenus.word(state), systemImage: "checkmark") } else { Text(RoomStatusMenus.word(state)) }
                }
            }
        } label: { Label("状态", systemImage: "circle.lefthalf.filled") }
        Menu {
            Button { owner(task, .nobody) } label: { if task.owner == nil { Label("没人负责", systemImage: "checkmark") } else { Text("没人负责") } }
            ForEach(RoomStatusMenus.owners(detail), id: \.self) { h in
                Button { owner(task, .seat(h)) } label: {
                    if task.owner == h { Label(RoomStatusMenus.ownerWord(h), systemImage: "checkmark") } else { Text(RoomStatusMenus.ownerWord(h)) }
                }
            }
        } label: { Label("负责", systemImage: "person") }
        Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = task.title }
        Section { Button("去掉状态…", systemImage: "minus.circle", role: .destructive) { dropping = task } }
    }
}

/// One topic of the board: a box that ticks it done (or to do again), its title, whose it is, what it is stuck on, how
/// many replies its topic has.
private struct RoomBoardRow<Actions: View>: View {
    let task: RoomTask
    let detail: RoomDetail
    let toggle: () -> Void
    /// Its topic opened; nil when it has none.
    let open: (() -> Void)?
    @ViewBuilder let actions: () -> Actions
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let done = task.state == .done
        HStack(alignment: .top, spacing: 10) {
            Button(action: toggle) { box }
                .buttonStyle(.plain)
                .accessibilityLabel(done ? "标为待办" : "标为完成")
            Button { open?() } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(task.title).font(.system(size: 15)).foregroundStyle(done ? Theme.secondaryInk : Theme.ink)
                        .strikethrough(done, color: Theme.inkDim)
                        .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    if task.state == .blocked, let note = task.note, !note.isEmpty {
                        Text(note).font(.system(size: 12.5)).foregroundStyle(Theme.waiting).lineLimit(3)
                    } else if done, let note = task.note, !note.isEmpty {
                        Text(note).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(2)
                    }
                    HStack(spacing: 6) {
                        if let owner = task.owner {
                            RoomFaceView(seat: detail.seat(owner), handle: owner, side: 16)
                            Text(RoomStatusMenus.ownerWord(owner)).foregroundStyle(Theme.secondaryInk)
                        } else {
                            Text("没人负责").foregroundStyle(Theme.inkDim)
                        }
                        if let n = task.topic, let replies = detail.topics[n]?.replies, replies > 0 {
                            Text("· \(RoomTopicWords.replies(replies))").foregroundStyle(Theme.inkDim)
                            if detail.topics[n]?.news == true { PixelDot(color: Theme.signal, size: 6) }
                        }
                        Spacer(minLength: 0)
                        Text(Date(timeIntervalSince1970: TimeInterval(task.updatedAt) / 1000).relative).foregroundStyle(Theme.inkDim)
                    }
                    .mono(11.5).lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(open == nil)
            Menu { actions() } label: {
                LookGlyph(glyph: "⋯", symbol: "ellipsis", size: 17, weight: .regular, scale: 0.9)
                    .foregroundStyle(Theme.secondaryInk).frame(width: 30, height: 26).contentShape(Rectangle())
            }
            .accessibilityLabel("More")
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) { HairRule().padding(.leading, look.isClassic ? 46 : 0) }
        .contentShape(Rectangle())
        .contextMenu { actions() }
    }

    /// Empty while it is to do, half while it is being done, a warning while stuck, ticked when done.
    @ViewBuilder private var box: some View {
        if look.isClassic {
            Image(systemName: task.state == .done ? "checkmark.circle.fill" : task.state == .blocked ? "exclamationmark.triangle.fill" : task.state == .doing ? "circle.lefthalf.filled" : "circle")
                .font(.system(size: 20)).foregroundStyle(task.state == .done ? Theme.done : task.state == .blocked ? Theme.waiting : task.state == .doing ? Theme.busy : Theme.inkDim)
        } else {
            Text(task.state == .done ? "[x]" : task.state == .blocked ? "[!]" : task.state == .doing ? "[~]" : "[ ]")
                .font(.system(size: 14, design: .monospaced)).foregroundStyle(task.state == .todo ? Theme.inkDim : task.state == .blocked ? Theme.waiting : Theme.ink)
                .padding(.top, 1)
        }
    }
}

/// The room's shared folder: where it is on the Mac and what is in it, the newest first. A tap on a file opens it
/// whole with the system's Quick Look, as a file a message came with is opened; `Show in Files` shows the folder it
/// is in on the Files page.
struct RoomFilesSheet: View {
    /// The Mac the room is on.
    let mac: String?
    let room: String
    /// Where the folder is, as the room said it; what the listing says comes in its place.
    let folder: String
    /// A file by where it is on the Mac (`Show in Files`): the sheet closes and the Files page shows it.
    let open: (String) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @Environment(\.dismiss) private var dismiss
    @State private var files: RoomFiles?
    @State private var error: String?
    @State private var preview: URL?
    /// A Markdown file tapped: shown rendered (user #1764).
    @State private var markdown: RoomMarkdownOpen?
    /// The file being fetched for the viewer, by where it is under the folder.
    @State private var opening: String?

    private var place: String { files.map(\.folder).flatMap { $0.isEmpty ? nil : $0 } ?? folder }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !place.isEmpty {
                        SectionLabel("Shared Folder").padding(.horizontal, Theme.Space.l).padding(.top, Theme.Space.l).padding(.bottom, 6)
                        Text(app.files.home.map { MacPath.short(place, home: $0) } ?? MacPath.tilde(place))
                            .code(12).foregroundStyle(Theme.ink).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, Theme.Space.l).padding(.bottom, 10)
                            .contextMenu { Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = place } }
                        HairRule()
                    }
                    if let error { Text(error).font(.footnote).foregroundStyle(Theme.failed).padding(.horizontal, Theme.Space.l).padding(.top, Theme.Space.m) }
                    if let files {
                        if files.files.isEmpty {
                            Text("共享文件夹里还没有文件。成员把要交给别人的文件（报告、截图、补丁）放在这里。").font(.subheadline).foregroundStyle(.secondary).padding(Theme.Space.l)
                        }
                        ForEach(files.files) { file in
                            Button { show(file, in: files.folder) } label: { row(file) }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("Open Preview", systemImage: "eye") { show(file, in: files.folder) }
                                    Button("Show in Files", systemImage: "folder") { dismiss(); open(RoomFiles.whole(file.path, in: files.folder)) }
                                    Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = RoomFiles.whole(file.path, in: files.folder) }
                                }
                        }
                        if files.more {
                            Text("文件很多，这里只列出一部分。").font(.footnote).foregroundStyle(.secondary).padding(Theme.Space.l)
                        }
                    } else if error == nil {
                        HStack(spacing: 8) { BrailleSpinner(color: Theme.secondaryInk); Text("Loading").mono(12).foregroundStyle(.secondary) }.padding(Theme.Space.l)
                    }
                }
                .padding(.bottom, Theme.Space.l)
            }
            .background { Theme.base.ignoresSafeArea() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { Text("Files").font(.headline) }
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { if look.isClassic { Text("Done") } else { Text("Done").mono(15) } }
                        .tint(look.isClassic ? Theme.signal : Theme.ink)
                }
            }
            .refreshable { await load() }
            .quickLookPreview($preview)
            .onChange(of: preview) { old, new in if new == nil, let old { RoomFileStore.forget(old) } }
            .sheet(item: $markdown) { RoomMarkdownSheet(first: $0.ref, folder: $0.folder).followsLook() }
        }
        .presentationDetents([.medium, .large])
        .task { await load() }
    }

    /// The file whole, for the system's viewer; one too big for the room's route is said so.
    private func show(_ file: RoomFile, in folder: String) {
        guard opening == nil else { return }
        guard file.size <= RoomFiles.maxFileBytes else { error = "文件超过 25 MB，手机上不预览。"; return }
        if MarkdownFile.isMarkdown(file.path) {
            // Shown rendered (user #1764).
            markdown = RoomMarkdownOpen(ref: RoomFileRef(mac: mac, room: room, path: RoomFiles.whole(file.path, in: folder), folder: folder), folder: folder)
            return
        }
        opening = file.path
        Task {
            defer { opening = nil }
            let ref = RoomFileRef(mac: mac, room: room, path: RoomFiles.whole(file.path, in: folder), folder: folder)
            do {
                preview = try await RoomFileStore.shared.file(ref, api: app.api, files: app.fileSource)
                error = nil
            } catch is CancellationError {
            } catch {
                self.error = RoomFileStore.sentence(error, mac: app.profile?.name ?? "Mac")
            }
        }
    }

    private func row(_ file: RoomFile) -> some View {
        HStack(spacing: 12) {
            if look.isClassic { Image(systemName: FileIcon.symbol(for: file.path)).font(.system(size: 17)).foregroundStyle(.secondary).frame(width: 22) } else { PixelSprite(rows: RoomArt.file, pixel: 2, color: Theme.secondaryInk).frame(width: 22) }
            VStack(alignment: .leading, spacing: 2) {
                Text(file.path).code(13).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
                Text("\(FileSize.short(file.size)) · \(file.modified.relative)").mono(11.5).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            if opening == file.path { BrailleSpinner(color: Theme.secondaryInk) } else { LookGlyph.onward().foregroundStyle(Theme.inkDim) }
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) { HairRule().padding(.leading, look.isClassic ? 50 : 0) }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        #if DEBUG
        if DemoRooms.isDemo { files = DemoRooms.files; return }
        #endif
        guard mac == YourName.mac else { return }
        guard let call = app.macCall else { error = "未连接 Mac。"; return }
        switch await call.ask({ try await $0.roomFiles(room) }) {
        case .success(let got)?: files = got; error = nil
        case .failure(let error)?: self.error = error.localizedDescription
        case nil: break
        }
    }
}

/// What a member says it is changing, in one small line: the files by name and when that ends by itself.
struct RoomClaimLine: View {
    let claim: RoomClaim

    var body: some View {
        // One name and how many more: the row is narrow, the card has them all.
        Text("Changing \(claim.names(limit: 1)) · \(claim.untilWord())")
            .mono(11.5).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            .accessibilityLabel("Changing \(claim.paths.joined(separator: ", ")), \(claim.untilWord())")
    }
}
