import AgentSwitchMacCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// The Chat Room page's parts (docs/chatroom-v0.md §10; concept `docs/design/concepts/chatroom.html`): a seat's face, a
// state's mark and word, a message's row, a member's row and card. Each is drawn in the look in force: pixels, keys and
// `[ Word ]` in the pixel look; dots, round corners and standard buttons in the classic one.

extension Color {
    /// The ten colours a face comes in, by day and by night.
    static let faces: [Color] = (0..<10).map { Color(nsColor: .dynamic(light: RoomFace.light[$0], dark: RoomFace.dark[$0], name: "AgentSwitchFace\($0)")) }
}

/// A seat's face (§1 头像), as its session chose it (2026-11-24, user #203: 像素风格的时候像素风头像，classic 风格的时候
/// 正常头像): in the pixel look its pixel avatar — a face of the library or drawn, or a 16 × 16 character — else the
/// seat's own face; in the classic look its emoji on a round ground, else its initials on the face's colour. The user is
/// a fixed `YOU`.
struct RoomFaceView: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    let seat: RoomSeat?
    /// The box's side; the cell is a fifth of what is left inside it.
    var side: CGFloat = 26
    var cell: CGFloat = 4
    /// Holiday ornament perched outside the avatar circle (disable for clipped 2×2 group grid tiles).
    var showHolidayHat: Bool = true
    @Environment(\.interfaceLook) private var look
    @Environment(\.holidayTheme) private var holidayTheme

    var body: some View {
        let classic = look.isClassic
        Group {
            // The user's own: `YOU`, until they choose one for this look (user #495).
            if seat?.isUser == true, (classic ? seat?.avatar?.classic == nil : seat?.avatar?.pixel == nil) {
                Text("YOU").font(.system(size: side * 0.38, weight: .bold, design: classic ? .default : .monospaced))
                    .foregroundStyle(classic ? Color.white : Look.ground)
                    .frame(width: side, height: side)
                    .background(classic ? Color.signal : Look.ink)
            } else if classic {
                RoomClassicAvatar(seat: seat, side: side)
            } else if case .grid = seat?.avatar?.pixel {
                RoomGridAvatar(pixel: seat!.avatar!.pixel!, side: side)
                    .overlay { Rectangle().strokeBorder(Look.line, lineWidth: 1) }
            } else if let face = seat.flatMap({ s in if case .face(_, let f)? = s.avatar?.pixel { return f } else { return s.face } }), !face.cells.isEmpty {
                let color = Color.faces[face.colorIndex]
                RoomFacePattern(face: face, cell: cell, color: color)
                    .frame(width: side, height: side)
                    .overlay { Rectangle().strokeBorder(color.opacity(0.45), lineWidth: 1) }
            } else {
                Text(String(seat?.handle.prefix(1) ?? "?").uppercased()).mono(side * 0.45, weight: .semibold).foregroundStyle(Look.ink2)
                    .frame(width: side, height: side)
                    .overlay { Rectangle().strokeBorder(Look.line, lineWidth: 1) }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: classic ? side / 2 : 0, style: .continuous))
        // Holiday avatar hat perched on every member avatar (hidden below 18pt, clear of top-right `↺`).
        .overlay(alignment: .top) {
            if showHolidayHat, holidayTheme.decorationsActive, side >= 18 {
                ChristmasSantaHat(side: side, classic: classic)
            }
        }
        // Taken back on Claude's safeguard (user #288): marked until the user has seen it on its card.
        .overlay(alignment: .topTrailing) {
            if let r = seat?.rewound, r.marked {
                Text("↺").font(.system(size: max(side * 0.32, 8), weight: .bold)).foregroundStyle(.white)
                    .frame(width: max(side * 0.44, 11), height: max(side * 0.44, 11))
                    .background(Circle().fill(Color.orange))
                    .offset(x: side * 0.16, y: -side * 0.16)
                    .help(r.says)
            }
        }
        .accessibilityLabel(seat.map { $0.isUser ? youWord : "@\($0.handle)" + ($0.rewound?.marked == true ? "，已退回" : "") } ?? "")
    }
}

/// A 5 × 5 face: squares that touch.
struct RoomFacePattern: View {
    let face: RoomFace
    var cell: CGFloat = 4
    let color: Color

    var body: some View {
        let cells = face.cells
        Canvas { context, _ in
            var path = Path()
            for c in cells { path.addRect(CGRect(x: CGFloat(c.x) * cell, y: CGFloat(c.y) * cell, width: cell, height: cell)) }
            context.fill(path, with: .color(color))
        }
        .frame(width: 5 * cell, height: 5 * cell)
    }
}

/// A 16 × 16 pixel character, each cell its colour, filling the box.
struct RoomGridAvatar: View {
    let pixel: RoomAvatar.Pixel
    let side: CGFloat

    var body: some View {
        let cells = pixel.cells
        Canvas { context, size in
            let step = size.width / 16
            for c in cells {
                context.fill(Path(CGRect(x: CGFloat(c.x) * step, y: CGFloat(c.y) * step, width: step + 0.3, height: step + 0.3)), with: .color(Color(red: Double((c.rgb >> 16) & 0xFF) / 255, green: Double((c.rgb >> 8) & 0xFF) / 255, blue: Double(c.rgb & 0xFF) / 255)))
            }
        }
        .frame(width: side, height: side)
        .background(Look.raised)
    }
}

/// The classic look's avatar: its emoji, or its initials, on a round ground of a face colour.
struct RoomClassicAvatar: View {
    let seat: RoomSeat?
    let side: CGFloat

    var body: some View {
        let chosen = seat?.avatar?.classic
        let bg = Color.faces[((chosen?.bg ?? seat?.face?.colorIndex ?? 0) % 10 + 10) % 10]
        ZStack {
            // None chosen (user #494, of six drawn: B): its initials in its colour on a light wash of the same — a
            // solid disc under white letters was heavy with several in a row.
            Circle().fill(bg.opacity(chosen == nil ? 0.2 : 0.28))
            if let chosen {
                Text(chosen.emoji).font(.system(size: side * 0.58))
            } else {
                Text(Self.initials(seat?.handle ?? "?")).font(.system(size: side * 0.4, weight: .bold)).foregroundStyle(bg)
            }
        }
        .frame(width: side, height: side)
    }

    /// `mac-app` → `MA`, `daemon` → `DA`, `ios2` → `IO`.
    static func initials(_ handle: String) -> String {
        let words = handle.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." }).filter { !$0.isEmpty }
        if words.count >= 2 { return words.prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased() }
        return String(handle.prefix(2)).uppercased()
    }
}

/// A seat's state as a mark (§6.1). Amber is what needs the user's hands, red what went wrong; what mends itself has no
/// colour: a grey spinner while it tries again, a dithered key (a faded dot) while it only waits.
struct SeatStateMark: View {
    let state: SeatState
    /// Drawn otherwise than its state: as what waits on the user, held at rest (`RoomSeat.tone`, lead #2988).
    var tone: SeatState.Tone? = nil
    /// What its mark says to VoiceOver besides the state's word.
    var why: String? = nil
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Group {
            switch tone ?? state.tone {
            case .working: BrailleSpinner()
            case .retrying: BrailleSpinner().saturation(0)
            case .needsYou: BlinkingSquare()
            case .ready: StatusMark(level: .ok)
            case .off: StatusMark(level: .off)
            case .failed: StatusMark(level: .error)
            case .held:
                if look.isClassic {
                    Circle().fill(Look.ink2.opacity(0.45)).frame(width: 8, height: 8)
                } else {
                    Canvas { context, _ in
                        var path = Path()
                        for y in 0..<4 { for x in 0..<4 where (x + y) % 2 == 0 { path.addRect(CGRect(x: x * 2, y: y * 2, width: 2, height: 2)) } }
                        context.fill(path, with: .color(Look.ink2))
                    }
                    .frame(width: 8, height: 8)
                }
            }
        }
        .frame(width: 10, height: 10)
        .accessibilityLabel([state.word, why].compactMap { $0 }.joined(separator: " · "))
    }
}

extension SeatState {
    /// The word's colour where a state is written out alone (the card): amber and red as the mark, the rest quiet.
    var wordColor: Color { tone.wordColor }
}

extension SeatState.Tone {
    var wordColor: Color {
        switch self {
        case .needsYou: .waiting
        case .failed: .failed
        case .working, .retrying, .ready, .off, .held: Look.ink
        }
    }
}

// MARK: - a message

