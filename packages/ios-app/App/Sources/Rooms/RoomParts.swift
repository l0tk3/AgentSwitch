import AgentSwitchKit
import AgentSwitchLive
import AgentSwitchLiveUI
import SwiftUI

// The pieces a room is drawn with (docs/chatroom-v0.md §1 头像, §6.1, §10): a seat's face, its state's mark and word,
// a message's text with its `@names`, and the pictures Chat Room adds.

/// A member's face as the look draws it (2026-11-24, avatars): the pixel look its pixel avatar — a 5 × 5 face or a
/// 16 × 16 character — or, unchosen, the seat's face; the classic look its emoji on its colour or, unchosen, its
/// initials in the face's colour on a light wash of it (user #494, B). The user is `YOU` until they choose one of their
/// own for the look (user #495).
struct RoomFaceView: View {
    let face: RoomFace?
    var you = false
    /// The side of the box; the cells are a fifth of what is left inside it.
    var side: CGFloat = 26
    /// Its session's avatars; nil: neither chosen.
    var avatar: RoomAvatar? = nil
    /// Whose it is: the classic look's initials when no emoji was chosen.
    var handle: String? = nil
    /// Taken back on Claude's safeguard or by a recall (user #288): an orange `↺` until the user has seen it on its card.
    var rewound = false
    /// Whether to wear a Santa hat when Christmas decorations are active (disabled on raw avatar-library template cells).
    var showHat = true
    @Environment(\.interfaceLook) private var look
    @Environment(\.activeHoliday) private var activeHoliday

    private static let fallback = RoomFace(rows: ["#.#.#", ".###.", "##.##", ".###.", "#.#.#"], color: 5)

    init(face: RoomFace?, you: Bool = false, side: CGFloat = 26, avatar: RoomAvatar? = nil, handle: String? = nil, showHat: Bool = true) {
        self.face = face
        self.you = you
        self.side = side
        self.avatar = avatar
        self.handle = handle
        self.showHat = showHat
    }

    /// A seat's own: its face, its avatars, its handle (`you` for the user's).
    init(seat: RoomSeat?, handle: String, side: CGFloat = 26) {
        self.init(face: seat?.face, you: handle == RoomSeat.you, side: side, avatar: seat?.avatar, handle: handle)
        rewound = seat?.rewound?.marked == true
    }

    var body: some View {
        drawn
            .overlay(alignment: .top) {
                if showHat, activeHoliday.decorationsActive, side >= 18 {
                    ChristmasSantaHat(side: side, classic: look.isClassic)
                }
            }
            .overlay(alignment: .topTrailing) {
                if rewound {
                if look.isClassic {
                    Text("↺").font(.system(size: max(side * 0.32, 8), weight: .bold)).foregroundStyle(.white)
                        .frame(width: max(side * 0.44, 11), height: max(side * 0.44, 11))
                        .background(Circle().fill(Theme.waiting))
                        .offset(x: side * 0.16, y: -side * 0.16)
                        .accessibilityLabel("已退回")
                } else {
                    PixelIconView(icon: .rewind, cell: 0.5, color: .black)
                        .frame(width: max(side * 0.48, 13), height: max(side * 0.48, 13))
                        .background(Rectangle().fill(Theme.waiting))
                        .offset(x: side * 0.16, y: -side * 0.16)
                        .accessibilityLabel("已退回")
                }
            }
        }
    }

    @ViewBuilder private var drawn: some View {
        if you, look.isClassic ? avatar?.classic == nil : avatar?.pixel == nil { youMark }
        else if look.isClassic {
            if let classic = avatar?.classic { emoji(classic) } else if let handle { initials(handle) } else { pattern(face ?? Self.fallback) }
        } else {
            switch avatar?.pixel {
            case .face(_, let drawn): pattern(drawn)
            case .grid(_, let palette, let rows): RoomGridView(palette: palette, rows: rows, side: side)
            case nil: pattern(face ?? Self.fallback)
            }
        }
    }

    private var youMark: some View {
        Text("YOU")
            .font(.system(size: side * 0.38, weight: .bold, design: look.isClassic ? .default : .monospaced))
            .foregroundStyle(look.isClassic ? Theme.onFill : Theme.base)
            .frame(width: side, height: side)
            .background(look.isClassic ? Theme.signal : Theme.ink, in: RoundedRectangle(cornerRadius: look.isClassic ? side * 0.3 : 0, style: .continuous))
            .accessibilityLabel(RoomSeat.youWord)
    }

