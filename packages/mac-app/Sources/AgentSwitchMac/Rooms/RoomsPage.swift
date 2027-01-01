import AgentSwitchMacCore
import QuickLook
import SwiftUI

/// The main window's Chat Room page (docs/chatroom-v0.md §10; concept `docs/design/concepts/chatroom.html`): the rooms
/// of the node the window is on · the room on screen with its timeline and the input · its members. Read again every
/// second or so while the page is the one shown (an unchanged room costs nothing: the service answers 304); while
/// another page is shown only the list is read, slowly, for the rail's mark.
struct RoomsPage: View {
    let state: MainWindowState
    /// The Dispatch page (the new dispatch, 2026-11-24): the 调度台 room alone, no list; while the dispatch is off, the
    /// way to turn it on.
    var desk = false
    /// A made-up page for the design preview.
    var demo: RoomsDemo?
    @Environment(AppModel.self) private var app
    @State private var model = RoomsModel()
    /// The dispatch, as the service tells it (the Dispatch page).
    @State private var dispatch: DispatchDesk?
    @State private var dispatchError: String?
    @State private var turningOn = false

    private var page: MainPage { desk ? .dispatch : .rooms }
    private var shown: Bool { state.page == page && state.windowVisible }

    var body: some View {
        Group {
            if desk && model.pinned == nil && demo == nil {
                DeskOff(dispatch: dispatch, error: dispatchError, turningOn: turningOn, nodeId: state.nodeId, turnOn: turnOn)
            } else {
                RoomsColumns(model: model, state: state, home: app.paths.userHome.path, list: !desk)
            }
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Look.ground)
            .tint(.brand)
            // What the user is called on this page's node, for every view below it (audit #1069).
            .environment(\.youWord, model.youWord)
            .followsWindow()
            .quickLookPreview($model.previewing)
            .sheet(item: $model.markdownShown) { doc in RoomMarkdownSheet(model: model, doc: doc) }
            .task(id: "\(shown)|\(state.nodeId ?? "")") {
                let node = state.nodeId
                model.client = { [app] in app.client(on: node) }
                model.openTerminal = { [state] id, node in state.onShowTerminal(id, node) }
                model.onThisMac = node == nil
                model.nodeId = node
                // A room asked for before this page was made (the island): taken once the client is set.
                if !desk, demo == nil, let id = state.takeRoomRequest() { model.selected = id }
                if let demo {
                    model.show(demo: demo.rooms, room: demo.room)
                    if let sheet = RoomsDemo.opens { model.open(sheet) }
                    if let card = RoomsDemo.card { model.card = card }
                    if let draft = RoomsDemo.draft { model.draft = draft }
                    RoomsDemo.setup?(model)
                    tell()
                    return
                }
                if shown { model.loadProfiles() }
                while !Task.isCancelled {
                    if desk {
                        // The node shown's own dispatch, this Mac's or another's (user #263).
                        if shown || dispatch == nil { await readDispatch(on: node) }
                        if model.pinned != nil, shown { await model.load() }
                    } else if shown { await model.load() } else if state.windowVisible { await model.loadList() }
                    // A task of a node left (or a page gone) says nothing to the window (review #1211).
                    guard !Task.isCancelled else { return }
                    tell()
                    try? await Task.sleep(for: shown ? .milliseconds(1500) : .seconds(15))
                }
            }
            .onChange(of: state.nodeId) { model.reset(); model.pinned = nil; dispatch = nil }
            .onChange(of: app.profilesRevision(for: state.nodeId)) { model.loadProfiles() }
            .onChange(of: shown) { _, isShown in if isShown { model.loadProfiles() } }
            .onChange(of: state.newRoomRequests) { if !desk { model.open(.new) } }
            .onChange(of: state.importRoomRequests) { if !desk { model.importRooms() } }
            .onChange(of: state.roomRequest?.n) { if !desk, let id = state.takeRoomRequest() { model.selected = id } }
            .onChange(of: model.selected) { if !desk { state.shownRoom = model.selected; state.shownRoomFolder = model.room?.folder } }
            .onChange(of: model.room?.folder, initial: true) { if !desk, let folder = model.room?.folder { state.shownRoomFolder = folder } }
            .onAppear {
                if desk { state.deskModel = model } else { state.roomsModel = model }
            }
            .onDisappear {
                if desk { if state.deskModel === model { state.deskModel = nil } }
                else { if state.roomsModel === model { state.roomsModel = nil } }
            }
    }

    private func readDispatch(on node: String?) async {
        do {
            let now = try await app.client(on: node).dispatchDesk()
            guard node == state.nodeId else { return }
            dispatch = now
            dispatchError = nil
            let room = now.settings.on ? now.room : nil
            if model.pinned != room { model.pinned = room }
        } catch {
            guard node == state.nodeId else { return }
            // An older node keeps its dispatch from other Macs (404): it is updated first.
            dispatchError = node == nil ? "读不到调度：\(error.localizedDescription)" : "读不到那台节点的调度。它要先更新到新版本（那台的 AgentSwitch ›「有新版本 · 安装并重启…」）。\n\(error.localizedDescription)"
        }
    }

    private func turnOn() {
        guard var settings = dispatch?.settings else { return }
        settings.on = true
        turningOn = true
        Task {
            let node = state.nodeId
            do { dispatch = try await app.client(on: node).setDispatchDesk(settings); dispatchError = nil } catch { dispatchError = "没打开：\(error.localizedDescription)" }
            turningOn = false
            await readDispatch(on: node)
        }
    }

    /// The window's bars and rail are told what the page has.
    private func tell() {
        if desk {
            var status: [String] = []
            if let dispatch { status.append(dispatch.state) }
            if let room = model.room, room.room.paused { status.append("Paused") }
            state.deskChanged(status: status, waiting: model.summary?.forYou == true)
            return
        }
        let waiting = model.rooms.filter(\.forYou).count
        var status = [model.rooms.count == 1 ? "1 Channel" : "\(model.rooms.count) Channels"]
        if let room = model.room {
            status.append(room.sessions.count == 1 ? "1 Session Here" : "\(room.sessions.count) Sessions Here")
            if room.room.paused { status.append("Paused") }
        }
        state.roomsChanged(activity: PageActivity(waiting: waiting), status: status, title: model.room?.room.name ?? model.summary?.name)
    }
}

/// The Dispatch page while the dispatch is off (or not read yet): what it is, and `Turn On`.
private struct DeskOff: View {
    let dispatch: DispatchDesk?
    let error: String?
    let turningOn: Bool
    let nodeId: String?
    let turnOn: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            if let dispatch, !dispatch.settings.on {
                Text("调度还没打开").font(.system(size: 15, weight: .semibold)).foregroundStyle(Look.ink)
                Text("打开后，调度是一个一直在的会话，在「调度台」等你说话：你说要做什么，它开房间、拉人或开新会话、分活、向你汇报。")
                    .foregroundStyle(Look.ink2).lineSpacing(4)
                HStack(spacing: 10) {
                    Button(action: turnOn) { BracketLabel(word: turningOn ? "Turning On…" : "Turn On") }
                        .buttonStyle(BracketButtonStyle(role: .primary)).disabled(turningOn)
                    Button { SettingsOpener.showDesk(nodeId) } label: { BracketLabel(word: "Settings…") }.buttonStyle(BracketButtonStyle())
                }
            } else if error == nil {
                BrailleSpinner()
                if let dispatch { Text(dispatch.state).foregroundStyle(Look.ink2) }
            }
            if let error { Text(error).foregroundStyle(Color.failed) }
        }
        .font(.system(size: 13))
        .multilineTextAlignment(.center)
        .frame(maxWidth: 420)
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A made-up room for the design preview.
struct RoomsDemo {
    /// The design preview: what floats over the made-up room when it is drawn.
    @MainActor static var opens: RoomsModel.Sheet?
    /// The folder typed in the new session's field, and what the service says of it.
    @MainActor static var folder: String?
    @MainActor static var trust: TrustCheck?
    #if DEBUG
    /// The stage of the design preview (user #368): a member's tab, a terminal, a file; made-up all.
    @MainActor static func stage(on model: RoomsModel, showing: String) {
        let items = [
            StageItem(id: "s1", kind: .tab, by: "daemon", title: "Shop Admin · 退款申请", handle: "daemon", terminal: "t1", tab: "b1", url: "https://admin.example-shop.com/refunds/2041"),
            StageItem(id: "s2", kind: .terminal, by: Room.you, title: "@mac-app · terminal", handle: "mac-app", terminal: "t2"),
            StageItem(id: "s3", kind: .file, by: "daemon", title: "login-api.md", path: "login-api.md"),
        ]
        let size = NSSize(width: 1280, height: 800)
        let image = NSImage(size: size, flipped: true) { rect in
            NSColor.windowBackgroundColor.setFill(); rect.fill()
            NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 1280, height: 64).fill()
            let title: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 22), .foregroundColor: NSColor.labelColor]
            let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 20), .foregroundColor: NSColor.secondaryLabelColor]
            "Shop Admin  /  退款申请".draw(at: NSPoint(x: 32, y: 20), withAttributes: title)
            NSColor.white.setFill()
            NSBezierPath(roundedRect: NSRect(x: 32, y: 96, width: 1216, height: 120), xRadius: 12, yRadius: 12).fill()
            NSBezierPath(roundedRect: NSRect(x: 32, y: 240, width: 1216, height: 200), xRadius: 12, yRadius: 12).fill()
            "订单号  EX-20261210-0417".draw(at: NSPoint(x: 60, y: 140), withAttributes: body)
            "申请金额  ¥ 268.00（实付 ¥ 268.00）".draw(at: NSPoint(x: 60, y: 276), withAttributes: body)
            NSColor(calibratedRed: 0.12, green: 0.44, blue: 0.92, alpha: 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: 60, y: 340, width: 150, height: 52), xRadius: 10, yRadius: 10).fill()
            "同意退款".draw(at: NSPoint(x: 92, y: 352), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 21), .foregroundColor: NSColor.white])
            return true
        }
        RoomStagePanel.demoPicture = (image, BrowserFrame(seq: 1, data: "", width: 1280, height: 800), BrowserAction(tool: "browser_click", description: "click 同意退款", box: BrowserBox(x: 60, y: 340, width: 150, height: 52)))
        RoomStagePanel.demoScreen = DaemonClient.StageScreen(rows: [
            "› npm test -- --filter login", "", " PASS  tests/login.test.ts", "  ✓ 正常登录返回 200 (41 ms)", "  ✓ 过期的令牌先刷新再重放 (63 ms)", "  ✓ 错误密码返回 401 (12 ms)", "",
            "Tests: 3 passed, 3 total", "", "⏺ 登录接口的测试都过了。接下来改 Session.swift 的 401 处理。", "", "✻ Editing Sources/Session.swift…",
        ], cols: 100, status: "working")
        RoomStagePanel.demoFile = Data("# 登录接口（v2）\n\n**POST /login** → `{ token, refreshToken, expiresAt }`\n\n- `expiresAt`：毫秒\n- 401 时先用 `refreshToken` 换新，**只重放一次**\n- 三端都按这个改：Mac、iOS、Web\n\n> 有疑问在 #重构登录模块 里 @daemon".utf8)
        model.show(demoStage: items, selected: showing)
    }

    #endif

    /// A made-up turn for the thinking sheet (user #350).
    @MainActor static let thinking: [RecordItem] = [
        RecordItem(id: "u1", kind: .user, text: "[Room 重构登录模块 · #12] @mac-app 把 token 过期后的自动刷新接上，然后在群里说一下。"),
        RecordItem(id: "w1", kind: .work, seconds: 48, steps: [
            RecordStep(kind: .think, text: "**过期分两种**：\n- access token 过期：用 refresh token 换；\n- refresh 也过期：只能回登录页。\n\n先看 `Session.swift` 里现在怎么处理 401。"),
            RecordStep(kind: .read, text: "Sources/Session.swift"),
            RecordStep(kind: .search, text: "refreshToken"),
            RecordStep(kind: .think, text: "现在 401 直接登出了。在 request() 里拦一次 401：刷新成功就重放原请求，只重放一次，避免死循环。"),
            RecordStep(kind: .edit, text: "Sources/Session.swift", added: 34, removed: 6),
            RecordStep(kind: .run, text: "swift test --filter SessionTests", note: "跑登录相关的测试"),
        ]),
        RecordItem(id: "a1", kind: .answer, text: "401 时先用 **refresh token** 换新的 access token，成功就重放原请求（只重放一次）；refresh 也失效才回登录页。`SessionTests` 12 个都过了。"),
    ]
    @MainActor static var card: String?
    @MainActor static var draft: String?
    /// What else is set on the made-up page before it is drawn (the drawer out, a task shown, a search).
    @MainActor static var setup: ((RoomsModel) -> Void)?
    /// Another made-up room drawn in place of `demo` (`showcase`, for the README).
    @MainActor static var instead: RoomsDemo?
    let rooms: [RoomSummary]
    let room: Room
}

/// The rooms list's right edge: 7 points to take hold of, nothing drawn but while it is held or under the pointer.
/// Dragged it sets the list's width; a double click puts it back.
private struct RoomsListEdge: View {
    static let width: CGFloat = 236, min: CGFloat = 180, max: CGFloat = 460
    static func clamped(_ width: Double) -> CGFloat { Swift.min(Swift.max(CGFloat(width), min), max) }

    @Binding var width: Double
    /// As wide as the list is shown: less than `width` while the window is too narrow for it (review #2964).
    var shown: CGFloat?
    @State private var hovering = false
    @State private var dragging = false
    /// The width when the drag began.
    @State private var start: CGFloat?

    var body: some View {
        Rectangle()
            .fill(hovering || dragging ? Look.ink2.opacity(0.6) : .clear)
            .frame(width: 1)
            .frame(maxHeight: .infinity)
            .overlay {
                Color.clear.frame(width: 7).contentShape(Rectangle())
                    .onHover { inside in
                        hovering = inside
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            dragging = true
                            let from = start ?? shown ?? Self.clamped(width)
                            start = from
                            width = Double(Self.clamped(Double(from + value.translation.width)))
                        }
                        .onEnded { _ in dragging = false; start = nil })
                    .simultaneousGesture(TapGesture(count: 2).onEnded { width = Double(Self.width) })
            }
            .help("Drag · Double-Click Resets")
    }
}

private struct RoomsColumns: View {
    @Bindable var model: RoomsModel
    let state: MainWindowState
    let home: String
    /// The list of rooms on the left (not on the Dispatch page, which has the one room).
    var list = true
    @Environment(\.interfaceLook) private var look
    @Environment(\.holidayTheme) private var holidayTheme
    @Environment(\.paletteStamp) private var paletteStamp
    /// The list's width, dragged at its right edge and kept (user #468: 侧边栏应该也做成可拉伸的).
    @AppStorage("rooms.listWidth") private var listWidth = Double(RoomsListEdge.width)
    /// The columns' width, for whether the members' list fits beside the room.
    @State private var width: CGFloat = 0
    private static let membersWidth = 232 + 2 * Look.panelGap

    /// The members' list fits beside the room at its narrowest, its stage out beside its talk (lead #2926: at 980 points
    /// the stage was given a sliver, at 850 nothing, and the talk's Send, Retry and ⋯ lay under the members): when not,
    /// the list is put away first, and the stage then goes over the talk only if it still does not fit.
    private var membersFit: Bool {
        guard width > 0, !model.topicsPage, model.room != nil else { return true }
        let room = width - (list ? listShown + Look.panelGap : 0) - Self.membersWidth
        return room - (look.isClassic ? (list ? 2 : 1) : 0) >= model.roomLeast
    }

    /// The list as wide as it was dragged — less, down to its least, while the talk alone would not fit beside it (review
    /// #2964: dragged to 460 points, at 850 the talk's Send and ⋯ went past the window's edge, Retry cut). The dragged
    /// width is kept, for a wider window; the members' list is put away before the list gives up any of it.
    private var listShown: CGFloat {
        let wanted = RoomsListEdge.clamped(listWidth)
        guard width > 0, !model.topicsPage, model.room != nil, model.talkLeast > 0 else { return wanted }
        let room = width - Look.panelGap - (look.isClassic ? 1 : 0) - model.talkLeast
        return max(RoomsListEdge.min, min(wanted, room))
    }