/// What a message's row asks of the page.
struct RoomRowActions {
    var card: (String) -> Void = { _ in }
    var reply: (Int) -> Void = { _ in }
    /// Shows a message's file in Finder; nil where the room is another node's (the path is that node's).
    var reveal: ((String) -> Void)?
    /// Opens a message's file in a preview (Quick Look); a room on another node's: fetched from there first.
    var preview: ((String) -> Void)?
    /// A room on another node: a message's file fetched from there into Downloads and opened (a click on it).
    var open: ((String) -> Void)?
    /// A room on another node: a message's file downloaded into Downloads and revealed in Finder without opening (#5505).
    var download: ((String) -> Void)?
    /// This Mac's room: opens a local file in its default external app from the context menu (#5274).
    var openExternal: ((String) -> Void)?
    /// Saves a copy of a message's file where the user chooses (local copy or remote fetch, #5626).
    var saveAs: ((String) -> Void)?
    /// Copies an image attachment to the clipboard (#5626).
    var copyImage: ((String) -> Void)?
    /// Whether an attachment currently has a local file, cached download, or loaded image ready to drag out (#5626, #5630).
    var canDrag: ((String) -> Bool)?
    /// Builds the drag item provider for a room image or file attachment (#5626, #5630).
    var dragProvider: ((String) -> NSItemProvider?)?
    /// A room on another node: a picture a message comes with, fetched from there (nil until it has come).
    var picture: ((String) -> NSImage?)?
    /// The timeline narrowed to a task's messages (its label clicked).
    var task: (Int) -> Void = { _ in }
    /// Brings a message into view (its quote clicked).
    var jump: (Int) -> Void = { _ in }
    /// The timeline shows one task: its messages' task labels say nothing and are not drawn.
    var inTask = false
    /// Lit for a moment: the message just gone to.
    var lit = false
    /// 戳一下: what waits for these members is given to them now.
    var poke: ([String]) -> Void = { _ in }
    /// 删除消息 (user #278): asks first.
    var delete: ((RoomMessage) -> Void)?
    /// Begins choosing several, with this one (user #4561).
    var select: ((RoomMessage) -> Void)?
    /// Several are being chosen: whether this is one of them; nil: they are not.
    var chosen: Bool?
    /// All from the first one chosen to this one (user #4742); nil: not from here.
    var selectTo: ((RoomMessage) -> Void)?
    /// It can be answered from where it stands.
    var canReply = true
    /// The messages that answer this one (user #554), opened at the side with its topic (user #724).
    var replies: ((Int) -> Void)?
    /// Shown in the side panel of this message's talk: a reply to it is not quoted there (all of them are).
    var threadRoot: Int?
    /// In that panel, said in the room as well: marked so (user #725: 回复和话题如何区分).
    var inRoom = false
    /// Only this member's messages, in the talk's place.
    var onlyFrom: ((String) -> Void)?
    /// A long message opened whole, kept by the page (the table's rows are reused, and its height changes with it);
    /// nil: kept by the row itself.
    var opened: Bool?
    var setOpened: ((Bool) -> Void)?
    /// The topic hanging from this message (user #568, the design): its foot drawn in place of the replies' count.
    var topic: RoomTopicPeek?
    /// Said in a topic and sent to the room as well: the topic's title.
    var fromTopic: String?
    /// Said in its topic alone, not in the room as well (one member's messages show both).
    var topicAlone = false
    var openTopic: ((Int) -> Void)?

    /// With what shows and opens the files a message comes with: the same in the talk, the search and a topic's panel
    /// (user #4196: the panel had only their names).
    @MainActor func withFiles(of model: RoomsModel, inTopic: Bool = false) -> RoomRowActions {
        var a = self
        let here = model.onThisMac
        a.preview = { RoomPictures.isPicture($0) ? model.view(picture: $0, inTopic: inTopic) : here ? model.preview(file: $0) : model.fetch(file: $0, as: .preview) }
        a.reveal = here ? { model.reveal($0) } : nil
        a.open = here ? nil : { model.fetch(file: $0, as: .open) }
        a.download = here ? nil : { model.fetch(file: $0, as: .download) }
        a.openExternal = here ? { model.openWorkspaceFile(URL(fileURLWithPath: $0)) } : nil
        a.saveAs = { model.saveAs(file: $0) }
        a.copyImage = { model.copyImage(at: $0) }
        a.canDrag = { model.canDragFile($0) }
        a.dragProvider = { model.dragProvider(for: $0) }
        a.picture = here ? nil : { model.picture($0) }
        return a
    }
}

