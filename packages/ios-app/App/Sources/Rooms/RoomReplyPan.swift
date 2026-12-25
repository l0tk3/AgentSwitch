import SwiftUI
import UIKit

extension View {
    /// A message's drag to answer it (user #991, `ReplySwipe`). iOS 18 on, a UIKit pan that begins only when the
    /// drag's first move is to the left, more sideways than not: a drag up or down is never taken, so the timeline
    /// scrolls wherever the finger lands — on a picture, a face, a link (user #1475, #1482: SwiftUI's drag on the row
    /// held the scroll when it began on a button, and the button then took it as a tap). Before iOS 18 there is no
    /// swipe (lead #1535): SwiftUI's drag, all there is there, could hold the scroll too; the message's menu has Reply. `changed`: the
    /// finger from where it began; `ended`: where it was let go, nil when it was cut short.
    @ViewBuilder func replySwipe(enabled: Bool, changed: @escaping (CGSize) -> Void, ended: @escaping (CGSize?) -> Void) -> some View {
        if #available(iOS 18.0, *) {
            gesture(RoomReplyPan(enabled: enabled, changed: changed, ended: ended))
        } else {
            self
        }
    }
}

@available(iOS 18.0, *)
struct RoomReplyPan: UIGestureRecognizerRepresentable {
    let enabled: Bool
    let changed: (CGSize) -> Void
    let ended: (CGSize?) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        pan.maximumNumberOfTouches = 1
        context.coordinator.enabled = enabled
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        context.coordinator.enabled = enabled
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let t = pan.translation(in: pan.view)
        let at = CGSize(width: t.x, height: t.y)
        switch pan.state {
        case .began, .changed: changed(at)
        case .ended: ended(at)
        case .cancelled, .failed: ended(nil)
        default: break
        }
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var enabled = true

        /// Asked once the finger has moved: taken only to the left and sideways, as `ReplySwipe` reads a drag.
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard enabled, let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let t = pan.translation(in: pan.view)
            return t.x < 0 && abs(t.x) > abs(t.y) * 1.5
        }

        /// Alongside the timeline's scrolling and the row's taps, but mutually exclusive with long-press / context menu
        /// recognizers so a thumb drift during a long press cannot jostle the row's swipe offset (user #5687).
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            !(other is UILongPressGestureRecognizer)
        }
    }
}