    var body: some View {
        HStack(spacing: 0) {
            if list {
                // Constrain and clip inside `sideCard` (as `BrowserPage` does) so narrowing the list never overflows
                // past `listShown` over the rail on the left or into the chat column under `RoomTypingLine` on the right (#5054).
                RoomsList(model: model)
                    .frame(width: listShown)
                    .clipped()
                    .sideCard(trailing: Look.panelGap)
                    .overlay(alignment: .trailing) { RoomsListEdge(width: $listWidth, shown: listShown) }
                // The classic look's place kept as it was (a clear point); the pixel look's columns are decks now.
                if look.isClassic { HairRule(color: .clear, vertical: true) }
            }
            center.frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(alignment: .top) {
                    if holidayTheme.isNewYear {
                        // MainBar already owns the full-width top sky wash; keep only particles here so no box edge cuts beside sideCards.
                        ChristmasSnowfallBand(height: 176, density: 34, backdropSoft: true, includeSky: false)
                    }
                }
                .overlay(alignment: .trailing) { membersOver }
                .animation(.easeOut(duration: 0.2), value: state.roomsMembersOver)
            if state.roomsMembers, membersFit, !model.topicsPage, let room = model.room {
                if look.isClassic { HairRule(color: .clear, vertical: true) }
                RoomMembers(model: model, room: room).frame(width: Self.membersWidth)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .background(alignment: .top) {
            if holidayTheme.isChristmas {
                // MainBar already owns the full-width top sky wash; keep only snowfall particles here so no seam appears below the garland or beside MainRail.
                ChristmasSnowfallBand(height: 96, density: 34, includeSky: false)
            }
        }
        // The bar's Members button is the Chat Room page's (the Dispatch page has none).
        .onChange(of: membersFit, initial: true) { _, fit in
            guard list else { return }
            state.roomsMembersCrowded = !fit
            if fit { state.roomsMembersOver = false }
        }
        // A member's card opened from the list laid over the room: the list goes, the card stands at the room's top
        // right where the list was (review #2960: it lay under it).
        .onChange(of: model.card) { _, card in if card != nil { state.roomsMembersOver = false } }
        .overlay { if model.sheet != nil { sheet } }
        .confirmationDialog("删除 #\(model.deletingMessage?.message.seq ?? 0)？", isPresented: Binding(get: { model.deletingMessage != nil }, set: { if !$0 { model.deletingMessage = nil } }), presenting: model.deletingMessage) { asked in
            let message = asked.message
            Button("Delete", role: .destructive) { model.delete(asked, tell: false) }
            if message.to.contains(where: { $0 != Room.you }) {
                Button("Delete and Tell Members") { model.delete(asked, tell: true) }
            }
            if let room = model.room, RoomSelection(message).ways(in: room).contains(.rewind) {
                Button("Recall and Rewind Members") { model.recall(asked) }
            }
        } message: { asked in
            Text(model.room.map { RoomSelection(asked.message).ways(in: $0).count > 1 } ?? false
                 ? "文字和附件链接会删掉，原位置留「这条消息已删除」。还没送到的成员不会再收到。「Delete and Tell Members」会发一句让已收到的成员忽略它。「Recall and Rewind Members」会把发它的成员退回到发之前、收到它的成员退回到收到之前（只退对话，代码不动；Claude Code、Codex、pi 会在新终端里接着跑，OpenCode 原地退回），其余的成员发一句让它们忽略。"
                 : "文字和附件链接会删掉，原位置留「这条消息已删除」。")
        }
        .sheet(isPresented: Binding(get: { model.filesBack != nil }, set: { if !$0 { model.filesBack = nil } })) {
            if let back = model.filesBack { FilesBackSheet(handle: back.handle, files: back.files, put: { model.putFilesBack(back, force: $0) }, cancel: { model.filesBack = nil }) }
        }
        .confirmationDialog(model.deletingSelected.map { $0.chosen.question($0.way) } ?? "", isPresented: Binding(get: { model.deletingSelected != nil }, set: { if !$0 { model.deletingSelected = nil } }), presenting: model.deletingSelected) { asked in
            Button(RoomSelectionBar.word(asked.way), role: .destructive) { model.deleteSelected(asked) }
        } message: { asked in
            if let room = model.room { Text(asked.chosen.says(asked.way, in: room)) }
        }
        .confirmationDialog(RoomClear.question(model.clearing?.name ?? ""), isPresented: Binding(get: { model.clearing != nil }, set: { if !$0 { model.clearing = nil } }), presenting: model.clearing) { asked in
            Button("Clear Messages", role: .destructive) { model.clearMessages(asked) }
            if asked.at.room == model.selected { Button("Export First…") { model.exportFirst() } }
        } message: { _ in
            Text(RoomClear.says)
        }
        .confirmationDialog("解散“\(model.room?.room.name ?? "")”？", isPresented: $model.deleting) {
            Button("Dissolve", role: .destructive) { model.delete() }
        } message: {
            Text("房间、里面的消息和共享文件夹一并删除（文件夹进废纸篓）。为这个房间新开的会话一起结束，对话记录留着可以恢复；原本就在跑的会话不受影响。" + (model.dissolvingFolder.map { "\n\n" + $0 } ?? ""))
        }
    }

    /// The members' list over the room's right while there is no room for it beside it, asked for with the bar's button.
    @ViewBuilder
    private var membersOver: some View {
        if list, !membersFit, state.roomsMembersOver, !model.topicsPage, let room = model.room {
            HStack(spacing: 0) {
                RoomScrim(help: "收起成员列表") { state.roomsMembersOver = false }
                RoomMembers(model: model, room: room).frame(width: Self.membersWidth).background { RoomScrim.lift }
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var center: some View {
        if model.topicsPage, list {
            RoomTopicsPage(model: model)
        } else if let room = model.room {
            RoomView(model: model, room: room, home: home, showTerminal: state.onShowTerminal)
        } else if model.loaded, model.rooms.isEmpty {
            EmptyStateView(
                glyph: "#", symbol: "bubble.left.and.bubble.right",
                title: "No Channels",
                message: model.error ?? "建一个频道，把正在运行的会话拉进来，它们就能互相说话。",
                isError: model.error != nil
            ) {
                HStack(spacing: 8) {
                    Button { model.open(.new) } label: { BracketLabel(word: "New Channel") }.buttonStyle(BracketButtonStyle(role: .primary))
                    Button { model.importRooms() } label: { BracketLabel(word: "Import…") }.buttonStyle(BracketButtonStyle())
                        .help("导入从另一个节点导出的群聊（.agentswitch-room.zip）。")
                }
            }
        } else if let error = model.error {
            EmptyStateView(glyph: "!", symbol: "exclamationmark.triangle", title: "Unable to Load", message: error, isError: true)
        } else {
            BrailleSpinner()
        }
    }

    private var sheet: some View {
        ZStack {
            // Its corners rounded as the page's cards are (user #623: 边角是直角不是圆角).
            RoundedRectangle(cornerRadius: look.isClassic ? Look.panelRadius : 0, style: .continuous).fill(Color.black.opacity(0.45))
                .contentShape(Rectangle()).onTapGesture { model.sheet = nil }
            switch model.sheet {
            case .notes: RoomNotesSheet(model: model)
            case .tasks: RoomTasksSheet(model: model)
            case .files: RoomFilesSheet(model: model)
            case .models: RoomModelsSheet(model: model)
            case .avatar: RoomAvatarSheet(model: model, initialLook: look)
            case .words: RoomWordsSheet(model: model)
            case .thinking: if let handle = model.thinkingOf { RoomThinkingSheet(model: model, handle: handle) }
            default: RoomSheet(model: model, kind: model.sheet ?? .new)
            }
        }
    }
}

private extension View {
    /// What waits for the user, said across the room: a band with a line under it in the pixel look; in the classic
    /// one a card with round corners that stands clear of the edges (§8.1).
    func noticeBand() -> some View { modifier(NoticeBand()) }
}

private struct NoticeBand: ViewModifier {
    @Environment(\.interfaceLook) private var look

    func body(content: Content) -> some View {
        if look.isClassic {
            content
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: Look.cardRadius, style: .continuous).fill(Color.waiting.opacity(0.14)))
                .padding(.horizontal, 12)
                .padding(.top, 6)
        } else {
            // A card as in the classic look, in pixels (§9.2): square, a 1 pt frame in the amber, a hard shadow.
            content
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.waiting.opacity(0.12))
                .background(Look.ground)
                .overlay(Rectangle().strokeBorder(Color.waiting.opacity(0.45), lineWidth: 1))
                .lifted()
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 4)   // its shadow clear of the timeline that scrolls on under it
        }
    }
}

// MARK: - the rooms

private struct RoomsList: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    @Bindable var model: RoomsModel
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack(spacing: 0) {
            // The pixel look's brackets at 11 and closer together: at 12 the label and both buttons ran into each other
            // in the column (user #620: 太挤).
            HStack(spacing: look.isClassic ? 6 : 4) {
                PartLabel("Channels").lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                Button { model.open(.models) } label: { BracketLabel(word: "Models") }.buttonStyle(BracketButtonStyle(size: look.isClassic ? 12 : 11)).fixedSize()
                    .help("管理员会话拉人时，每个配置下哪些模型能用。")
                Button { model.open(.new) } label: { BracketLabel(word: "New") }.buttonStyle(BracketButtonStyle(size: look.isClassic ? 12 : 11)).fixedSize().help("New Channel")
            }
            .padding(.horizontal, look.isClassic ? 12 : 10)
            .frame(height: 40)
            // Three groups, each folded or open as it was left (user #488, #492): what waits for the user — the
            // 等你处理 entry's list, now rows here —, the dispatch desk, and the channels.
            ScrollView {
                LazyVStack(spacing: look.isClassic ? 2 : 0) {
                    // The topics the user follows, a page of their own (user #833, as Slack's Threads; it took the
                    // place of #782's group of them here).
                    if RoomTopicEntry.load(entryWord).sidebar {
                        RoomTopicsEntryRow(count: model.followed.filter { $0.unseen && !$0.closed }.count, current: model.topicsPage) { model.topicsPage = true }
                            .padding(.top, 4)
                    }
                    if !mentions.isEmpty {
                        RoomGroupHead(title: "Mentions", count: mentionCount, hot: true, folded: $mentionsFolded)
                        if !mentionsFolded {
                            let shown = mentionsExpanded || mentions.count <= Self.mentionCap ? mentions : Array(mentions.prefix(Self.mentionCap))
                            ForEach(shown) { item in RoomMentionRow(item: item) { item.open(model) } }
                            if mentions.count > Self.mentionCap {
                                RoomMentionsToggleRow(expanded: mentionsExpanded, hidden: mentions.count - Self.mentionCap) {
                                    mentionsExpanded.toggle()
                                }
                            }
                        }
                    }
                    // The desk first, then the rooms the dispatch made (user #500).
                    let desks = model.rooms.filter(\.desk) + model.rooms.filter { $0.byDesk && !$0.desk }
                    if !desks.isEmpty {
                        RoomGroupHead(title: "Dispatch", count: desks.reduce(0) { $0 + $1.unread }, hot: desks.contains { $0.forYou }, folded: $dispatchFolded)
                        if !dispatchFolded { rows(desks) }
                    }
                    // The channels themselves (user #782: 「Topics」改名叫「Channels」 — it is the topics' list now).
                    let topics = model.rooms.filter { !$0.desk && !$0.byDesk }
                    RoomGroupHead(title: "Channels", count: topics.reduce(0) { $0 + $1.unread }, hot: topics.contains { $0.forYou }, folded: $topicsFolded)
                    if !topicsFolded { rows(topics) }
                }
                .padding(.bottom, 8)
            }
        }
        .task(id: model.attentionCount) { await model.loadAttention() }
        .onChange(of: mentions.count <= Self.mentionCap) { _, small in if small { mentionsExpanded = false } }
    }

    private static let mentionCap = 3
    @State private var mentionsExpanded = false
    @AppStorage("rooms.fold.mentions") private var mentionsFolded = false
    @AppStorage("rooms.fold.dispatch") private var dispatchFolded = false
    @AppStorage("rooms.fold.topics") private var topicsFolded = false
    @AppStorage(RoomTopicEntry.key) private var entryWord = RoomTopicEntry.both.rawValue

    private func rows(_ rooms: [RoomSummary]) -> some View {
        ForEach(rooms) { room in
            RoomListRow(room: room, current: room.id == model.selected && !model.topicsPage) { model.selected = room.id }
                .contextMenu {
                    // Pinned to the top of its group (user #371); the dispatch desk is first anyway.
                    if !room.desk {
                        Button(room.pinned ? "Unpin" : "Pin to Top") { model.setPinned(!room.pinned, room: room.id) }
                    }
                }
        }
    }

    /// What waits on the user's hand, a row each, then the channels with a message for the user and nothing else
    /// waiting in them.
    private var mentions: [RoomMention] {
        let waiting = model.attention.map { item in RoomMention(id: item.id, room: item.roomName, line: item.line, open: { $0.open(attention: item) }) }
        let held = Set(model.attention.map(\.room))
        let said = model.rooms.filter { $0.forYou && $0.unread > 0 && !held.contains($0.id) }.map { room in
            RoomMention(id: "said|\(room.id)", room: room.name, line: room.lastLine(you: youWord), open: { $0.selected = room.id })
        }
        return waiting + said
    }

    private var mentionCount: Int { mentions.count }
}

/// A row of `Mentions`: the channel, and under it who waits and for what.
struct RoomMention: Identifiable {
    let id: String
    let room: String
    let line: String
    let open: @MainActor (RoomsModel) -> Void
}

/// A group's head in the channel list: its name, how much is new in it, and the mark that folds it.
private struct RoomGroupHead: View {
    let title: String
    let count: Int
    /// Something in it is for the user: the count in amber.
    let hot: Bool
    @Binding var folded: Bool
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button { folded.toggle() } label: {
            HStack(spacing: look.isClassic ? 6 : 8) {
                LookGlyph(glyph: folded ? "▸" : "▾", symbol: folded ? "chevron.right" : "chevron.down", size: 9)
                    .foregroundStyle(Look.ink2)
                    .frame(width: look.isClassic ? 10 : 14)
                PartLabel(title)
                Spacer(minLength: 4)
                if count > 0 {
                    if look.isClassic {
                        Text(verbatim: "\(count)").font(.system(size: 10.5, weight: .bold)).foregroundStyle(hot ? Color.white : Look.ink2)
                            .padding(.horizontal, 5).frame(minWidth: 17, minHeight: 17).background(Capsule().fill(hot ? Color.waiting : Look.raised))
                    } else {
                        Text(verbatim: "[\(count)]").code(11.5).foregroundStyle(hot ? Color.waiting : Look.ink2)
                    }
                }
            }
            .padding(.horizontal, look.isClassic ? 14 : 12)
            .padding(.top, 10).padding(.bottom, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(folded ? "Expand" : "Collapse")
    }
}

private struct RoomMentionRow: View {
    let item: RoomMention
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let preview = DispatchMarkdown.preview(item.line)
        Button(action: action) {
            HStack(alignment: look.isClassic ? .firstTextBaseline : .top, spacing: 8) {
                if look.isClassic {
                    Text("@").font(.system(size: 14, weight: .regular)).foregroundStyle(Color.waiting).frame(width: 14)
                } else {
                    PixelIconView(icon: .at, color: Color.waiting).frame(width: 14, height: 18)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.room).mono(13, weight: look.isClassic ? .semibold : .regular).foregroundStyle(Look.ink).lineLimit(1).truncationMode(.tail)
                    Text(preview).font(.system(size: 11.5)).foregroundStyle(Look.ink2).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, look.isClassic ? 10 : 12)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0).fill(hovering ? Look.hover : Color.clear))
            .padding(.horizontal, look.isClassic ? 8 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(String(preview.characters))
    }
}

