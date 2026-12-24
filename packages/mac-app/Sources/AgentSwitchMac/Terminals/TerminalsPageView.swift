import AgentSwitchMacCore
import AppKit
import SwiftUI

/// The Terminals page (docs/terminal-v0.md §1 Mac; dispatch-v0 §1): the list on the left — its edge dragged for its
/// width, past the window's edge to close it —, the panes on the right, and over both the page's question when it asks
/// one. Dark, in the terminal's own ground; the system's light or dark while the pane in focus shows a record.
struct TerminalsPageView: View {
    let model: TerminalsModel
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                if !model.sideClosed {
                    // Constrain and clip inside `sideCard` (as `BrowserPage` and `RoomsColumns` do) so narrowing the
                    // list never overflows left over `MainRail` or right into the panes (#5075).
                    TerminalSidebar(model: model)
                        .frame(width: max(0, model.sideWidth - Look.panelGap))
                        .clipped()
                        .sideCard(trailing: Look.panelGap)
                    SideEdge(model: model, pageWidth: geometry.size.width)
                }
                TerminalPanesArea(model: model)
                    .modifier(TerminalPaneCard(leading: model.sideClosed ? Look.panelGap : 0,
                                               ground: model.focusedLight ? Look.ground : Color(nsColor: model.ground),
                                               light: model.focusedLight))
            }
            .overlay {
                if let sheet = model.sheet { TerminalSheetView(sheet: sheet, model: model) }
                else if model.rewinding != nil { TerminalRewindPanel(model: model) }
            }
        }
        // Classic: always on `Look.ground` so both the sidebar card and the rounded terminal pane card float over the
        // window's ground (matching BrowserPage). Pixel: raw terminals merge edge-to-edge with the terminal ground.
        .background(look.isClassic ? Look.ground : ((model.focusedLight || scheme == .light) ? Look.ground : Color(nsColor: model.ground)))
        .tint(.brand)
        .followsWindow()
    }
}

/// Classic rounded card chrome around `TerminalPanesArea` (`Look.panelRadius`, `Look.panelGap` trailing/collapsed-leading,
/// `2pt` bottom; light-gray `Look.ring` omitted on dark terminals in Light mode to avoid jagged bright edge aliasing,
/// kept for light Simple cards and Dark mode, #5230/#5358). Pixel stays hard square edge-to-edge.
struct TerminalPaneCard: ViewModifier {
    let leading: CGFloat
    let ground: Color
    let light: Bool
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if look.isClassic {
            let shape = RoundedRectangle(cornerRadius: Look.panelRadius, style: .continuous)
            content
                .background(ground)
                .clipShape(shape)
                .background {
                    // Inset the shadow emitter by 0.5pt so its anti-aliased curve stays behind the clipped card
                    // and never double-composites a rough fringe on dark terminals (#5358).
                    shape.inset(by: 0.5)
                        .fill(ground)
                        .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.08), radius: scheme == .dark ? 12 : 8, y: 2)
                }
                .overlay {
                    if light || scheme == .dark {
                        shape.strokeBorder(Look.ring, lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.leading, leading)
                .padding(.trailing, Look.panelGap)
                .padding(.bottom, 2)
        } else {
            content
        }
    }
}

/// The list's right edge: 1 pt drawn, 7 to take hold of. Dragged it sets the list's width; a double click puts it back.
private struct SideEdge: View {
    let model: TerminalsModel
    let pageWidth: CGFloat
    @State private var hovering = false
    @State private var dragging = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Rectangle()
            .fill(hovering || dragging ? Look.ink2 : look.isClassic ? .clear : Look.line)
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
                            model.dragSide(to: model.sideWidth + value.translation.width - moved, pageWidth: pageWidth)
                            moved = value.translation.width
                        }
                        .onEnded { _ in
                            dragging = false
                            moved = 0
                        })
                    .simultaneousGesture(TapGesture(count: 2).onEnded { model.sideWidth = TerminalsModel.Side.width })
            }
            .zIndex(1)
            .help("Drag · Double-Click Resets")
    }

    /// How far the drag under way has moved the edge already.
    @State private var moved: CGFloat = 0
}