/// One message (§10): the speaker's face, name and the time on the first of a run; the quoted one above a reply; the
/// text with its `@names`; and, while anything is still on its way, one small line saying to whom.
struct RoomMessageRow: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    let row: RoomRow
    let room: Room
    let actions: RoomRowActions
    @State private var hovering = false
    /// A long message opened whole (user #280: 发送的消息太长的话可以折叠).
    @State private var openedHere = false
    private var expanded: Bool { actions.opened ?? openedHere }
    private func toggleExpanded() { if let set = actions.setOpened { set(!expanded) } else { openedHere.toggle() } }
    @Environment(\.interfaceLook) private var look
    @Environment(\.holidayTheme) private var holidayTheme
    /// How tightly messages are laid (user #548: 群聊信息密度很大，有没有什么排版能让它好看一些).
    @AppStorage(RoomLayout.key) private var layoutWord = RoomLayout.standard.rawValue
    private var layout: RoomLayout { RoomLayout(rawValue: layoutWord) ?? .standard }

    private var message: RoomMessage { row.message }
    private var handles: Set<String> { Set(room.seats.map(\.handle)) }
    /// Folded to this many lines when longer.
    private var foldLines: Int { layout == .roomy ? 12 : 6 }
    /// The digest: a message of several paragraphs shows its first, the rest behind 展开全文.
    private var digest: (lead: String, more: Int)? { layout == .digest && !message.deleted ? RoomLayout.digest(message.text) : nil }
    private var long: Bool { digest != nil || RoomText.isLong(message.text, lines: foldLines) }

    /// Beside the row while several are chosen.
    private var choiceWidth: CGFloat { look.isClassic ? 26 : 32 }

    @ViewBuilder
    var body: some View {
        if let chosen = actions.chosen {
            // The whole row is the choice's: no link, name or button in it is pressed meanwhile.
            shown.allowsHitTesting(false).padding(.leading, choiceWidth)
                .overlay {
                    if !message.deleted {
                        // With ⇧, all from the first one chosen to this one, as in a list.
                        Button { if (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.shift), let to = actions.selectTo { to(message) } else { actions.select?(message) } } label: {
                            LookChoice(on: chosen, multi: true).foregroundStyle(chosen ? Color.signal : Look.ink2)
                                .padding(.leading, look.isClassic ? 16 : 10).padding(.top, 9)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Select #\(message.seq)").accessibilityAddTraits(chosen ? .isSelected : [])
                        .contextMenu {
                            // Never empty: a right click on a button without a menu presses it.
                            Group {
                                if let select = actions.select {
                                    Button { select(message) } label: { Label(chosen ? "Deselect" : "Select", systemImage: chosen ? "minus.circle" : "checkmark.circle") }
                                }
                                if let to = actions.selectTo {
                                    Button { to(message) } label: { Label("Select to Here", systemImage: "checklist") }
                                }
                            }
                            .labelStyle(.titleAndIcon)
                        }
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if hovering, let to = actions.selectTo {
                        Button { to(message) } label: { BracketLabel(word: "Select to Here").fixedSize() }.buttonStyle(BracketButtonStyle(size: 12))
                            .background(look.isClassic ? Color.clear : Look.ground)
                            .padding(.trailing, 14).padding(.top, 5)
                            .help("从最先选的那条到这一条，全部选上（⇧ 点击也可以）")
                    }
                }
                .onHover { hovering = $0 }
        } else { shown }
    }

    @ViewBuilder
    private var shown: some View {
        // A topic closed (user #573: 折叠): one line in the talk, its conclusion; the rest a click away.
        if let topic = actions.topic, let conclusion = topic.closed {
            RoomTopicClosedRow(message: message, room: room, peek: topic, conclusion: conclusion) { actions.openTopic?(message.seq) }
        } else {
            full
        }
    }

    @ViewBuilder
    private var full: some View {
        let seat = room.seat(message.from)
        let classic = look.isClassic
        // Classic (user #467, beside a Discord channel): a larger round face level with the name, the quoted line
        // above both with a hook down to the face, more air between speakers.
        let face: CGFloat = classic ? 30 : 26
        let quoted = message.replyTo.flatMap { n in n == actions.threadRoot ? nil : room.messages.first { $0.seq == n } }
        let tight = layout != .roomy
        HStack(alignment: .top, spacing: 12) {
            if row.continues {
                Color.clear.frame(width: face, height: 1)
            } else {
                Button { actions.card(message.from) } label: { RoomFaceView(seat: seat, side: face, cell: classic ? 5 : 4) }.buttonStyle(.plain)
                    .padding(.top, classic ? (quoted == nil || tight ? 2 : 22) : 1)
                    .overlay(alignment: .topLeading) { if classic, quoted != nil, !tight { ReplyHook().stroke(Look.faint, lineWidth: 1.5).frame(width: 22, height: 11).offset(x: face / 2, y: 8) } }
            }
            VStack(alignment: .leading, spacing: classic ? 3 : 2) {
                if let quoted, !tight { quote(quoted).padding(.bottom, classic ? 3 : 0) }
                if !row.continues { head(seat) }
                if let from = actions.fromTopic { RoomFromTopicLine(title: from, also: !actions.topicAlone) { actions.openTopic?(message.topic ?? message.seq) } }
                // Classic (user #487: 每个人的消息分界区分度太低): what a message says, with its files, on a round block of
                // its own, as wide as it is — the user's own on the accent's tint.
                HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: classic ? 3 : 2) {
                // The tighter layouts (user #671: 回复的哪个消息一眼看不出来; #697: 包在气泡内): what it answers at the
                // top of its box, a bar and its writer's first words, as the chat programs show it.
                if let quoted, tight { slimQuote(quoted).padding(.bottom, 2) }
                if message.deleted {
                    Text("这条消息已删除").font(.system(size: Look.scaled(13))).italic().foregroundStyle(Look.faint)
                } else {
                    Group {
                        if let digest, !expanded {
                            RoomMessageText(text: digest.lead, handles: handles, size: 13, tinted: false, bold: true, lineSpacing: 3)
                                .opacity(message.rewound ? 0.55 : 1)
                        } else {
                            RoomMessageText(text: message.text, handles: handles, size: tight ? 13 : classic ? 13 : 13.5, fold: long && !expanded ? foldLines : nil,
                                            tinted: !tight, lineSpacing: tight ? 3 : 4)
                                .opacity(message.rewound ? 0.55 : 1)
                        }
                    }
                    // WeChat-style right-click (#5410): default to the message menu unless clicking inside selected text.
                    .background(RoomMessageContextAnchor(active: actions.chosen == nil))
                    if message.rewound {
                        Text("已退回 · 它退回到这之前了，不记得说过这条").font(.system(size: 11.5)).foregroundStyle(Look.faint)
                    }
                    if long {
                        Button { toggleExpanded() } label: {
                            Text(expanded ? "收起" : digest.map { "展开全文（还有 \($0.more) 段）" } ?? "展开全文").font(.system(size: 12)).foregroundStyle(Color.signal)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 2)
                    }
                }
                if !shownFiles.isEmpty { files }
                }
                // As wide as what it says (user #679: 我发送一个字也标记一整行), up to 680 in the tighter layouts.
                .modifier(RoomHug(max: tight ? 680 : .infinity))
                // A box under what was said in both looks (user #621: the pixel look as layered as the classic): the
                // classic look's round bubble; the pixel look's square one a ground a step up, yours one more.
                .padding(.horizontal, classic ? 11 : 10).padding(.vertical, classic ? 7 : 6)
                .background(RoundedRectangle(cornerRadius: classic ? Look.cardRadius : 0, style: .continuous)
                    .fill(seat?.isUser == true ? (classic ? Look.said : Look.raised) : Look.panel))
                // Who has read it, at its box's foot beside it (user #697: 已读…放在这里有点太奇怪了), not at the
                // row's far edge.
                // Its own width first (user #707: in the topic's narrow panel it lay over the words): the box wraps
                // in what is left.
                readCount.fixedSize().padding(.bottom, 1).layoutPriority(1)
                }
                .padding(.top, classic && !row.continues ? 2 : 0)
                if let topic = actions.topic {
                    RoomTopicFooter(peek: topic, room: room) { actions.openTopic?(message.seq) }
                } else if row.answers > 0, let replies = actions.replies {
                    // Who answered it (user #554: 看某个消息被谁引用回复过).
                    RoomAnswersLink(count: row.answers) { replies(message.seq) }
                        .padding(.top, 1)
                        .help("只看回复 #\(message.seq) 的消息")
                }
                failures
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, classic ? 18 : 14)
        .padding(.top, (row.continues ? (classic ? 2 : 1) : tight ? (classic ? 4 : 6) : classic ? 7 : 9) + (!row.continues && holidayTheme.decorationsActive ? 6 : 0))
        .padding(.bottom, classic ? 2 : 3)
        // Lit (its topic open, a search's find): in the classic look a round card a little in from the edges, not a
        // square band across the page (user #729: 这个直角也改一下).
        .background {
            RoundedRectangle(cornerRadius: classic ? Look.cardRadius : 0, style: .continuous)
                .fill(actions.lit ? Color.signal.opacity(0.14) : row.forYou && look.isClassic ? Color.waiting.opacity(0.07) : hovering && !classic ? Look.hover : Color.clear)
                .padding(.horizontal, classic ? 6 : 0)
        }
        .padding(.top, !row.continues && classic && !tight ? 4 : 0)
        // For the user and not yet seen: amber, the colour of what waits for you.
        .overlay(alignment: .leading) {
            if row.forYou {
                RoundedRectangle(cornerRadius: classic ? 1.5 : 0).fill(Color.waiting).frame(width: 3)
                    .padding(.leading, classic ? 6 : 0).padding(.vertical, classic ? 6 : 0)
            }
        }
        .overlay(alignment: .topTrailing) {
            if hovering, actions.chosen == nil {
                HStack(spacing: look.isClassic ? 8 : 4) {
                    Text(verbatim: "#\(message.seq)").mono(11).foregroundStyle(Look.faint).monospacedDigit()
                        .padding(.trailing, look.isClassic ? 0 : 4)
                    if actions.canReply { Button { actions.reply(message.seq) } label: {
                        LookGlyph(glyph: "↩", symbol: "arrowshape.turn.up.left", size: 13)
                            .frame(width: look.isClassic ? nil : 20, height: look.isClassic ? nil : 20)
                            .contentShape(Rectangle())
                    }
                        .buttonStyle(.plain).foregroundStyle(Look.ink2).help("Reply") }
                    // Its talk at the side, not in the room's (user #568).
                    if let openTopic = actions.openTopic, !message.deleted {
                        Button { openTopic(message.topic ?? message.seq) } label: {
                            LookGlyph(glyph: "≡", symbol: "bubble.left.and.text.bubble.right", size: 13)
                                .frame(width: look.isClassic ? nil : 20, height: look.isClassic ? nil : 20)
                                .contentShape(Rectangle())
                        }
                            .buttonStyle(.plain).foregroundStyle(Look.ink2).help("Reply in Topic")
                    }
                }
                .padding(.trailing, 14).padding(.top, row.continues ? 1 : 7)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            if !message.deleted {
                Group {
                    if actions.canReply {
                        Button { actions.reply(message.seq) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                    }
                    if let openTopic = actions.openTopic {
                        Button { openTopic(message.topic ?? message.seq) } label: { Label("Reply in Topic", systemImage: "bubble.left.and.text.bubble.right") }
                    }
                    if row.answers > 0, let replies = actions.replies {
                        Button { replies(message.seq) } label: { Label("Show \(row.answers) Repl\(row.answers == 1 ? "y" : "ies")", systemImage: "bubble.left.and.bubble.right") }
                    }
                    if let onlyFrom = actions.onlyFrom {
                        Button { onlyFrom(message.from) } label: { Label("Only Messages from \(message.from == Room.you ? youWord : "@" + message.from)", systemImage: "line.3.horizontal.decrease.circle") }
                    }
                    Button { Clipboard.copy(message.text) } label: { Label("Copy", systemImage: "doc.on.doc") }
                    ForEach(Array(RoomText.links(message.text).prefix(3)), id: \.self) { link in
                        Button { Clipboard.copy(link) } label: { Label("Copy Link  \(link.count > 48 ? String(link.prefix(48)) + "…" : link)", systemImage: "link") }
                    }
                    if long {
                        Button { toggleExpanded() } label: { Label(expanded ? "Collapse" : "Expand", systemImage: expanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical") }
                    }
                    if let delete = actions.delete {
                        Divider()
                        if let select = actions.select {
                            Button { select(message) } label: { Label("Select", systemImage: "checkmark.circle") }
                        }
                        Button(role: .destructive) { delete(message) } label: { Label("Delete Message…", systemImage: "trash") }
                    }
                }
                .labelStyle(.titleAndIcon)
            }
        }
    }

    private func head(_ seat: RoomSeat?, answers quoted: RoomMessage? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button { actions.card(message.from) } label: {
                Text(seat?.isUser == true ? youWord : message.from).mono(13, weight: .semibold).foregroundStyle(Look.ink)
            }
            .buttonStyle(.plain)
            if let agent = seat?.card?.agent {
                AgentSprite(harness: agent)
                    .scaleEffect(look.isClassic ? 0.8 : 1)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            }
            Text(TimeText.at(message.date)).mono(11.5).foregroundStyle(Look.faint)
            if let quoted {
                // The message answered, in the head's line instead of one of its own (the tighter layouts).
                Button { actions.jump(quoted.seq) } label: {
                    HStack(spacing: 4) {
                        LookGlyph(icon: .reply, symbol: "arrowshape.turn.up.left", size: 10)
                        Text(verbatim: "\(quoted.from == Room.you ? youWord : quoted.from) #\(quoted.seq)").font(.system(size: 11.5, design: look.isClassic ? .default : .monospaced))
                    }
                    .foregroundStyle(Look.faint)
                }
                .buttonStyle(.plain)
                .help(quoted.deleted ? "跳到 #\(quoted.seq)" : "跳到 #\(quoted.seq)：" + String(DispatchMarkdown.preview(RoomText.quoteHead(quoted.text, handles: handles)).characters))
            }
            if actions.inRoom { RoomAsideLabel(word: "Channel", help: "这条在群里也看得到；在这里回的只在这里，除非勾上“同时发送到群”") }
            if message.aside { RoomAsideLabel() }
            if message.relayed { RoomAsideLabel(word: "转自终端", help: "它这一轮没在群里回，这是它在终端里最后说的话，替它发到群里") }
            // Said in the room about a topic being worked on, not in it (user #837): which, and a click opens it.
            if let n = message.task, !actions.inTask, message.topic == nil, let t = room.tasks.first(where: { $0.n == n }), let topic = t.topic, topic != message.seq {
                RoomTaskLabel(n: n, title: t.title) { actions.task(topic) }
            }
        }
        .lineLimit(1)
    }

    /// The message answered, in the tighter layouts: a bar in the accent, its writer and its first words; a click goes
    /// to it.
    private func slimQuote(_ quoted: RoomMessage) -> some View {
        Button { actions.jump(quoted.seq) } label: {
            HStack(spacing: 6) {
                Rectangle().fill(Look.faint.opacity(0.6)).frame(width: 2)
                Text((quoted.from == Room.you ? youWord : quoted.from) + "：").font(.system(size: Look.scaled(12), weight: .medium)).foregroundStyle(Look.faint).fixedSize()
                if quoted.deleted {
                    Text("已删除").font(.system(size: Look.scaled(12))).italic().foregroundStyle(Look.faint)
                } else {
                    Text(DispatchMarkdown.preview(RoomText.quoteHead(quoted.text, handles: handles))).font(.system(size: Look.scaled(12))).foregroundStyle(Look.faint).truncationMode(.tail)
                }
            }
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 560, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("跳到 #\(quoted.seq)")
    }

    /// The message answered, on one line above (2026-11-24, user: 引用标识里的内容加上 md 解析): its author and its first
    /// words drawn as the message is (bold, code); a click goes to it.
    private func quote(_ quoted: RoomMessage) -> some View {
        Button { actions.jump(quoted.seq) } label: {
            HStack(spacing: 6) {
                if look.isClassic {
                    EmptyView()
                } else {
                    Text("┌─").code(12).foregroundStyle(Look.faint)
                }
                Text(quoted.from == Room.you ? youWord : quoted.from).font(.system(size: 12, weight: .medium))
                if quoted.deleted {
                    Text("已删除").font(.system(size: 12)).italic().foregroundStyle(Look.faint)
                } else {
                    Text(RoomRich.text(RoomText.quoteHead(quoted.text, handles: handles), handles: handles, look: look, size: 12)).truncationMode(.tail)
                }
            }
            .lineLimit(1)
            .foregroundStyle(Look.ink2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("跳到 #\(quoted.seq)")
    }

    /// The files a message comes with (§3 附件), as in a chat: a picture is shown, any other file is a card with its
    /// icon, name and size. A click opens it in a preview; the menu shows it in Finder. Where the room is another
    /// node's the path is that node's: a name only.
    /// With the files it came with, those its words name (a picture by its path, a Markdown link's file), read from
    /// where its writer works (§9.3, user #934; RoomTextFiles).
    private var shownFiles: [String] { RoomTextFiles.shown(by: message, in: room) }

    private var files: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(shownFiles, id: \.self) { path in
                if actions.preview == nil {
                    HStack(spacing: 6) {
                        LookGlyph(glyph: "⎘", symbol: "paperclip", size: 12)
                        Text((path as NSString).lastPathComponent).mono(12).lineLimit(1).truncationMode(.middle)
                    }
                    .foregroundStyle(Look.ink2)
                    .help(path)
                } else {
                    let isMarkdown = MarkdownFile.named(path)
                    let isPicture = RoomPictures.isPicture(path)
                    let renderedImage = actions.picture != nil ? actions.picture?(path) : RoomPictures.thumb(path)
                    let draggable = actions.canDrag?(path) == true
                    Button {
                        if isMarkdown || isPicture || actions.open == nil { actions.preview?(path) } else { actions.open?(path) }
                    } label: {
                        // Another node's room: only the picture fetched from there. A file of this Mac at the same path
                        // is another one, and was shown in its place until that came.
                        if let image = renderedImage {
                            // At the picture's own shape, so the round corners are the picture's: in a box 320 wide a
                            // narrow picture had them on its left only, the right ones out on the empty part (user #497).
                            let fit = min((actions.threadRoot == nil ? 320 : 280) / max(image.size.width, 1), 200 / max(image.size.height, 1), 1)
                            Image(nsImage: image).resizable().interpolation(.medium)
                                .frame(width: max(image.size.width * fit, 24), height: max(image.size.height * fit, 24))
                                .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? 8 : 0))
                                .framed(Look.line, radius: look.isClassic ? 8 : 0)
                                .lifted()
                        } else {
                            HStack(spacing: 9) {
                                Image(nsImage: actions.open == nil ? RoomPictures.icon(path) : RoomPictures.icon(named: path)).resizable().frame(width: 30, height: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text((path as NSString).lastPathComponent).font(.system(size: 12.5)).foregroundStyle(Look.ink).lineLimit(1).truncationMode(.middle)
                                    Text(actions.open == nil ? RoomPictures.note(path) : RoomPictures.kind(path)).mono(11).foregroundStyle(Look.faint).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(maxWidth: actions.threadRoot == nil ? 300 : 280, alignment: .leading)
                            .grounded(Look.raised, radius: look.isClassic ? 8 : 0)
                            .framed(Look.line, radius: look.isClassic ? 8 : 0)
                            .lifted()
                            .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    .help(isMarkdown ? "点开：预览 Markdown\n\(path)" : (isPicture || actions.open == nil ? path : "点开：下载到「下载」文件夹并打开\n\(path)"))
                    .contextMenu {
                        Group {
                            if isMarkdown {
                                Button { actions.preview?(path) } label: { Label("Preview Markdown", systemImage: "doc.richtext") }
                                if let open = actions.open {
                                    Button { open(path) } label: { Label("Download and Open", systemImage: "arrow.down.doc") }
                                }
                                if let download = actions.download {
                                    Button { download(path) } label: { Label("Download", systemImage: "arrow.down.circle") }
                                }
                                if let openExternal = actions.openExternal {
                                    Button { openExternal(path) } label: { Label("Open in Default App", systemImage: "arrow.up.forward.app") }
                                }
                                if let reveal = actions.reveal {
                                    Button { reveal(path) } label: { Label("Show in Finder", systemImage: "folder") }
                                }
                                if let saveAs = actions.saveAs {
                                    Button { saveAs(path) } label: { Label("Save As…", systemImage: "square.and.arrow.down") }
                                }
                                Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(path, forType: .string) } label: { Label("Copy Path", systemImage: "doc.on.doc") }
                            } else {
                                if isPicture, renderedImage != nil, let copyImage = actions.copyImage {
                                    Button { copyImage(path) } label: { Label("Copy Image", systemImage: "photo.on.rectangle") }
                                }
                                if let open = actions.open {
                                    Button { open(path) } label: { Label("Download and Open", systemImage: "arrow.down.doc") }
                                }
                                Button { actions.preview?(path) } label: { Label("Quick Look", systemImage: "eye") }
                                if let download = actions.download {
                                    Button { download(path) } label: { Label("Download", systemImage: "arrow.down.circle") }
                                }
                                if let openExternal = actions.openExternal {
                                    Button { openExternal(path) } label: { Label("Open in Default App", systemImage: "arrow.up.forward.app") }
                                }
                                if let reveal = actions.reveal {
                                    Button { reveal(path) } label: { Label("Show in Finder", systemImage: "folder") }
                                }
                                if let saveAs = actions.saveAs {
                                    Button { saveAs(path) } label: { Label("Save As…", systemImage: "square.and.arrow.down") }
                                }
                                Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(path, forType: .string) } label: { Label("Copy Path", systemImage: "doc.on.doc") }
                            }
                        }
                        .labelStyle(.titleAndIcon)
                    }
                    .modifier(OptionalFileDrag(enabled: draggable) { actions.dragProvider?(path) ?? NSItemProvider() })
                }
            }
        }
        .padding(.top, 4)
    }

    /// How many of those the user's message was for have read it (user #191: 回执只显示几个已读，停上去看是谁):
    /// `2/3 已读` at the message's foot, the names and where each stands when the pointer rests on it. On the user's
    /// own messages that were for someone only.
    @ViewBuilder
    private var readCount: some View {
        let who = room.readers(of: message)
        let total = who.read.count + who.unread.count
        if message.from == Room.you, total > 0 {
            HStack(spacing: 8) {
                // Still on its way to someone busy (user #236): 戳一下 gives it now.
                let waiting = room.receipts(of: message.seq).filter { $0.receipt == .sent || $0.receipt == .queued }.map(\.handle)
                if !waiting.isEmpty {
                    Button { actions.poke(waiting) } label: { Text("戳一下").mono(11).foregroundStyle(Color.signal) }
                        .buttonStyle(.plain)
                        .help("现在就送到 \(waiting.map { "@" + $0 }.joined(separator: " "))：先打断它手上的事（Esc），再把消息打进它的终端")
                }
                Text("\(who.read.count)/\(total) 已读").mono(11).foregroundStyle(who.unread.isEmpty ? Look.faint : Look.ink2)
                    .help(readHelp(who))
            }
        }
    }

    private func readHelp(_ who: (read: [String], unread: [String])) -> String {
        let open = Dictionary(room.receipts(of: message.seq).map { ($0.handle, $0.receipt) }, uniquingKeysWith: { a, _ in a })
        // 已读: it had the message whole. Given, but only a line of it (with another one it was woken for): said so, not
        // the bare 未读 of one it never got (user #583).
        let lines = who.read.map { "✓ \($0) 已读" } + who.unread.map { handle in
            open[handle].map { RoomText.receipt($0, to: room.seat(handle), handle: handle, classic: true, you: youWord) } ?? "○ \(handle) 已送到，还没读全文"
        }
        return lines.joined(separator: "\n")
    }

    /// What could not be given: said under the message, in red, whoever wrote it — the one thing of a receipt that
    /// asks something of the user.
    @ViewBuilder
    private var failures: some View {
        let failed = room.receipts(of: message.seq).filter { RoomText.failed($0.receipt) }
        if !failed.isEmpty {
            HStack(spacing: 12) {
                ForEach(failed, id: \.handle) { item in
                    Text(RoomText.receipt(item.receipt, to: room.seat(item.handle), handle: item.handle, classic: look.isClassic, you: youWord)).foregroundStyle(Color.failed)
                }
            }
            .mono(11.5)
            .lineLimit(1)
            .padding(.top, 1)
        }
    }
}

/// From the middle of the face up and over to the quoted line: a reply's hook.
private struct ReplyHook: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + 6))
        p.addQuadCurve(to: CGPoint(x: r.minX + 6, y: r.minY), control: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        return p
    }
}

/// What a message says as it is drawn: its words (RoomRich), its tables as tables (2026-12-02, user #191), and its
/// fenced code blocks as monospaced horizontally-scrolling `CodeBlockView`s (`#6411`; `RoomText.segments`). A message
/// without tables or fenced code is the one text it always was.
struct RoomMessageText: View {
    let text: String
    let handles: Set<String>
    var size: CGFloat = 13.5
    /// Folded to this many lines (a long message before 展开全文): trims text, table rows, and fenced code lines to fit.
    var fold: Int? = nil
    /// The classic look's tint behind an `@name`; off: the name in the accent alone.
    var tinted = true
    /// The digest's lead: all of it bold.
    var bold = false
    var lineSpacing: CGFloat = 4
    @Environment(\.interfaceLook) private var look
    @Environment(\.roomNumbers) private var numbers

    struct DisplayedSegment: Equatable {
        let segment: RoomText.Segment
        /// Full code source when a folded `.code` segment was truncated for display.
        let copyText: String?
    }

    var body: some View {
        let segments = RoomText.segments(text)
        if segments.count == 1, case .text(let all) = segments[0] {
            words(all, limit: fold)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(Self.shown(segments, fold: fold).enumerated()), id: \.offset) { _, item in
                    switch item.segment {
                    case .text(let part): words(part, limit: nil)
                    case .table(let header, let rows):
                        MarkdownBlockView(block: .table(header: header, rows: rows), size: Look.scaled(size), lineSpacing: 4)
                            .foregroundStyle(Look.ink)
                            .textSelection(.enabled)
                    case .code(let language, let code):
                        CodeBlockView(code: code, language: language, size: max(10, Look.scaled(size) - 1.5), copyText: item.copyText)
                    }
                }
            }
        }
    }

    /// Folded: the segments up to about `fold` lines, counting a table row or code line as one line plus one header line.
    static func shown(_ segments: [RoomText.Segment], fold: Int?) -> [DisplayedSegment] {
        guard let fold else { return segments.map { DisplayedSegment(segment: $0, copyText: nil) } }
        var left = fold
        var out: [DisplayedSegment] = []
        for segment in segments where left > 0 {
            switch segment {
            case .text(let words):
                let lines = words.components(separatedBy: "\n")
                out.append(DisplayedSegment(segment: .text(lines.prefix(left).joined(separator: "\n")), copyText: nil))
                left -= lines.count
            case .table(let header, let rows):
                out.append(DisplayedSegment(segment: .table(header: header, rows: Array(rows.prefix(max(1, left - 1)))), copyText: nil))
                left -= rows.count + 1
            case .code(let language, let code):
                let lines = code.components(separatedBy: "\n")
                let budget = max(1, left - 1)
                if lines.count <= budget {
                    out.append(DisplayedSegment(segment: .code(language: language, text: code), copyText: nil))
                } else {
                    let preview = lines.prefix(budget).joined(separator: "\n") + "\n…"
                    out.append(DisplayedSegment(segment: .code(language: language, text: preview), copyText: code))
                }
                left -= lines.count + 1
            }
        }
        return out
    }

    private func words(_ words: String, limit: Int?) -> some View {
        Text(RoomRich.numbered(RoomRich.text(words, handles: handles, look: look, size: size, tinted: tinted, bold: bold), numbers))
            .font(.system(size: Look.scaled(size), weight: bold ? .semibold : .regular))
            .lineSpacing(lineSpacing)
            .foregroundStyle(Look.ink)
            .textSelection(.enabled)
            .lineLimit(limit)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The messages of the room a text is drawn in that `#n` may link to (lead #1582): up to its last, not one known
/// deleted. Not set (a page of several rooms' words): no `#n` is a link.
struct RoomNumbers: Equatable {
    let last: Int
    let gone: Set<Int>
    /// Those up to here were cleared (Clear Messages).
    let cleared: Int?

    /// `also`: the open topic's, which the room's talk leaves out (review #1616: one deleted there is no link either).
    init(_ room: Room, also more: [RoomMessage] = []) {
        last = room.room.lastSeq
        cleared = room.room.clearedSeq
        gone = Set((room.messages + more).lazy.filter(\.deleted).map(\.seq))
    }

    func has(_ n: Int) -> Bool { n <= last && !gone.contains(n) && !RoomClear.gone(n, cleared) }

    static let scheme = "agentswitch-message"
    static func url(_ n: Int) -> URL? { URL(string: "\(scheme):\(n)") }
    /// The number a link of these names; nil: another link.
    static func number(_ url: URL) -> Int? { url.scheme == scheme ? Int(url.absoluteString.dropFirst(scheme.count + 1)) : nil }
}

extension EnvironmentValues {
    @Entry var roomNumbers: RoomNumbers? = nil
}

enum RoomRich {
    /// The `#n` links of a message's words kept where the room has n (`numbers`), the rest plain words again.
    static func numbered(_ text: AttributedString, _ numbers: RoomNumbers?) -> AttributedString {
        var out = text
        for r in text.runs {
            guard let url = r.link, let n = RoomNumbers.number(url) else { continue }
            if numbers?.has(n) != true { out[r.range].link = nil }
        }
        return out
    }

    /// A message's text as it is drawn: code in fixed-width letters on a wash, an `@name` bold in the pixel look and in
    /// the accent in the classic one — never a status colour — and the user's own name alone on a ground.
    static func text(_ text: String, handles: Set<String>, look: InterfaceLook, size base: CGFloat = 13.5, tinted: Bool = true, bold: Bool = false) -> AttributedString {
        // Made once for each message as it is drawn (user #561: 每条消息解析好的富文本缓存起来): a room opened again,
        // or read again every few seconds, parses nothing it parsed before.
        let key = "\(look.rawValue)|\(base)|\(Look.scaled(base))|\(tinted)|\(bold)|\(handles.sorted().joined(separator: ","))|\(text)" as NSString
        if let kept = made.object(forKey: key) { return kept.value }
        let out = make(text, handles: handles, look: look, size: base, tinted: tinted, bold: bold)
        made.setObject(Made(out), forKey: key, cost: text.utf16.count)
        return out
    }

    private final class Made { let value: AttributedString; init(_ value: AttributedString) { self.value = value } }
    private nonisolated(unsafe) static let made: NSCache<NSString, Made> = { let c = NSCache<NSString, Made>(); c.totalCostLimit = 8_000_000; return c }()

    private static func make(_ text: String, handles: Set<String>, look: InterfaceLook, size base: CGFloat, tinted: Bool, bold: Bool) -> AttributedString {
        var out = AttributedString()
        let size = Look.scaled(base)
        var lineStart = true
        for piece in RoomText.pieces(text, handles: handles, inlineCode: false) {
            defer {
                switch piece {
                case .plain(let s), .code(let s): lineStart = s.hasSuffix("\n")
                case .mention: lineStart = false
                }
            }
            switch piece {
            case .plain(let s):
                var run = markdown(s, lineStart: lineStart, size: size)
                if bold { for r in run.runs where r.font == nil { run[r.range].font = .system(size: size, weight: .semibold) } }
                out += run
            case .code(let s):
                var run = AttributedString(s)
                run.font = .system(size: size * 0.88, design: .monospaced)
                run.backgroundColor = Look.code
                out += run
            case .mention(let name):
                var run = AttributedString("@\(name)")
                let me = name == Room.you
                if look.isClassic {
                    // A soft tint behind every name, a little stronger behind the user's own: a solid block was loud.
                    run.font = .system(size: size, weight: .medium)
                    run.foregroundColor = Color.signal
                    if tinted || me { run.backgroundColor = Color.signal.opacity(me ? 0.22 : 0.12) }
                } else {
                    run.font = .system(size: size - 0.5, weight: .semibold, design: .monospaced)
                    run.foregroundColor = me ? Look.ground : Look.ink
                    if me { run.backgroundColor = Look.ink }
                }
                out += run
            }
        }
        return out
    }

    /// The Markdown of a stretch of plain text (2026-11-23, user: md没正确渲染): bold, italic, strikethrough and links
    /// as they read; a heading's line bold; a list's `-` / `*` a bullet. Lines stay as written (no reflowing), and
    /// what does not parse is shown as typed.
    static func markdown(_ s: String, lineStart: Bool, size: CGFloat) -> AttributedString {
        var out = AttributedString()
        let lines = s.components(separatedBy: "\n")
        for (i, raw) in lines.enumerated() {
            if i > 0 {
                // An empty line between paragraphs is half a line high, not a whole one.
                var br = AttributedString("\n")
                if raw.isEmpty { br.font = .system(size: size * 0.45) }
                out += br
            }
            var line = Substring(raw)
            var heading = false
            if i > 0 || lineStart {
                if let m = line.firstMatch(of: /^#{1,6}\s+/) { line = line[m.range.upperBound...]; heading = true }
                else if let m = line.firstMatch(of: /^(\s*)[-*+]\s+/) { out += AttributedString(m.output.1 + "• "); line = line[m.range.upperBound...] }
            }
            var run = DispatchMarkdown.chineseMarkdown(String(line), options: .init(allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)) ?? AttributedString(line)
            // An e-mail address is words, not a link to open (user #282: 这种邮箱就不要出现超链接).
            for r in run.runs where r.link?.scheme == "mailto" { run[r.range].link = nil }
            // A written-out address ends where its own characters end, Chinese text right after it or not (user #458).
            for r in run.runs where r.link != nil {
                let text = String(run[r.range].characters)
                guard text.hasPrefix("http://") || text.hasPrefix("https://") else { continue }
                let address = RoomText.address(text)
                guard address.count < text.count else { continue }
                run[r.range].link = nil
                let end = run.characters.index(r.range.lowerBound, offsetBy: address.count)
                run[r.range.lowerBound..<end].link = URL(string: address)
            }
            // A message named by number, `#1572`, a link to it (lead #1582) — not in code, not in a link already.
            for (range, n) in RoomText.numbers(String(run.characters)) {
                let lo = run.characters.index(run.characters.startIndex, offsetBy: range.lowerBound)
                let hi = run.characters.index(lo, offsetBy: range.count)
                guard !run[lo..<hi].runs.contains(where: { $0.link != nil || $0.inlinePresentationIntent?.contains(.code) == true }) else { continue }
                run[lo..<hi].link = RoomNumbers.url(n)
            }
            for r in run.runs where r.inlinePresentationIntent?.contains(.code) == true {
                run[r.range].font = .system(size: size * 0.88, design: .monospaced)
                run[r.range].backgroundColor = Look.code
            }
            if heading { run.font = .system(size: size, weight: .semibold) }
            out += run
        }
        return out
    }
}

/// The day's line between messages of different days.
struct RoomDayLine: View {
    let day: String

    var body: some View {
        HStack(spacing: 10) {
            HairRule(color: Look.line)
            Text(day).mono(11.5).foregroundStyle(Look.faint).fixedSize()
            HairRule(color: Look.line)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }
}

// MARK: - members

/// A member in the list: its face with its state's mark off the corner, `@handle` over its state in a word, its agent
/// and its profile's dot at the row's end.
struct RoomMemberRow: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    let seat: RoomSeat
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                RoomFaceView(seat: seat, side: 22, cell: 3)
                    .overlay(alignment: .bottomTrailing) {
                        if let state = seat.state {
                            SeatStateMark(state: state, tone: seat.tone, why: seat.blockedSays).scaleEffect(0.9)
                                .frame(width: 12, height: 12)
                                .background(Look.ground)
                                .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? 6 : 0))
                                .offset(x: 4, y: 4)
                        }
                    }
                VStack(alignment: .leading, spacing: 1) {
                    Text(seat.isUser ? youWord : "@\(seat.handle)").mono(12.5).foregroundStyle(Look.ink).lineLimit(1).truncationMode(.tail)
                    Text(line).mono(11).lineLimit(1).truncationMode(.tail).help(seat.blockedSays ?? "")
                }
                Spacer(minLength: 4)
                if let agent = seat.card?.agent { AgentSprite(harness: agent) }
                // The profile's dot has a column of its own, so every row's agent's mark stands at the same place
                // whether or not that member has a profile (docs/design-rules.md §3.3; user #508).
                ZStack(alignment: .trailing) {
                    Color.clear
                    if let color = seat.card?.profileColor { ProfileDot(color: color).help("配置 \(seat.card?.profile ?? "")") }
                }
                .frame(width: 12, height: 12, alignment: .trailing)
            }
            .padding(.horizontal, look.isClassic ? 6 : 12)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: look.isClassic ? 7 : 0).fill(hovering ? Look.hover : Color.clear))
            .padding(.horizontal, look.isClassic ? 6 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    /// `Idle · 输入框里有字 · Admin · 2 Unread · No Kit`: quiet, what needs the user in amber — held at rest (lead
    /// #2988; its reason alone, the row being narrow: `打不进去：…` on the card and in the row's help), without the Kit,
    /// which must be resumed once (§6).
    private var line: AttributedString {
        // Waiting on what the service names (agy asking to be rated): that alone leads, the row being too narrow for
        // the state word too (review #3658); its amber mark says it waits.
        let parts: [(String, Bool)] = [
            (seat.waitingSays == nil ? seat.stateSays.map { ClassicWords.word($0, in: look) } : nil, false),
            (seat.remoteNodeName, false),
            (seat.blockedSays == nil ? nil : seat.sayBlocked, seat.sayHeld || seat.waitingSays != nil),
            (seat.canAdd ? "Admin" : nil, false),
            (seat.muted ? "Muted" : nil, false),
            (seat.unread > 0 ? "\(seat.unread) Unread" : nil, false),
            (seat.needsResume ? "No Kit" : nil, true),
        ].compactMap { word, amber in word.map { ($0, amber) } }
        var line = AttributedString()
        for (i, (word, amber)) in parts.enumerated() {
            var run = AttributedString((i == 0 ? "" : " · ") + word)
            run.foregroundColor = amber ? Color.waiting : Look.faint
            line += run
        }
        return line
    }
}