/// `Show N More` / `Show Less` row under `Mentions` when more than 3 mentions exist (#5219).
private struct RoomMentionsToggleRow: View {
    let expanded: Bool
    let hidden: Int
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                LookGlyph(icon: expanded ? .chevronUp : .chevronDown, symbol: expanded ? "chevron.up" : "chevron.down", size: 9.5)
                    .foregroundStyle(Look.ink2)
                    .frame(width: 14)
                Text(expanded ? "Show Less" : "Show \(hidden) More")
                    .font(look.isClassic ? .system(size: 11.5, weight: .medium) : .system(size: 11, design: .monospaced))
                    .foregroundStyle(Look.ink2)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, look.isClassic ? 10 : 12)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0).fill(hovering ? Look.hover : Color.clear))
            .padding(.horizontal, look.isClassic ? 8 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct RoomListRow: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    let room: RoomSummary
    let current: Bool
    /// Something in it the user has not seen, or that waits for them.
    private var fresh: Bool { room.unread > 0 || room.attention > 0 || room.rounds != nil }
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button(action: action) {
            // A channel: `#` and its name on one line (user #436: rooms改成channels…按照这种方式显示), what waits in it at
            // the row's end. A channel with nothing new is quieter; the 调度台 keeps its own mark. What was said last
            // is the row's help.
            HStack(spacing: 8) {
                if room.desk {
                    LookGlyph(glyph: "◆", symbol: "person.crop.circle.badge.checkmark", size: 12).foregroundStyle(current ? Color.signal : Look.ink2).frame(width: 14).help("调度台：你和调度说话的地方")
                } else if look.isClassic {
                    Text("#").font(.system(size: 15, weight: .regular)).foregroundStyle(current ? Look.ink : Look.faint).frame(width: 14)
                } else {
                    PixelIconView(icon: .hash, color: current ? Look.ink : Look.faint).frame(width: 14)
                }
                Text(room.name).mono(13, weight: look.isClassic ? (fresh || current ? .semibold : .medium) : .regular)
                    .foregroundStyle(fresh || current ? Look.ink : Look.ink2).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                if room.pinned, !room.desk {
                    LookGlyph(glyph: "⊤", symbol: "pin.fill", size: 10).foregroundStyle(Look.faint).rotationEffect(.degrees(look.isClassic ? 45 : 0)).fixedSize().help("已置顶（右键取消）")
                }
                if room.paused { Text("Paused").mono(11).foregroundStyle(Look.faint).lineLimit(1).fixedSize() }
                // Someone in it is at work (user #269, #5235): spinner only so narrow sidebars never wrap text vertically.
                if room.working > 0, !room.paused {
                    BrailleSpinner(size: 11)
                        .foregroundStyle(Color.signal)
                        .fixedSize()
                        .help(room.working == 1 ? "1 个成员正在工作" : "\(room.working) 个成员正在工作")
                }
                // Sessions went many rounds without the user (§7): the mark of what waits for you, where no count stands.
                if room.rounds != nil, room.unread == 0, !room.paused { BlinkingSquare().fixedSize().help("会话之间已经往返多次，没有你参与。") }
                if room.unread > 0 { count.fixedSize() }
            }
            .help(String(DispatchMarkdown.preview(room.lastLine(you: youWord)).characters))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, look.isClassic ? 10 : 12)
            .padding(.vertical, look.isClassic ? 6 : 7)
            // The room open is plain to see (user #301: 好像没有选中效果？): in the classic look tinted in the signal colour, as
            // the terminals' list marks its own; a row under the pointer only a light wash.
            .background(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous).fill(current ? (look.isClassic ? Color.signal.opacity(0.18) : Look.raised) : hovering ? Look.hover : Color.clear))
            .overlay(alignment: .leading) { if current, !look.isClassic { Rectangle().fill(Color.signal).frame(width: 3) } }
            .padding(.horizontal, look.isClassic ? 8 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    /// How many the user has not seen: amber when one of them is for the user (what waits for you), quiet otherwise.
    @ViewBuilder
    private var count: some View {
        if look.isClassic {
            Text(verbatim: "\(room.unread)").font(.system(size: 10.5, weight: .bold)).foregroundStyle(room.forYou ? Color.white : Look.ink2)
                .padding(.horizontal, 5).frame(minWidth: 17, minHeight: 17)
                .background(Capsule().fill(room.forYou ? Color.waiting : Look.raised))
        } else {
            Text(verbatim: "[\(room.unread)]").code(11.5).foregroundStyle(room.forYou ? Color.waiting : Look.ink2)
        }
    }
}

// MARK: - merged main bar title & controls (Batch 1B)

/// Single window-bar title for Channels and Dispatch, replacing the duplicated `MainBar` + `RoomView.head` headers.
struct RoomBarTitle: View {
    let model: RoomsModel?
    let desk: Bool
    var fallbackTitle: String? = nil
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if !desk, model?.topicsPage == true {
            DispatchTitleView(title: BarTitle("Topics"))
        } else if let room = model?.room {
            HStack(spacing: 8) {
                RoomNameThenTopic {
                    Group {
                        if desk {
                            Text("Dispatch")
                                .font(look.isClassic ? .system(size: 13, weight: .semibold) : .system(size: 12.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Look.ink).lineLimit(1).truncationMode(.tail)
                        } else if look.isClassic {
                            Text("# " + room.room.name)
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Look.ink).lineLimit(1).truncationMode(.tail)
                        } else {
                            HStack(spacing: 5) {
                                PixelIconView(icon: .hash, color: Look.ink2)
                                Text(room.room.name)
                                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced)).foregroundStyle(Look.ink).lineLimit(1).truncationMode(.tail)
                            }
                        }
                    }
                    .help(desk ? "Dispatch" : room.room.name)
                    if !desk, !room.room.topic.isEmpty {
                        Text(room.room.topic)
                            .font(look.isClassic ? .system(size: 12) : .system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Look.ink2).lineLimit(1).truncationMode(.tail)
                            .help(room.room.topic)
                    }
                }
                if room.room.endsAt != nil {
                    TimelineView(.everyMinute) { context in
                        if let says = Room.endsSays(room.room.endsAt, now: context.date) {
                            Text(says).font(.system(size: 11.5)).foregroundStyle(Color.waiting).lineLimit(1).fixedSize()
                                .help("这个房间到时自动解散：为它新开的会话一起结束（对话记录留着），被拉进来的会话不受影响。⋯ 菜单里可以取消。")
                        }
                    }
                }
            }
        } else {
            DispatchTitleView(title: BarTitle(desk ? "Dispatch" : (fallbackTitle.map { "# \($0)" } ?? "Channels")))
        }
    }
}

/// Room controls hosted directly in `MainBar` (Topics, Search, Stage, and Room Menu).
struct RoomBarControls: View {
    @Bindable var model: RoomsModel
    let desk: Bool
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @AppStorage(RoomLayout.key) private var layoutWord = RoomLayout.standard.rawValue
    @AppStorage(RoomTopicEntry.key) private var topicEntryWord = RoomTopicEntry.both.rawValue

    private var moveTargets: [(id: String?, name: String)] {
        var out: [(id: String?, name: String)] = model.nodeId == nil ? [] : [(nil, "This Mac")]
        for node in app.nodes.nodes where node.id != model.nodeId && node.state == .online { out.append((node.id, node.name)) }
        return out
    }

    var body: some View {
        if let room = model.room, desk || !model.topicsPage {
            HStack(spacing: look.isClassic ? 2 : 4) {
                if RoomTopicEntry.load(topicEntryWord).header {
                    topicsButton(room)
                }
                Button { model.searching = true } label: {
                    if look.isClassic {
                        LookGlyph(glyph: "⌕", symbol: "magnifyingglass", size: 13).foregroundStyle(Look.ink2).frame(width: 26, height: 22).contentShape(Rectangle())
                    } else {
                        PixelIconView(icon: .search, color: Look.ink2).frame(width: 26, height: 24).contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain).help("搜索这个房间（⌘F）").keyboardShortcut("f", modifiers: .command)
                if !room.stage.isEmpty {
                    Button { model.stageShown.toggle() } label: {
                        HStack(spacing: 4) {
                            if look.isClassic {
                                Image(systemName: "rectangle.righthalf.inset.filled").font(.system(size: 13))
                                Text(verbatim: "\(room.stage.count)").font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                            } else {
                                PixelIconView(icon: .side)
                                Text(verbatim: "\(room.stage.count)").font(.system(size: 11, design: .monospaced)).monospacedDigit()
                            }
                        }
                        .fixedSize()
                        .foregroundStyle(model.stageShown ? Color.signal : Look.ink2)
                        .padding(.horizontal, look.isClassic ? 5 : 7)
                        .frame(height: look.isClassic ? 22 : 24)
                        .background(!look.isClassic && model.stageShown ? Look.raised : Color.clear)
                        .overlay { if !look.isClassic && model.stageShown { Rectangle().strokeBorder(Look.line, lineWidth: 1) } }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help(model.stageShown ? "收起舞台" : "打开舞台：台上有 \(room.stage.count) 项")
                }
                Menu {
                    Button(room.tasks.isEmpty ? "Board…" : "Board \(room.tasks(.done).count)/\(room.tasks.count)…") { model.open(.tasks) }
                    Button("Files…") { model.open(.files) }
                    if model.redactOn { Button("Words…") { model.open(.words) } }
                    Button("Passwords…") { PasswordsOpener.showRoom(model.nodeId, room.room.id, room.room.name) }
                    Button(room.notes == nil ? "Notes…" : "Notes · \(room.notes!.who(you: model.youWord))…") { model.open(.notes) }
                    Picker("Layout", selection: $layoutWord) {
                        ForEach(RoomLayout.allCases, id: \.rawValue) { layout in Text(layout.title).tag(layout.rawValue) }
                    }
                    Button("Channel Settings…") { SettingsOpener.show(.channels) }
                    Divider()
                    if room.room.desk != true, let summary = model.summary {
                        Button(summary.pinned ? "Unpin Channel" : "Pin Channel to Top") { model.setPinned(!summary.pinned, room: summary.id) }
                    }
                    Button("Export Channel…") { model.exportRoom() }
                    Menu("Move to Node") {
                        let targets = moveTargets
                        if targets.isEmpty { Text("没有其他在线的节点") }
                        ForEach(targets, id: \.name) { target in
                            Button(target.name) { model.moveRoom(to: app.client(on: target.id), named: target.id == nil ? "这台 Mac" : target.name) }
                        }
                    }
                    .help("把这个群复制一份到另一个节点：消息、话题、笔记和文件都带过去，这里的群保持原样。")
                    Button("Import Channel…") { model.importRooms() }
                    Divider()
                    Button("Edit Channel…") { model.open(.edit) }
                    Picker("Reduce Interruptions", selection: Binding(
                        get: { RoomQuietOverride(quiet: room.room.quiet) },
                        set: { choice in
                            if choice != RoomQuietOverride(quiet: room.room.quiet) {
                                model.setQuiet(choice)
                            }
                        }
                    )) {
                        ForEach(RoomQuietOverride.allCases, id: \.self) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    Button(room.room.paused ? "Resume Channel" : "Pause Channel") { model.setPaused(!room.room.paused) }
                    if room.room.endsAt != nil { Button("Cancel Auto-Dissolve") { model.keepRoom() } }
                    Divider()
                    Button("Clear Messages…", role: .destructive) { model.askClear(room.room) }.disabled(model.isRecalling)
                    if room.room.desk != true {
                        Button("Dissolve Channel…", role: .destructive) { model.deleting = true }
                    }
                } label: {
                    if look.isClassic {
                        Image(systemName: "ellipsis").font(.system(size: 13, weight: .regular)).foregroundStyle(Color.secondary).frame(width: 26, height: 22).contentShape(Rectangle())
                    } else {
                        PixelMenuLabel(icon: .more, size: NSSize(width: 26, height: 24))
                    }
                }
                .menuStyle(.borderlessButton)
                .tint(Look.ink)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("看板、共享文件、置顶笔记、房间设置")
            }
        }
    }

    private func topicsButton(_ room: Room) -> some View {
        let open = room.topics.values.filter { $0.closed == nil }.count + room.threads.count
        let news = room.topics.values.contains(where: \.news)
        let shown = model.topicList && model.openTopic == nil
        return Button {
            if shown { model.topicList = false } else { model.openTopic = nil; model.topicList = true }
        } label: {
            HStack(spacing: 4) {
                if look.isClassic {
                    Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 12))
                    Text("Topics").font(.system(size: 12, weight: .medium))
                    if open > 0 { Text(verbatim: "\(open)").font(.system(size: 11, weight: .semibold)).monospacedDigit() }
                    if news { Circle().fill(Color.signal).frame(width: 5, height: 5) }
                } else {
                    PixelIconView(icon: .topics)
                    Text("Topics").font(.system(size: 11.5, design: .monospaced))
                    if open > 0 { Text(verbatim: "\(open)").font(.system(size: 11, design: .monospaced)).monospacedDigit().foregroundStyle(shown ? Color.signal : Look.ink2) }
                    if news { Rectangle().fill(Color.signal).frame(width: 4, height: 4) }
                }
            }
            .fixedSize()
            .foregroundStyle(shown ? Color.signal : Look.ink2)
            .padding(.horizontal, look.isClassic ? 7 : 6).frame(height: look.isClassic ? 22 : 24)
            .background(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous).fill(shown ? (look.isClassic ? Color.signal.opacity(0.12) : Look.raised) : Color.clear))
            .overlay {
                if shown, !look.isClassic { Rectangle().strokeBorder(Look.line, lineWidth: 1) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("这个群的话题：进行中的、已结的，可以只看关注的或有状态的（⌘⇧T）")
        .keyboardShortcut("t", modifiers: [.command, .shift])
    }
}

// MARK: - a room

struct RoomView: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    @Bindable var model: RoomsModel
    let room: Room
    let home: String
    var showTerminal: (String, String?) -> Void = { _, _ in }
    @Environment(\.interfaceLook) private var look
    @Environment(\.holidayTheme) private var holidayTheme
    @Environment(\.paletteStamp) private var paletteStamp
    /// The page seen or not, handed to the table's rows by hand: hosted apart, they would think themselves always seen
    /// and keep the typing dots moving (review #1756).
    @Environment(\.onScreen) private var onScreen
    @Environment(AppModel.self) private var app
    /// The reader is at the timeline's end (2026-11-24, user: 应该加一个回到底部的按钮): `↓ Latest` is away; `unseen`:
    /// a message came while they were reading further up, and they were left where they were.
    @State private var atEnd = true
    /// How many of the loaded rows are laid out, the newest (user #557: 消息多了之后切换群组会延迟一两秒): a room
    /// opens on its last `step`, and `step` more come in above whenever the top is reached.
    @State private var window = RoomView.step
    /// The timeline has come to rest at its end since it opened: only then does reaching the top bring more in (on
    /// its first layout it stands at the top a moment).
    @State private var rested = false
    static let step = 40
    /// How tightly messages are laid (user #548), chosen in the room's menu.
    @AppStorage(RoomLayout.key) private var layoutWord = RoomLayout.standard.rawValue
    @State private var unseen = false
    /// Which timeline draws the room (user #561): the stack, its last rows only — measured as quick to open a room
    /// as the table, 200 messages or 1000 — or the table, every row reused, all the room's past scrolled through.
    @AppStorage(RoomTimeline.key) private var timelineWord = "stack"
    @AppStorage(RoomTypingStyle.key) private var typingWord = RoomTypingStyle.hop.rawValue
    @AppStorage(RoomTopicOrder.key) private var topicOrderWord = RoomTopicOrder.started.rawValue
    @AppStorage(RoomTopicEntry.key) private var topicEntryWord = RoomTopicEntry.both.rawValue
    /// What is asked of the table: to the end, to a message.
    @State private var ask = RoomTableAsk()
    /// The message gone to, lit a moment.
    @State private var lit: Int?
    /// Files held over the room (user #914: 拖到窗口里就可以直接加入).
    @State private var dropping = false
    /// The message just sent on its way from the box to its place, over everything (user #783: 发送消息的动画从下往上飞入的
    /// 时候，经过输入框的时候会被裁减 — risen inside the timeline, it was cut at the timeline's edge). Its row waits unseen
    /// until it lands.
    @State private var flight: RoomFlight?
    /// What stands between the timeline's last row and the box's foot, for where the flight starts and lands.
    @State private var writerHeight: CGFloat = 0
    @State private var typingRowsHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The room's width, and as wide as it has to be for the stage to lie beside the talk: narrower, the stage is over it.
    @State private var width: CGFloat = 0
    @State private var least: CGFloat = 0

    /// The stage is out: something is on it, and it is not put away.
    private var stageOut: Bool { !room.stage.isEmpty && model.stageShown }
    /// The stage lies over the talk, the room too narrow for it beside it.
    private var stageOver: Bool { stageOut && width > 0 && width < least }

    var body: some View {
        RoomTalkAndStage {
            // A topic open at the side (user #568), over the talk's right edge, not beside it: the talk keeps its
            // width, so opening one lays out none of its messages again (user #695: 出来话题页面的时候很卡).
            talk.frame(maxWidth: .infinity)
            // As narrow as the talk can be, and as wide as the room has to be for the stage to lie beside it: laid so
            // by the layout.
            Color.clear.allowsHitTesting(false).accessibilityHidden(true)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { model.talkLeast = $0 }
            Color.clear.allowsHitTesting(false).accessibilityHidden(true)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { least = $0; model.roomLeast = $0 }
            // The stage beside the talk (user #368), when something is on it and it is out; over it when the room is
            // too narrow for both (lead #2926), the rest of the talk dimmed under what puts it away.
            if stageOut {
                RoomScrim(help: "收起舞台") { model.stageShown = false }.transition(.opacity)
                HairRule(color: look.isClassic ? Look.ring : Look.line, vertical: true)
                RoomStagePanel(model: model, room: room, over: stageOver)
                    .background { if stageOver { RoomScrim.lift } }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .overlay(alignment: .topTrailing) { if stageOver { memberCard } }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .animation(.easeOut(duration: 0.2), value: model.stageShown)
        .onChange(of: room.stage.count) { was, now in if now > was { model.stageShown = true; model.stageSelected = nil } }
        .onChange(of: topicOrderWord) { model.relayout() }
        // `#n` in what is said here a link to that message (lead #1582): the timeline, its topics, the drawer.
        .environment(\.roomNumbers, RoomNumbers(room, also: model.topicThread))
        .environment(\.openURL, numberLinks)
        #if DEBUG
        .onAppear {
            if RoomTopicDesign.on { model.show(demoFollowed: RoomTopicDesign.followed); model.topicList = RoomTopicDesign.list; model.topicsPage = RoomTopicDesign.page }
            if RoomTopicDesign.on, let n = RoomTopicDesign.open, let t = RoomTopicDesign.thread(n) { model.showTopic(demo: n, thread: t.0.messages) }
            if RoomsDemo.listOpen { model.topicList = true }
            if let from = RoomsDemo.openFrom { let n = model.topicFor(from); model.showTopic(demo: n, thread: RoomThread.keep(room.messages, of: n)) }
        }
        #endif
    }

    @ViewBuilder
    private var topicPanel: some View {
        if model.openTopic != nil || model.topicList {
            HStack(spacing: 0) {
                if !look.isClassic { Rectangle().fill(Look.line).frame(width: 1) }
                Group {
                    if let n = model.openTopic { RoomTopicPanel(model: model, room: room, n: n) } else { RoomTopicListPanel(model: model, room: room) }
                }
                    .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? Look.panelRadius : 0, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: look.isClassic ? Look.panelRadius : 0, style: .continuous).strokeBorder(look.isClassic ? Look.line : .clear, lineWidth: 1))
            }
            .shadow(color: .black.opacity(look.isClassic ? 0.12 : 0.25), radius: look.isClassic ? 16 : 8, x: -2)
            .padding(look.isClassic ? EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 10) : EdgeInsets())
            .frame(maxWidth: 440)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
    }

    /// The message just sent, from over the box to the foot of the timeline, where its row is once the timeline has
    /// gone to its end.
    @ViewBuilder private var flying: some View {
        if let flight {
            // The timeline's foot: its padding (the stack's and the table's alike, the line's room in it), who is answering.
            let foot = timelineFoot + typingRowsHeight
            RoomMessageRow(row: flight.row, room: room, actions: RoomRowActions())
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .scaleEffect(flight.landed ? 1 : 0.94, anchor: .bottomLeading)
                .opacity(flight.landed ? 1 : 0.4)
                .offset(y: flight.landed ? -foot : writerHeight * 0.7)
                .allowsHitTesting(false)
        }
    }

    /// The row of the user's message read back while the one on its way is still in the air: it shows when that lands.
    private func awaited(_ seq: Int) -> Bool { flight != nil && model.risen == seq }

    private func fly() {
        guard let row = model.outgoing?.row, !reduceMotion else { return }
        let at = row.message.at
        flight = RoomFlight(row: row)
        Task { @MainActor in
            // Drawn where it starts first, then sent on its way.
            try? await Task.sleep(for: .milliseconds(16))
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) { flight?.landed = true }
            try? await Task.sleep(for: .milliseconds(420))
            if flight?.row.message.at == at { flight = nil }
        }
    }

    private var talk: some View {
        VStack(spacing: 0) {
            if model.searching {
                RoomSearchBar(model: model, room: room)
                HairRule(color: look.isClassic ? .clear : Look.line)
            } else if let only = model.only {
                RoomMemberTalkBar(model: model, room: room, talk: only)
                HairRule(color: look.isClassic ? .clear : Look.line)
            }
            if room.room.paused { banner } else if let rounds = room.room.rounds { told(rounds) }
            needs
            if let said = model.problem ?? model.error { problem(said) }
            if model.isRecalling { carried("正在让成员退回，可能要几十秒…", busy: true) }
            if let carrying = model.carrying { carried(carrying.text, busy: carrying.busy) }
            VStack(spacing: 0) {
                if model.searching { RoomSearchResults(model: model, room: room) }
                else if let only = model.only { RoomMemberTalkList(model: model, room: room, talk: only).id(only.handle) } else { timeline }
            }
            // Who is answering, over the timeline's foot (user #1978: 输入框上面那条“门槛”去掉 — a strip of its own under
            // the timeline, the timeline cut off over it): the timeline runs on to the box, and keeps the line's room
            // clear under its last row (`timelineFoot`), so it neither jumps nor is covered (user #702).
            .overlay(alignment: .bottom) {
                if !model.searching, model.only == nil {
                    RoomTypingLine(handles: model.typing.map(\.handle)).animation(.easeOut(duration: 0.2), value: model.typing.map(\.handle))
                }
            }
            .overlay(alignment: .bottom) { flying }
            // A topic open at the side (user #568), over the timeline's right edge, not beside the talk: the talk keeps
            // its width, so opening one lays out none of its messages again (user #695: 出来话题页面的时候很卡); the
            // room's bar and its box stay clear.
            .overlay(alignment: .trailing) { topicPanel }
            .animation(.snappy(duration: 0.25), value: model.openTopic != nil || model.topicList)
            // Over the box below, so what flies from it is drawn whole.
            .zIndex(1)
            HairRule(color: look.isClassic ? .clear : Look.line)
            Group {
                if let selection = model.selection { RoomSelectionBar(model: model, room: room, selection: selection) } else { RoomWriter(model: model, room: room) }
            }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { writerHeight = $0 }
                // The names offered after `@` stand over the timeline's foot: while they show, the box is over the
                // timeline, not under it (user #931: the last message lay over them).
                .zIndex(model.offered.isEmpty ? 0 : 2)
        }
        .onChange(of: model.outgoing?.row.message.at) { fly() }
        // A file dropped anywhere on the room is attached, as if dropped on the box (user #914).
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            model.attach(urls: files)
            return true
        } isTargeted: { dropping = $0 }
        .overlay { if dropping { RoundedRectangle(cornerRadius: look.isClassic ? Look.panelRadius : 0, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false) } }
        #if DEBUG
        .overlay { if RoomTopicDesign.on, RoomTopicDesign.board { ZStack { Color.black.opacity(0.18); RoomTasksSheet(model: model) } } }
        #endif
        // A picture, large, paged with ‹ › (user #554).
        .overlay { if let set = model.viewing { RoomPictureViewer(model: model, set: set) } }
        // A member's card at the talk's top right; over the stage while that lies over the talk (review #2960: under it,
        // the card could not be seen), and then over the whole room.
        .overlay(alignment: .topTrailing) { if !stageOver { memberCard } }
    }

