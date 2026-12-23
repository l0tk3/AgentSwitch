import AgentSwitchMacCore
import AppKit
import SwiftUI

/// The Terminals page (docs/terminal-v0.md §1 Mac; dispatch-v0 §1): the list on the left — its edge dragged for its
/// width, past the window's edge to close it —, the panes on the right, and over both the page's question when it asks
/// one. Dark, in the terminal's own ground; the system's light or dark while the pane in focus shows a record.
struct TerminalsPageView: View {
    let model: TerminalsModel
    @Environment(\.interfaceLook) private var look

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
            }
            .overlay {
                if let sheet = model.sheet { TerminalSheetView(sheet: sheet, model: model) }
                else if model.rewinding != nil { TerminalRewindPanel(model: model) }
            }
        }
        // The terminal's dark block, in its own ground; with a record in the pane in focus, the system's light or dark,
        // and the list with it (docs/simple-view-v0.md §5.2; the window is dressed the same way).
        .background(model.focusedLight ? Look.ground : Color(nsColor: model.ground))
        .modifier(DarkUnlessRecord(record: model.focusedLight))
        .tint(.brand)
        .followsWindow()
    }
}

/// Dark whatever the system says, except while the pane in focus shows a record.
private struct DarkUnlessRecord: ViewModifier {
    let record: Bool

    func body(content: Content) -> some View {
        if record { content } else { content.environment(\.colorScheme, .dark) }
    }
}

/// The list's right edge: 1 pt drawn, 7 to take hold of. Dragged it sets the list's width; a double click puts it back.
private struct SideEdge: View {
    let model: TerminalsModel
    let pageWidth: CGFloat
    @State private var hovering = false
    @State private var dragging = false

    var body: some View {
        Rectangle()
            .fill(hovering || dragging ? Look.ink2 : InterfaceLook.current.isClassic ? .clear : Look.line)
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
