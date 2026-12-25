import AgentSwitchMacCore
import AppKit
import SwiftUI

/// Who is answering now and what the user just sent (user #543: 加一个发送消息的动画，和输入中的提示; #547: 三个点上下跳).
/// A member is "typing" while its session works: it was woken by the room or is at its own task, and has not spoken
/// yet. Its face and three dots that hop in turn stand at the timeline's end; a line over the box names them.

/// Three dots hopping one after another, as a chat's "typing…" (the classic look's round dots, the pixel look's
/// squares). Still where motion is turned down or the page is away.
struct TypingDots: View {
    var dot: CGFloat = 6
    var color: Color = Look.ink2
    /// Lit one after another in place, not hopping (RoomTypingStyle.glow).
    var glow = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.onScreen) private var onScreen
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if reduceMotion || !onScreen {
            dots(at: nil)
        } else {
            // Hopping in Core Animation, not a frame of SwiftUI each: a TimelineView(.animation) here, at the end of
            // a timeline laid out whole, had its 200 rows placed again every frame while a member worked (lead #1714:
            // 50% CPU, NSHostingView.layout / StackLayout.placeChildren).
            HoppingDots(dot: dot, color: color, glow: glow, square: !look.isClassic)
                .frame(width: dot * 4.4, height: dot * 2)
        }
    }

    /// One hop every 1.2 s, each dot 0.15 s after the one before; a dot is lifted and full while it hops, else low and faint.
    private func dots(at time: Double?) -> some View {
        HStack(spacing: dot * 0.7) {
            ForEach(0..<3, id: \.self) { i in
                let lift = time.map { Self.lift(($0 - Double(i) * 0.15).truncatingRemainder(dividingBy: 1.2) / 1.2) } ?? 0.5
                Group {
                    if look.isClassic { Circle().fill(color) } else { Rectangle().fill(color) }
                }
                .frame(width: dot, height: dot)
                .opacity(glow ? 0.25 + 0.75 * lift : 0.4 + 0.6 * lift)
                .offset(y: glow ? 0 : -dot * 0.8 * lift)
            }
        }
        .frame(height: dot * 2)
    }

    /// 0…1 over a cycle: up and down in its first 60 %, at rest after (the web demo's `bounce`).
    static func lift(_ phase: Double) -> Double {
        let p = phase < 0 ? phase + 1 : phase
        guard p < 0.6 else { return 0 }
        return sin(p / 0.6 * .pi)
    }
}

/// TypingDots' motion as layers the render server moves on its own: the same hop (`TypingDots.lift`, 1.2 s, each dot
/// 0.15 s after the one before), its phase the clock's as the drawn ones are; the app does nothing between frames.
private struct HoppingDots: NSViewRepresentable {
    let dot: CGFloat
    let color: Color
    let glow: Bool
    let square: Bool

    func makeNSView(context: Context) -> DotsView { DotsView() }
    func updateNSView(_ view: DotsView, context: Context) {
        view.set(.init(dot: dot, color: NSColor(color), glow: glow, square: square))
    }

    struct Shape: Equatable { var dot: CGFloat; var color: NSColor; var glow: Bool; var square: Bool }

    final class DotsView: NSView {
        private var shape: Shape?
        private var dots: [CALayer] = []
        override var isFlipped: Bool { true }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func set(_ new: Shape) {
            guard new != shape else { return }
            let layoutChanged = shape == nil || shape?.dot != new.dot || shape?.glow != new.glow || shape?.square != new.square
            shape = new
            if layoutChanged { lay() } else { paint() }
        }

        override func layout() { super.layout(); place() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); lay() }
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); paint() }

        private func lay() {
            guard let shape, let layer else { return }
            dots.forEach { $0.removeFromSuperlayer() }
            dots = (0..<3).map { _ in CALayer() }
            dots.forEach(layer.addSublayer)
            place()
            paint()
            guard window != nil else { return }
            let steps = 24
            // A cycle: up and down in its first 60 %, at rest after.
            let times = (0...steps).map { Double($0) / Double(steps) * 0.6 } + [1]
            let lifts = (0...steps).map { TypingDots.lift(Double($0) / Double(steps) * 0.6) } + [0]
            let now = Date().timeIntervalSinceReferenceDate
            for (i, dot) in dots.enumerated() {
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = lifts.map { shape.glow ? 0.25 + 0.75 * $0 : 0.4 + 0.6 * $0 }
                fade.keyTimes = times.map { NSNumber(value: $0) }
                var parts: [CAAnimation] = [fade]
                if !shape.glow {
                    let hop = CAKeyframeAnimation(keyPath: "transform.translation.y")
                    hop.values = lifts.map { -shape.dot * 0.8 * $0 }
                    hop.keyTimes = fade.keyTimes
                    parts.append(hop)
                }
                let cycle = CAAnimationGroup()
                cycle.animations = parts
                cycle.duration = 1.2
                cycle.repeatCount = .infinity
                cycle.isRemovedOnCompletion = false
                // Where the clock is in this dot's cycle: every typing mark hops together, as the drawn ones did.
                let phase = (now - Double(i) * 0.15).truncatingRemainder(dividingBy: 1.2)
                cycle.timeOffset = phase < 0 ? phase + 1.2 : phase
                dot.add(cycle, forKey: "hop")
            }
        }

        private func place() {
            guard let shape else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (i, dot) in dots.enumerated() {
                dot.frame = CGRect(x: CGFloat(i) * shape.dot * 1.7, y: (bounds.height - shape.dot) / 2, width: shape.dot, height: shape.dot)
                dot.cornerRadius = shape.square ? 0 : shape.dot / 2
                dot.opacity = shape.glow ? 0.25 : 0.4
            }
            CATransaction.commit()
        }

        private func paint() {
            guard let shape else { return }
            var color: CGColor = shape.color.cgColor
            effectiveAppearance.performAsCurrentDrawingAppearance { color = shape.color.cgColor }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dots.forEach { $0.backgroundColor = color }
            CATransaction.commit()
        }
    }
}