    /// A member's card, opened from its name or the members' list; a click beside it puts it away.
    @ViewBuilder private var memberCard: some View {
        if let handle = model.card, let seat = room.seat(handle), !seat.isUser {
            // Every button does what it says to the one shown, not to who has the name by the time it is pressed.
            let mark = model.naming
            let running = seat.isRemote ? nil : seat.terminal.flatMap { id in model.terminals.first { $0.id == id } }
            let openTerm: (() -> Void)? = if seat.isRemote {
                (model.nodeId == nil && seat.nodeId != nil) ? seat.terminal.map { id in { model.card = nil; showTerminal(id, seat.nodeId) } } : nil
            } else {
                seat.terminal.map { id in { model.card = nil; showTerminal(id, nil) } }
            }
            ZStack(alignment: .topTrailing) {
                Color.clear.contentShape(Rectangle()).onTapGesture { model.card = nil }
                RoomMemberCard(seat: seat, home: home, isDesk: room.room.desk == true, claim: room.claim(of: handle), setCanAdd: { on in model.named(mark) { model.setCanAdd(on, seat: handle) } },
                               setMuted: { on in model.named(mark) { model.setMuted(on, seat: handle) } }, resume: { model.named(mark) { model.resume(seat: handle) } },
                               sessions: model.terminals.filter { t in !room.seats.contains { $0.here && !$0.isRemote && $0.terminal == t.id } },
                               takeSeat: seat.waitsForSession ? { id in model.named(mark) { model.takeSeat(handle, terminal: id) } } : nil, loadSessions: { model.loadTerminals() },
                               thinking: seat.terminal == nil ? nil : { model.named(mark) { model.card = nil; model.showThinking(handle) } }, retry: { model.named(mark) { model.retry([seat]) } },
                               stage: seat.terminal == nil ? nil : { what in model.named(mark) { model.stagePut(what, handle: handle) } },
                               mention: { model.named(mark) { model.mention(handle) } }, kick: { model.named(mark) { model.kick(seat: handle) } }, end: { delete in model.named(mark) { model.end(seat: handle, delete: delete) } }, rename: { name in model.named(mark) { model.rename(seat: handle, to: name) } },
                               openTerminal: openTerm, avatar: { model.named(mark) { model.chooseAvatar(handle) } },
                               messages: { model.named(mark) { model.showOnly(handle) } }, rewindSeen: { model.named(mark) { model.rewindSeen(handle) } }, filesBack: { model.named(mark) { model.card = nil; model.lookAtFilesBack(handle) } },
                               continueChoices: seat.isRemote ? model.remoteContinueChoices(for: seat) : (running.map { model.continueChoices($0) } ?? []),
                               continueAs: { profile in
                                   if seat.isRemote {
                                       model.named(mark) { model.continueAsRemote(seat: handle, profile: profile) }
                                   } else if let running {
                                       model.named(mark) { model.continueAs(seat: handle, terminal: running, profile: profile) }
                                   }
                               },
                               modelOptions: model.seatModelOptions(for: seat, running: running),
                               baseModels: model.seatBaseModels(for: seat, running: running),
                               effortLevels: model.seatEffortLevels(for: seat, running: running),
                               changingSettings: model.seatChanging.contains(handle),
                               setModel: { id in model.named(mark) { model.setSeatModel(id, seat: handle) } },
                               setEffort: { level in model.named(mark) { model.setSeatEffort(level, seat: handle) } })
                    .padding(.top, 10).padding(.trailing, 18)
                    .task(id: handle) {
                        if seat.isRemote {
                            model.loadRemoteSeat(handle)
                        } else {
                            model.loadTerminals()
                            model.loadProfiles()
                        }
                    }
            }
        }
    }

    /// Paused: messages are written and not given (§2).
    private var banner: some View {
        HStack(spacing: 10) {
            BlinkingSquare()
            Text("房间已暂停。消息照写，不投递。").font(.system(size: 12.5)).foregroundStyle(Look.ink)
            Spacer()
            Button { model.setPaused(false) } label: { BracketLabel(word: "Resume") }.buttonStyle(BracketButtonStyle(role: .primary, size: 12))
        }
        .noticeBand()
    }

    /// Many rounds without the user (§7): told, not stopped. `OK` counts again from here; `Pause` is the user's to press.
    private func told(_ rounds: Int) -> some View {
        HStack(spacing: 10) {
            BlinkingSquare()
            Text(Room.roundsSays(rounds)).font(.system(size: 12.5)).foregroundStyle(Look.ink)
            Spacer()
            Button { model.setPaused(true) } label: { BracketLabel(word: "Pause") }.buttonStyle(BracketButtonStyle(size: 12))
            Button { model.roundsSeen() } label: { BracketLabel(word: "OK") }.buttonStyle(BracketButtonStyle(role: .primary, size: 12))
        }
        .noticeBand()
    }

    /// Splits active trust-prompt seats into local (handled by `POST /rooms/:id/trust`) vs remote (peer terminal only, `#6229`/`#6253`).
    static func splitTrustAsking(_ sessions: [RoomSeat]) -> (local: [RoomSeat], remote: [RoomSeat]) {
        let active = sessions.filter { !$0.elsewhere && $0.asks?.trust == true }
        return (active.filter { !$0.isRemote }, active.filter(\.isRemote))
    }

    /// Members that need one thing of the user, several at once (§6.2): their agents ask whether a folder is trusted,
    /// or their sessions have ended.
    @ViewBuilder
    private var needs: some View {
        let trust = Self.splitTrustAsking(room.sessions)
        let ended = room.sessions.filter { $0.state == .exited && !$0.waitsForSession && !$0.isRemote }
        let brought = room.sessions.filter(\.waitsForSession)
        let failed = room.sessions.filter { !$0.elsewhere && $0.failed != nil && $0.here }
        if !trust.local.isEmpty {
            let folders = Array(Set(trust.local.compactMap { $0.card?.cwd })).sorted()
            notice("\(trust.local.map { "@" + $0.handle }.joined(separator: " ")) 在等你确认是否信任它的文件夹，确认之前收不到消息。",
                   help: folders.joined(separator: "\n"), word: trust.local.count > 1 ? "Trust All" : "Trust",
                   also: folders.isEmpty ? nil : ("Always Trust", { model.trustAll(always: folders) })) { model.trustAll() }
        }
        if !trust.remote.isEmpty {
            let who = trust.remote.map { "@" + $0.handle }.joined(separator: " ")
            let folders = trust.remote.compactMap { $0.card?.cwd }.joined(separator: "\n")
            if model.nodeId == nil,
               let first = trust.remote.first(where: { $0.terminal != nil && $0.nodeId != nil }),
               let term = first.terminal, let peerNode = first.nodeId {
                notice("\(who) 在对端节点等你确认是否信任它的文件夹，请到终端里确认。", help: folders, word: "Terminal") {
                    showTerminal(term, peerNode)
                }
            } else {
                HStack(spacing: 10) {
                    BlinkingSquare()
                    Text("\(who) 在对端节点等你确认是否信任它的文件夹，请到对端终端里确认。")
                        .font(.system(size: 12.5)).foregroundStyle(Look.ink).lineLimit(2).help(folders)
                    Spacer()
                }
                .noticeBand()
            }
        }
        if !failed.isEmpty {
            notice("\(failed.map { "@" + $0.handle }.joined(separator: " ")) 上一轮出错结束了（\(failed.first?.failed?.line ?? "")）。",
                   help: failed.compactMap { $0.failed.map { "\($0.line)" } }.joined(separator: "\n"),
                   word: failed.count > 1 ? "Retry All" : "Retry") { model.retry(failed) }
        }
        if !brought.isEmpty {
            let nodes = Array(Set(brought.compactMap(\.from))).sorted().joined(separator: "、")
            notice("\(brought.map { "@" + $0.handle }.joined(separator: " ")) 是跟着群从 \(nodes) 搬来的，这里还没有会话，消息送不到它们。",
                   help: "点它的头像，在卡片里给它换一个这个节点上正在运行的会话；名字、头像和说过的话都不变。",
                   word: "Members") { model.card = brought.first?.handle; model.loadTerminals() }
        }
        if !ended.isEmpty {
            notice("\(ended.map { "@" + $0.handle }.joined(separator: " ")) 的会话已经结束。", help: "用同一个会话、同一个目录恢复，席位不变。",
                   word: ended.count > 1 ? "Resume All" : "Resume") { model.resumeAll() }
        }
    }

