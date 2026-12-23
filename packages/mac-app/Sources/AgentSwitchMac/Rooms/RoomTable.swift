import AgentSwitchMacCore
import AppKit
import SwiftUI

// A room's timeline as the chat programs lay theirs (user #559–#561: 微信 telegram 等消息软件是怎么做的 · 都做了): an
// AppKit table whose rows are reused, so only the messages on screen are drawn; each message's height measured once
// and kept by what it says and the width it was laid at, so a room opened again lays out nothing it laid out
// before; rows not measured yet stand at a guess from their length until they come into view, measured then, the
// message the reader looks at held in place. Each row is still the room's own SwiftUI row.

/// One line of the timeline as the table holds it.
struct RoomLine: Equatable {
    enum Kind: Equatable {
        case earlier(loading: Bool, failed: String?)
        case opening
        case day(String)
        case message(RoomRow)
        case outgoing(RoomRow)
        case typing([String])
    }
    let id: String
    let kind: Kind
    /// What its height depends on: another shape is measured again.
    let shape: Int

    /// A row's height before it is measured: from its words' length at this width, near enough to scroll by.
    func guess(width: CGFloat) -> CGFloat {
        switch kind {
        case .earlier: return 34
        case .opening: return 110
        case .day: return 30
        case .typing(let handles): return handles.isEmpty ? 1 : CGFloat(handles.count) * 40 + 8
        case .message(let row), .outgoing(let row):
            let perLine = max(12, (min(width, 760) - 110) / 13.5)
            var lines: CGFloat = 0
            for part in row.message.text.split(separator: "\n", omittingEmptySubsequences: false) {
                lines += part.isEmpty ? 0.5 : max(1, (CGFloat(part.count) / perLine).rounded(.up))
            }
            let files = CGFloat(row.message.files.count) * 60
            return min(lines, 14) * 22 + files + (row.continues ? 22 : 52)
        }
    }
}

/// The heights measured, kept across rooms while the page lives: by line, shape and width.
@MainActor
final class RoomLineHeights {
    private var kept: [String: CGFloat] = [:]

    private func key(_ line: RoomLine, _ width: CGFloat) -> String { "\(line.id)|\(line.shape)|\(Int(width))" }
    func height(_ line: RoomLine, width: CGFloat) -> CGFloat? { kept[key(line, width)] }
    func keep(_ height: CGFloat, _ line: RoomLine, width: CGFloat) {
        if kept.count > 50_000 { kept.removeAll(keepingCapacity: true) }
        kept[key(line, width)] = height
    }
}

/// What the page asks of the table besides showing the lines: to go to the end, or to a message (each with a count,
/// so the same ask made again is seen).
struct RoomTableAsk: Equatable {
    var toEnd = 0
    var toEndAnimated = false
    var goTo: (seq: Int, n: Int)?
    static func == (a: RoomTableAsk, b: RoomTableAsk) -> Bool { a.toEnd == b.toEnd && a.goTo?.seq == b.goTo?.seq && a.goTo?.n == b.goTo?.n }
}

struct RoomTable: NSViewRepresentable {
    #if DEBUG
    /// The design preview's: rows with files measured this much short (`roomfold`).
    @MainActor static var measuredShortBy: CGFloat = 0
    #endif
    let lines: [RoomLine]
    let roomID: String
    let heights: RoomLineHeights
    let ask: RoomTableAsk
    /// What is kept clear under the last row: a little, and the room of the line of who is answering, which stands
    /// over the table's foot (user #1978).
    let foot: CGFloat
    /// A line as the room draws it.
    let content: (RoomLine) -> AnyView
    /// The reader is at the end, or left it.
    let atEnd: (Bool) -> Void
    /// The reader scrolled to the top while earlier pages can be fetched.
    var atTop: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        let column = NSTableColumn(identifier: .init("line"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.gridStyleMask = []
        table.usesAutomaticRowHeights = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.focusRingType = .none
        table.allowsColumnReordering = false
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 10, left: 0, bottom: foot, right: 0)
        scroll.contentView.postsBoundsChangedNotifications = true
        let c = context.coordinator
        c.table = table
        c.scroll = scroll
        c.parent = self
        table.dataSource = c
        table.delegate = c
        NotificationCenter.default.addObserver(c, selector: #selector(Coordinator.scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(c, selector: #selector(Coordinator.resized), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        c.lines = lines
        c.ask = ask
        c.plan(atEnd: true)
        table.reloadData()
        c.toEnd(animated: false, settle: true)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.update(self) }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) { NotificationCenter.default.removeObserver(coordinator) }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        weak var table: NSTableView?
        weak var scroll: NSScrollView?
        var parent: RoomTable?
        var lines: [RoomLine] = []
        var ask = RoomTableAsk()
        /// The heights the table was given, by row, to see which change once measured.
        private var given: [String: CGFloat] = [:]
        private var pending = IndexSet()
        private var correcting = false
        private var wasAtEnd = true
        private var width: CGFloat = 0
        private let sizer = NSHostingController(rootView: AnyView(EmptyView()))

