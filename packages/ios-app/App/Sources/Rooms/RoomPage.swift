import AgentSwitchKit
import PhotosUI
import SwiftUI

/// One room (docs/chatroom-v0.md §10; its second version, design-room-ui-v2): its timeline and the box the user writes
/// in. The timeline reads as a chat's: one head per speaker — face, name, agent, time — with what they say under it,
/// no frames; a reply's quote in one line; on the user's own message for others, how many have read it. Each task of
/// the room's list is like a channel: the title (`T3 登录接口 ▾`) or a swipe from the left pulls out the task drawer,
/// and a task picked narrows the timeline to it. ⌕ searches, 👥 opens the members. The room is read again every few
/// seconds while the page is on screen, and what is in it is then seen.
struct RoomPage: View {
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @Environment(\.dismiss) private var dismiss
    @State private var model: RoomPageModel
    /// The members sheet; with a handle, that member's card first.
    @State private var members: MembersRequest?
    /// Choosing the user's own avatar (their face in the timeline tapped).
    @State private var ownAvatar = false
    @State private var adding = false
    @State private var editing = false
    @State private var confirmDelete = false
    /// The message the user asked to delete, while its confirmation is open (user #278).
    @State private var deletingMessage: RoomMessage?
    @State private var notes = false
    @State private var tasks = false
    /// The tasks sheet opens on a new task (`+ 新任务` in the drawer).
    @State private var newTask = false
    @State private var files = false
    @State private var drawer = false
    @State private var searching = false
    /// A file of the shared folder's sheet asked for on the Files page (`Show in Files`): shown there once the sheet is gone.
    @State private var fileToShow: String?
    /// The reader is at the timeline's end; `unseen`: a message came while they were not.
    @State private var atEnd = true
    @State private var unseen = false
    @State private var visibleHeight: CGFloat = 0
    /// A message marked for a moment, once brought into view.
    @State private var flash: Int?
    /// Where the page was asked to open (等你处理): a task, a message, a member's card; taken once.
    @State private var opening: RoomRoute.Open?
    /// The box has the keyboard. A plain state: the box is UIKit's text view (it takes pasted pictures), which SwiftUI's
    /// focus does not follow.
    @State private var writing = false
    /// `Resume` / `Resume All` asked and not answered yet: its button waits.
    @State private var resuming = false
    /// Move to Node (chatroom-v0 §13.5): the paired Mac asked about, what is being done, and what it came to.
    @State private var moveTarget: ServerProfile?
    @State private var carrying: String?
    @State private var carried: String?
    /// The room's archive on this phone while the share sheet is up; removed when it closes.
    @State private var exported: URL?
    /// Shown as the Dispatch tab's own page (the dispatch desk), not pushed from the list: the tab bar stays, and the
    /// title is this instead of the room's name.
    private let tabTitle: String?

    struct MembersRequest: Identifiable {
        let id = UUID()
        var card: String?
    }

    init(id: String, detail: RoomDetail? = nil, open: RoomRoute.Open? = nil, tabTitle: String? = nil) {
        self.tabTitle = tabTitle
        _model = State(initialValue: RoomPageModel(id: id, detail: detail))
        _opening = State(initialValue: open)
    }