    private func notice(_ text: String, help: String, word: String, also: (String, () -> Void)? = nil, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            BlinkingSquare()
            Text(text).font(.system(size: 12.5)).foregroundStyle(Look.ink).lineLimit(2).help(help)
            Spacer()
            if let also {
                Button(action: also.1) { BracketLabel(word: also.0) }.buttonStyle(BracketButtonStyle(size: 12))
                    .help("以后在这些文件夹及其子文件夹中启动的会话不再询问：\n\(help)")
            }
            Button(action: action) { BracketLabel(word: word) }.buttonStyle(BracketButtonStyle(role: .primary, size: 12))
        }
        .noticeBand()
    }

    /// A room on its way to another node, or brought here, and what came of it.
    private func carried(_ text: String, busy: Bool) -> some View {
        HStack(spacing: 8) {
            if busy { BrailleSpinner() } else { StatusMark(level: .ok) }
            Text(text).font(.system(size: 12.5)).foregroundStyle(Look.ink).lineLimit(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer()
            if !busy {
                Button { model.dismissCarrying() } label: { LookGlyph(glyph: "×", symbol: "xmark", size: 12).foregroundStyle(Look.ink2).frame(width: 22, height: 22).contentShape(Rectangle()) }
                    .buttonStyle(.plain).help("Dismiss")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) { HairRule(color: look.isClassic ? .clear : Look.line) }
    }

    private func problem(_ text: String) -> some View {
        HStack(spacing: 8) {
            StatusMark(level: .error)
            RoomProblemText(text: text).id(text)
            Spacer()
            if model.problem != nil {
                Button { model.dismissProblem() } label: { LookGlyph(glyph: "×", symbol: "xmark", size: 12).foregroundStyle(Look.ink2).frame(width: 22, height: 22).contentShape(Rectangle()) }
                    .buttonStyle(.plain).help("Dismiss")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) { HairRule(color: look.isClassic ? .clear : Look.line) }
    }

    @ViewBuilder
    private var timeline: some View {
        if !model.rows.isEmpty, timelineWord == "table" { table } else { stack }
    }

    /// The room the line of who is answering takes over the timeline's foot (user #1978).
    private var typingRoom: CGFloat { model.searching ? 0 : RoomTypingLine.room(typingWord) }
    /// What the timeline keeps under its last row, the stack and the table alike: a little, and the line's room.
    private var timelineFoot: CGFloat { typingRoom > 0 ? 8 + typingRoom : 14 }
    /// `↓ Latest` over the timeline's foot, clear of the line of who is answering.
    private var latestFoot: CGFloat { max(10, typingRoom + 6) }

    /// The timeline's lines for the table: the room's opening, each day's line and message, what is being sent, who
    /// is answering.
    private var lines: [RoomLine] {
        var out: [RoomLine] = []
        let tight = layoutWord, scale = Look.scaled(13)
        if model.olderFailed != nil || model.canLoadOlder {
            var h = Hasher(); h.combine(model.loadingOlder); h.combine(model.olderFailed); h.combine(scale)
            out.append(RoomLine(id: "earlier", kind: .earlier(loading: model.loadingOlder, failed: model.olderFailed), shape: h.finalize()))
        } else if room.messages.first?.seq == 1 || model.olderAtStart {
            var h = Hasher(); h.combine(room.room.name); h.combine(room.room.topic); h.combine(model.taskFilter); h.combine(scale)
            out.append(RoomLine(id: "opening", kind: .opening, shape: h.finalize()))
        }
        for row in model.rows {
            if let day = row.day { out.append(RoomLine(id: "day\(row.id)", kind: .day(day), shape: day.hashValue ^ scale.hashValue)) }
            out.append(RoomLine(id: "m\(row.id)", kind: .message(row), shape: shape(row, tight: tight, scale: scale)))
        }
        if let outgoing = model.outgoingRow, model.taskFilter == nil || model.taskFilter == outgoing.message.task {
            out.append(RoomLine(id: "outgoing\(outgoing.message.at)", kind: .outgoing(outgoing), shape: shape(outgoing, tight: tight, scale: scale)))
        }
        if model.taskFilter == nil {
            let handles = typingWord == RoomTypingStyle.off.rawValue ? [] : model.typing.map(\.handle)
            out.append(RoomLine(id: "typing", kind: .typing(handles), shape: handles.hashValue))
        }
        return out
    }

    /// What a message's height depends on.
    private func shape(_ row: RoomRow, tight: String, scale: CGFloat) -> Int {
        var h = Hasher()
        let m = row.message
        h.combine(m.text); h.combine(m.files); h.combine(m.deleted); h.combine(m.rewound); h.combine(m.replyTo)
        h.combine(row.continues); h.combine(row.answers); h.combine(tight); h.combine(scale); h.combine(look.rawValue); h.combine(holidayTheme.rawValue); h.combine(paletteStamp)
        h.combine(model.openedMessages.contains("\(room.room.id)#\(m.seq)"))
        h.combine(room.receipts(of: m.seq).filter { RoomText.failed($0.receipt) }.count)
        if !model.onThisMac {
            h.combine(m.files.filter { model.picture($0) != nil }.count)
            let shown = RoomTextFiles.shown(by: m, in: room)
            if !shown.isEmpty {
                _ = model.cachedFilesStamp
                h.combine(shown.filter { model.cachedLocalURL(for: $0) != nil }.count)
            }
        }
        // Its topic's foot, come or gone, and the one line it is once closed (user #707: the foot was cut off and the
        // row over it drawn on top, the height kept from before the topic began).
        if m.topic == nil, let info = room.topics[m.seq], info.replies > 0 || info.closed != nil {
            h.combine(true); h.combine(info.closed?.text); h.combine(RoomTopicPeek.taskOf(m, room: room) != nil)
            // Its last replies over the foot, a line each (user #782).
            h.combine(info.recent.count)
        }
        h.combine(m.alsoRoom && m.topic != nil)
        // Narrower beside its choice.
        h.combine(model.selection != nil)
        // The read count beside the box takes its width first: the words wrap in what is left.
        if m.from == Room.you {
            let who = room.readers(of: m)
            h.combine(who.read.count); h.combine(who.unread.count)
            h.combine(room.receipts(of: m.seq).contains { $0.receipt == .sent || $0.receipt == .queued })
        }
        return h.finalize()
    }

    /// A row's topic (user #568): its foot under the message it hangs from (one line once closed), the topic named
    /// over a reply sent to the room as well, and the way to open it.
    private func dressed(_ row: RoomRow, _ a: RoomRowActions) -> RoomRowActions {
        var a = a
        let m = row.message
        if m.topic == nil, let info = room.topics[m.seq], info.replies > 0 || info.closed != nil {
            a.topic = RoomTopicPeek.of(info, root: m, room: room, you: youWord)
            // Its answers in the room are in the same panel (user #724): counted with the topic's, every one of them —
            // the panel counts the one right under it too, and the two numbers are to agree (user #765).
            // A chain of answers is the first one's (user #1493): c answering b answering it counted too.
            a.topic?.replies += row.answersInRoom
        }
        if m.alsoRoom, let n = m.topic { a.fromTopic = RoomTopicPeek.title(room.messages.first { $0.seq == n }, n: n, room: room) }
        a.openTopic = { model.openTopic = model.topicFor($0) }
        a.select = model.isRecalling ? nil : model.ofRow { model.select($0) }
        if model.isRecalling { a.delete = nil }
        a.chosen = model.selection.map { $0.has(m.seq) }
        if model.canSelect(to: m) { a.selectTo = model.ofRow { model.select(to: $0) } }
        if model.openTopic == m.seq { a.lit = true }
        return a
    }

    private func actions(_ row: RoomRow) -> RoomRowActions {
        let key = "\(room.room.id)#\(row.id)"
        return dressed(row, RoomRowActions(card: model.opensCard(), reply: { model.reply(to: $0) }, task: { model.openTopic = $0 },
                              jump: { model.go(to: $0) }, inTask: model.taskFilter != nil, lit: lit == row.id, poke: { model.poke($0) }, delete: model.ofRow { model.askDelete($0) }, replies: { model.openTopic = model.topicFor($0) }, onlyFrom: model.opensOnly(),
                              opened: model.openedMessages.contains(key), setOpened: { open in if open { model.openedMessages.insert(key) } else { model.openedMessages.remove(key) } }).withFiles(of: model))
    }

    /// One line as the table draws it.
    private func lineView(_ line: RoomLine) -> AnyView {
        let view: AnyView
        switch line.kind {
        case .earlier(let loading, let failed): view = AnyView(earlierRow(loading: loading, failed: failed) { Task { await model.loadOlderMessages() } })
        case .opening: view = AnyView(opening)
        case .day(let day): view = AnyView(RoomDayLine(day: day))
        case .message(let row): view = AnyView(RoomMessageRow(row: row, room: room, actions: actions(row)).opacity(awaited(row.id) ? 0 : 1))
        case .outgoing(let row):
            view = AnyView(RoomMessageRow(row: row, room: room, actions: RoomRowActions())
                .overlay(alignment: .bottomTrailing) { Text("发送中…").font(.system(size: 11)).foregroundStyle(Look.faint).padding(.trailing, 14).padding(.bottom, 3) }
                .opacity(flight == nil ? 1 : 0))
        // Measured as the stack's are (user #1033): the message flying from the box lands over them, and with them
        // left out it landed lower than its row, which then jumped up into place.
        case .typing: view = AnyView(RoomTypingRows(seats: model.typing, card: model.opensCard()).padding(.bottom, 2)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { typingRowsHeight = $0 })
        }
        // The table's rows are hosted apart: what the page knows goes down to them by hand.
        return AnyView(view.frame(maxWidth: .infinity, alignment: .topLeading).environment(\.interfaceLook, look).environment(\.holidayTheme, holidayTheme).environment(\.paletteStamp, paletteStamp).environment(\.youWord, youWord).environment(\.onScreen, onScreen)
            .environment(\.roomNumbers, RoomNumbers(room, also: model.topicThread)).environment(\.openURL, numberLinks))
    }

    /// A `#n` link clicked: to that message; any other link as it opens.
    private var numberLinks: OpenURLAction {
        OpenURLAction { [model] url in
            guard let n = RoomNumbers.number(url) else { return .systemAction }
            model.goTo(number: n)
            return .handled
        }
    }

    private var table: some View {
        RoomTable(lines: lines, roomID: room.room.id + "|" + String(describing: model.taskFilter), heights: model.lineHeights, ask: ask, foot: timelineFoot, content: lineView,
                  atEnd: { now in atEnd = now; if now { unseen = false } },
                  atTop: { if model.canLoadOlder, !model.loadingOlder, model.olderFailed == nil { Task { await model.loadOlderMessages() } } })
            .onChange(of: model.jump) {
                guard let seq = model.jump else { return }
                model.jump = nil
                ask.goTo = (seq, (ask.goTo?.n ?? 0) + 1)
                Task { @MainActor in
                    lit = seq
                    try? await Task.sleep(for: .seconds(1.6))
                    withAnimation(.easeOut(duration: 0.4)) { if lit == seq { lit = nil } }
                }
            }
            .onAppear { if let seq = model.jump { model.jump = nil; ask.goTo = (seq, (ask.goTo?.n ?? 0) + 1) } }
            // Emptied (Clear Messages): what is said next is at the end, whatever was scrolled back to before.
            .onDisappear { if model.rows.isEmpty { atEnd = true; unseen = false } }
            .onChange(of: model.outgoing?.row.message.at) { if model.outgoing != nil { ask.toEndAnimated = true; ask.toEnd += 1 } }
            .onChange(of: model.rows.last?.id) { had, now in
                // Newest deleted or cleared: none came, stay put (lead #4927).
                if let had, now.map({ $0 <= had }) ?? true { return }
                // Followed while the reader is at the end (the table does), or when it is the user's own; else left.
                if room.messages.last?.from == Room.you { ask.toEndAnimated = false; ask.toEnd += 1 } else if !atEnd { unseen = true }
            }
            .overlay(alignment: .bottom) {
                if !atEnd {
                    Button { unseen = false; ask.toEndAnimated = true; ask.toEnd += 1 } label: {
                        Text(unseen ? "↓ New" : "↓ Latest").mono(Look.size(11.5, look), weight: .medium).foregroundStyle(unseen ? Color.signal : Look.ink)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .grounded(Look.panel, radius: look.isClassic ? 13 : 0)
                            .framed(Look.line, radius: look.isClassic ? 13 : 0)
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .padding(.bottom, latestFoot)
                }
            }
    }

    @ViewBuilder
    private var stack: some View {
        if model.rows.isEmpty {
            VStack(spacing: 10) {
                Text("这个房间里还没有消息。").font(.system(size: 13)).foregroundStyle(Look.ink2)
                Text(example).font(.system(size: 12.5)).foregroundStyle(Look.faint).multilineTextAlignment(.center).lineSpacing(4)
            }
            .padding(.horizontal, 40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    // Laid out whole while there are not many (user #385: 怎么还是有白屏的bug): a lazy stack guesses the
                    // heights of the rows it has not drawn, and the page then stood past them, blank, with `↓ Latest`
                    // — the guards below did not catch every case. A room's page is 200 messages, a few pages read
                    // back at most; beyond `eagerRows` it is lazy again.
                    let shown = model.rows.suffix(window)
                    EagerOrLazy(eager: shown.count <= Self.eagerRows) {
                        if shown.count < model.rows.count {
                            // The top reached: the rows above come in, and the one that was first stays in place.
                            Button { grow(proxy, keeping: shown.first?.id, asked: true) } label: {
                                Text("Earlier Messages").font(.system(size: 12)).foregroundStyle(Color.signal).frame(maxWidth: .infinity).padding(.vertical, 8)
                            }
                            .buttonStyle(.plain)
                            .onAppear { grow(proxy, keeping: shown.first?.id) }
                        } else if model.olderFailed != nil || model.canLoadOlder {
                            earlierRow(loading: model.loadingOlder, failed: model.olderFailed) { loadOlder(proxy, keeping: shown.first?.id) }
                        } else if room.messages.first?.seq == 1 || model.olderAtStart { opening }
                        ForEach(shown) { row in
                            if let day = row.day { RoomDayLine(day: day) }
                            RoomMessageRow(row: row, room: room, actions: dressed(row, RoomRowActions(card: model.opensCard(), reply: { model.reply(to: $0) }, task: { model.openTopic = $0 },
                                                                                       jump: { model.go(to: $0) }, inTask: model.taskFilter != nil, lit: lit == row.id, poke: { model.poke($0) }, delete: model.ofRow { model.askDelete($0) }, replies: { model.openTopic = model.topicFor($0) }, onlyFrom: model.opensOnly()).withFiles(of: model)))
                                .opacity(awaited(row.id) ? 0 : 1)
                                .id(row.id)
                        }
                        if let outgoing = model.outgoingRow, model.taskFilter == nil || model.taskFilter == outgoing.message.task {
                            RoomMessageRow(row: outgoing, room: room, actions: RoomRowActions())
                                .overlay(alignment: .bottomTrailing) { Text("发送中…").font(.system(size: 11)).foregroundStyle(Look.faint).padding(.trailing, 14).padding(.bottom, 3) }
                                .opacity(flight == nil ? 1 : 0)
                                .id("outgoing")
                        }
                        if model.taskFilter == nil {
                            RoomTypingRows(seats: model.typing, card: model.opensCard())
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { typingRowsHeight = $0 }
                        }
                        // The timeline's foot, with the room of the line of who is answering over it (user #1978): over
                        // what is gone to as the end, not a padding under it, which going to the end leaves out of sight.
                        // The end itself a point high, as before: read back past it, the timeline is not at its end
                        // (review #1995).
                        Color.clear.frame(height: timelineFoot - 1)
                        Color.clear.frame(height: 1).id("end")
                            .onAppear { atEnd = true; unseen = false }
                            .onDisappear { atEnd = false }
                    }
                    .padding(.top, 10)
                    .background(GeometryReader { g in
                        let seen = g.bounds(of: .scrollView)
                        let top = g.size.height > (seen?.height ?? 0) && (seen?.minY ?? .infinity) < 40
                        Color.clear.onChange(of: top) {
                            guard top, rested else { return }
                            if shown.count < model.rows.count {
                                grow(proxy, keeping: shown.first?.id)
                            } else if model.canLoadOlder, !model.loadingOlder, model.olderFailed == nil {
                                loadOlder(proxy, keeping: shown.first?.id)
                            }
                        }
                    })
                }
                // Opened at the end. A lazy stack guesses the height of rows it has not laid out, so one jump to the
                // end can land in empty space past the rows it measured since (user #578: coming back from Terminals
                // showed a blank page and `↓ Latest`): held at the bottom, and sent there again once the rows on screen
                // are laid out.
                .defaultScrollAnchor(.bottom)
                .modifier(PastTheEnd(proxy: proxy))
                .onAppear { if let seq = model.jump { goTo(seq, proxy) } else { settle(proxy) } }
                .onChange(of: room.room.id) { window = Self.step; rested = false; settle(proxy) }
                .onChange(of: model.taskFilter) { window = Self.step; proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: model.jump) { if let seq = model.jump { goTo(seq, proxy) } }
                .onChange(of: model.outgoing?.row.message.at) { if model.outgoing != nil { withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo("end", anchor: .bottom) } } }
                .onChange(of: model.typing.map(\.handle)) { if atEnd { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) } } }
                .onChange(of: model.rows.last?.id) { had, now in
                    // Newest deleted or cleared: none came, stay put (lead #4927).
                    if let had, now.map({ $0 <= had }) ?? true { return }
                    // Followed while the reader is at the end, or when it is the user's own; else left where it is.
                    if atEnd || room.messages.last?.from == Room.you { proxy.scrollTo("end", anchor: .bottom) } else { unseen = true }
                }
                .overlay(alignment: .bottom) {
                    if !atEnd {
                        Button { unseen = false; withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) } } label: {
                            Text(unseen ? "↓ New" : "↓ Latest").mono(Look.size(11.5, look), weight: .medium).foregroundStyle(unseen ? Color.signal : Look.ink)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .grounded(Look.panel, radius: look.isClassic ? 13 : 0)
                                .framed(Look.line, radius: look.isClassic ? 13 : 0)
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .padding(.bottom, latestFoot)
                    }
                }
            }
        }
    }

    /// How many rows a room's page lays out whole before it draws them lazily.
    static let eagerRows = 400

    /// To the end, and again after the rows on screen have been measured (a lazy stack's first guess is not where
    /// they end up).
    private func settle(_ proxy: ScrollViewProxy) {
        proxy.scrollTo("end", anchor: .bottom)
        Task { @MainActor in
            for wait in [50, 150, 350] {
                try? await Task.sleep(for: .milliseconds(wait))
                if model.jump == nil { proxy.scrollTo("end", anchor: .bottom) }
            }
            rested = true
        }
    }

    /// A message gone to: brought to the middle and lit a moment.
    private func grow(_ proxy: ScrollViewProxy, keeping first: Int?, asked: Bool = false) {
        guard rested || asked, window < model.rows.count else { return }
        window += Self.step
        guard let first else { return }
        Task { @MainActor in proxy.scrollTo(first, anchor: .top) }
    }

    /// Fetches messages older than the latest 200 window from the service, holding the topmost visible message in place.
    private func loadOlder(_ proxy: ScrollViewProxy, keeping first: Int?) {
        Task { @MainActor in
            let added = await model.loadOlderMessages()
            guard added > 0 else { return }
            window = max(window, model.rows.count)
            guard let first else { return }
            for wait in [0, 30, 60] {
                try? await Task.sleep(for: .milliseconds(wait))
                proxy.scrollTo(first, anchor: .top)
            }
        }
    }

    @ViewBuilder
    private func earlierRow(loading: Bool, failed: String?, action: @escaping () -> Void) -> some View {
        if let failed {
            HStack(spacing: 8) {
                Text(failed).font(.system(size: 12)).foregroundStyle(Color.failed).lineLimit(2)
                Button(action: action) { BracketLabel(word: "Retry") }.buttonStyle(BracketButtonStyle(size: 12))
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        } else if loading {
            ProgressView().controlSize(.small)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        } else {
            Button(action: action) {
                Text("Earlier Messages").font(.system(size: 12)).foregroundStyle(Color.signal).frame(maxWidth: .infinity).padding(.vertical, 8)
            }
            .buttonStyle(.plain)
        }
    }

    private func goTo(_ seq: Int, _ proxy: ScrollViewProxy) {
        model.jump = nil
        // One above what is laid out: laid out down from it first.
        if let at = model.rows.firstIndex(where: { $0.id == seq }), model.rows.count - at > window { window = model.rows.count - at + 4 }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(seq, anchor: .center) }
            lit = seq
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation(.easeOut(duration: 0.4)) { if lit == seq { lit = nil } }
        }
    }

    /// The room's first words, over its first message (Discord's channel start): its name, its topic, where it begins.
    private var opening: some View {
        let task = model.taskFilter.flatMap { n in room.tasks.first { $0.n == n } }
        return VStack(alignment: .leading, spacing: 6) {
            Text(task.map { RoomTaskLabel.word($0.n, $0.title) } ?? "# " + room.room.name).font(.system(size: 20, weight: .bold)).foregroundStyle(Look.ink)
            let desk = task == nil && room.room.desk == true
            if let detail = task.map({ $0.detail }) ?? (room.room.topic.isEmpty || desk ? nil : room.room.topic) {
                Text(detail).font(.system(size: 13)).foregroundStyle(Look.ink2).fixedSize(horizontal: false, vertical: true)
            }
            if !desk {
                Text(task == nil ? "这是房间「\(room.room.name)」的开始。" : "这是这个任务的消息。在这里发的话都算它的。").font(.system(size: 12.5)).foregroundStyle(Look.faint)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var example: String {
        let first = room.sessions.first?.handle
        return first.map { "写一句并用 @ 指定收件人，例如：@\($0) 接口改完了吗" } ?? "先把正在运行的会话拉进来（成员栏的 Add）。"
    }
}

/// In the box's place while several messages are chosen (user #4561): how many, and what may be done with them.
struct RoomSelectionBar: View {
    @Bindable var model: RoomsModel
    let room: Room
    let selection: RoomSelection

    /// As in the question about one message.
    static func word(_ way: RoomSelection.Way) -> String {
        switch way { case .delete: "Delete"; case .tell: "Delete and Tell Members"; case .rewind: "Recall and Rewind Members" }
    }

    var body: some View {
        // Side by side where they fit, else one under another.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { count; tooMany.fixedSize(); Spacer(minLength: 8); ways; cancel }
            VStack(alignment: .leading, spacing: 8) { HStack { count; Spacer(minLength: 8); cancel }; tooMany; ways }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var count: some View {
        HStack(spacing: 8) {
            Text("\(selection.count) Selected").font(.system(size: 13, weight: .medium)).foregroundStyle(Look.ink).monospacedDigit().fixedSize()
            if model.choosingMore { BrailleSpinner() }
        }
    }

    /// Why there is no recall among the ways (lead #4744).
    @ViewBuilder private var tooMany: some View {
        if selection.tooManyToRecall { Text("超过 \(RoomSelection.limit) 条不能撤回，只能删除").font(.system(size: 12)).foregroundStyle(Look.faint) }
    }

    @ViewBuilder private var ways: some View {
        ForEach(selection.ways(in: room), id: \.self) { way in
            Button { model.askDeleteSelected(way) } label: { BracketLabel(word: Self.word(way) + "…").fixedSize() }
                .buttonStyle(BracketButtonStyle(role: .destructive)).disabled(selection.count == 0)
        }
    }

    private var cancel: some View {
        Button { model.selection = nil } label: { BracketLabel(word: "Cancel", key: "esc").fixedSize() }.buttonStyle(BracketButtonStyle()).keyboardShortcut(.cancelAction)
    }
}

/// The input (§10): the terminal's reply field, the names offered over it while an `@` is being typed, the message
/// being answered above it, and the key that sends.
private struct RoomWriter: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    @Bindable var model: RoomsModel
    let room: Room
    @Environment(\.interfaceLook) private var look

    /// The box at one line: `+` and the send button are centred on this height, at the row's foot (user #473).
    private static let boxHeight = ComposeField.minHeight + 12

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let reply = model.replyTo, let quoted = room.messages.first(where: { $0.seq == reply }) {
                HStack(spacing: 8) {
                    LookGlyph(glyph: "↩", symbol: "arrowshape.turn.up.left", size: 13)
                    Text("Reply to \(quoted.from == Room.you ? youWord : quoted.from)").mono(12)
                    // Its Markdown drawn, as in the line above a reply: the marks themselves were shown here (user #463).
                    let handles = Set(room.seats.map(\.handle))
                    Text(RoomRich.text(RoomText.quoteHead(quoted.text, handles: handles, limit: 120), handles: handles, look: look, size: 12)).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button { model.replyTo = nil } label: { LookGlyph(glyph: "×", symbol: "xmark", size: 13) }.buttonStyle(.plain).help("Close")
                }
                .foregroundStyle(Look.ink2)
            }
            if !model.files.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(model.files, id: \.self) { path in
                        HStack(spacing: 6) {
                            if let image = model.attachedThumb(path) {
                                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).frame(width: 28, height: 28).clipped()
                                    .framed(Look.line, radius: 0).onTapGesture { model.previewAttached(path) }
                            } else {
                                LookGlyph(glyph: "⎘", symbol: "paperclip", size: 12)
                            }
                            Text((path as NSString).lastPathComponent).mono(12).lineLimit(1).truncationMode(.middle).help(path)
                            Button { model.detach(path) } label: { LookGlyph(glyph: "×", symbol: "xmark", size: 12) }.buttonStyle(.plain).help("Remove")
                        }
                        .foregroundStyle(Look.ink2)
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                // `+`: files; in a room with tasks, the task this message is about too (user #438: `Task: —` under the
                // box was in the way — it shows there only once a task is chosen).
                Button { model.pickFiles() } label: { plus.frame(height: Self.boxHeight) }
                    .buttonStyle(.plain)
                    .help(model.uploading > 0 ? "正在上传…" : "Attach Files")
                ComposeField(text: $model.draft, height: $model.draftHeight, focusRequests: model.focusRequests, insert: model.insert, label: "Message",
                             placeholder: placeholder, replace: model.replace, onKey: { model.key($0) }, onCaret: { model.caretMoved($0, $1) },
                             onSubmit: { model.send() }, onFiles: { model.attach(urls: $0) }, onPasteAttachments: { model.pasteFromClipboard() }, onFocus: { _ in })
                    .frame(height: min(max(model.draftHeight, ComposeField.minHeight), ComposeField.maxHeight))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .grounded(Look.raised, radius: 17)
                    .christmasSnowdrift(radius: Look.bubbleRadius, compact: true)
                    .framed(Look.line, radius: 17)
                    .sunk()
                Button { model.send() } label: {
                    Group {
                        if model.sending { BrailleSpinner() }
                        else if look.isClassic { Image(systemName: "arrow.up").font(.system(size: 12, weight: .bold)) }
                        else { Text("Send").font(.system(size: 12, weight: .semibold, design: .monospaced)) }
                    }
                    .foregroundStyle(model.canSend ? (look.isClassic ? Color.white : Look.ground) : Look.faint)
                    .padding(.horizontal, look.isClassic ? 0 : 10)
                    .frame(width: look.isClassic ? 30 : nil, height: look.isClassic ? 30 : 34)
                    .background(sendGround)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(height: Self.boxHeight)
                .disabled(!model.canSend)
                .help(ClassicWords.help("Send ↩", in: look))
            }
            if room.room.paused {
                HStack(spacing: 12) {
                    Text("Paused")
                }
                .font(.system(size: 11.5))
                .foregroundStyle(Look.faint)
            }
        }
        .padding(.horizontal, 14)
        // Near the timeline's foot, which runs on to it (user #1978).
        .padding(.top, 6)
        .padding(.bottom, 12)
        // The names stand over the box, their foot on its top edge: hung from a line of no height there, so that
        // nothing depends on an alignment guide (one set before the padding was lost, and the names lay over the box).
        .overlay(alignment: .top) {
            Color.clear.frame(maxWidth: .infinity).frame(height: 0)
                .overlay(alignment: .bottomLeading) {
                    if !model.offered.isEmpty { names.padding(.leading, 14).padding(.bottom, 4) }
                }
        }
    }

    /// Where the message goes, said in the box (user #191): the task shown, or the room.
    private var placeholder: String {
        if room.room.desk == true { return "跟调度说要做什么…" }
        if let n = model.taskFilter { return "发消息到 " + RoomTaskLabel.word(n, room.tasks.first { $0.n == n }?.title) + "…  @ 唤醒成员" }
        return "发消息到 \(room.room.name)…  @ 唤醒成员"
    }

    /// Which task the next message is about (2026-11-24): taken from the message answered or the task the timeline
    /// shows; the user can change it or say none.
    private var plus: some View {
        LookGlyph(glyph: "+", symbol: "plus", size: 15).foregroundStyle(Look.ink2).frame(width: 30, height: look.isClassic ? 30 : 34).contentShape(Rectangle())
    }


    @ViewBuilder
    private var sendGround: some View {
        if look.isClassic {
            Circle().fill(model.canSend ? Color.signal : Look.raised)
        } else {
            Rectangle().fill(model.canSend ? Look.ink : Look.line)
        }
    }

    private var names: some View {
        RoomNamesList(room: room, names: model.offered, index: model.offeredIndex) { model.take($0) }
    }
}