/// A member's card (§1 名片): who it is, where, in what state, who seated it; the Kit's one switch (§6); and what the
/// user can do with it. No account, no address.
struct RoomMemberCard: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    let seat: RoomSeat
    let home: String
    /// Whether this card is opened inside the Dispatch desk channel (`room.desk == true`), where Dispatch is sole admin.
    var isDesk: Bool = false
    /// What it says it is changing now (§9).
    var claim: RoomClaim? = nil
    let setCanAdd: (Bool) -> Void
    let setMuted: (Bool) -> Void
    let resume: () -> Void
    /// The sessions running on this node that sit in no seat here, for a seat brought from another node.
    var sessions: [TerminalInfo] = []
    /// A seat brought from another node given one of them; nil: the seat is not one of those.
    var takeSeat: ((String) -> Void)? = nil
    var loadSessions: () -> Void = {}
    /// Its last turn's thinking and steps, in the room (user #350); nil: it has no terminal here.
    var thinking: (() -> Void)? = nil
    /// Its failed turn goes on.
    var retry: () -> Void = {}
    /// Its browser tab or its terminal put up on the room's stage (user #368); nil: it has no terminal here.
    var stage: ((StageItem.Kind) -> Void)? = nil
    let mention: () -> Void
    let kick: () -> Void
    /// Out of the room and its terminal closed; true: its conversation's record deleted too.
    var end: (Bool) -> Void = { _ in }
    /// Its nickname in this room.
    var rename: (String) -> Void = { _ in }
    /// Its own terminal, on the Terminals page; nil: it has none here.
    var openTerminal: (() -> Void)? = nil
    /// Its avatar chosen (one for each look).
    var avatar: (() -> Void)? = nil
    /// The mark of its last rewind seen; its files put back to before it (退代码, user #290).
    var messages: (() -> Void)? = nil
    var rewindSeen: (() -> Void)? = nil
    var filesBack: (() -> Void)? = nil
    /// `Continue As` (user #503): the profiles its session could go on under, and going on under one; empty: none.
    var continueChoices: [AgentProfile] = []
    var continueAs: (AgentProfile) -> Void = { _ in }
    /// Live model & effort controls on the card when the seat's terminal supports `sets` (#5259/#5260).
    var modelOptions: [TerminalModelOption] = []
    var baseModels: [TerminalModelOption] = []
    var effortLevels: [String] = []
    var changingSettings: Bool = false
    var setModel: ((String) -> Void)? = nil
    var setEffort: ((String) -> Void)? = nil
    @State private var renaming = false
    @State private var newName = ""
    @Environment(\.interfaceLook) private var look
    @Environment(\.holidayTheme) private var holidayTheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                RoomFaceView(seat: seat)
                Text("@\(seat.handle)").font(.system(size: 14, weight: .semibold)).foregroundStyle(Look.ink).lineLimit(1)
                Spacer(minLength: 4)
                if let state = seat.state { SeatStateMark(state: state, tone: seat.tone, why: seat.blockedSays) }
                ZStack(alignment: .trailing) {
                    Color.clear
                    if let color = seat.card?.profileColor { ProfileDot(color: color) }
                }
                .frame(width: 12, height: 12, alignment: .trailing)
            }
            .padding(.top, holidayTheme.decorationsActive ? 6 : 0)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                if let card = seat.card {
                    let canSwitch = seat.here && seat.terminal != nil && card.sets == true
                    let modelDisplay = RecordDisplay.modelLabel(card.model, in: modelOptions + baseModels)
                    let modelLock = canSwitch ? (Self.settingLock(harness: card.agent, state: seat.state, whileWorking: false) ?? (modelOptions.isEmpty ? "还没有读到它的模型列表。" : nil)) : nil
                    let effortDisplay = card.effort.map(TerminalEffort.name)
                    let effortLock = canSwitch ? Self.settingLock(harness: card.agent, state: seat.state, whileWorking: card.agent == "claude-code") : nil
                    line("Agent", HarnessName.display(card.agent))
                    if canSwitch {
                        modelRow(card: card, display: modelDisplay ?? "Model", lock: modelLock)
                    } else if let modelDisplay {
                        line("Model", modelDisplay)
                    }
                    if canSwitch && !effortLevels.isEmpty {
                        effortRow(card: card, display: effortDisplay ?? "Default", lock: effortLock)
                    } else if let effortDisplay {
                        line("Effort", effortDisplay)
                    }
                    line("Profile", card.profile ?? "Default")
                    line("Node", card.node ?? seat.remoteNodeName ?? "This Node")
                    line("Folder", DisplayPath.short(card.cwd, home: home), mono: true)
                    if let mode = card.mode { line("Mode", ClassicWords.word(mode, in: look)) }
                } else if let node = seat.remoteNodeName {
                    line("Node", node)
                }
                if let state = seat.state {
                    // At rest yet a message cannot be typed in (lead #2988): why, after the word, in amber while it is
                    // the user's to see to.
                    line("State", [ClassicWords.word(seat.stateSays ?? state.word, in: look), seat.sayBlockedSays].compactMap { $0 }.joined(separator: " · "),
                         color: (seat.tone ?? state.tone).wordColor)
                }
                if seat.needsResume { line("Kit", "No Kit", color: .waiting) }
                if seat.canAdd { line("Role", "Admin") }
                if seat.muted { line("Muted", "by @" + (seat.mutedBy ?? "?"), color: .waiting) }
                line("Seated By", seat.addedBy == Room.you ? youWord : "@\(seat.addedBy)")
                if seat.here { line("Unread", seat.unread == 0 ? "Read everything" : "\(seat.unread) messages", help: "房间里它还没读过的消息数（它入座之后别人说的）。") }
                if let asks = seat.visibleAsks { line("Asks", asks.title, color: .waiting, help: asks.options.joined(separator: "\n")) }
                if let stats = seat.stats { line("Channel Cost", stats.says, help: "这个成员在房间里的开销：被唤醒几次、送进去多少字、发了几条消息、调了几次房间工具。花了多少 token 要看它自己的用量。") }
                if let claim { line("Changing", "\(claim.names) → \(claim.untilDate.formatted(date: .omitted, time: .shortened))", mono: true, help: claim.paths.joined(separator: "\n") + (claim.why.map { "\n\($0)" } ?? "")) }
            }
            .padding(.top, 10)
            .padding(.bottom, 12)
            if seat.here {
                HairRule(color: Look.line)
                if !isDesk && !seat.isRemote {
                    Button { setCanAdd(!seat.canAdd) } label: {
                        HStack(spacing: 10) {
                            Text("Admin").mono(12.5)
                            Spacer()
                            if look.isClassic {
                                Toggle("", isOn: .constant(seat.canAdd)).labelsHidden().toggleStyle(.switch).controlSize(.mini).allowsHitTesting(false)
                            } else {
                                Text(seat.canAdd ? "[x]" : "[ ]").code(12.5)
                            }
                        }
                        .foregroundStyle(Look.ink)
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("管理员：可以拉人、恢复已结束的会话、禁言和踢人。")
                    HairRule(color: Look.line)
                }
                if seat.needsResume {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        BlinkingSquare()
                        Text(RoomSeat.needsResumeSays).font(.system(size: 12)).foregroundStyle(Look.ink).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 8)
                }
                if let r = seat.rewound {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(r.says).font(.system(size: 12)).foregroundStyle(r.marked ? Color.orange : Look.faint).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            if let filesBack, seat.card?.agent == "claude-code" { wide("Rewind Files…", help: "把它自己改过的文件也退回到那一刻。先列出会改哪些文件，确认后再改。", action: filesBack) }
                            if r.marked, let rewindSeen { wide("Got It", help: "去掉头像上的标记。", action: rewindSeen) }
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(.top, 8)
                }
                if seat.muted {
                    Text("已禁言（@\(seat.mutedBy ?? "?")）。还能读、还能工作，但不能发消息、不能写置顶笔记。").font(.system(size: 12)).foregroundStyle(Look.faint).lineSpacing(3).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
                }
                if let says = seat.state?.says, !(seat.elsewhere && (seat.state == .busy || seat.state == .waiting)) {
                    Text(says).font(.system(size: 12)).foregroundStyle(Look.faint).lineSpacing(3).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
                }
                if let failed = seat.visibleFailed, seat.here {
                    RoomFailedBox(failed: failed, retry: retry).padding(.top, 10)
                } else if let retrying = seat.visibleRetrying {
                    TimelineView(.periodic(from: .now, by: 1)) { t in
                        Text(retrying.line(at: t.date)).font(.system(size: 12)).foregroundStyle(Color.waiting).padding(.top, 8)
                    }
                }
                if let takeSeat {
                    Text("跟着群从 \(seat.from ?? "另一个节点") 搬来，这里还没有它的会话。给它一个这个节点上正在运行的会话，名字、头像和说过的话都不变。")
                        .font(.system(size: 12)).foregroundStyle(Look.ink).lineSpacing(3).fixedSize(horizontal: false, vertical: true).padding(.top, 8)
                    Menu {
                        if sessions.isEmpty { Text("这个节点上没有空闲的会话，先开一个终端") }
                        ForEach(sessions) { t in
                            Button("\(t.name) · \(HarnessName.display(t.harness)) · \(DisplayPath.short(t.cwd, home: home))") { takeSeat(t.id) }
                        }
                    } label: { BracketLabel(word: "Give It a Session…") }
                        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(BracketButtonStyle()).fixedSize()
                        .padding(.top, 10)
                        .onAppear(perform: loadSessions)
                } else if seat.state == .exited && !seat.isRemote {
                    Button(action: resume) { BracketLabel(word: "Resume", key: "↩") }
                        .buttonStyle(BracketButtonStyle(role: .primary))
                        .help("用同一个会话、同一个配置恢复这个成员；席位名字和颜色不变。")
                        .padding(.top, 10)
                }
                // What is done with a member: what goes on with it in two short rows at the left (they fit the card in
                // both looks), then, under a rule and at the right, the three in red that take it out, in the order of
                // how much they undo.
                // Three to a row, each as wide as the others (user #354: 这个按钮排版有点难看).
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), alignment: .leading, spacing: 6) {
                    if let openTerminal, seat.state != .exited {
                        wide("Terminal", role: .primary, fill: true, help: "跳到它自己的终端。", action: openTerminal)
                    }
                    if let thinking, seat.state != .exited {
                        wide("Thinking", fill: true, help: "就在这里看它这一轮在想什么、做了哪些步骤，每两秒刷新。", action: thinking)
                    }
                    wide("Mention", fill: true, help: "在输入框里 @ 它。", action: mention)
                    wide("Rename", fill: true, help: "改它在这个房间里的名字。") { renaming.toggle(); newName = seat.handle }
                    wide(seat.muted ? "Unmute" : "Mute", fill: true, help: "禁言：还能读、还能工作，但不能发消息、不能写置顶笔记。") { setMuted(!seat.muted) }
                    if let avatar { wide("Avatar", fill: true, help: "换它的头像：像素外观一个、经典外观一个，所有房间都一样。", action: avatar) }
                }
                .padding(.top, 12)
                // The two that open a list, two to a row: `[ Continue As ]` is wider than a third of the card in the
                // pixel look, and laid in the three it ran into `[ Stage ]` beside it (review #2734).
                if seat.state != .exited, !continueChoices.isEmpty || stage != nil {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 2), alignment: .leading, spacing: 6) {
                        if !continueChoices.isEmpty {
                            Menu {
                                Text("会传递旧上下文，换新会话 ID；当前进程结束，正在做的会中断。")
                                ForEach(continueChoices) { profile in
                                    Button(ProfileWords.line(profile)) { continueAs(profile) }
                                }
                            } label: { BracketLabel(word: "Continue As") }
                                .menuStyle(.button).menuIndicator(.hidden)
                                .buttonStyle(BracketButtonStyle(size: 12, fill: true))
                                .help("用另一个档案接着这个会话；在群里还是同一个成员。")
                        }
                        if let stage {
                            Menu {
                                Button("Its Browser Tab") { stage(.tab) }
                                Button("Its Terminal") { stage(.terminal) }
                            } label: { BracketLabel(word: "Stage") }
                                .menuStyle(.button).menuIndicator(.hidden)
                                .buttonStyle(BracketButtonStyle(size: 12, fill: true))
                                .help("放到群里的舞台上，大家一起看：它最近用的浏览器标签页（实时画面），或者它的终端。")
                        }
                    }
                    .padding(.top, 6)
                }
                if let messages { wide("Show Messages", fill: true, help: "只看这个成员在群里发的消息。", action: messages).padding(.top, 6) }
                if renaming {
                    HStack(spacing: 6) {
                        RoomField(prompt: "New name in this room", text: $newName, submit: { if !newName.trimmingCharacters(in: .whitespaces).isEmpty { rename(newName) } })
                        Button { rename(newName) } label: { BracketLabel(word: "Save", key: "↩") }
                            .buttonStyle(BracketButtonStyle(role: .primary)).disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .padding(.top, 6)
                    Text("只改它在这个房间里的名字（@ 它时用的）；会话自己的名字不变。旧名字仍然能叫到它。").font(.system(size: 11.5)).foregroundStyle(Look.faint).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                }
                HairRule(color: Look.line).padding(.top, 10)
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    wide("Kick", role: .destructive, help: "移出房间；会话本身继续运行，之后还能再拉进来。", action: kick)
                    if !seat.isRemote {
                        wide("End", role: .destructive, help: "移出房间并关掉它的终端；对话记录留着，之后还能恢复。") { end(false) }
                        wide("Delete", role: .destructive, help: "移出房间、关掉终端，并删除它的对话记录。删了就恢复不了。") { end(true) }
                    }
                }
                .padding(.top, 10)
            } else {
                Text("已离开房间。").font(.system(size: 12)).foregroundStyle(Look.faint)
                if let messages { wide("Show Messages", help: "只看这个成员在群里发的消息。", action: messages).padding(.top, 8) }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 300)
        .roomFloat()
    }

    /// One of the card's buttons.
    private func wide(_ word: String, role: BracketButtonStyle.Role = .normal, fill: Bool = false, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { BracketLabel(word: word) }
            .buttonStyle(BracketButtonStyle(role: role, size: 12, fill: fill))
            .help(help)
    }

    private func line(_ label: String, _ value: String, mono: Bool = false, color: Color = Look.ink, help: String? = nil) -> some View {
        GridRow {
            Text(label).mono(12).foregroundStyle(Look.faint).gridColumnAlignment(.leading)
            Text(value).font(.system(size: 12, design: mono ? .monospaced : .default)).foregroundStyle(color).lineLimit(1).truncationMode(.middle).help(help ?? value)
        }
    }

    @ViewBuilder
    private func modelRow(card: SeatCard, display: String, lock: String?) -> some View {
        GridRow {
            Text("Model").mono(12).foregroundStyle(Look.faint).gridColumnAlignment(.leading)
            if lock == nil, !changingSettings, let setModel {
                MenuButton(entries: { modelMenuEntries(card: card, choose: setModel) }, help: "Model") {
                    HStack(spacing: 4) {
                        Text(display).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                        LookGlyph(glyph: "▾", symbol: "chevron.down", size: 9).foregroundStyle(Look.ink2)
                    }
                    .foregroundStyle(Look.ink)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 4) {
                    if changingSettings { BrailleSpinner() }
                    Text(display).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                }
                .foregroundStyle(Look.faint)
                .help(lock ?? display)
            }
        }
    }

    @ViewBuilder
    private func effortRow(card: SeatCard, display: String, lock: String?) -> some View {
        GridRow {
            Text("Effort").mono(12).foregroundStyle(Look.faint).gridColumnAlignment(.leading)
            if lock == nil, !changingSettings, let setEffort {
                MenuButton(entries: { effortMenuEntries(card: card, choose: setEffort) }, help: TerminalEffort.word(card.agent)) {
                    HStack(spacing: 4) {
                        Text(display).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                        LookGlyph(glyph: "▾", symbol: "chevron.down", size: 9).foregroundStyle(Look.ink2)
                    }
                    .foregroundStyle(Look.ink)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 4) {
                    if changingSettings { BrailleSpinner() }
                    Text(display).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                }
                .foregroundStyle(Look.faint)
                .help(lock ?? display)
            }
        }
    }

    private func modelMenuEntries(card: SeatCard, choose: @escaping (String) -> Void) -> [MenuEntry] {
        let entry = { (option: TerminalModelOption) in
            MenuEntry(title: option.name, checked: RecordDisplay.isCurrent(option, model: card.model), action: { choose(option.id) })
        }
        let older = modelOptions.filter(\.older)
        return modelOptions.filter { !$0.older }.map(entry)
            + (older.isEmpty ? [] : [.separator, MenuEntry(title: "Older", symbol: "clock", children: older.map(entry))])
            + (card.agent == "claude-code" ? [.separator, MenuEntry(title: "Claude Code 会把它记成新会话的默认模型", enabled: false)]
                : card.agent == "grok" ? [.separator, MenuEntry(title: "Grok 会把它记成新会话的默认模型", enabled: false)]
                : card.agent == "agy" ? [.separator, MenuEntry(title: "Antigravity 会把它记成新会话的默认模型", enabled: false)] : [])
    }

    private func effortMenuEntries(card: SeatCard, choose: @escaping (String) -> Void) -> [MenuEntry] {
        effortLevels.map { level in
            MenuEntry(title: TerminalEffort.name(level), checked: card.effort == level, action: { choose(level) })
        }
    }

    static func settingLock(harness: String, state: SeatState?, whileWorking: Bool) -> String? {
        switch state {
        case .idle:
            return RecordDisplay.locked(harness: harness, status: "idle", waiting: false, whileWorking: whileWorking, sets: true)
        case .busy:
            return RecordDisplay.locked(harness: harness, status: "working", waiting: false, whileWorking: whileWorking, sets: true)
        case .waiting:
            return RecordDisplay.locked(harness: harness, status: "waiting", waiting: true, whileWorking: whileWorking, sets: true)
        case .exited:
            return RecordDisplay.locked(harness: harness, status: "exited", waiting: false, whileWorking: whileWorking, sets: true)
        case .reconnecting, .limited, .signedOut, .blocked, .error, .offline:
            return "当前状态（\(state?.word ?? "")）下暂不可切换。"
        case nil:
            return "当前状态未知，暂不可切换。"
        }
    }
}