    var body: some View {
        let detail = model.detail
        VStack(spacing: 0) {
            HairRule()
            // No word any more of sessions going back and forth without the user (§7, user #575): the Mac says none.
            if let detail, detail.room.paused { pausedBanner }
            if let detail, !detail.ended.isEmpty { endedBanner(detail.ended) }
            if let detail, let says = RoomCarry.carriedBanner(detail.carried) { carriedBanner(says) }
            if let carrying { carryingLine(carrying) }
            if let error = model.error {
                ErrorText(message: Binding(get: { model.error }, set: { model.error = $0 }))
                    .padding(.horizontal, Theme.Space.l).padding(.vertical, 6).id(error)
            }
            if let detail { timeline(detail) } else { Spacer(minLength: 0) }
        }
        .background { ZStack { Theme.base; if !look.isClassic { Scanlines() } }.ignoresSafeArea() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let detail {
                RoomWriter(model: model, seats: detail.seats, writing: $writing) { Task { await model.send(app.api) } }
            }
        }
        .overlay {
            if drawer {
                RoomTaskDrawer(model: model, close: { withAnimation(.easeOut(duration: 0.2)) { drawer = false } },
                               newTask: { withAnimation(.easeOut(duration: 0.2)) { drawer = false }; newTask = true; tasks = true })
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(tabTitle == nil ? .hidden : .automatic, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .principal) { titleButton(detail) }
            ToolbarItem(placement: .primaryAction) {
                Button { searching = true } label: {
                    if look.isClassic { Image(systemName: "magnifyingglass") } else { PixelSprite(rows: RoomArt.search, pixel: 2, color: Theme.ink) }
                }
                .accessibilityLabel("搜索")
                .disabled(detail == nil)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { members = MembersRequest() } label: {
                    if look.isClassic { Image(systemName: "person.2") } else { PixelSprite(rows: RoomArt.people, pixel: 2.5, color: Theme.ink) }
                }
                .accessibilityLabel("Members")
                .disabled(detail == nil)
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if detail?.room.paused == true {
                        Button("Resume", systemImage: "play") { Task { await model.run(app.api) { try await $0.updateRoom(model.id, paused: false) } } }
                    } else {
                        Button("Pause", systemImage: "pause") { Task { await model.run(app.api) { try await $0.updateRoom(model.id, paused: true) } } }
                    }
                    Button(detail?.notes == nil ? "Notes" : "Notes ·", systemImage: "pin") { notes = true }
                    Button(detail.map { $0.openTasks > 0 ? "Tasks · \($0.openTasks)" : "Tasks" } ?? "Tasks", systemImage: "checklist") { newTask = false; tasks = true }
                    Button("Files", systemImage: "folder") { files = true }
                    Button("Add Sessions…", systemImage: "plus") { adding = true }
                    Button("Rename…", systemImage: "pencil") { editing = true }
                    // To another paired Mac, as a new room; this one is left as it is (user #328, #330).
                    if !app.otherMacs.isEmpty {
                        Menu("Move to Node", systemImage: "arrow.right.square") {
                            ForEach(app.otherMacs, id: \.fingerprint) { mac in Button(mac.name) { moveTarget = mac } }
                        }
                        .disabled(carrying != nil)
                    }
                    Button("Export…", systemImage: "square.and.arrow.up") { export() }.disabled(carrying != nil)
                    // Dissolved by the service at `endsAt` (dispatch-rooms/phones.md §2); the date taken away here.
                    if detail?.room.endsAt != nil {
                        Button("Cancel Auto-Dissolve", systemImage: "hourglass") { Task { await model.run(app.api) { try await $0.cancelAutoDissolve(model.id) } } }
                    }
                    // 解散 (user #230); not the 调度台, which goes with the dispatch turned off on the Mac.
                    if detail?.room.desk != true {
                        Section { Button("Dissolve Room…", systemImage: "trash", role: .destructive) { confirmDelete = true } }
                    }
                } label: { LookGlyph.more }
                .tint(look.isClassic ? Theme.signal : Theme.ink)
                .accessibilityLabel("More")
                .disabled(detail == nil)
            }
        }
        .confirmationDialog(moveTarget.map { "把“\(detail?.room.name ?? "")”搬到 \($0.name)？" } ?? "",
                            isPresented: Binding(get: { moveTarget != nil }, set: { if !$0 { moveTarget = nil } }), titleVisibility: .visible,
                            presenting: moveTarget) { mac in
            Button("Move") { move(to: mac) }
            Button("Cancel", role: .cancel) {}
        } message: { mac in
            Text("在 \(mac.name) 上新建一个同样的群：消息、任务、笔记和共享文件夹都带过去，成员保留名字和头像。这里的群保持原样。")
        }
        .alert("Moved", isPresented: Binding(get: { carried != nil }, set: { if !$0 { carried = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(carried ?? "") }
        .sheet(isPresented: Binding(get: { exported != nil }, set: { if !$0 { endExport() } })) {
            if let exported { ActivitySheet(items: [exported]) { endExport() } }
        }
        .task(id: app.connection.endpoint) {
            while !Task.isCancelled {
                await model.refresh(app.api)
                try? await Task.sleep(for: RoomPageModel.pollInterval)
            }
        }
        // Asked to open somewhere (等你处理): once the room is there.
        .onChange(of: model.detail != nil, initial: true) { _, here in if here { openAsked() } }
        // Deleted, here or from another screen: back to the list.
        .onChange(of: model.gone) { _, gone in if gone { Task { await app.rooms.refresh(app.api) }; dismiss() } }
        .onDisappear {
            if app.viewedRoom == model.id { app.viewedRoom = nil }
            Task { await app.rooms.refresh(app.api) }
        }
        .onAppear { app.viewedRoom = model.id }
        // The user's own avatar, one for every room (user #495).
        .sheet(isPresented: $ownAvatar) { RoomAvatarPicker(model: model, handle: RoomSeat.you).followsLook() }
        .sheet(item: $members) { asked in
            RoomMembersSheet(model: model, opening: asked.card, add: { adding = true }, mention: { mention($0) }).followsLook()
        }
        .sheet(isPresented: $adding) {
            RoomSessionsSheet(purpose: .add(room: model.id, seated: Set(detail?.sessions.compactMap(\.terminal) ?? []))) { _ in
                Task { await model.run(app.api) { _ in } }
            }
            .followsLook()
        }
        .sheet(isPresented: $editing) {
            RoomEditSheet(name: detail?.room.name ?? "", topic: detail?.room.topic ?? "") { name, topic in
                await model.run(app.api) { try await $0.updateRoom(model.id, name: name, topic: topic) }
            }
            .followsLook()
        }
        .sheet(isPresented: $notes) {
            RoomNotesSheet(notes: detail?.notes) { text in
                await model.run(app.api) { try await $0.setRoomNotes(model.id, text: text) }
            }
            .followsLook()
        }
        .sheet(isPresented: $tasks) {
            RoomTasksSheet(model: model, addingAtOpen: newTask || Self.sampleScreen == "roomtaskadd").followsLook()
        }
        .sheet(isPresented: $files, onDismiss: { if let path = fileToShow { fileToShow = nil; showFile(path) } }) {
            RoomFilesSheet(room: model.id, folder: detail?.folder ?? "") { fileToShow = $0 }.followsLook()
        }
        .sheet(isPresented: $searching) {
            RoomSearchPage(model: model, initial: Self.sampleScreen == "roomsearch" ? "接口" : "") { seq in
                Task { await model.reveal(seq, api: app.api) }
            }
            .followsLook()
        }
        #if DEBUG
        // The sample screens' sheets, as taps would open them.
        .onAppear {
            guard DemoRooms.isDemo else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                switch DemoRooms.screen {
                case "roommembers": members = MembersRequest()
                case "roomcard": members = MembersRequest(card: "android")
                case "roomcarriedcard": members = MembersRequest(card: "mac-app")
                case "roomavatar", "roomavatarclassic": members = MembersRequest(card: "daemon")
                case "roomadd": adding = true
                case "roomnotes": notes = true
                case "roomtasks", "roomtaskadd": tasks = true
                case "roomfiles": files = true
                case "roomdrawer": withAnimation { drawer = true }
                case "roomsearch": searching = true
                case "roomtask": model.taskFilter = 4
                // A picture named in a member's words, from its folder (§9.3), brought into view.
                case "roomtextfiles": DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { model.focus = 39 }
                // What the room's `+` picks, waiting above the box: a photo, a file of this phone's, the Mac's file and folder.
                case "roomattach":
                    let photo = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 120)).jpegData(withCompressionQuality: 0.9) { ctx in
                        UIColor.systemTeal.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
                        UIColor.systemOrange.setFill(); ctx.fill(CGRect(x: 30, y: 40, width: 60, height: 50))
                    }
                    Task {
                        await model.attach([UploadFile(name: "photo.jpg", type: "image/jpeg", data: photo), UploadFile(name: "report.pdf", type: "application/pdf", data: Data("%PDF-1.4".utf8))])
                        model.attach(mac: [MacPick(path: "/Users/demo/Projects/web/src/login.ts", isFolder: false), MacPick(path: "/Users/demo/Projects/web/docs", isFolder: true)])
                        model.draft += "看下这几个"
                    }
                default: break
                }
            }
        }
        #endif
        .confirmationDialog("删除 #\(deletingMessage?.seq ?? 0)？", isPresented: Binding(get: { deletingMessage != nil }, set: { if !$0 { deletingMessage = nil } }),
                            titleVisibility: .visible, presenting: deletingMessage) { m in
            Button("删除", role: .destructive) { deletingMessage = nil; Task { await model.deleteMessage(m.seq, tell: false, api: app.api) } }
            if m.to.contains(where: { $0 != RoomSeat.you }) {
                Button("删除并告诉成员", role: .destructive) { deletingMessage = nil; Task { await model.deleteMessage(m.seq, tell: true, api: app.api) } }
            }
            if m.recallable {
                Button("撤回并退回成员", role: .destructive) { deletingMessage = nil; Task { await model.recallMessage(m.seq, api: app.api) } }
            }
            Button("Cancel", role: .cancel) { deletingMessage = nil }
        } message: { m in
            Text(m.recallable
                 ? "文字和附件链接会删掉，原位置留「这条消息已删除」。「撤回并退回成员」会把发它的成员退回到发之前、收到它的成员退回到收到之前（只退对话，代码不动），退不回的成员会收到一句让它忽略。"
                 : "文字和附件链接会删掉，原位置留「这条消息已删除」。还没送到的成员不会再收到；已经收到的成员看过了，删不掉它记得的内容")
        }
        .pixelBox(isPresented: $confirmDelete) {
            PixelBox(head: "Dissolve Room", tone: .red, message: "解散“\(detail?.room.name ?? "")”？房间、消息和共享文件夹一并删除。为这个房间新开的会话一起结束，对话记录留着可以恢复；原本就在跑的会话不受影响。",
                     actions: [.init(label: "Dissolve", role: .destructive) { Task { await model.delete(app.api) } }])
        }
    }

