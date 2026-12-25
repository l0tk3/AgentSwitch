import AgentSwitchKit
import SwiftUI

// Who is in the room and what each is at (#1045, as the Mac's room page, user #543): the members' faces under the
// room's name, each ringed in its state's colour, a tap there opening the members; and at the timeline's end each one
// answering now, its face and three dots hopping in a bubble.

/// The line under the room's name (user #3113; lead #3321, as the phone's review #3320): the first of
/// `RoomTitleLine.ways` that fits the bar, its faces then its words; heard whole, as the widest says it.
struct RoomTitleLineView: View {
    let seats: [RoomSeat]
    let ways: [RoomTitleLine.Way]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(ways, id: \.self) { way in
                HStack(spacing: 4) {
                    if way.faces > 0 { RoomTitleFaces(seats: Array(seats.prefix(way.faces))) }
                    Text(way.text).lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(seats.isEmpty ? ways.first?.text ?? "" : "Members")
        .accessibilityValue(seats.isEmpty ? "" : ways.first?.text ?? "")
    }
}

/// The members under the room's name, in place of the Members bar (user #2462, #3113; concept #2470): their faces
/// overlapping, those that need the user first (`RoomDetail.strip`), as many as the line has room for — each ringed in
/// its state's colour (amber what waits for the user, red what went wrong, the working colour while it works, none
/// otherwise).
struct RoomTitleFaces: View {
    let seats: [RoomSeat]
    @Environment(\.interfaceLook) private var look

    var body: some View {
        HStack(spacing: -4) {
            ForEach(seats) { face($0) }
        }
    }

    @ViewBuilder private func face(_ seat: RoomSeat) -> some View {
        let ring: Color? = switch seat.dot {
        case .amber: Theme.waiting
        case .red: Theme.failed
        case .spinner: Theme.busy
        default: nil
        }
        // Round in the classic look, square in the pixel one; the page's ground around each keeps them apart.
        if look.isClassic {
            RoomFaceView(seat: seat, handle: seat.handle, side: 15).clipShape(Circle())
                .padding(1.5)
                .overlay { if let ring { Circle().strokeBorder(ring, lineWidth: 1.5) } }
                .background(Theme.base, in: Circle())
        } else {
            RoomFaceView(seat: seat, handle: seat.handle, side: 15).clipShape(Rectangle())
                .padding(1.5)
                .overlay { if let ring { Rectangle().strokeBorder(ring, lineWidth: 1.5) } }
                .background(Theme.base, in: Rectangle())
        }
    }
}

/// A member's state as the dot on its face: amber what needs the user, red what went wrong, the working colour while it
/// works, green ready; hollow once ended. A ring of the page around it keeps it off the face.
struct RoomSeatDot: View {
    let mark: SeatState.Mark
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let side: CGFloat = look.isClassic ? 10 : 8
        Group {
            if look.isClassic {
                Circle().fill(color).overlay { if mark == .ended { Circle().strokeBorder(Theme.inkDim, lineWidth: 1.5).background(Circle().fill(Theme.base)) } }
            } else {
                Rectangle().fill(color).overlay { if mark == .ended { Rectangle().strokeBorder(Theme.inkDim, lineWidth: 1.5).background(Rectangle().fill(Theme.base)) } }
            }
        }
        .frame(width: side, height: side)
        .padding(look.isClassic ? 2 : 1.5)
        .background { if look.isClassic { Circle().fill(Theme.base) } else { Rectangle().fill(Theme.base) } }
        .accessibilityHidden(true)
    }

    private var color: Color {
        switch mark {
        case .spinner: Theme.busy
        case .amber: Theme.waiting
        case .ready: Theme.done
        case .red: Theme.failed
        case .held: Theme.secondaryInk
        case .ended: Theme.base
        }
    }
}

/// The members answering now at the timeline's end, laid as a message is: each one's face and a bubble of hopping dots.
/// A face opens its member's card as a message's does (lead #2443); with VoiceOver each row is that face's button.
struct RoomTypingRows: View {
    let seats: [RoomSeat]
    let openCard: (String) -> Void
    @Environment(\.interfaceLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let classic = look.isClassic
        VStack(alignment: .leading, spacing: 6) {
            ForEach(seats) { seat in
                HStack(alignment: .center, spacing: 10) {
                    Button { openCard(seat.handle) } label: { RoomFaceView(seat: seat, handle: seat.handle, side: 30) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(RoomTyping.face(seat.handle))
                    TypingDots()
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background {
                            if classic { RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(Theme.panel) } else { Rectangle().fill(Theme.panel) }
                        }
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 14)
                .transition(reduceMotion ? .opacity : .asymmetric(insertion: .opacity.combined(with: .offset(y: 6)), removal: .opacity.combined(with: .scale(scale: 0.9, anchor: .leading))))
            }
        }
        .padding(.top, seats.isEmpty ? 0 : 8)
        .animation(.easeOut(duration: 0.25), value: seats.map(\.handle))
        .geometryGroup()
    }
}

/// Three dots hopping one after another, as a chat's "typing…" (round in the classic look, square in the pixel one);
/// still where motion is turned down or the app is away.
struct TypingDots: View {
    var dot: CGFloat = 6
    var color: Color = Theme.secondaryInk
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if reduceMotion || phase != .active {
            dots(at: nil)
        } else {
            TimelineView(.animation) { t in dots(at: t.date.timeIntervalSinceReferenceDate) }
        }
    }

    /// One hop every 1.2 s, each dot 0.15 s after the one before; lifted and full while it hops, low and faint after.
    private func dots(at time: Double?) -> some View {
        HStack(spacing: dot * 0.7) {
            ForEach(0..<3, id: \.self) { i in
                let lift = time.map { Self.lift(($0 - Double(i) * 0.15).truncatingRemainder(dividingBy: 1.2) / 1.2) } ?? 0.5
                Group {
                    if look.isClassic { Circle().fill(color) } else { Rectangle().fill(color) }
                }
                .frame(width: dot, height: dot)
                .opacity(0.4 + 0.6 * lift)
                .offset(y: -dot * 0.8 * lift)
            }
        }
        .frame(height: dot * 2)
    }

    /// 0…1 over a cycle: up and down in its first 60 %, at rest after.
    static func lift(_ phase: Double) -> Double {
        let p = phase < 0 ? phase + 1 : phase
        guard p < 0.6 else { return 0 }
        return sin(p / 0.6 * .pi)
    }
}