/// A member's turn that ended in an error, and Retry: one box, the error under its title, the button at its side.
struct RoomFailedBox: View {
    let failed: RoomSeat.Failed
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            LookGlyph(icon: .warning, symbol: "exclamationmark.triangle.fill", size: 13).foregroundStyle(Color.failed)
            VStack(alignment: .leading, spacing: 2) {
                Text("上一轮出错结束").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.failed)
                Text(failed.line).font(.system(size: 11.5)).foregroundStyle(Look.ink2).lineLimit(2).fixedSize(horizontal: false, vertical: true).help(failed.line)
            }
            Spacer(minLength: 6)
            Button(action: retry) { BracketLabel(word: "Retry") }
                .buttonStyle(BracketButtonStyle(role: .primary, size: 12))
                .help("让它接着做：在它的终端里发一句 continue。")
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous).fill(Color.failed.opacity(0.12)))
    }
}

/// Conditionally attaches `.onDrag` so remote uncached files do not start empty drags (#5626, #5630).
struct OptionalFileDrag: ViewModifier {
    let enabled: Bool
    let provider: () -> NSItemProvider

    func body(content: Content) -> some View {
        if enabled {
            content.onDrag(provider)
        } else {
            content
        }
    }
}

/// Pictures a message comes with, read once each and kept small.
@MainActor
enum RoomPictures {
    private static let kept = NSCache<NSString, NSImage>()
    private static let kinds: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp"]