/// The members working now at the timeline's end: each one's face and a bubble of hopping dots, laid as a message is.
/// A face opens its member's card, as a message's face does (user #2442).
struct RoomTypingRows: View {
    let seats: [RoomSeat]
    /// A face clicked: its member's handle.
    var card: (String) -> Void = { _ in }
    @Environment(\.interfaceLook) private var look
    @AppStorage(RoomTypingStyle.key) private var styleWord = RoomTypingStyle.hop.rawValue

    var body: some View {
        let classic = look.isClassic
        let style = RoomTypingStyle.load(styleWord)
        let seats = style == .off ? [] : seats
        VStack(alignment: .leading, spacing: classic ? 6 : 4) {
            ForEach(seats) { seat in
                HStack(alignment: .center, spacing: 12) {
                    Button { card(seat.handle) } label: { RoomFaceView(seat: seat, side: classic ? 30 : 26, cell: classic ? 5 : 4) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(RoomTyping.face(seat.handle))
                    TypingMark(style: style)
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: classic ? Look.cardRadius : 0, style: .continuous).fill(Look.panel))
                        .help("@\(seat.handle) 正在输入…")
                        // Its face says it to a screen reader, and is the one to click.
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, classic ? 18 : 14)
                .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 6)), removal: .opacity.combined(with: .scale(scale: 0.9, anchor: .leading))))
            }
        }
        .padding(.top, seats.isEmpty ? 0 : 8)
        .animation(.easeOut(duration: 0.25), value: seats.map(\.handle))
        // Each face a button of its own (review #2444): the rows were one element read as the line, which hid them.
        .accessibilityElement(children: .contain)
    }
}

/// The line over the box: who is typing.
struct RoomTypingLine: View {
    let handles: [String]
    @AppStorage(RoomTypingStyle.key) private var styleWord = RoomTypingStyle.hop.rawValue

    /// How tall the line stands.
    static let height: CGFloat = 23
    /// What the timeline keeps clear at its foot for the line, there whether anyone is answering or not (user #702:
    /// 有时候会遮挡说话气泡 — the line coming and going made the timeline shorter and longer, its last message cut under it
    /// while the timeline caught up). None while it is turned off.
    static func room(_ styleWord: String) -> CGFloat { RoomTypingStyle.load(styleWord) == .off ? 0 : height }

    var body: some View {
        let style = RoomTypingStyle.load(styleWord)
        // Over the timeline's foot, not a strip of its own under it (user #1978: 输入框上面那条“门槛”去掉): the
        // timeline runs on to the box.
        if style != .off {
            let line = RoomTyping.line(handles)
            HStack(spacing: 6) {
                if let line {
                    // The words say it already: the shimmer is the line's own, the dots a mark before it.
                    if style != .shimmer { TypingDots(dot: 3.5, color: Look.faint, glow: style == .glow) }
                    if style == .shimmer { ShimmerText(text: line, size: 11.5).lineLimit(1) } else {
                        Text(line).font(.system(size: 11.5)).foregroundStyle(Look.ink2).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(height: Self.height - 8)
            .padding(.horizontal, 16).padding(.vertical, 4)
            // No ground of its own: at the timeline's end there is nothing under it. Scrolled back, the messages
            // going by under the words fade out under them while someone is answering, so the words can be read.
            .background {
                if line != nil {
                    LinearGradient(stops: [.init(color: Look.ground.opacity(0), location: 0), .init(color: Look.ground.opacity(0.92), location: 0.5), .init(color: Look.ground, location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                        .padding(.top, -12)
                }
            }
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }
}

/// A message the user just sent on its way from the box into the timeline (the web demo's `rise`), drawn over both:
/// where it starts, then `landed`. None where motion is turned down.
struct RoomFlight {
    let row: RoomRow
    var landed = false
}

/// How tightly a room's messages are laid (user #548: 群聊信息密度很大): `roomy` as it was — the answered message on
/// a line of its own, bubbles as wide as the page, 12 lines before folding; `compact` — the answered one named in the
/// head's line (↩ who #n), bubbles at most 680 wide, a size smaller, `@names` without their tint, 6 lines; `digest` —
/// compact, and a message of several paragraphs shows its first in bold, the rest behind 展开全文.
enum RoomLayout: String, CaseIterable {
    case roomy, compact, digest
    static let key = "rooms.layout"
    /// Until one is chosen: the digest (user #554, after the three were shown in #553).
    static let standard = RoomLayout.digest

    var title: String {
        switch self {
        case .roomy: "Roomy"
        case .compact: "Compact"
        case .digest: "Compact with Summaries"
        }
    }

    /// The lead paragraph and how many follow, for a message long enough to be worth it: two paragraphs or more and
    /// over 160 characters. A table or a list does not lead: then nil, and it folds by lines.
    static func digest(_ text: String) -> (lead: String, more: Int)? {
        let paragraphs = text.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard paragraphs.count >= 2, text.count > 160, let lead = paragraphs.first, !lead.hasPrefix("|"), !lead.hasPrefix("- "), !lead.hasPrefix("```") else { return nil }
        return (lead, paragraphs.count - 1)
    }
}