/// The talk and beside it the stage, up to half the room wide and never so wide the talk is narrower than 460 points —
/// less when the talk can be no narrower than it is (a wide table in it, its cards with their buttons): the stage takes
/// what the talk leaves, and is never laid on past the room's edge, under the members beside it (lead #2812: the stage's
/// last tab cut through its icon there, and its file's lines). When the talk leaves the stage less than `stageLeast`, or
/// less than it can be, the stage is laid over the talk's right instead, as wide as it would be beside it (lead #2926:
/// beside it, it was given a sliver, an empty strip at 980 points).
///
/// Its subviews: the talk; two gauges, laid as narrow as the talk can be, and as wide as the room has to be for the stage
/// to lie beside the talk (the talk's least again while the stage is away); and while the stage is out, what dims the
/// talk under it (nothing while it is beside it), the rule at its edge and the stage.
private struct RoomTalkAndStage: Layout {
    /// The stage beside the talk is never narrower: a file, a screen, a page still read in it.
    static let stageLeast: CGFloat = 340
    static func stage(in width: CGFloat) -> CGFloat { min(max(width * 0.5, stageLeast), max(width - 460, stageLeast)) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count >= 3 else { return }
        let talk = subviews[0], gauge = subviews[2], side = Array(subviews.dropFirst(3))
        let height = bounds.height
        let talkLeast = talk.sizeThatFits(ProposedViewSize(width: 0, height: height)).width
        subviews[1].place(at: bounds.origin, proposal: ProposedViewSize(width: talkLeast, height: 0))
        guard side.count == 3 else {
            talk.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: height))
            gauge.place(at: bounds.origin, proposal: ProposedViewSize(width: talkLeast, height: 0))
            return
        }
        let (dim, rule, stage) = (side[0], side[1], side[2])
        let stageLeast = max(Self.stageLeast, stage.sizeThatFits(ProposedViewSize(width: 0, height: height)).width)
        let least = talkLeast + 1 + stageLeast
        gauge.place(at: bounds.origin, proposal: ProposedViewSize(width: least, height: 0))
        let beside = bounds.width >= least
        let stageWidth = beside ? min(Self.stage(in: bounds.width), bounds.width - 1 - talkLeast)
                                : max(0, min(bounds.width - 1, max(stageLeast, Self.stage(in: bounds.width))))
        let edge = bounds.maxX - stageWidth - 1
        talk.place(at: bounds.origin, proposal: ProposedViewSize(width: beside ? edge - bounds.minX : bounds.width, height: height))
        dim.place(at: bounds.origin, proposal: beside ? .zero : ProposedViewSize(width: edge - bounds.minX, height: height))
        rule.place(at: CGPoint(x: edge, y: bounds.minY), proposal: ProposedViewSize(width: 1, height: height))
        stage.place(at: CGPoint(x: edge + 1, y: bounds.minY), proposal: ProposedViewSize(width: stageWidth, height: height))
    }
}

/// What lies under a page laid over the room while there is no room for it beside it (the stage, the members' list):
/// the room dimmed; a click on it puts the page away (lead #2926).
private struct RoomScrim: View {
    let help: String
    let close: () -> Void

    var body: some View {
        // As dim as under a sheet (`RoomsColumns.sheet`).
        Color.black.opacity(0.45).contentShape(Rectangle()).onTapGesture(perform: close).help(help).accessibilityHidden(true)
    }

    /// Under the page laid over the room: its ground, standing off the room as a topic's panel does (`topicPanel`) —
    /// the shadow cast by the ground alone, not by what changes on the page.
    static var lift: some View { LookLift() }

    private struct LookLift: View {
        @Environment(\.interfaceLook) private var look

        var body: some View {
            Rectangle().fill(Look.ground)
                .shadow(color: .black.opacity(look.isClassic ? 0.12 : 0.25), radius: look.isClassic ? 16 : 8, x: -2)
        }
    }
}

/// A room's name in its bar and what follows it (its topic): the name as wide as it is, cut short only when the bar has
/// not room for it whole; what follows in the room left, or not at all when that is too little to say anything — a
/// lone `…` (review #2817: the name held at its whole width pushed 话题, search and ⋯ off the bar).
private struct RoomNameThenTopic: Layout {
    var spacing: CGFloat = 10
    /// Less room than this left after the name: what follows is not shown.
    var least: CGFloat = 56

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
        let whole = ideal.map(\.width).reduce(0, +) + spacing * CGFloat(max(0, ideal.count - 1))
        let height = ideal.map(\.height).max() ?? 0
        guard let width = proposal.width, width.isFinite else { return CGSize(width: whole, height: height) }
        return CGSize(width: min(width, whole), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let name = subviews.first else { return }
        let nameWidth = min(name.sizeThatFits(.unspecified).width, bounds.width)
        name.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: nameWidth, height: bounds.height))
        var x = bounds.minX + nameWidth + spacing
        for rest in subviews.dropFirst() {
            let left = bounds.maxX - x
            let width = left >= least ? min(rest.sizeThatFits(.unspecified).width, left) : 0
            rest.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + spacing
        }
    }
}