    static func isPicture(_ path: String) -> Bool { kinds.contains((path as NSString).pathExtension.lowercased()) }

    /// A picture's bytes whole, for the viewer: at most 4096 pixels on its long side, drawn at the screen's scale.
    static func large(data: Data) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 4096, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        return NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale))
    }

    /// A picture's bytes made small, as `thumb` makes a file's.
    static func thumb(data: Data) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 720, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
        return NSImage(cgImage: small, size: NSSize(width: small.width / 2, height: small.height / 2))
    }

    static func thumb(_ path: String) -> NSImage? {
        guard isPicture(path) else { return nil }
        if let image = kept.object(forKey: path as NSString) { return image }
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 720, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
        let image = NSImage(cgImage: small, size: NSSize(width: small.width / 2, height: small.height / 2))
        kept.setObject(image, forKey: path as NSString)
        return image
    }

    /// The file's own icon, as Finder shows it.
    static func icon(_ path: String) -> NSImage { NSWorkspace.shared.icon(forFile: path) }

    /// A file on another node's icon, by its name alone: a file of this Mac at the same path is another one (review #1063).
    static func icon(named path: String) -> NSImage {
        let ext = (path as NSString).pathExtension
        return NSWorkspace.shared.icon(for: ext.isEmpty ? .data : UTType(filenameExtension: ext) ?? .data)
    }

    /// `12 KB · Markdown`, a folder's word, or that the file is not there any more.
    /// What a file on another node is, by its name alone (user #1024: no "在另一台节点上 · 点开下载" under it).
    static func kind(_ path: String) -> String {
        let ext = (path as NSString).pathExtension
        if ext.isEmpty { return "File" }
        return UTType(filenameExtension: ext)?.localizedDescription ?? ext.uppercased()
    }

    static func note(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey, .localizedTypeDescriptionKey]) else { return "Not Found" }
        if values.isDirectory == true { return "Folder" }
        let size = ByteCountFormatter.string(fromByteCount: Int64(values.fileSize ?? 0), countStyle: .file)
        return [size, values.localizedTypeDescription].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - what floats