    /// What is being looked at — the task (`T3 登录接口 ▾`, its owner and state under it) or the room — and the way to
    /// the drawer.
    private func titleButton(_ detail: RoomDetail?) -> some View {
        let task = model.taskFilter.flatMap { n in detail?.tasks.first { $0.n == n } }
        return Button { withAnimation(.easeOut(duration: 0.2)) { drawer.toggle() } } label: {
            VStack(spacing: 1) {
                HStack(spacing: 4) {
                    Text(model.taskFilter.map { RoomMessage.taskWord($0, task?.title) } ?? tabTitle ?? detail?.room.name ?? "Room")
                        .font(.headline).foregroundStyle(Theme.ink).lineLimit(1)
                    LookGlyph.fold(open: drawer, size: 11).foregroundStyle(Theme.secondaryInk)
                }
                if let task {
                    HStack(spacing: 0) {
                        Text((task.owner.map { $0 == RoomSeat.you ? "你" : "@" + $0 } ?? "没人认领") + " · ")
                            .foregroundStyle(.secondary)
                        Text(task.state.says).foregroundStyle(task.state == .blocked ? Theme.waiting : .secondary)
                    }
                    .mono(11).lineLimit(1)
                } else if let detail {
                    let n = detail.sessions.count
                    let line = "\(n) \(n == 1 ? "Session" : "Sessions")\(detail.room.paused ? " · Paused" : "")"
                    if let endsAt = detail.room.endsAt {
                        // `23 分钟后解散`, said again every minute.
                        TimelineView(.everyMinute) { tick in
                            // The words of when keep their room; the count gives way first.
                            HStack(spacing: 0) {
                                Text("\(line) · ").lineLimit(1).truncationMode(.middle)
                                Text(RoomLifetime.says(endsAt: endsAt, now: tick.date)).lineLimit(1).fixedSize().layoutPriority(1)
                            }
                            .mono(11).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(line).mono(11).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("任务")
        .accessibilityHint("拉出任务列表")
    }

    /// Messages are written and not handed over (§2 暂停).
    private var pausedBanner: some View {
        HStack(spacing: 10) {
            SeatStateMark(state: .waiting)
            Text("房间已暂停。消息照写，不投递。").font(.system(size: 13)).foregroundStyle(Theme.ink).frame(maxWidth: .infinity, alignment: .leading)
            Button { Task { await model.run(app.api) { try await $0.updateRoom(model.id, paused: false) } } } label: { ButtonWord("Resume") }
                .buttonStyle(SquareButtonStyle(prominent: true, expand: false))
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 8)
        .background(Theme.waiting.opacity(0.14))
        .overlay(alignment: .bottom) { HairRule() }
    }

    /// Members whose sessions have ended (Mac RoomsPage `needs`): resumed with the same session in the same folder, the
    /// seat kept. Who could not be says why, in the page's error line; the banner goes when their seats are back.
    private func endedBanner(_ ended: [RoomSeat]) -> some View {
        HStack(spacing: 10) {
            SeatStateMark(state: .exited)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(ended.map { "@" + $0.handle }.joined(separator: " ")) 的会话已经结束。").font(.system(size: 13)).foregroundStyle(Theme.ink).lineLimit(2)
                Text("用同一个会话、同一个目录恢复，席位不变。").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { resumeEnded() } label: {
                if resuming { ProgressView().controlSize(.small) } else { ButtonWord(ended.count > 1 ? "Resume All" : "Resume") }
            }
            .buttonStyle(SquareButtonStyle(prominent: true, expand: false))
            .disabled(resuming)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 8)
        .background(Theme.secondaryInk.opacity(0.10))
        .overlay(alignment: .bottom) { HairRule() }
    }

    /// Members brought with the room from another node: no Resume, a session of this node given from their cards.
    private func carriedBanner(_ says: String) -> some View {
        HStack(spacing: 10) {
            LookGlyph(glyph: "↘", symbol: "arrow.down.right.square", size: 14).foregroundStyle(Theme.secondaryInk)
            Text(says).font(.system(size: 13)).foregroundStyle(Theme.ink).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 8)
        .background(Theme.secondaryInk.opacity(0.10))
        .overlay(alignment: .bottom) { HairRule() }
    }

    private func carryingLine(_ says: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(says).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 6)
    }

    /// Exported here, imported there, the bytes only in this phone's memory on the way; the room here is not touched.
    private func move(to mac: ServerProfile) {
        guard let api = app.api, carrying == nil else { return }
        let name = model.detail?.room.name ?? ""
        carrying = "正在把“\(name)”搬到 \(mac.name)…"
        Task {
            do {
                let archive = try await api.exportRoom(model.id)
                let done = try await app.onOtherMac(mac.fingerprint) { try await $0.importRoom(archive) }
                carried = RoomCarry.imported(done, at: mac.name)
            } catch {
                model.error = "搬到 \(mac.name) 失败：\(error.localizedDescription)"
            }
            carrying = nil
        }
    }

    /// The archive handed to the share sheet, from a folder of its own under this phone's temporary files.
    private func export() {
        guard let api = app.api, carrying == nil else { return }
        let name = model.detail?.room.name ?? ""
        carrying = "正在导出“\(name)”…"
        Task {
            do {
                let archive = try await api.exportRoom(model.id)
                let folder = FileManager.default.temporaryDirectory.appending(path: "room-export-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appending(path: RoomCarry.archiveName(name))
                try archive.write(to: file, options: [.atomic, .completeFileProtection])
                exported = file
            } catch {
                model.error = "导出失败：\(error.localizedDescription)"
            }
            carrying = nil
        }
    }

    private func endExport() {
        if let exported { try? FileManager.default.removeItem(at: exported.deletingLastPathComponent()) }
        exported = nil
    }

    private func resumeEnded() {
        guard !resuming else { return }
        resuming = true
        Task {
            var failed: String?
            _ = await model.run(app.api) { failed = try await $0.resumeEnded(in: model.id).says }
            if let failed { model.error = failed }
            resuming = false
        }
    }

    private func timeline(_ detail: RoomDetail) -> some View {
        let messages = model.shown
        let rows = RoomRow.rows(messages)
        let handles = RoomText.handles(of: detail.seats)
        let task = model.taskFilter.flatMap { n in detail.tasks.first { $0.n == n } }
        // The room's beginning is on the page: its first message, or none yet.
        let atStart = model.taskFilter == nil && (messages.first.map { $0.seq <= 1 } ?? true)
        return ScrollViewReader { proxy in
            ScrollView {
                // Not lazy (2026-11-24, user: 白屏bug): a lazy stack guesses the heights of rows it has not drawn,
                // and a jump to its end as the keyboard came up landed past what was drawn — an empty screen
                // until it was dragged. A room holds a few hundred messages at most: laid out whole, the end is
                // where it is.
                VStack(alignment: .leading, spacing: 0) {
                    if let task {
                        RoomTaskCard(task: task, detail: detail)
                    } else if atStart {
                        RoomOpening(detail: detail)
                    }
                    if rows.isEmpty { empty(detail) }
                    ForEach(rows) { row in
                        RoomMessageRow(row: row, detail: detail, handles: handles,
                                       quoted: row.message.replyTo.flatMap { model.message($0) },
                                       forMe: row.message.to.contains(RoomSeat.you) && row.message.seq > (model.seenAtOpen ?? .max),
                                       tagTask: model.taskFilter == nil,
                                       flashing: flash == row.id,
                                       openCard: { if $0 == RoomSeat.you { ownAvatar = true } else { members = MembersRequest(card: $0) } },
                                       reply: { model.replyTo = row.message.seq; writing = true },
                                       mention: { mention($0) },
                                       openFile: { showFile($0) },
                                       openTask: { n in withAnimation(.easeOut(duration: 0.15)) { model.taskFilter = n } },
                                       jump: { seq in Task { await model.reveal(seq, api: app.api) } },
                                       poke: { handles in Task { await model.poke(handles, api: app.api) } },
                                       delete: { deletingMessage = $0 })
                            .id(row.id)
                    }
                    Color.clear.frame(height: 8).id("end").reportsListEnd(in: "roomTimeline")
                }
            }
            .coordinateSpace(name: "roomTimeline")
            .background(GeometryReader { g in Color.clear.onAppear { visibleHeight = g.size.height }.onChange(of: g.size.height) { _, h in visibleHeight = h } })
            .onPreferenceChange(ListEndY.self) { endY in
                let now = visibleHeight == 0 || endY <= visibleHeight + 40
                if now != atEnd { withAnimation(.easeOut(duration: 0.15)) { atEnd = now } }
                if now { unseen = false }
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            // A swipe to the right from the page's left part pulls out the task drawer (the very edge is the way back).
            .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { drag in
                guard drag.startLocation.x < 140, drag.translation.width > 70, abs(drag.translation.height) < 50 else { return }
                withAnimation(.easeOut(duration: 0.2)) { drawer = true }
            })
            .onChange(of: messages.last?.seq) {
                if atEnd || messages.last?.from == RoomSeat.you { withAnimation(nil) { proxy.scrollTo("end", anchor: .bottom) } } else { unseen = true }
            }
            .onChange(of: model.taskFilter) { DispatchQueue.main.async { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: model.focus) { _, seq in
                guard let seq else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(seq, anchor: .center) }
                    flash = seq
                    model.focus = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { withAnimation(.easeOut(duration: 0.4)) { if flash == seq { flash = nil } } }
                }
            }
            .onChange(of: writing) { _, on in if on && atEnd { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { proxy.scrollTo("end", anchor: .bottom) } } }
            .overlay(alignment: .bottomTrailing) {
                if !atEnd && !rows.isEmpty {
                    LatestButton(unseen: unseen) { unseen = false; withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) } }
                        .padding(.trailing, Theme.Space.l)
                }
            }
        }
    }

    private func empty(_ detail: RoomDetail) -> some View {
        let first = detail.sessions.first?.handle
        return VStack(spacing: 10) {
            if model.taskFilter != nil {
                Text("这个任务里还没有消息。在这里发的消息都属于它。").font(.system(size: 13)).foregroundStyle(Theme.inkDim).multilineTextAlignment(.center)
            } else if let first {
                Text("写一句并用 @ 指定收件人，例如：\n@\(first) 现在在做什么").font(.system(size: 13)).foregroundStyle(Theme.inkDim).multilineTextAlignment(.center)
            } else {
                Text("房间里还没有会话。点右上角 ⋯ 里的 Add Sessions，把正在运行的会话拉进来。").font(.system(size: 13)).foregroundStyle(Theme.inkDim).multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 40)
        .padding(.vertical, 24)
    }

    /// Where 等你处理 asked the page to open, once.
    private func openAsked() {
        guard let open = opening else { return }
        opening = nil
        if let task = open.task { model.taskFilter = task }
        if let seq = open.seq { Task { await model.reveal(seq, api: app.api) } }
        if let card = open.card { members = MembersRequest(card: card) }
    }

    /// A file by where it is on the Mac — one a message came with from outside the shared folder, or any `Show in
    /// Files`: the folder it is in, on the Files page.
    private func showFile(_ path: String) { app.showInFiles(MacPath.parent(path) ?? path) }

    /// The sample screen asked for; nil with a real Mac.
    private static var sampleScreen: String? {
        #if DEBUG
        return DemoRooms.isDemo ? DemoRooms.screen : nil
        #else
        return nil
        #endif
    }

    /// `@name` put at the end of what is being written.
    private func mention(_ handle: String) {
        guard handle != RoomSeat.you else { return }
        let draft = model.draft
        model.draft = draft + (draft.isEmpty || draft.hasSuffix(" ") || draft.hasSuffix("\n") ? "" : " ") + "@\(handle) "
        writing = true
    }
}

/// One message of the timeline (design v2): face, name, agent, time — and in `# 全部` its task's tag — on one line;
/// the quote of what it answers; what it says, whole, in Markdown; and on the user's own message for others, how
/// many have read it.
private struct RoomMessageRow: View {
    let row: RoomRow
    let detail: RoomDetail
    let handles: Set<String>
    /// The message it answers, wherever the page has it.
    let quoted: RoomMessage?
    /// It names the user and came after what the user had seen: marked amber (amber is what waits for you).
    let forMe: Bool
    /// `# 全部`: a message about a task says which (`T3`) after the name.
    let tagTask: Bool
    /// Just brought into view (a search's hit, a quote tapped): marked for a moment.
    let flashing: Bool
    let openCard: (String) -> Void
    let reply: () -> Void
    let mention: (String) -> Void
    /// A file a message came with, by where it is on the node.
    let openFile: (String) -> Void
    /// The timeline narrowed to a task's messages (its tag tapped).
    let openTask: (Int) -> Void
    /// The message a quote stands for, brought into view.
    let jump: (Int) -> Void
    /// 戳一下: what still waits for these busy members given to them now.
    let poke: ([String]) -> Void
    /// 删除消息 (user #278): asks first.
    let delete: (RoomMessage) -> Void
    @Environment(\.interfaceLook) private var look
    /// A long message opened whole (user #280: 发送的消息太长的话可以折叠).
    @State private var expanded = false

    private static let faceSide: CGFloat = 30
    /// Folded to this many lines when longer.
    private static let foldLines = 12

    var body: some View {
        let m = row.message
        let seat = detail.seat(m.from)
        VStack(alignment: .leading, spacing: 0) {
            if row.newDay { day(m.date) }
            HStack(alignment: .top, spacing: 10) {
                if row.continues {
                    Color.clear.frame(width: Self.faceSide, height: 1)
                } else {
                    // The user's own face opens the choice of their avatar (user #495); a member's, its card.
                    Button { openCard(m.from) } label: { RoomFaceView(seat: seat, handle: m.from, side: Self.faceSide) }
                        .buttonStyle(.plain).padding(.top, 2)
                }
                VStack(alignment: .leading, spacing: 3) {
                    if !row.continues { head(m, seat) }
                    // Under the same name as the message before it: its `Aside` stands on a line of its own.
                    if row.continues, m.aside { asideTag }
                    if let n = m.replyTo { quote(n) }
                    said(m, own: m.from == RoomSeat.you)
                    readers(m)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, row.continues ? (look.isClassic ? 3 : 2) : 12)
            .padding(.bottom, 2)
            .background(flashing ? Theme.signal.opacity(0.14) : forMe && look.isClassic ? Theme.waiting.opacity(0.09) : Color.clear)
            .overlay(alignment: .leading) { if forMe { Theme.waiting.frame(width: 3) } }
            .contentShape(Rectangle())
            .contextMenu {
                if !m.deleted { Button("Reply", systemImage: "arrowshape.turn.up.left") { reply() } }
                if m.from != RoomSeat.you, seat?.here == true { Button("Mention", systemImage: "at") { mention(m.from) } }
                if tagTask, let n = m.task { Button("只看 T\(n)", systemImage: "number") { openTask(n) } }
                if !m.deleted {
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = m.text }
                    Divider()
                    Button("删除消息…", systemImage: "trash", role: .destructive) { delete(m) }
                }
            }
        }
    }

    /// What a message says, with its files, on a block of its own as wide as it is (user #487, #498, #644, as on the
    /// Mac): in the classic look round, the user's own on a light tint of the accent; in the pixel look square, a step
    /// off the page, the user's own a step further (docs/ui-v0.md §9.2).
    @ViewBuilder private func said(_ m: RoomMessage, own: Bool) -> some View {
        let classic = look.isClassic
        VStack(alignment: .leading, spacing: 3) {
                    if m.deleted {
                        Text("这条消息已删除").font(.system(size: 14)).italic().foregroundStyle(Theme.inkDim)
                    } else {
                        let long = RoomMessage.isLong(m.text, lines: Self.foldLines)
                        RoomSaidText(text: m.text, handles: handles, look: look, fold: long && !expanded ? Self.foldLines : nil)
                            .opacity(m.rewound ? 0.55 : 1)
                        if m.rewound {
                            Text("已退回 · 它退回到这之前了，不记得说过这条").font(.system(size: 12)).foregroundStyle(Theme.inkDim)
                        }
                        if long {
                            Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                                Text(expanded ? "收起" : "展开全文").font(.system(size: 13)).foregroundStyle(Theme.signal)
                                    .padding(.vertical, 2).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    // With the files it came with, those its words name (a picture by its path, a Markdown link's file),
                    // read from where its writer works (§9.3, user #934).
                    let files = m.deleted ? [] : m.files + RoomTextFiles.paths(in: m.text, cwd: detail.seats.first { $0.handle == m.from }?.card?.cwd).filter { !m.files.contains($0) }
                    if !files.isEmpty { RoomMessageFiles(room: detail.room.id, folder: detail.folder, paths: files, showInFiles: openFile) }
        }
        .padding(.horizontal, classic ? 11 : 10).padding(.vertical, classic ? 7 : 6)
        .background {
            if classic { RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(own ? Theme.signal.opacity(0.1) : Theme.panel) }
            else { Rectangle().fill(own ? Theme.raised : Theme.panel) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A line across with the day in it: `今天`, `昨天`, `11月24日`.
    private func day(_ date: Date) -> some View {
        HStack(spacing: 10) {
            HairRule()
            Text(RoomWords.day(date)).mono(11.5).foregroundStyle(Theme.inkDim).fixedSize()
            HairRule()
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 0)
    }

    /// Who and when, nothing more (2026-11-22, user: 聊天中的信息展示能不能精简一些): the agent is the picture beside the
    /// name; the model, the folder and the mode are on the card.
    private func head(_ m: RoomMessage, _ seat: RoomSeat?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Button { openCard(m.from) } label: {
                Text(RoomWords.who(m.from)).font(.system(size: look.isClassic ? 15 : 14, weight: .semibold, design: look.isClassic ? .default : .monospaced))
                    .foregroundStyle(nameColor(seat)).lineLimit(1)
            }
            .buttonStyle(.plain)
            if let agent = seat?.card?.agent, !agent.isEmpty { RoomAgentMark(agent: agent) }
            // Its answer beside its turn (`/btw`, docs/chatroom-v0.md §13).
            if m.aside { asideTag }
            if tagTask, let n = m.task { taskTag(n) }
            Text(RoomWords.time(m.date)).mono(11.5).foregroundStyle(Theme.inkDim)
        }
    }

    private var asideTag: some View {
        Group {
            if look.isClassic {
                Text("Aside").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondaryInk)
                    .padding(.horizontal, 6).padding(.vertical, 1.5).background(Theme.panel, in: Capsule())
            } else {
                Text("[Aside]").mono(10.5, weight: .medium).foregroundStyle(Theme.secondaryInk)
            }
        }
        .accessibilityLabel("Aside")
    }

    /// The name in the face's colour in the classic look (as a chat's names are); ink in the pixel one.
    private func nameColor(_ seat: RoomSeat?) -> Color {
        guard look.isClassic else { return Theme.ink }
        // The ground of its chosen emoji, else its face's.
        if let classic = seat?.avatar?.classic { return Color(light: classic.rgb(dark: false), dark: classic.rgb(dark: true)) }
        guard let face = seat?.face else { return Theme.ink }
        return Color(light: face.rgb(dark: false), dark: face.rgb(dark: true))
    }

    /// A message's task in `# 全部`: a small `T3`; a tap shows that task alone.
    private func taskTag(_ n: Int) -> some View {
        Button { openTask(n) } label: {
            Text("T\(n)").mono(10.5, weight: .medium).foregroundStyle(Theme.secondaryInk).lineLimit(1)
                .padding(.horizontal, 4).padding(.vertical, 0.5)
                .grounded(look.isClassic ? Theme.panel : Color.clear, radius: 4)
                .framed(Theme.line, radius: look.isClassic ? 4 : 0)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("只看 T\(n) " + (detail.tasks.first { $0.n == n }?.title ?? ""))
    }

    /// What it answers in one line: its author and its first words, as Markdown; a tap brings it into view.
    private func quote(_ n: Int) -> some View {
        Button { jump(n) } label: {
            HStack(spacing: 6) {
                if look.isClassic { Theme.line.frame(width: 2, height: 14) } else { Text("┌").font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.inkDim) }
                if let quoted, quoted.deleted {
                    (Text(RoomWords.who(quoted.from) + "：").font(.system(size: 12.5, weight: .semibold)) + Text("已删除").font(.system(size: 12.5)).italic())
                        .foregroundStyle(.secondary).lineLimit(1)
                } else if let quoted {
                    (Text(RoomWords.who(quoted.from) + "：").font(.system(size: 12.5, weight: .semibold)) + Text(RoomWords.inline(RoomRow.quoteLine(quoted.text), size: 12.5)))
                        .foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text("#\(n)").mono(12).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("回复 \(quoted.map { RoomWords.who($0.from) } ?? "#\(n)")")
    }

    /// On the user's own message for others: `2/3 已读`, at its foot on the right; a long press says who has and who
    /// has not, and where the message stands for each.
    @ViewBuilder private func readers(_ m: RoomMessage) -> some View {
        let who = RoomReaders.of(m, in: detail)
        if who.total > 0 {
            let lines = Dictionary(RoomReceiptLine.lines(m, in: detail).map { ($0.handle, $0) }, uniquingKeysWith: { a, _ in a })
            let failed = who.unread.contains { lines[$0]?.failed == true }
            let waiting = m.from == RoomSeat.you
                ? (detail.receipts[m.seq] ?? [:]).filter { $0.value == .sent || $0.value == .queued }.keys.sorted() : []
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                if !waiting.isEmpty {
                    Button { poke(waiting) } label: {
                        Text("戳一下").mono(11).foregroundStyle(Theme.signal)
                            .padding(.vertical, 2).padding(.horizontal, 6).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("戳一下 " + waiting.map { "@\($0)" }.joined(separator: " "))
                }
                Text(who.word).mono(11).foregroundStyle(failed ? Theme.failed : who.unread.isEmpty ? Theme.inkDim : Theme.secondaryInk)
                    .padding(.vertical, 2).padding(.leading, 12)
                    .contentShape(Rectangle())
                    .contextMenu {
                        ForEach(who.read, id: \.self) { h in Text("✓ \(h) 已读") }
                        ForEach(who.unread, id: \.self) { h in
                            if let line = lines[h] { Text("\(line.tick) \(h) · \(ClassicWords.word(line.word, in: look))") } else { Text("○ \(h) 未读") }
                        }
                    }
                    .accessibilityLabel(who.word)
            }
        }
    }
}

/// The box the user writes in: the `@name` being typed offers the members, a reply says what it answers. Beside it
/// `+`, as the terminal's simple view has it (user #924): Camera, Photos, Files of this phone, Files on Mac, Paste Image.
/// What is picked waits above the box and goes with the message: this phone's put into the room's shared folder, the
/// Mac's by their own paths (as the Mac's room attaches them).
private struct RoomWriter: View {
    let model: RoomPageModel
    let seats: [RoomSeat]
    @Binding var writing: Bool
    @State private var pending: [String] = []
    let send: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @State private var pickingPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var pickingFiles = false
    @State private var takingPhoto = false
    @State private var browsingMac = false

    var body: some View {
        @Bindable var model = model
        let offers = RoomMention.query(model.draft).map { RoomMention.offers($0, seats: seats) } ?? []
        VStack(alignment: .leading, spacing: 6) {
            if !offers.isEmpty { picker(offers) }
            if let n = model.replyTo { replying(n) }
            if model.sendError != nil { ErrorText(message: $model.sendError) }
            RoomAttachmentStrip(model: model)
            HStack(alignment: .bottom, spacing: 6) {
                // The same words, in the same order, as the terminal's `+` (TerminalPage).
                Menu {
                    Button("Camera", systemImage: "camera") { writing = false; takingPhoto = true }
                        .disabled(!CameraPicker.isAvailable)
                    Button("Photos", systemImage: "photo.on.rectangle") { writing = false; pickingPhotos = true }
                    Button("Files", systemImage: "folder") { writing = false; pickingFiles = true }
                    Button("Files on Mac", systemImage: "laptopcomputer") { writing = false; browsingMac = true }
                    Button("Paste Image", systemImage: "doc.on.clipboard") { pasteImages() }
                } label: {
                    LookGlyph(glyph: "+", symbol: "plus", size: 19, weight: .medium, scale: 0.95)
                        .foregroundStyle(Theme.secondaryInk).frame(width: 34, height: 34).contentShape(Rectangle())
                }
                .tint(Theme.ink)
                .disabled(model.sending || model.preparing || model.attachmentRoom == 0)
                .opacity(model.attachmentRoom == 0 ? 0.4 : 1)
                .accessibilityLabel("attach")
                // UIKit's text view, as the terminal's reply box has: its Paste takes a picture off the clipboard, which
                // becomes one of the message's files (user #458: 群聊消息框手机上不能直接粘贴图).
                ReplyTextView(prompt: placeholder, text: $model.draft, pending: $pending, focused: $writing, lines: 1...6,
                              onImages: model.attachmentRoom == 0 ? nil : { images in Task { await model.attach(PickedFiles.files(from: images)) } })
                    .padding(.vertical, 7)
                Button(action: send) {
                    if model.sending {
                        BrailleSpinner(color: Theme.base)
                    } else if look.isClassic {
                        Image(systemName: "arrow.up").font(.system(size: 14, weight: .bold))
                    } else {
                        Text("→").font(.system(size: 16, weight: .bold, design: .monospaced))
                    }
                }
                .buttonStyle(SquareIconButtonStyle(active: model.canSend || model.sending, side: 34))
                .disabled(!model.canSend)
                .accessibilityLabel("Send")
            }
            .padding(.leading, 4)
            .padding(.trailing, 3)
            .padding(.vertical, 3)
            .grounded(look.isClassic ? Theme.panel : Color.clear, radius: look.isClassic ? 21 : 0)
            .framed(Theme.line, radius: look.isClassic ? 21 : 0)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, Theme.Space.s)
        .background(alignment: .top) {
            VStack(spacing: 0) { Theme.line.frame(height: 1); Theme.base }.ignoresSafeArea(.container, edges: .bottom)
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photoItems, maxSelectionCount: max(1, model.attachmentRoom), matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            Task { await model.attach(await PickedFiles.photos(items)) }
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                Task {
                    let (files, skipped) = await Task.detached(priority: .userInitiated) { PickedFiles.read(urls) }.value
                    if !files.isEmpty { await model.attach(files) }
                    if !skipped.isEmpty { model.sendError = "未加上：\(skipped.joined(separator: "、"))（超过 50 MB 或无法读取）" }
                }
            case .failure(let failure): model.sendError = failure.localizedDescription
            }
        }
        .fullScreenCover(isPresented: $takingPhoto) {
            CameraPicker { data in
                takingPhoto = false
                if let data { Task { await model.attach([UploadFile(name: "photo.jpg", type: "image/jpeg", data: data)]) } }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $browsingMac) {
            MacFilesSheet(terminal: model.id, start: macStart) { picks in
                browsingMac = false
                model.attach(mac: picks)
            }
            .followsLook()
        }
    }

    /// Where `+` › Files on Mac opens: the folder the first member seated works in, else where the Mac starts this
    /// phone.
    private var macStart: String? {
        let ids = seats.filter { !$0.isUser && $0.left == nil }.compactMap(\.terminal)
        return ids.lazy.compactMap { id in app.terminals.terminals.first { $0.id == id }?.workdir }.first
    }

    private func pasteImages() {
        let images = PickedFiles.pastedImages()
        guard !images.isEmpty else { model.sendError = "剪贴板中无图片"; return }
        Task { await model.attach(images) }
    }

    /// Where what is written goes: `发消息到 T3 登录接口…`, or to the room.
    private var placeholder: String {
        if let n = model.taskFilter { return "发消息到 " + RoomMessage.taskWord(n, model.detail?.tasks.first { $0.n == n }?.title) + "…" }
        // The dispatch desk: what the user says is for the dispatch, with no `@`.
        if model.detail?.room.desk == true { return "跟调度说要做什么…" }
        return "发消息到 \(model.detail?.room.name ?? "房间")…"
    }

    private func replying(_ n: Int) -> some View {
        HStack(spacing: 8) {
            if look.isClassic { Image(systemName: "arrowshape.turn.up.left").font(.system(size: 12)) } else { PixelSprite(rows: RoomArt.reply, pixel: 2, color: Theme.secondaryInk) }
            Text("回复 \(RoomWords.who(model.message(n)?.from ?? "#\(n)"))").mono(12).lineLimit(1)
            Spacer(minLength: 0)
            Button { model.replyTo = nil } label: { LookGlyph(glyph: "×", symbol: "xmark", size: 15) }
                .buttonStyle(.plain).accessibilityLabel("Close")
        }
        .foregroundStyle(.secondary)
    }

    /// The members the `@name` being typed may become, the newest-seated last, then `all`.
    private func picker(_ offers: [String]) -> some View {
        VStack(spacing: 0) {
            Text("只有被 @ 的成员会被唤醒").mono(11).foregroundStyle(Theme.inkDim)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.top, 7).padding(.bottom, 3)
            ForEach(offers.suffix(6), id: \.self) { handle in
                let seat = seats.first { $0.handle == handle }
                Button { model.draft = RoomMention.complete(model.draft, with: handle) } label: {
                    HStack(spacing: 10) {
                        if handle == RoomSeat.all { Color.clear.frame(width: 10, height: 10) } else { SeatStateMark(state: seat?.state).frame(width: 10) }
                        if handle == RoomSeat.all { Color.clear.frame(width: 20, height: 20) } else { RoomFaceView(seat: seat, handle: handle, side: 20) }
                        Text("@\(handle)").font(.system(size: 14, weight: .semibold, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Theme.ink)
                        Text(handle == RoomSeat.all ? "全体，只有你能用"
                             : [seat?.card.map { RoomArt.agentName($0.agent) }, seat?.state?.word(in: look)].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                        if let color = seat?.card?.color { ProfileDot(color: color) }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if handle != offers.suffix(6).last { HairRule() }
            }
        }
        .grounded(Theme.panel, radius: Theme.Radius.card)
        .framed(look.isClassic ? Theme.line : Theme.ink, radius: Theme.Radius.card)
    }
}