    private func emoji(_ classic: RoomClassicAvatar) -> some View {
        Text(classic.emoji)
            .font(.system(size: side * 0.58))
            .frame(width: side, height: side)
            .background(Circle().fill(Color(light: classic.rgb(dark: false), dark: classic.rgb(dark: true)).opacity(0.28)))
            .accessibilityHidden(true)
    }

    private func initials(_ handle: String) -> some View {
        let f = face ?? Self.fallback
        let color = Color(light: f.rgb(dark: false), dark: f.rgb(dark: true))
        return Text(RoomAvatar.initials(handle))
            .font(.system(size: side * 0.4, weight: .bold))
            .foregroundStyle(color)
            .minimumScaleFactor(0.5)
            .frame(width: side, height: side)
            .background(Circle().fill(color.opacity(0.2)))
            .accessibilityHidden(true)
    }

    private func pattern(_ face: RoomFace) -> some View {
        let color = Color(light: face.rgb(dark: false), dark: face.rgb(dark: true))
        let classic = look.isClassic
        // Whole points per cell; the classic look's dots stand a point apart.
        let cell = max(1, ((side - 4) / 5).rounded(.down) - (classic ? 1 : 0)), step = cell + (classic ? 1 : 0)
        let drawn = step * 5 - (classic ? 1 : 0)
        return Canvas { context, size in
            let origin = CGPoint(x: ((size.width - drawn) / 2).rounded(), y: ((size.height - drawn) / 2).rounded())
            for c in face.cells {
                let rect = CGRect(x: origin.x + CGFloat(c.x) * step, y: origin.y + CGFloat(c.y) * step, width: cell, height: cell)
                context.fill(classic ? Path(roundedRect: rect, cornerRadius: cell * 0.35) : Path(rect), with: .color(color))
            }
        }
        .frame(width: side, height: side)
        .background {
            if classic { RoundedRectangle(cornerRadius: side * 0.3, style: .continuous).fill(color.opacity(0.2)) }
        }
        .overlay {
            if !classic { Rectangle().strokeBorder(color.opacity(0.45), lineWidth: 1) }
        }
        .accessibilityHidden(true)
    }
}

/// A 16 × 16 pixel character (the library's `p…`): each cell its palette colour, the empty ones clear, in a box
/// framed as the faces are.
struct RoomGridView: View {
    let palette: [String]
    let rows: [String]
    var side: CGFloat = 26

    var body: some View {
        let cells = RoomGrid.cells(palette: palette, rows: rows)
        Canvas { context, size in
            let inner = size.width - 2
            let cell = inner / 16
            for c in cells {
                let rect = CGRect(x: 1 + CGFloat(c.x) * cell, y: 1 + CGFloat(c.y) * cell, width: cell + 0.3, height: cell + 0.3)
                context.fill(Path(rect), with: .color(Color(uiColor: UIColor(rgb: c.rgb))))
            }
        }
        .frame(width: side, height: side)
        .overlay { Rectangle().strokeBorder(Theme.inkDim.opacity(0.4), lineWidth: 1) }
        .accessibilityHidden(true)
    }
}

/// A seat's state as a mark (§6.1). Amber is what needs the user's hands, red what went wrong; what mends itself has
/// no colour — a spinner while it tries again, a dim key while it only waits. Never the colour alone: the word stands
/// beside it.
struct SeatStateMark: View {
    let state: SeatState?
    /// Drawn otherwise than its state: amber while a message cannot be typed in (`RoomSeat.mark`).
    var mark: SeatState.Mark?
    @Environment(\.interfaceLook) private var look

    var body: some View {
        switch mark ?? state?.mark {
        case .spinner: BrailleSpinner(color: state == .reconnecting ? Theme.secondaryInk : Theme.busy)
        case .amber:
            if look.isClassic { ClassicWaitingDot() } else { PixelSprite(rows: PixelArt.square, pixel: 2, color: Theme.waiting).waitingBlink() }
        case .ready: PixelSprite(rows: PixelArt.square, pixel: 2, color: Theme.done)
        case .red: PixelSprite(rows: PixelArt.square, pixel: 2, color: Theme.failed)
        case .held: PixelSprite(rows: look.isClassic ? PixelArt.square : RoomArt.dither, pixel: 2, color: Theme.secondaryInk).opacity(look.isClassic ? 0.45 : 1)
        case .ended, nil: PixelSprite(rows: PixelArt.hollow, pixel: 2, color: Theme.inkDim)
        }
    }
}