extension View {
    /// What floats over the page: a 1 px ink frame over a dithered hard shadow in the pixel look; a round card with a
    /// soft shadow in the classic one.
    func roomFloat() -> some View { modifier(RoomFloat()) }
}

private struct RoomFloat: ViewModifier {
    @Environment(\.interfaceLook) private var look

    func body(content: Content) -> some View {
        if look.isClassic {
            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
            content.background(shape.fill(Look.panel)).overlay(shape.strokeBorder(Look.line, lineWidth: 0.5)).clipShape(shape)
                .shadow(color: .black.opacity(0.3), radius: 16, y: 8)
        } else {
            content.background(Look.ground).overlay(Rectangle().strokeBorder(Look.ink, lineWidth: 1))
                .background(Checker().offset(x: 6, y: 6))
        }
    }
}

/// A text field of a sheet: a framed box on the raised ground.
struct RoomField: View {
    let prompt: String
    @Binding var text: String
    var submit: () -> Void = {}

    var body: some View {
        TextField(prompt, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(Look.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .grounded(Look.raised, radius: Look.controlRadius)
            .framed(Look.line, radius: Look.controlRadius)
            .onSubmit(submit)
    }
}

/// A member at work's quick answer, asked through its own `/btw` while the user's message waits for its main line
/// (docs/chatroom-v0.md §13, 2026-11-26, user #529): a word beside its name, drawn as a task's label is.
struct RoomAsideLabel: View {
    var word = "Aside"
    var help = "忙碌中的快速回答；原消息仍在排队，这一轮结束后它会看到"
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Text(word).mono(11).foregroundStyle(Look.ink2).lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .grounded(look.isClassic ? Look.raised : Color.clear, radius: 4)
            .framed(Look.line, radius: look.isClassic ? 4 : 0)
            .fixedSize()
            .help(help)
    }
}

/// The topic a message said in the room is about (2026-11-24, user: 给消息加tag; a task's then, a topic's since #837):
/// `↗ 登录接口`; a click opens it.
struct RoomTaskLabel: View {
    let n: Int
    let title: String?
    var action: () -> Void = {}
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button(action: action) {
            Text(Self.word(n, title)).mono(11).foregroundStyle(Look.ink2).lineLimit(1)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .grounded(look.isClassic ? Look.raised : Color.clear, radius: 4)
                .framed(Look.line, radius: look.isClassic ? 4 : 0)
        }
        .buttonStyle(.plain)
        .help("打开这个话题")
    }