/// The members whose name begins with what is typed after `@`, and `all`: over the room's box, or a topic's reply box.
struct RoomNamesList: View {
    let room: Room
    let names: [String]
    /// The one the keys are on.
    let index: Int
    let take: (String) -> Void
    @Environment(\.interfaceLook) private var look
    /// As many rows as are seen at once; more scroll, the one the keys are on kept in sight (review #2751: a room may
    /// seat sixteen, and over a topic's reply box the first rows ran off the panel's top — Return took one not seen).
    static let shownRows = 7
    @State private var rowHeight: CGFloat = 30

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("只有 @ 到的成员会被唤醒").font(.system(size: 11)).foregroundStyle(Look.faint).padding(.horizontal, 10).padding(.top, 2).padding(.bottom, 4)
            if names.count > Self.shownRows {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) { rows }
                        .frame(height: rowHeight * CGFloat(Self.shownRows))
                        .onChange(of: index) { _, now in if names.indices.contains(now) { proxy.scrollTo(names[now]) } }
                        .onChange(of: names) { _, now in if let first = now.first { proxy.scrollTo(first) } }
                        .onAppear { if names.indices.contains(index) { proxy.scrollTo(names[index]) } }
                }
            } else {
                rows
            }
        }
        .padding(.vertical, 4)
        .frame(width: 300)
        .roomFloat()
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(names.enumerated()), id: \.element) { index, handle in
                let on = index == self.index
                let seat = room.seat(handle)
                Button { take(handle) } label: {
                    HStack(spacing: 9) {
                        if let seat, let state = seat.state { SeatStateMark(state: state, tone: seat.tone, why: seat.blockedSays) } else { Color.clear.frame(width: 10, height: 10) }
                        Text("@\(handle)").mono(12.5)
                        if let why = seat?.waitingSays {
                            // The reason alone, whole and amber (review #3658): the agent and the state word go.
                            Text(why).font(.system(size: 12)).foregroundStyle(Color.waiting).lineLimit(1)
                        } else {
                            Text(note(seat)).font(.system(size: 12)).opacity(0.7).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if let color = seat?.card?.profileColor { ProfileDot(color: color) }
                    }
                    .foregroundStyle(on && !look.isClassic ? Look.ground : Look.ink)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous).fill(on ? (look.isClassic ? Look.raised : Look.ink) : Color.clear))
                    .padding(.horizontal, look.isClassic ? 4 : 0)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .id(handle)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if index == 0, abs(height - rowHeight) > 0.5 { rowHeight = height }
                }
            }
        }
    }

    private func note(_ seat: RoomSeat?) -> String {
        guard let seat else { return "全体，只有你能用" }
        return [seat.card.map { HarnessName.display($0.agent) }, seat.stateSays.map { ClassicWords.word($0, in: look) }, seat.blockedSays].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - the members

private struct RoomMembers: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) private var youWord
    @Bindable var model: RoomsModel
    let room: Room
    @Environment(\.interfaceLook) private var look
    @Environment(\.holidayTheme) private var holidayTheme
    @Environment(\.paletteStamp) private var paletteStamp

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                PartLabel("Members")
                Spacer()
                Text(verbatim: "\(room.sessions.count + 1)").mono(11.5).foregroundStyle(Look.ink2)
                Button { model.open(.add) } label: { BracketLabel(word: "Add") }.buttonStyle(BracketButtonStyle(size: 12))
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            HairRule(color: look.isClassic ? .clear : Look.line)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(room.sessions) { seat in
                        let open = model.opensCard(), only = model.opensOnly()
                        RoomMemberRow(seat: seat) { if model.card == seat.handle { model.card = nil } else { open(seat.handle) } }
                            .contextMenu { Button("Only Messages from \(seat.isUser ? youWord : "@" + seat.handle)") { only(seat.handle) } }
                    }
                    if room.sessions.isEmpty {
                        Text("还没有会话。").font(.system(size: 12)).foregroundStyle(Look.faint).padding(.horizontal, 12).padding(.top, 10)
                    }
                }
                .padding(.top, holidayTheme.decorationsActive ? 10 : 4)
                .padding(.bottom, 10)
            }
        }
        .frame(width: 232)
        .clipped()
        .sideCard(leading: Look.panelGap, trailing: Look.panelGap)
    }
}

// MARK: - the pinned notes

/// The room's pinned notes (§9): one text every member reads and writes whole — what was agreed. The user edits it
/// here; a session writes it with its tool. Who wrote it last and when stands under the title.
private struct RoomNotesSheet: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    @Bindable var model: RoomsModel
    @State private var text = ""
    @Environment(\.interfaceLook) private var look

    private var notes: RoomNotes? { model.room?.notes }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Notes").mono(look.isClassic ? 14 : 12.5, weight: .semibold).foregroundStyle(Look.ink)
                if let notes { Text("\(notes.who(you: youWord)) · \(TimeText.at(notes.date))").mono(11.5).foregroundStyle(Look.faint) }
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(look.isClassic ? Color.clear : Look.raised)
            HairRule(color: Look.line)
            VStack(alignment: .leading, spacing: 8) {
                Text("房间里的成员都能读、能改的一份文本：约定、接口、待办。保存会整份替换。").font(.system(size: 12)).foregroundStyle(Look.faint)
                TextEditor(text: $text)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(Look.ink)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(height: 300)
                    .grounded(Look.raised, radius: Look.controlRadius)
                    .framed(Look.line, radius: Look.controlRadius)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            HairRule(color: Look.line)
            HStack(spacing: 10) {
                Spacer()
                Button { model.sheet = nil } label: { BracketLabel(word: "Cancel", key: "esc") }.buttonStyle(BracketButtonStyle()).keyboardShortcut(.cancelAction)
                Button { model.saveNotes(text) } label: { BracketLabel(word: "Save", key: "⌘↩") }
                    .buttonStyle(BracketButtonStyle(role: .primary)).keyboardShortcut(.return, modifiers: .command).disabled(text == (notes?.text ?? ""))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(width: 600)
        .roomFloat()
        .onAppear { text = notes?.text ?? "" }
    }
}

// MARK: - a room made, sessions added, a room's name changed

struct RoomSheet: View {
    @Bindable var model: RoomsModel
    let kind: RoomsModel.Sheet
    @State private var name = ""
    @State private var topic = ""
    @State private var quiet: RoomQuietOverride = .inherit
    @State private var initialQuiet: RoomQuietOverride = .inherit
    @State private var picked: [String] = []
    /// Selected remote terminals across mutually-paired peers (`#6064`).
    @State private var pickedRemote: [RoomsModel.RemotePick] = []
    /// Active peer tab in the node switcher (`nil` = This Node, `#6064`).
    @State private var selectedPeerId: String? = nil

    init(model: RoomsModel, kind: RoomsModel.Sheet, initialPeerId: String? = nil) {
        self.model = model
        self.kind = kind
        _selectedPeerId = State(initialValue: initialPeerId)
    }
    /// Sessions to start with the channel (user #504): the ones added, and the one being filled in.
    @State private var fresh: [RoomsModel.NewSession] = []
    @State private var folder = ""
    @State private var agent = "claude-code"
    @State private var profile: [String: String] = [:]
    /// The model and the thinking level for each agent; none: the agent's own.
    @State private var modelOf: [String: String] = [:]
    @State private var effortOf: [String: String] = [:]
    /// The search over the sessions to pick (2026-11-23, user: 和终端那里的搜索功能一样): by name, agent, model,
    /// profile and folder at once, and by what was said in them once typing pauses.
    @State private var query = ""
    @State private var said: [String: String] = [:]
    @State private var saidFor = ""
    /// The folder's completion, as on the new-terminal panel (user #4186).
    @State private var completion = PathCompleter()
    /// `Trust This Folder` (lead #4188): ticked again for each session added; what the service said of the folder,
    /// and the agent and folder it said it of.
    @State private var trustTicked = true
    @State private var trustCheck: TrustCheck?
    @State private var trustCheckedFor = ""
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look

    private var title: String {
        switch kind {
        case .new: "New Channel"
        case .add: "Add Sessions"
        case .edit: "Edit Channel"
        case .notes: "Notes"
        case .tasks: "Tasks"
        case .files: "Files"
        case .models: "Models"
        case .avatar: "Avatar"
        case .thinking: "Thinking"
        case .words: "Words"
        }
    }

    /// The sessions that can be seated: running on this node, and not in the room already.
    private var candidates: [TerminalInfo] {
        let seated = kind == .add ? Set(model.room?.sessions.filter { !$0.isRemote }.compactMap(\.terminal) ?? []) : []
        let all = model.terminals.filter { !seated.contains($0.id) }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { t in
            TerminalSearch.match(q, in: Self.searched(t)) != nil || (saidFor == q.lowercased() && saidOf(t) != nil)
        }
    }

    private var selectedPeer: RoomPeer? {
        guard let selectedPeerId else { return nil }
        return model.peers.first { $0.id == selectedPeerId }
    }

    /// Running sessions on the chosen remote peer that are not already seated in this room (`#6064`).
    private func remoteCandidates(for peer: RoomPeer) -> [RoomPeerTerminal] {
        let seated: Set<String> = kind == .add
            ? Set(model.room?.sessions.filter { $0.here && $0.isRemote && $0.remoteNodeName == peer.name }.compactMap(\.terminal) ?? [])
            : []
        let all = peer.terminals.filter { !seated.contains($0.id) }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { t in
            let text = [t.name, HarnessName.display(t.harness), t.model.map(ModelName.display), t.model, t.workdir].compactMap { $0 }.joined(separator: "  ")
            return TerminalSearch.match(q, in: text) != nil
        }
    }

    /// What a row is searched by, besides what was said in it.
    private static func searched(_ t: TerminalInfo) -> String {
        [t.name, HarnessName.display(t.harness), t.model.map(ModelName.display), t.model, t.profileName, t.workdir].compactMap { $0 }.joined(separator: "  ")
    }

    private func saidOf(_ t: TerminalInfo) -> String? {
        guard let session = t.agentSessionId else { return nil }
        return said["\(t.harness):\(session)"]
    }

    /// What was said, asked of the service once typing pauses; an answer to an older query is dropped.
    private func searchSaid(_ q: String) async {
        let q = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { said = [:]; saidFor = ""; return }
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled, let hits = await model.searchSaid(q), !Task.isCancelled,
              query.trimmingCharacters(in: .whitespacesAndNewlines) == q else { return }
        said = hits
        saidFor = q.lowercased()
    }

    private var ready: Bool {
        switch kind {
        case .edit: !name.trimmingCharacters(in: .whitespaces).isEmpty
        case .new: !name.trimmingCharacters(in: .whitespaces).isEmpty && !trustBlocks
        case .add: (!picked.isEmpty || !pickedRemote.isEmpty || !starting.isEmpty) && !trustBlocks
        case .notes, .tasks, .files, .models, .avatar, .words, .thinking: false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).mono(look.isClassic ? 14 : 12.5, weight: .semibold).foregroundStyle(Look.ink)
                .padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
                .background(look.isClassic ? Color.clear : Look.raised)
            HairRule(color: Look.line)
            VStack(alignment: .leading, spacing: 12) {
                if kind != .add {
                    field("Name") { RoomField(prompt: "Channel Name", text: $name) }
                    field("Topic") { RoomField(prompt: "进来的成员先读到的一句话", text: $topic) }
                }
                if kind == .edit {
                    HairRule(color: Look.line)
                    let globalQuiet = app.roomSettings.shown == (model.nodeId ?? "") ? app.roomSettings.quietMentions : nil
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(QuietMentions.title).mono(12.5).foregroundStyle(Look.ink)
                            Text(quiet.says(globalDefault: globalQuiet))
                                .font(.system(size: 11.5)).foregroundStyle(Look.ink2).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        SettingsSegments(
                            name: QuietMentions.title,
                            options: RoomQuietOverride.allCases.map { ($0.title, $0) },
                            selection: $quiet
                        )
                    }
                }
                if kind != .edit {
                    if kind == .new { HairRule(color: Look.line) }
                    if !model.peers.isEmpty {
                        nodeSwitcher
                    }
                    if let peer = selectedPeer {
                        remoteSessionsSection(peer)
                    } else {
                        newSession
                        HairRule(color: Look.line)
                        PartLabel("Running Sessions")
                        if !model.terminals.isEmpty { searchLine }
                        if candidates.isEmpty {
                            Text(!query.trimmingCharacters(in: .whitespaces).isEmpty ? "没有找到匹配的会话。" : kind == .add ? "这个节点上正在运行的会话都已经在房间里了。" : "这个节点上没有正在运行的会话。房间可以先建，之后再拉人。")
                                .font(.system(size: 12)).foregroundStyle(Look.faint)
                        } else {
                            ScrollView {
                                VStack(spacing: 0) { ForEach(candidates, id: \.id) { pick($0) } }
                            }
                            .frame(maxHeight: 240)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            HairRule(color: Look.line)
            HStack(spacing: 10) {
                if kind == .edit, model.room?.room.desk != true {
                    Button { model.sheet = nil; model.deleting = true } label: { BracketLabel(word: "Dissolve…") }.buttonStyle(BracketButtonStyle(role: .destructive))
                }
                Spacer()
                // While folders are offered, Esc and ↩ are the list's (the field has the keyboard then).
                Button { model.sheet = nil } label: { BracketLabel(word: "Cancel", key: "esc") }.buttonStyle(BracketButtonStyle()).keyboardShortcut(completion.shown ? nil : .cancelAction)
                Button(action: create) {
                    BracketLabel(word: kind == .new ? "Create" : kind == .add ? "Add" : "Save", key: "↩")
                }
                .buttonStyle(BracketButtonStyle(role: .primary)).keyboardShortcut(completion.shown ? nil : .defaultAction).disabled(!ready)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(width: 560)
        .roomFloat()
        .onAppear {
            if kind == .edit, let room = model.room {
                name = room.room.name
                topic = room.room.topic
                let current = RoomQuietOverride(quiet: room.room.quiet)
                quiet = current
                initialQuiet = current
            }
            if model.demo, let typed = RoomsDemo.folder { folder = typed }
        }
        .onChange(of: model.peers) { _, next in
            let onlineIds = Set(next.filter(\.online).map(\.id))
            pickedRemote.removeAll { pick in
                guard onlineIds.contains(pick.nodeId),
                      let peer = next.first(where: { $0.id == pick.nodeId }) else { return true }
                return !peer.terminals.contains { $0.id == pick.terminal }
            }
            if let id = selectedPeerId, !onlineIds.contains(id) {
                selectPeer(nil)
            }
        }
    }

    /// Switches the active node tab and clears hidden picks/new-session drafts so nothing off-tab submits silently (`#6064`, `#6152`, `#6162`).
    private func selectPeer(_ peerId: String?) {
        guard selectedPeerId != peerId else { return }
        selectedPeerId = peerId
        picked.removeAll()
        pickedRemote.removeAll()
        fresh.removeAll()
        folder = ""
        query = ""
        trustCheck = nil
        trustCheckedFor = ""
        trustTicked = false
    }

    private func create() {
        guard ready else { return }
        let quietChange: RoomQuietOverride? = (kind == .edit && quiet != initialQuiet) ? quiet : nil
        model.finish(name: name, topic: topic, picked: picked, pickedRemote: pickedRemote, fresh: starting, quiet: quietChange)
    }

    /// Frameless horizontal node switcher shown only when mutually-paired remote peers exist (`#6064`).
    private var nodeSwitcher: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .bottom, spacing: 16) {
                    nodeTab(title: "This Node", badge: picked.count + starting.count, online: true, selected: selectedPeerId == nil) {
                        selectPeer(nil)
                    }
                    ForEach(model.peers) { peer in
                        let count = pickedRemote.filter { $0.nodeId == peer.id }.count
                        nodeTab(title: peer.name, badge: count, online: peer.online, selected: selectedPeerId == peer.id) {
                            selectPeer(peer.id)
                        }
                    }
                }
            }
            HairRule(color: Look.line)
        }
    }

    private func nodeTab(title: String, badge: Int, online: Bool, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .center, spacing: 0) {
                HStack(spacing: 5) {
                    if !online {
                        Text(title)
                            .mono(12, weight: .regular)
                            .foregroundStyle(Look.faint)
                            .lineLimit(1)
                        Text("Offline")
                            .mono(10.5)
                            .foregroundStyle(Look.faint)
                    } else {
                        if look.isClassic {
                            Circle()
                                .fill(Color.ok.opacity(selected ? 0.85 : 0.6))
                                .frame(width: 5.5, height: 5.5)
                        } else {
                            Rectangle()
                                .fill(Color.ok.opacity(selected ? 0.9 : 0.65))
                                .frame(width: 4.5, height: 4.5)
                        }
                        Text(title)
                            .mono(12, weight: selected ? .semibold : .regular)
                            .foregroundStyle(selected ? Look.ink : Look.ink2)
                            .lineLimit(1)
                        if badge > 0 {
                            Text("(\(badge))")
                                .mono(10.5)
                                .foregroundStyle(Look.faint)
                        }
                    }
                }
                .padding(.bottom, 7)
                Rectangle()
                    .fill(selected ? Look.ink : Color.clear)
                    .frame(height: 1.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!online)
    }