        func update(_ next: RoomTable) {
            guard let table else { return }
            let old = lines, roomChanged = parent?.roomID != next.roomID
            parent = next
            let atEnd = roomChanged || isAtEnd()
            // Keep the first visible content row's anchor when older pages are prepended while reading up.
            var anchor: (id: String, offset: CGFloat)?
            if !roomChanged, !atEnd, let scroll {
                let top = scroll.contentView.bounds.minY
                let first = table.row(at: NSPoint(x: 1, y: max(0, top) + 1))
                if first >= 0, first < old.count {
                    var pick = first
                    if case .earlier = old[pick].kind, pick + 1 < old.count { pick += 1 }
                    anchor = (old[pick].id, table.rect(ofRow: pick).minY - top)
                }
            }
            // The line of who is answering turned on or off: its room kept, or given back.
            if let scroll, scroll.contentInsets.bottom != next.foot { scroll.contentInsets.bottom = next.foot }
            lines = next.lines
            var reloaded = false
            let oldIDs = old.map(\.id), newIDs = next.lines.map(\.id)
            var same = 0
            while same < oldIDs.count, same < newIDs.count, oldIDs[same] == newIDs[same] { same += 1 }
            if roomChanged || oldIDs != newIDs {
                if !roomChanged, same > 0, oldIDs.count - same <= 8, newIDs.count - same <= 60 {
                    // Changed at the end only (a message come, the one on its way read back, who is answering): those
                    // rows taken and added, the rest left as they are — not the whole table drawn again (user #672).
                    plan(atEnd: atEnd)
                    changed(old: old, upTo: same)
                    table.beginUpdates()
                    if same < oldIDs.count { table.removeRows(at: IndexSet(integersIn: same..<oldIDs.count), withAnimation: []) }
                    if same < newIDs.count { table.insertRows(at: IndexSet(integersIn: same..<newIDs.count), withAnimation: []) }
                    table.endUpdates()
                } else {
                    given = [:]
                    plan(atEnd: atEnd)
                    table.reloadData()
                    reloaded = true
                    if let anchor, let row = lines.firstIndex(where: { $0.id == anchor.id }), let scroll {
                        table.layoutSubtreeIfNeeded()
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(-scroll.contentInsets.top, table.rect(ofRow: row).minY - anchor.offset)))
                        scroll.reflectScrolledClipView(scroll.contentView)
                    }
                }
            } else {
                plan(atEnd: atEnd)
                changed(old: old, upTo: old.count)
            }
            // Views made by the reload are drawn from the room as it is now already.
            if !reloaded { refreshShown() }
            if next.ask != ask {
                let was = ask
                ask = next.ask
                if let go = next.ask.goTo, go.n != was.goTo?.n { goTo(go.seq); return }
                if next.ask.toEnd != was.toEnd { toEnd(animated: next.ask.toEndAnimated, settle: false); return }
            }
            if atEnd { toEnd(animated: false, settle: roomChanged) }
        }

        /// Rows whose shape changed: measured again.
        private func changed(old: [RoomLine], upTo n: Int) {
            var moved = IndexSet()
            for i in 0..<min(n, lines.count) where old[i].shape != lines[i].shape { moved.insert(i); given[lines[i].id] = nil }
            if !moved.isEmpty { held { table?.noteHeightOfRows(withIndexesChanged: moved) } }
        }

        /// The rows on screen drawn again from what the room is now (who read what, what is lit).
        private func refreshShown() {
            guard let table else { return }
            let range = table.rows(in: table.visibleRect)
            guard range.length > 0 else { return }
            for row in range.location..<(range.location + range.length) where row < lines.count {
                if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? RoomLineCell { show(lines[row], in: cell) }
            }
        }

        private func content(_ line: RoomLine) -> AnyView { AnyView((parent?.content(line) ?? AnyView(EmptyView())).id(line.id)) }

        /// A line put in its row, telling the height it is laid out at: a row drawn taller than it was measured (a
        /// picture readable only after the measure, anything else its shape does not say) is given that height, not
        /// left with its first lines under the row above and its foot cut off (user #1437).
        private func show(_ line: RoomLine, in cell: RoomLineCell) {
            let id = line.id
            cell.show(AnyView(content(line).onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self, weak cell] h in
                MainActor.assumeIsolated { if let cell { self?.laidOut(id, height: h, in: cell) } }
            }))
        }

        /// A row's content laid out at `height` in `cell`: kept, and the table told, when the row was given another.
        private func laidOut(_ id: String, height: CGFloat, in cell: RoomLineCell) {
            let h = ceil(height), w = currentWidth
            // Only at the width the rows are measured at (not midway through a resize), and only for a row the table
            // has a height for now.
            guard h > 1, w > 100, abs(cell.bounds.width - w) <= 1, let given = given[id], abs(given - h) > 0.5,
                  let row = lines.firstIndex(where: { $0.id == id }), let parent else { return }
            parent.heights.keep(h, lines[row], width: w)
            pending.insert(row)
            flush()
        }

        // MARK: the table

        func numberOfRows(in tableView: NSTableView) -> Int { lines.count }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard lines.indices.contains(row), let parent else { return 1 }
            let line = lines[row], w = currentWidth
            // Measured where it is or may soon be on screen; a guess further off, measured when it comes into view.
            let h = parent.heights.height(line, width: w) ?? (hot.contains(row) && w > 100 ? exact(line) : line.guess(width: w))
            given[line.id] = h
            return max(1, h)
        }

        /// The rows measured as soon as the table asks their height (the rest stand at a guess until they come into
        /// view): set once before each change, not worked out row by row — the table asks every row's height on a
        /// reload, and the rows on screen are not known while it does.
        private var hot: Range<Int> = 0..<0

        /// Which rows those are for the change to come: at the end, the last ones back to two screens up (a room
        /// opens at its end); elsewhere, those on screen and a screen's worth around them.
        func plan(atEnd: Bool) {
            guard let table, let scroll, let parent else { hot = 0..<0; return }
            let w = currentWidth, seen = max(scroll.contentView.bounds.height, 400)
            guard w > 100 else { hot = max(0, lines.count - 30)..<lines.count; return }
            if atEnd {
                var start = lines.count, total: CGFloat = 0
                while start > 0, total < seen * 2 {
                    start -= 1
                    total += parent.heights.height(lines[start], width: w) ?? exact(lines[start])
                }
                hot = start..<lines.count
            } else {
                let range = table.rows(in: table.visibleRect.insetBy(dx: 0, dy: -seen))
                hot = range.length > 0 ? max(0, range.location)..<min(lines.count, range.location + range.length) : 0..<0
            }
        }

        /// A line's height measured now and kept.
        private func exact(_ line: RoomLine) -> CGFloat {
            if let kept = parent?.heights.height(line, width: currentWidth) { return kept }
            let h = measure(line)
            parent?.heights.keep(h, line, width: currentWidth)
            return h
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard lines.indices.contains(row) else { return nil }
            let cell = (tableView.makeView(withIdentifier: RoomLineCell.id, owner: nil) as? RoomLineCell) ?? RoomLineCell()
            let line = lines[row]
            show(line, in: cell)
            // Come into view not measured yet: measured now, and the table told when the guess was off.
            if currentWidth > 100 {
                let h = exact(line)
                if abs((given[line.id] ?? 0) - h) > 0.5 { pending.insert(row); flush() }
            }
            return cell
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { RoomLineRowView() }

        private var currentWidth: CGFloat { (table?.bounds.width ?? 0).rounded() }

        private func measure(_ line: RoomLine) -> CGFloat {
            sizer.rootView = content(line)
            let w = max(currentWidth, 200)
            let h = ceil(sizer.sizeThatFits(in: CGSize(width: w, height: 100_000)).height)
            #if DEBUG
            // The design preview's row measured short, as one whose picture came only after the measure (user #1437).
            if case .message(let row) = line.kind, !row.message.files.isEmpty { return max(1, h - RoomTable.measuredShortBy) }
            #endif
            return h
        }

        /// The rows measured since: the table told at once, after this pass of the layout.
        private func flush() {
            guard !correcting else { return }
            correcting = true
            DispatchQueue.main.async { [weak self] in
                guard let self, let table = self.table else { return }
                self.correcting = false
                let rows = self.pending.filteredIndexSet { $0 < self.lines.count }
                self.pending = []
                guard !rows.isEmpty else { return }
                self.held { table.noteHeightOfRows(withIndexesChanged: rows) }
            }
        }

        /// A change of heights with the reader's place kept: at the end, still at the end; elsewhere, the first row
        /// on screen where it was.
        private func held(_ change: () -> Void) {
            guard let table, let scroll else { change(); return }
            let atEnd = isAtEnd()
            let top = scroll.contentView.bounds.minY
            let first = table.row(at: NSPoint(x: 1, y: max(0, top) + 1))
            let offset = first >= 0 ? table.rect(ofRow: first).minY - top : 0
            // At once: the table moves its rows to a new height over a quarter second if let, the rows laid over one
            // another meanwhile.
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            NSAnimationContext.current.allowsImplicitAnimation = false
            change()
            NSAnimationContext.endGrouping()
            table.layoutSubtreeIfNeeded()
            if atEnd { toEnd(animated: false, settle: false); return }
            guard first >= 0, first < table.numberOfRows else { return }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: first).minY - offset))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        // MARK: where the reader is

        /// From where going to the end puts it (review #1995): the room kept under the last row is not nearness.
        func isAtEnd() -> Bool {
            guard let table, let scroll else { return true }
            return RoomTimelineEnd.reached(offset: scroll.contentView.bounds.origin.y, end: endOffset(table, scroll))
        }

        /// Where going to the end scrolls: the last row and what is kept under it in view, or the top when all is.
        private func endOffset(_ table: NSTableView, _ scroll: NSScrollView) -> CGFloat {
            max(-scroll.contentInsets.top, table.bounds.maxY - scroll.contentView.bounds.height + scroll.contentInsets.bottom)
        }

        @objc func scrolled() {
            let now = isAtEnd()
            if now != wasAtEnd { wasAtEnd = now; let tell = parent?.atEnd; DispatchQueue.main.async { tell?(now) } }
            if !now, let table, let scroll, table.bounds.height > scroll.contentView.bounds.height + 20,
               scroll.contentView.bounds.origin.y <= -scroll.contentInsets.top + 40,
               let askTop = parent?.atTop {
                DispatchQueue.main.async { askTop() }
            }
        }

        @objc func resized() {
            guard let table else { return }
            let w = currentWidth
            guard abs(w - width) > 0.5 else { return }
            width = w
            given = [:]
            plan(atEnd: wasAtEnd || isAtEnd())
            held { table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<lines.count)) }
            // Those on screen keep their views: measured at the new width here, as viewFor does for new ones.
            if wasAtEnd || isAtEnd() { toEnd(animated: false, settle: true) }
        }

        func toEnd(animated: Bool, settle: Bool) {
            guard let table, let scroll, !lines.isEmpty else { return }
            let go = {
                table.layoutSubtreeIfNeeded()
                let y = self.endOffset(table, scroll)
                if animated {
                    NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.22; scroll.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: y)) }
                } else {
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                }
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            go()
            // Rows measured as they came into view may have moved the end: there again once they are.
            if settle { DispatchQueue.main.async { go(); DispatchQueue.main.async { go() } } }
        }

        func goTo(_ seq: Int) {
            guard let table, let scroll, let row = lines.firstIndex(where: { if case .message(let r) = $0.kind { r.id == seq } else { false } }) else { return }
            // Measured first where it is, so the middle is the middle.
            table.scrollRowToVisible(row)
            DispatchQueue.main.async {
                let rect = table.rect(ofRow: row)
                let y = max(-scroll.contentInsets.top, rect.midY - scroll.contentView.bounds.height / 2)
                NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.25; scroll.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: y)) }
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
    }
}

/// A row of the table: the line's SwiftUI view, filling it.
final class RoomLineCell: NSView {
    static let id = NSUserInterfaceItemIdentifier("roomLine")
    private let host = NSHostingView(rootView: AnyView(EmptyView()))

    init() {
        super.init(frame: .zero)
        identifier = Self.id
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = true
        host.autoresizingMask = [.width, .height]
        host.frame = bounds
        addSubview(host)
    }

    required init?(coder: NSCoder) { nil }

    func show(_ view: AnyView) { host.rootView = view }
}

/// No selection and no row lines: the timeline's ground shows through.
final class RoomLineRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {}
    override func drawSeparator(in dirtyRect: NSRect) {}
    override var isEmphasized: Bool { get { false } set {} }
}