    /// A task's state in the user's words.
    static func stateWord(_ state: RoomTask.State) -> String {
        switch state {
        case .todo: "未开始"
        case .doing: "进行中"
        case .blocked: "卡住"
        case .done: "已完成"
        }
    }

    /// `↗ 登录接口`, the title cut to what fits beside a name.
    static func word(_ n: Int, _ title: String?) -> String {
        guard let title, !title.isEmpty else { return "↗ 话题" }
        return "↗ " + (title.count > 20 ? String(title.prefix(19)) + "…" : title)
    }
}

/// A message's box as wide as what is in it: offered the room's width (or `max`), it takes only what its lines use.
struct RoomHug: ViewModifier {
    let max: CGFloat
    func body(content: Content) -> some View { RoomHugLayout(max: max) { content } }
}

private struct RoomHugLayout: Layout {
    let max: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let one = subviews.first else { return .zero }
        return one.sizeThatFits(ProposedViewSize(width: proposal.width.map { min($0, max) } ?? (max.isFinite ? max : nil), height: proposal.height))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// `↩ N 条回复` under a message answered further down (user #554, #669: 好难看): as quiet as its read count beside it,
/// the accent only under the pointer.
struct RoomAnswersLink: View {
    let count: Int
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 4) {
                LookGlyph(icon: .reply, symbol: "arrowshape.turn.up.left", size: 10)
                Text(verbatim: "\(count) 条回复").mono(11)
            }
            .foregroundStyle(hovering ? Color.signal : Look.faint)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