extension SeatState {
    /// The colour its word is written in beside the mark: only what needs the user or went wrong has one.
    var wordColor: Color {
        switch mark {
        case .amber: return Theme.waiting
        case .red: return Theme.failed
        default: return Theme.secondaryInk
        }
    }
}

/// Chat Room's own 1-bit pictures (the concept page's): the room's speech box, people, a reply's arrow, the Files
/// folder of the Terminals page's top bar, and the dithered key of a seat that only waits.
enum RoomArt {
    static let people = ["..##...##", "..##...##", ".####.###", ".####.###"]
    /// A lens on its handle: search, in the bar beside the people (the character `⌕` stood smaller than its neighbours).
    static let search = [".####...", "#....#..", "#....#..", "#....#..", "#....#..", ".####...", ".....##.", "......##"]
    static let reply = ["..#....", ".##....", "#######", ".##...#", "..#...#"]
    static let files = ["####.....", "#...#####", "#.......#", "#.......#", "#.......#", "#.......#", "#########"]
    static let dither = ["#.#.", ".#.#", "#.#.", ".#.#"]
    /// A sheet of paper, its corner folded: a file a message came with.
    static let file = ["####..", "#..##.", "#...##", "#....#", "#....#", "#....#", "######"]
    /// A framed view — a sun, two hills: the pictures of this phone, beside the box.
    static let picture = ["##########", "#......#.#", "#........#", "#...#....#", "#..#.#.#.#", "#.#...#.##", "##########"]

    static func agentName(_ harness: String) -> String {
        NewTerminalSheet.agents.first { $0.id == harness }?.name ?? harness
    }
}

extension ShadedSprite {
    /// The Rooms tab's picture in the pixel look (the app's own): a speech box raised off the ground — a light edge
    /// above and left, a dark one below and right — two lines written in it, its tail below.
    static let rooms = ShadedSprite([
        "WWWWWWWWWWWWWWW#", "W##############m", "W##############m", "W##kkkkkkkkk###m", "W##############m", "W##kkkkkk######m",
        "W##############m", "W##############m", "#mmmW##mmmmmmmmd", "....W#m.........", "....W#d.........", "....#d..........",
    ])
}

/// An agent's mark at a line's size, dim: beside a name, in a member's row.
struct RoomAgentMark: View {
    let agent: String
    var pixel: CGFloat = 2

    var body: some View {
        PixelSprite(rows: PixelArt.agents[agent] ?? PixelArt.square, pixel: pixel, color: .secondary, strength: 0.9, shadow: false)
            .accessibilityLabel(RoomArt.agentName(agent))
    }
}