    private func remoteSessionsSection(_ peer: RoomPeer) -> some View {
        let rows = remoteCandidates(for: peer)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                PartLabel("Running Sessions · \(peer.name)")
                Spacer(minLength: 4)
                Text("Remote members cannot be admins")
                    .font(.system(size: 11))
                    .foregroundStyle(Look.faint)
            }
            if !peer.terminals.isEmpty { searchLine }
            if !peer.online {
                Text("节点「\(peer.name)」当前离线，无法读取会话列表。")
                    .font(.system(size: 12)).foregroundStyle(Look.faint)
            } else if rows.isEmpty {
                Text(!query.trimmingCharacters(in: .whitespaces).isEmpty ? "没有找到匹配的远端会话。" : "「\(peer.name)」上没有可拉入的运行中会话。")
                    .font(.system(size: 12)).foregroundStyle(Look.faint)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(rows) { terminal in
                            pickRemote(terminal, on: peer)
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
    }

    private func pickRemote(_ terminal: RoomPeerTerminal, on peer: RoomPeer) -> some View {
        let item = RoomsModel.RemotePick(nodeId: peer.id, terminal: terminal.id)
        let on = pickedRemote.contains(item)
        return Button {
            if on { pickedRemote.removeAll { $0 == item } } else { pickedRemote.append(item) }
        } label: {
            HStack(spacing: 10) {
                LookChoice(on: on, multi: true, size: 12.5).foregroundStyle(on ? (look.isClassic ? Color.signal : Look.ink) : Look.ink2)
                SeatStateMark(state: terminal.seatState)
                VStack(alignment: .leading, spacing: 2) {
                    Text(ListLook.marked(terminal.name, query: query, classic: look.isClassic)).mono(12.5).foregroundStyle(Look.ink).lineLimit(1).truncationMode(.tail)
                    if !terminal.workdir.isEmpty {
                        Text(DisplayPath.short(terminal.workdir, home: NSHomeDirectory())).mono(10.5).foregroundStyle(Look.faint).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 4)
                Text([HarnessName.display(terminal.harness), terminal.model.map(ModelName.display)].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 12)).foregroundStyle(Look.ink2).lineLimit(1)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var typedFolder: String { folder.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var trustKey: String { agent + "|" + typedFolder }

    /// The box for the agent and the folder in the fields.
    private var trustBox: NewSessionTrust.Box {
        NewSessionTrust.box(remote: model.client().isRemote, agent: agent, folder: typedFolder, answered: trustCheckedFor == trustKey, check: trustCheck)
    }

    private var trustBlocks: Bool { NewSessionTrust.blocks(trustBox, ticked: trustTicked) }

    /// What the service says of the folder typed, a moment after typing stops; this Mac's folders only.
    private func checkTrust() async {
        let key = trustKey, typed = typedFolder, agent = agent
        guard !typed.isEmpty, TrustChoice.asks(agent), !model.client().isRemote else { return }
        if model.demo { trustCheck = RoomsDemo.trust; trustCheckedFor = key; return }
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        let got = try? await model.client().trustCheck(typed, harness: agent)
        guard !Task.isCancelled, key == trustKey else { return }
        trustCheck = got
        trustCheckedFor = key
    }

    /// What is started on Create: the sessions added, and the one in the fields when it has a folder.
    private var starting: [RoomsModel.NewSession] {
        let typed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        return fresh + (typed.isEmpty ? [] : [filled(typed)])
    }

    private func filled(_ folder: String) -> RoomsModel.NewSession {
        RoomsModel.NewSession(folder: folder, agent: agent, profile: chosenProfile, model: chosenModel, effort: chosenEffort,
                              trust: NewSessionTrust.request(trustBox, ticked: trustTicked))
    }

    /// The effective profile id for model lookup (including a lone `Default` configured with an API key, #5081).
    private var effectiveProfile: String { chosenProfile ?? model.profiles[agent]?.current ?? "default" }

    /// The models offered for the selected agent and profile (`profileModels` when the profile pays by key).
    private var offeredModels: [TerminalModelOption] {
        model.profileModels[agent]?[effectiveProfile]?.models ?? model.models[agent] ?? []
    }

    /// The model picked for the agent, while the agent/profile still lists it.
    private var chosenModel: String? { modelOf[agent].flatMap { id in offeredModels.contains { $0.id == id } ? id : nil } }

    /// The levels the model picked takes (the agent/profile's default model's where none is picked).
    private var levels: [String] {
        if let id = chosenModel { return offeredModels.first { $0.id == id }?.efforts ?? [] }
        if let keyDefault = model.profileModels[agent]?[effectiveProfile]?.default,
           let own = offeredModels.first(where: { $0.id == keyDefault })?.efforts { return own }
        return model.efforts[agent] ?? []
    }

    private var chosenEffort: String? { effortOf[agent].flatMap { levels.contains($0) ? $0 : nil } }

    /// The profile for the agent picked: nil where the agent has only the Mac's own.
    private var chosenProfile: String? {
        guard let list = model.profiles[agent], list.several else { return nil }
        return profile[agent].flatMap { id in list.profiles.first { $0.id == id }?.id } ?? list.offered?.id
    }

    /// A session started with the channel: its folder (typed, chosen, or dropped here), its agent, its profile.
    private var newSession: some View {
        VStack(alignment: .leading, spacing: 8) {
            PartLabel("New Session")
            ForEach(fresh) { one in
                HStack(spacing: 8) {
                    AgentSprite(harness: one.agent)
                    Text(TerminalTree.tilde(one.folder)).mono(12.5).foregroundStyle(Look.ink).lineLimit(1).truncationMode(.head)
                    if let id = one.profile, let name = model.profiles[one.agent]?.profiles.first(where: { $0.id == id })?.name {
                        Text(name).font(.system(size: 12)).foregroundStyle(Look.ink2).lineLimit(1)
                    }
                    if let id = one.model { Text([ModelName.display(id), one.effort?.capitalized].compactMap { $0 }.joined(separator: " · ")).font(.system(size: 12)).foregroundStyle(Look.ink2).lineLimit(1) }
                    Spacer(minLength: 4)
                    if one.trust == false { Text("Not Trusted").mono(11.5).foregroundStyle(Look.faint).lineLimit(1) }
                    Button { fresh.removeAll { $0.id == one.id } } label: { LookGlyph(glyph: "×", symbol: "xmark", size: 12) }.buttonStyle(.plain).foregroundStyle(Look.ink2).help("Remove")
                }
                .padding(.horizontal, 4)
            }
            HStack(spacing: 8) {
                // Folders completed as they are typed (user #4186): Tab, ↑↓, ↩ and Esc as on the new-terminal panel.
                PlainField(text: $folder, placeholder: "~/Folder", onSubmit: create,
                           onCancel: { model.sheet = nil }, completion: completion)
                    .onAppear { completion.client = { model.client() } }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .grounded(Look.raised, radius: Look.controlRadius)
                    .framed(Look.line, radius: Look.controlRadius)
                if !model.client().isRemote {
                    Button {
                        if let url = FolderPanel.choose(message: "选择新会话所在的文件夹。", startingAt: nil) { folder = url.path }
                    } label: { BracketLabel(word: "Choose…") }.buttonStyle(BracketButtonStyle(size: 12))
                }
            }
            PathCompletionList(completer: completion, text: folder) { folder = $0 }
            trustLine
            HStack(spacing: 8) {
                Picker("", selection: $agent) {
                    ForEach(TerminalListText.agents, id: \.id) { Text($0.name).tag($0.id) }
                }
                .labelsHidden().fixedSize()
                if let list = model.profiles[agent], list.several {
                    Picker("", selection: Binding(get: { chosenProfile ?? "" }, set: { profile[agent] = $0 })) {
                        ForEach(list.profiles, id: \.id) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden().fixedSize()
                }
                Spacer(minLength: 0)
            }
            // The model and how hard it thinks on a row of their own: four menus and a button did not fit one.
            HStack(spacing: 8) {
                if !offeredModels.isEmpty {
                    Picker("", selection: Binding(get: { chosenModel ?? "" }, set: { modelOf[agent] = $0.isEmpty ? nil : $0 })) {
                        Text("Default Model").tag("")
                        ForEach(offeredModels) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden().fixedSize()
                }
                if !levels.isEmpty {
                    Picker("", selection: Binding(get: { chosenEffort ?? "" }, set: { effortOf[agent] = $0.isEmpty ? nil : $0 })) {
                        Text("Default Effort").tag("")
                        ForEach(levels, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                Spacer(minLength: 4)
                Button {
                    fresh.append(filled(typedFolder))
                    folder = ""
                    trustTicked = true
                } label: { BracketLabel(word: "Add Another") }
                .buttonStyle(BracketButtonStyle(size: 12))
                .disabled(typedFolder.isEmpty || trustBlocks)
            }
        }
        // A folder dragged onto the sheet is the folder (a file: the one it is in); this Mac's only.
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.client().isRemote, let url = urls.first(where: \.isFileURL) else { return false }
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { return false }
            folder = isFolder.boolValue ? url.path : url.deletingLastPathComponent().path
            return true
        }
        .task(id: trustKey) { await checkTrust() }
    }

    /// `Trust This Folder` under the folder (lead #4188): this Mac's folders, for the agents that ask about one.
    @ViewBuilder private var trustLine: some View {
        let box = trustBox
        if box != .hidden {
            let on = NewSessionTrust.shownTicked(box, ticked: trustTicked)
            let mine = NewSessionTrust.mayToggle(box, ticked: trustTicked)
            Button { trustTicked.toggle() } label: {
                HStack(spacing: 8) {
                    LookChoice(on: on, multi: true, size: 12.5).foregroundStyle(on && mine ? Color.signal : Look.ink2)
                    Text("Trust This Folder").font(.system(size: 12.5)).foregroundStyle(mine ? Look.ink2 : Look.faint)
                    if let why = NewSessionTrust.note(box) { Text(why).font(.system(size: 12)).foregroundStyle(Look.faint).lineLimit(1) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!mine)
            .help(box == .listed ? "You trusted this folder before." : box == .open ? "Unticked, the agent asks about the folder itself when it starts." : "")
        }
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Text(label).mono(12.5).foregroundStyle(Look.ink2).frame(width: 66, alignment: .leading)
            content()
        }
    }

    /// `/ Search`, as on the Terminals page.
    private var searchLine: some View {
        HStack(spacing: look.isClassic ? 6 : 4) {
            if look.isClassic {
                Image(systemName: "magnifyingglass").font(.system(size: 11.5)).foregroundStyle(Look.faint)
            } else {
                Text("/").font(.system(size: 12.5, weight: .bold, design: .monospaced)).foregroundStyle(Color.signal)
            }
            PlainField(text: $query, placeholder: "Search",
                       font: look.isClassic ? .systemFont(ofSize: 13) : .monospacedSystemFont(ofSize: 12.5, weight: .regular),
                       takesFocusAtFirst: kind == .add,
                       onCancel: { if query.isEmpty { model.sheet = nil } else { query = "" } })
        }
        .padding(.horizontal, look.isClassic ? 8 : 6)
        .frame(height: look.isClassic ? 28 : 26)
        .background(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous).fill(look.isClassic ? Look.ink.opacity(0.07) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous).strokeBorder(look.isClassic ? Color.clear : Look.line, lineWidth: 1))
        .task(id: query) { await searchSaid(query) }
    }

    private func pick(_ terminal: TerminalInfo) -> some View {
        let on = picked.contains(terminal.id)
        // The rooms it sits in already are said beside it; it can sit in this one too.
        let held = model.roomHolding(terminal.id, besides: kind == .add ? model.selected : nil)
        return Button {
            if on { picked.removeAll { $0 == terminal.id } } else { picked.append(terminal.id) }
        } label: {
            HStack(spacing: 10) {
                LookChoice(on: on, multi: true, size: 12.5).foregroundStyle(on ? (look.isClassic ? Color.signal : Look.ink) : Look.ink2)
                SeatStateMark(state: terminal.status == "working" ? .busy : terminal.status == "waiting" ? .waiting : .idle)
                VStack(alignment: .leading, spacing: 2) {
                    Text(ListLook.marked(terminal.name, query: query, classic: look.isClassic)).mono(12.5).foregroundStyle(Look.ink).lineLimit(1).truncationMode(.tail)
                    if let words = saidOf(terminal), saidFor == query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), TerminalSearch.match(query, in: terminal.name) == nil {
                        Text(ListLook.marked(words, query: query, classic: look.isClassic)).font(.system(size: 11)).foregroundStyle(Look.ink2).lineLimit(1).truncationMode(.middle)
                    }
                }
                Text([HarnessName.display(terminal.harness), terminal.model.map(ModelName.display)].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 12)).foregroundStyle(Look.ink2).lineLimit(1)
                Spacer(minLength: 4)
                if let held { Text("In " + held.name).mono(11.5).foregroundStyle(Look.faint).lineLimit(1).truncationMode(.middle) }
                if let color = terminal.profileColor { ProfileDot(color: color) }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(held.map { "已经在房间「\($0.name)」里；也能再进这一个。" } ?? "")
    }
}


/// What went wrong, in two lines; a longer one (many members, each with a reason) opens to be read whole.
private struct RoomProblemText: View {
    let text: String
    @State private var open = false
    @State private var shown: CGFloat = 0
    @State private var whole: CGFloat = 0

    private var said: some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(Color.failed)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            said.lineLimit(open ? nil : 2).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shown = $0 }
                .background(alignment: .topLeading) {
                    said.fixedSize(horizontal: false, vertical: true).hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { whole = $0 }
                }
            if open || whole > shown + 1 {
                Button { open.toggle() } label: { Text(open ? "收起" : "展开全文").font(.system(size: 12)).foregroundStyle(Color.signal) }.buttonStyle(.plain)
            }
        }
    }
}

/// 退代码 (user #290): what putting a member's files back to before its last rewind would do, asked before it is done.
private struct FilesBackSheet: View {
    let handle: String
    let files: [RewindFile]
    let put: (Bool) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("把 @\(handle) 的文件退回到它退回的那一刻？").font(.headline)
            Text("只退它自己用 Write/Edit 改过的文件，命令行改的不算。之后又被别人改过的文件，默认不动。").font(.callout).foregroundStyle(.secondary)
            if files.isEmpty {
                Text("它在那之后没有改过文件。").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(files) { f in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(Self.word(f)).font(.caption.weight(.semibold)).foregroundStyle(Self.tint(f)).frame(width: 52, alignment: .leading)
                                Text(f.path).font(.system(.caption, design: .monospaced)).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                                if f.changed { Text("之后被改过").font(.caption).foregroundStyle(.orange) }
                            }
                        }
                    }
                }
                .frame(minHeight: 80, maxHeight: 280)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                if files.contains(where: { $0.changed && $0.unknown != true }) {
                    Button("Restore All, Including Changed") { put(true) }
                }
                Button("Restore") { put(false) }.keyboardShortcut(.defaultAction).disabled(files.allSatisfy { $0.changed || $0.unknown == true })
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private static func word(_ f: RewindFile) -> String { f.unknown == true ? "无法恢复" : f.action == "remove" ? "删除" : "恢复" }
    private static func tint(_ f: RewindFile) -> Color { f.unknown == true ? .secondary : f.action == "remove" ? .red : .accentColor }
}

/// A lazy stack guesses the height of rows it has not laid out; when the rows it then measures come out shorter, the
/// scroll view's content shrinks under a reader held at the bottom and leaves them past its end, on a blank page with
/// `↓ Latest` (user #578, #723: 偶尔还是会白屏，得向上滑动才能解除). Seen from the scroll view's own geometry, and sent back
/// to the last row at once.
/// A column of rows, laid out whole (every row measured: the scroll view knows where they end) or lazily.
struct EagerOrLazy<Content: View>: View {
    let eager: Bool
    @ViewBuilder let content: Content

    var body: some View {
        if eager { VStack(alignment: .leading, spacing: 0) { content } } else { LazyVStack(alignment: .leading, spacing: 0) { content } }
    }
}

private struct PastTheEnd: ViewModifier {
    let proxy: ScrollViewProxy

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollGeometryChange(for: Bool.self) { g in
                g.contentSize.height > g.containerSize.height && g.contentOffset.y > g.contentSize.height - g.containerSize.height + 24
            } action: { _, past in
                if past { proxy.scrollTo("end", anchor: .bottom) }
            }
        } else {
            content
        }
    }
}

/// A Markdown file a message came with, as it reads (user #1764, lead #1765): its name, `Rendered / Source`, `Done`.
private struct RoomMarkdownSheet: View {
    let model: RoomsModel
    let doc: RoomsModel.RoomMarkdown
    @Environment(\.dismiss) private var dismiss
    @State private var read: MarkdownFile.Read?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(doc.name).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            HairRule(color: Look.line)
            MarkdownDocView(text: read?.text, size: read?.size ?? 0, problem: read?.problem,
                            base: URL(fileURLWithPath: (doc.path as NSString).deletingLastPathComponent, isDirectory: true),
                            open: { model.openMarkdownLink($0, from: doc) })
        }
        .frame(minWidth: 560, idealWidth: 720, minHeight: 420, idealHeight: 640)
        .background(Look.ground)
        .task(id: doc.id) {
            if let got = doc.read { read = got; return }
            let got = await MarkdownDocRead.local(doc.local)
            if !Task.isCancelled { read = got }
        }
    }
}