enum RoomWords {
    /// A message's time in its head: the hour and minute.
    static func time(_ date: Date) -> String { date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) }

    /// The day written above the first message of a day.
    static func day(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let thisYear = calendar.component(.year, from: Date())
        return (parts.year == thisYear ? "" : "\(parts.year ?? 0)年") + "\(parts.month ?? 0)月\(parts.day ?? 0)日"
    }

    /// The user by the name they go by (user #591), "You" without one.
    static func who(_ handle: String) -> String { handle == RoomSeat.you ? RoomSeat.youWord : handle }

    /// A message's text as it is drawn: `@names` of seats firm (the classic look: in the accent), the user's own on a
    /// ground, `code` in the code font; the plain words' Markdown as it reads (RoomMarkdown).
    /// One line of Markdown as it reads, `code` in the code font — bold that holds code, too (a reply's quote).
    static func inline(_ text: String, size: CGFloat) -> AttributedString {
        var run = RoomMarkdown.attributed(text, lineStart: false)
        for r in run.runs where r.inlinePresentationIntent?.contains(.code) == true {
            run[r.range].font = .system(size: size - 1, design: .monospaced)
            run[r.range].backgroundColor = Theme.code
        }
        return run
    }

    /// Compact inline Markdown preview for room list & mentions rows: strips `.link` and flattens newlines (#5186).
    static func preview(_ text: String, size: CGFloat) -> AttributedString {
        var run = RoomMarkdown.preview(text)
        for r in run.runs where r.inlinePresentationIntent?.contains(.code) == true {
            let bold = r.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
            run[r.range].font = .system(size: size - 1, weight: bold ? .bold : .regular, design: .monospaced)
            run[r.range].backgroundColor = Theme.code
        }
        return run
    }

    /// `known`: the room's numbers, `#1572` written alone a link to it (RoomRefs), not in code. Read as Markdown whole,
    /// each mention standing in as one character meanwhile (RoomText.markingMentions): a `**` around a code span or a
    /// `@name` closes (lead #2553).
    static func text(_ text: String, handles: Set<String>, look: InterfaceLook, size: CGFloat = 15, known: RoomRefs.Known? = nil) -> AttributedString {
        var (out, names) = RoomText.reading(text, handles: handles) { marked in
            var read = AttributedString()
            var fenced = false
            for stretch in RoomRefs.stretches(marked, fenced: &fenced) {
                let part = RoomMarkdown.attributed(stretch.text, lineStart: true)
                read += known.flatMap { stretch.code ? nil : RoomRefs.linked(part, known: $0) } ?? part
            }
            return read
        }
        for r in out.runs where r.inlinePresentationIntent?.contains(.code) == true {
            // Code in bold is bold too, as on Android (#2572).
            let bold = r.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
            out[r.range].font = .system(size: size - 1, weight: bold ? .bold : .regular, design: .monospaced)
            out[r.range].backgroundColor = Theme.code
        }
        // In the bold, italics or strikethrough it stands in, as Android draws it (#2570, #2572), on its link.
        return RoomText.unmarking(out, names: names) { mention($0, look: look, size: size, around: $1) }
    }

    private static func mention(_ name: String, look: InterfaceLook, size: CGFloat, around: InlinePresentationIntent) -> AttributedString {
        let me = name == RoomSeat.you
        var run = AttributedString(me ? " @\(name) " : "@\(name)")
        let bold = around.contains(.stronglyEmphasized), italic = around.contains(.emphasized)
        if look.isClassic {
            run.font = .system(size: size, weight: bold ? .bold : .medium)
            run.foregroundColor = me ? Theme.onFill : Theme.signal
            if me { run.backgroundColor = Theme.signal }
        } else {
            run.font = .system(size: size - 1, weight: bold ? .heavy : .semibold, design: .monospaced)
            run.foregroundColor = me ? Theme.base : Theme.ink
            if me { run.backgroundColor = Theme.ink }
        }
        if italic { run.font = run.font?.italic() }
        if around.contains(.strikethrough) { run.strikethroughStyle = .single }
        return run
    }
}

/// What a message says (RoomPage): as RoomWords.text draws it, with its pipe tables as tables (RoomTable, user #191)
/// and fenced code blocks as monospaced horizontally-scrollable CodeBlocks (`#6411`). `fold`: the lines it is cut to
/// while folded; a message with blocks is cut to as high as those lines would be.
struct RoomSaidText: View {
    let text: String
    let handles: Set<String>
    let look: InterfaceLook
    let fold: Int?
    @Environment(\.roomRefs) private var known

    var body: some View {
        let stretches = RoomTable.stretches(text)
        if stretches.count == 1, case .text = stretches[0] {
            words(text).lineLimit(fold)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(stretches.indices, id: \.self) { i in
                    switch stretches[i] {
                    case .text(let s):
                        if !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { words(s) }
                    case .table(let header, let rows):
                        MarkdownTable(header: header, rows: rows)
                    case .code(let language, let code):
                        CodeBlock(code: code, language: language)
                    }
                }
            }
            .frame(maxHeight: fold.map { CGFloat($0) * 21 }, alignment: .top)
            .clipped()
        }
    }

    private func words(_ s: String) -> some View {
        Text(RoomWords.text(s, handles: handles, look: look, known: known))
            .font(.system(size: 15)).foregroundStyle(Theme.ink).lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}


extension EnvironmentValues {
    /// The numbers of the room whose words are drawn, `#1572` in them a link (RoomRefs); nil: none is.
    @Entry var roomRefs: RoomRefs.Known? = nil
}

/// `#1572` links taken here (RoomRefs): `go` to the message; any other link as the page above takes it.
struct RoomRefTaps: ViewModifier {
    let go: (Int) -> Void
    @Environment(\.openURL) private var outer

    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            if let seq = RoomRefs.seq(from: url) { go(seq); return .handled }
            outer(url)
            return .handled
        })
    }
}
