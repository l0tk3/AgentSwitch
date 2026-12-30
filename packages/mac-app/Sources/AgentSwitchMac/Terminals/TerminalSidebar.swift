import AgentSwitchMacCore
import AppKit
import SwiftUI

// The Terminals page's list (docs/terminal-v0.md §1; demos `terminal.html`, `classic.html`): the search line, then the
// directory tree — a folder's line, its running terminals (each with its sub-agents at work), its earlier sessions, the
// folders under it. Pixel look: tree lines in characters, a 3 pt signal bar on the row on screen; classic look: rows
// with round corners, set in by depth. The rows themselves come from TerminalListRows (MacCore).

/// The page's greys over the terminal's black (terminal.css `--hover`, `--sel`).
enum ListLook {
    /// `text` with the search's match marked in the signal colour (nothing marked while nothing is searched for).
    static func marked(_ text: String, query: String, classic: Bool) -> AttributedString {
        var out = AttributedString(text)
        guard let range = TerminalSearch.match(query, in: text), let hit = Range(range, in: out) else { return out }
        out[hit].backgroundColor = Color.signal.opacity(classic ? 0.36 : 1)
        if !classic { out[hit].foregroundColor = .black }
        return out
    }

    // A wash of the ink, not of white: the list is light while the pane in focus shows a record (simple-view-v0 §5.2).
    static var hover: Color { Look.ink.opacity(0.04) }
    static var selected: Color { Look.ink.opacity(0.08) }
    /// A character's width in the list's 12.5 pt monospaced type.
    static let ch: CGFloat = 7.55
}

struct TerminalSidebar: View {
    let model: TerminalsModel
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack(spacing: 0) {
            SearchLine(model: model)
            if model.filters { FilterLine(model: model) }
            if !model.outdated.isEmpty, !model.selecting, model.query.isEmpty { OutdatedLine(model: model) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.rows) { row in
                        ListRow(row: row, model: model)
                    }
                }
                .padding(.top, 2)
                .padding(.bottom, 12)
                .padding(.horizontal, look.isClassic ? 8 : 0)
            }
            .scrollIndicators(.never)
            if model.selecting { SelectFoot(model: model) }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background { if !look.isClassic { ScanLines() } }
    }
}

/// Under the list while sessions are being picked (docs/terminal-v0.md §5 批量删除): how many, `Delete`, `Done`.
private struct SelectFoot: View {
    let model: TerminalsModel
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let count = model.pickedSessions.count
        let terminals = model.pickedTerminals.count
        HStack(spacing: look.isClassic ? 6 : 4) {
            Text(SessionDeleteWords.selected(count + terminals))
                .font(.system(size: 11.5, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Look.ink2)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if terminals > 0, count == 0, let all = model.pickedContinuable {
                Menu {
                    ForEach(all.profiles) { profile in
                        Button(ProfileWords.line(profile)) { model.continueAs(all.terminals, profile: profile) }
                    }
                } label: { Text("Continue As").font(.system(size: 11.5, design: look.isClassic ? .default : .monospaced)) }
                .menuStyle(.borderlessButton).fixedSize()
            }
            if count > 0 { RowButton(word: "Delete", destructive: true) { model.deletePicked() }.fixedSize() }
            RowButton(word: "Done", primary: true) { model.endSelecting() }.fixedSize()
        }
        .lineLimit(1)
        .padding(.horizontal, look.isClassic ? 12 : 12)
        .frame(height: look.isClassic ? 34 : 30)
        .overlay(alignment: .top) { Rectangle().fill(Look.line).frame(height: 1) }
    }
}

/// The pixel look's list has a screen's faint lines: one in three a little lighter.
private struct ScanLines: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            var y: CGFloat = 0
            while y < size.height {
                path.addRect(CGRect(x: 0, y: y, width: size.width, height: 1))
                y += 3
            }
            context.fill(path, with: .color(.white.opacity(0.022)))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// `/ Search ⌘F`: folders by name, terminals and sessions by name and by what was said in them.
private struct SearchLine: View {
    let model: TerminalsModel
    @State private var focused = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        @Bindable var model = model
        HStack(spacing: look.isClassic ? 6 : 4) {
            if look.isClassic {
                Image(systemName: "magnifyingglass").font(.system(size: 11.5)).foregroundStyle(Look.faint)
            } else {
                Text("/").font(.system(size: 12.5, weight: .bold, design: .monospaced)).foregroundStyle(Color.signal)
            }
            PlainField(text: $model.query, placeholder: "Search",
                       font: look.isClassic ? .systemFont(ofSize: 13) : .monospacedSystemFont(ofSize: 12.5, weight: .regular),
                       focusRequests: model.searchFocus, onSubmit: {}, onCancel: model.leaveSearch, onFocus: { focused = $0 })
            if !focused { Text("⌘F").font(.system(size: 11, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Look.faint) }
        }
        .padding(.horizontal, look.isClassic ? 8 : 6)
        .frame(height: look.isClassic ? 28 : 26)
        .background(RoundedRectangle(cornerRadius: look.isClassic ? 7 : 0).fill(look.isClassic ? Look.ink.opacity(0.07) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: look.isClassic ? 7 : 0)
            .strokeBorder(look.isClassic ? (focused ? Color.signal.opacity(0.45) : Color.clear) : (focused ? Look.ink2 : Look.line), lineWidth: look.isClassic ? 1.5 : 1))
        .padding(.trailing, 30)
        .overlay(alignment: .trailing) { FoldersButton(model: model) }
        .padding(EdgeInsets(top: look.isClassic ? 10 : 8, leading: look.isClassic ? 8 : 10, bottom: look.isClassic ? 6 : 4, trailing: look.isClassic ? 8 : 10))
    }
}

/// `+` beside the search (2026-11-11, user: 在搜索旁边 加一个加号，输入目录之后就可以展示在侧边栏并强行扫里面的session展示
/// 出来): a folder to show in the list with everything under it — a temporary one too, which the list leaves out by
/// itself — and the folders shown and hidden so far, each taken back with its `×`.
private struct FoldersButton: View {
    let model: TerminalsModel
    @State private var open = false
    @State private var hovering = false
    @State private var path = ""
    @State private var picking = false
    @State private var completion = PathCompleter()
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button { open.toggle() } label: {
            LookGlyph(glyph: "+", symbol: "plus", size: 13).foregroundStyle(hovering || open ? Look.ink : Look.ink2)
                .frame(width: 24, height: look.isClassic ? 28 : 26)
                .background(RoundedRectangle(cornerRadius: look.isClassic ? 6 : 0).fill(hovering || open ? ListLook.selected : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Show a Folder")
        .popover(isPresented: $open, arrowEdge: .bottom) { box }
    }

    private var box: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Show a Folder").mono(12, weight: .semibold).foregroundStyle(Look.ink)
            HStack(spacing: 8) {
                // Folders completed as they are typed (user #310): Tab, ↑↓, ↩ as zsh has them.
                PlainField(text: $path, placeholder: model.client().isRemote ? "/tmp/demo or ~/demo" : "/tmp/demo or ~/Desktop/demo",
                           takesFocusAtFirst: true, onSubmit: show, onCancel: { open = false }, completion: completion)
                    .onAppear { completion.client = model.client }
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: Look.controlRadius).fill(Look.ground))
                    .overlay(RoundedRectangle(cornerRadius: Look.controlRadius).strokeBorder(Look.line, lineWidth: 1))
                    .frame(width: 280)
                // The system's panel shows this Mac's folders (2026-11-13, user: 当我在连接远程节点的时候点这个地方弹出来的是
                // 我本机的文件夹？ — a folder picked there was this Mac's path, sent to the node as one of its own): on
                // another node its own folders are walked instead.
                Button("Choose…") { if model.client().isRemote { picking = true } else { choose() } }
                    .popover(isPresented: $picking, arrowEdge: .bottom) {
                        NodeFolderPicker(client: model.client(), typed: path, choose: { picking = false; path = ""; model.sessionFolder("show", $0) }, cancel: { picking = false })
                    }
                Button("Show", action: show).keyboardShortcut(.defaultAction).disabled(path.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            PathCompletionList(completer: completion, text: path) { path = $0 }.frame(width: 280)
            Text("这个目录和它下面各级目录里的会话都会列出来，临时目录也一样。").font(.system(size: 11.5)).foregroundStyle(Look.ink2)
            list("Shown", model.folders.shown)
            list("Hidden", model.folders.hidden)
        }
        .padding(14)
        .frame(width: 460, alignment: .leading)
    }

    @ViewBuilder private func list(_ title: String, _ folders: [String]) -> some View {
        if !folders.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                SectionLabel(title)
                ForEach(folders, id: \.self) { folder in
                    HStack(spacing: 6) {
                        Text(TerminalTree.tilde(folder)).font(.system(size: 12, design: .monospaced)).foregroundStyle(Look.ink).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Button { model.sessionFolder("forget", folder) } label: { LookGlyph(icon: .close, symbol: "xmark", size: 11).foregroundStyle(Look.ink2).frame(width: 18, height: 18).contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .help(title == "Hidden" ? "Show Again" : "No Longer Show")
                    }
                }
            }
        }
    }

    private func show() {
        let text = path.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        path = ""
        model.sessionFolder("show", text)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.showsHiddenFiles = true
        panel.message = "A folder whose sessions the list shows"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.sessionFolder("show", url.path)
    }
}

/// Under the search line (2026-10-11, user: 这里要加上筛选某个agent的会话 和筛选活跃会话的功能): each agent's mark — one
/// alone, clicked again every agent's — and `Active`: the terminals that run and the sessions being written now.
/// `Recent` before it (2026-11-11): the open terminals and the sessions of the last few days.
private struct FilterLine: View {
    let model: TerminalsModel
    @Environment(\.interfaceLook) private var look

    var body: some View {
        // On one line while it fits; narrower (the list dragged in, many agents), `Recent` and `Active` go under the
        // marks at the right — squeezed onto one line they were drawn over each other (user #2647).
        ViewThatFits(in: .horizontal) {
            HStack(spacing: spacing) {
                marks
                Spacer(minLength: 8)
                words
            }
            VStack(alignment: .trailing, spacing: 2) {
                FlowLayout(spacing: spacing, lineSpacing: 2) { marks }
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: spacing) { words }
            }
        }
        .padding(EdgeInsets(top: 0, leading: look.isClassic ? 10 : 12, bottom: look.isClassic ? 4 : 3, trailing: look.isClassic ? 10 : 12))
    }

    private var spacing: CGFloat { look.isClassic ? 2 : 4 }

    @ViewBuilder private var marks: some View {
        ForEach(model.filterAgents, id: \.self) { agent in
            FilterMark(on: model.filter.agent == agent, help: "\(HarnessName.display(agent)) Only") {
                model.filter = model.filter.choosing(agent)
            } label: { on in
                PixelSprite(rows: PixelArt.agents[agent] ?? PixelArt.agents["pi"]!, pixel: 2, color: on ? Look.ink : Look.ink2, strength: on ? 1 : 0.6, shadow: false)
            }
        }
    }

    @ViewBuilder private var words: some View {
        FilterMark(on: model.filter.recent, help: "Open Terminals and Sessions of the Last \(TerminalListFilter.recentDays) Days") {
            model.filter.recent.toggle()
        } label: { on in word("Recent", on: on) }
        FilterMark(on: model.filter.active, help: "Running Terminals and Sessions Being Written Now") {
            model.filter.active.toggle()
        } label: { on in word("Active", on: on) }
    }
}

private extension FilterLine {
    func word(_ text: String, on: Bool) -> some View {
        Text(text).font(look.isClassic ? .system(size: 11, weight: on ? .semibold : .medium) : .system(size: 11.5, weight: .regular, design: .monospaced))
            .foregroundStyle(on ? (look.isClassic ? Color.signal : Look.ink) : Look.ink2)
            .padding(.horizontal, look.isClassic ? 3 : 1)
            // One line whatever the column's width: narrow, the word was broken in two ("Recen / t", 2026-11-22).
            .lineLimit(1).fixedSize()
    }
}

/// One of the filter line's switches: on, it sits on a wash of the signal colour (classic) or over a signal line
/// (pixel); off, it is as quiet as the list's other marks.
private struct FilterMark<Label: View>: View {
    let on: Bool
    let help: String
    let action: () -> Void
    @ViewBuilder let label: (Bool) -> Label
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button(action: action) {
            label(on)
                .padding(.horizontal, 6)
                .frame(minWidth: 26, minHeight: 20)
                .background(RoundedRectangle(cornerRadius: look.isClassic ? 5 : 0)
                    .fill(look.isClassic ? (on ? Color.signal.opacity(0.2) : hovering ? ListLook.selected : Color.clear) : (hovering && !on ? ListLook.selected : Color.clear)))
                .overlay(alignment: .bottom) { if on, !look.isClassic { Rectangle().fill(Color.signal).frame(height: 2) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Over the list while some terminals run an older build of their agent (user #4059): how many, and all of them
/// restarted on the new one.
private struct OutdatedLine: View {
    let model: TerminalsModel
    @Environment(\.interfaceLook) private var look

    var body: some View {
        // As drawn: what is counted is what is asked for (review #4112).
        let list = model.outdated
        let words = Text(RestartWords.summary(list.count))
            .font(.system(size: 11, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Look.ink2).lineLimit(1)
        let button = RowButton(word: RestartWords.allWord(list.count)) { model.restart(list, all: true) }
            .disabled(!model.restarting.isEmpty)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { words; Spacer(minLength: 6); button.fixedSize() }
            VStack(alignment: .leading, spacing: 3) { words; button.fixedSize().padding(.leading, look.isClassic ? 0 : -4) }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(EdgeInsets(top: 2, leading: look.isClassic ? 16 : 14, bottom: 6, trailing: look.isClassic ? 16 : 12))
    }
}

/// Under a terminal on an older build of its agent: `Old Version` with `Restart on New Version`, `Restarts when idle`
/// with `Cancel`, `Restarting`. Where the list is too narrow for both, the word to press comes under the pointer.
private struct OldVersionRow: View {
    let terminal: TerminalInfo
    let twig: String
    let depth: Int
    let model: TerminalsModel
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let busy = model.restarting.contains(terminal.id)
        HStack(spacing: 0) {
            if look.isClassic {
                // From the status mark's column, not the name's: both words fit at the list's own width.
                Color.clear.frame(width: CGFloat(depth) * 14 + 27 - 8 + 6, height: 1)
            } else {
                Text(twig).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Look.line)
                    .padding(.leading, (3 + CGFloat(depth) * 2) * ListLook.ch)
                    .padding(.trailing, ListLook.ch)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { mark(busy).fixedSize(); Spacer(minLength: 0); if !busy { button(short: false).fixedSize() } }
                HStack(spacing: 6) { mark(busy).fixedSize(); Spacer(minLength: 0); if !busy { button(short: true).fixedSize() } }
                HStack(spacing: 0) { if hovering, !busy { button(short: true) } else { mark(busy) }; Spacer(minLength: 0) }
            }
        }
        .lineLimit(1)
        .padding(.leading, look.isClassic ? 8 : 10)
        .padding(.trailing, look.isClassic ? 8 : 12)
        .frame(height: look.isClassic ? 24 : 22)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private func mark(_ busy: Bool) -> some View {
        Text(RestartWords.mark(terminal, restarting: busy) ?? "")
            .font(.system(size: 11, design: look.isClassic ? .default : .monospaced))
            .foregroundStyle(busy || terminal.restartPending ? Look.ink2 : Color.waiting)
    }

    @ViewBuilder private func button(short: Bool) -> some View {
        if terminal.restartPending {
            RowButton(word: "Cancel") { model.cancelRestart(terminal) }.help(RestartWords.cancel)
        } else {
            RowButton(word: short ? RestartWords.short : RestartWords.one) { model.restart([terminal]) }
                .help(short ? RestartWords.one : "")
                .disabled(!model.restarting.isEmpty)
        }
    }
}

private struct ListRow: View {
    let row: TerminalListRow
    let model: TerminalsModel

    var body: some View {
        switch row {
        case .folder(let folder): FolderLine(folder: folder, model: model)
        case .terminal(let terminal, let twig, let depth, let index): TerminalRow(terminal: terminal, twig: twig, depth: depth, index: index, model: model)
        case .subagent(let agent, let terminal, let twig, let depth): SubagentRow(agent: agent, terminal: terminal, twig: twig, depth: depth, model: model)
        case .version(let terminal, let twig, let depth): OldVersionRow(terminal: terminal, twig: twig, depth: depth, model: model)
        case .session(let session, let twig, let depth): SessionRow(session: session, twig: twig, depth: depth, model: model)
        case .more(let cwd, let twig, let depth, let hidden, let all): MoreRow(cwd: cwd, twig: twig, depth: depth, hidden: hidden, all: all, model: model)
        case .hit(_, let text, let twig, let terminal, let session): HitRow(text: text, twig: twig, terminal: terminal, session: session, model: model)
        case .found(let said): FoundLine(text: said)
        case .note(let said): NoteLine(text: said)
        }
    }
}

// MARK: - a folder's line

private struct FolderLine: View {
    let folder: TerminalListRow.Folder
    let model: TerminalsModel
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        HStack(spacing: look.isClassic ? 6 : 0) {
            chevron
            name
            Spacer(minLength: 6)
            if hovering, !folder.found {
                Button { model.showCreate(folder: folder.cwd) } label: {
                    Group {
                        if look.isClassic { Image(systemName: "plus").font(.system(size: 10.5, weight: .semibold)) } else { PixelIconView(icon: .plus) }
                    }
                    .foregroundStyle(Look.ink2)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("New Terminal Here")
            } else {
                counts
            }
        }
        .padding(.leading, look.isClassic ? 6 + CGFloat(folder.depth) * 14 : 10 + CGFloat(folder.depth) * 2 * ListLook.ch)
        .padding(.trailing, look.isClassic ? 8 : 12)
        .frame(height: look.isClassic ? 26 : 22)
        .background(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous)
            .fill(folder.holds ? (look.isClassic ? Color.signal.opacity(0.18) : ListLook.selected) : hovering ? ListLook.hover : Color.clear))
        .overlay(alignment: .leading) { if folder.holds, !look.isClassic { Rectangle().fill(Color.signal).frame(width: 3) } }
        .contentShape(Rectangle())
        .onTapGesture { if !folder.found { model.toggleFolder(folder.cwd) } }
        .onHover { hovering = $0 }
        .help(TerminalTree.tilde(folder.cwd))
        // A folder's own menu (docs/files-v0.md §0): what its `+` does, and the Files column there.
        .contextMenu {
            Button("New Terminal Here") { model.showCreate(folder: folder.cwd) }
            Button("Show in Files") { model.files?.show(folder: folder.cwd) }
            // Out of the list with everything under it; nothing is deleted, and the `+` beside the search has it back.
            Button("Hide Folder") { model.sessionFolder("hide", folder.cwd) }
            // Trusted once in AgentSwitch: an agent started here, or below, does not ask whether to trust the folder.
            // This Mac's own list (Settings › General › Trusted Folders); not offered for another node's folders.
            if !model.client().isRemote {
                Button("Trust in AgentSwitch") { model.trustFolder(folder.cwd) }
            }
            let own = model.ownSessions(in: folder.cwd).count
            if own > 0 {
                Divider()
                Button(own == 1 ? "Delete Session…" : "Delete All \(own) Sessions…", role: .destructive) { model.deleteAll(in: folder.cwd) }
            }
        }
        .padding(.top, look.isClassic ? (folder.depth == 0 ? 6 : 0) : (folder.own || folder.depth == 0 ? 8 : 2))
    }

    @ViewBuilder
    private var chevron: some View {
        if look.isClassic {
            HStack(spacing: 5) {
                Image(systemName: folder.closed ? "chevron.right" : "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Look.faint).frame(width: 10)
                Image(systemName: "folder").font(.system(size: 11.5)).foregroundStyle(Look.ink2)
            }
        } else {
            PixelIconView(icon: folder.closed ? .chevronRight : .chevronDown, color: Look.ink2)
                .frame(width: 2 * ListLook.ch, alignment: .leading)
        }
    }

    private var name: some View {
        HStack(spacing: look.isClassic ? 8 : ListLook.ch) {
            Text(ListLook.marked(look.isClassic ? folder.name : TerminalTree.slashed(folder.name), query: folder.found ? model.query : "", classic: look.isClassic))
                .font(look.isClassic ? .system(size: 12, weight: folder.own ? .semibold : .medium) : .system(size: 12.5, weight: folder.own ? .bold : .medium, design: .monospaced))
                .foregroundStyle(look.isClassic || !folder.own ? Look.ink2 : Look.ink)
                .lineLimit(1).truncationMode(.middle)
            if let git = folder.git {
                Text(TerminalWindowText.git(git)).font(.system(size: 11, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Look.faint).lineLimit(1)
                    .layoutPriority(-1)
            }
        }
    }

    /// `▪2 5`: the running terminals (amber while one waits for you) and the sessions, in the folder and under it.
    @ViewBuilder
    private var counts: some View {
        HStack(spacing: 6) {
            if folder.live > 0 {
                if look.isClassic {
                    // A solid mark, as a notification's count is (it was grey on grey): the green of a running
                    // terminal's dot, amber while one waits for you.
                    // Smaller since 2026-11-11 (user: 这个图标可以改小一点): 18 points across was the row's largest mark.
                    Text(String(folder.live)).font(.system(size: 9.5, weight: .bold)).monospacedDigit()
                        .foregroundStyle(folder.waiting ? Color.white : Color.black.opacity(0.8))
                        .padding(.horizontal, 4).frame(minWidth: 14, minHeight: 14)
                        .background(Capsule().fill(folder.waiting ? Color.waiting : Color.ok))
                } else {
                    // Amber and blinking while one waits for you (it may be folded away).
                    HStack(spacing: 4) {
                        Rectangle().fill(folder.waiting ? Color.waiting : Color.ok).frame(width: 5, height: 5)
                        Text(verbatim: "\(folder.live)").font(.system(size: 11, design: .monospaced)).foregroundStyle(folder.waiting ? Color.waiting : Color.ok)
                    }
                    .blinks(folder.waiting)
                }
            }
            if folder.sessions > 0 {
                Text(String(folder.sessions)).font(.system(size: 11, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Look.faint)
            }
        }
    }
}

// MARK: - rows

/// A row's frame: its number, its branch of the tree, its mark, its name, and at its end what it says of itself — or,
/// under the pointer, what can be done to it.
private struct RowFrame<Mark: View, Name: View, Meta: View, Actions: View>: View {
    var index: Int?
    let twig: String
    let depth: Int
    var selected = false
    var dimmed = false
    var selectRow: (() -> Void)? = nil
    var renameRow: (() -> Void)? = nil
    @ViewBuilder let mark: Mark
    @ViewBuilder let name: Name
    @ViewBuilder let meta: Meta
    @ViewBuilder let actions: Actions
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    private var rowLabel: some View {
        HStack(spacing: 0) {
            if look.isClassic {
                Color.clear.frame(width: CGFloat(depth) * 14 + 27 - 8)
            } else {
                Text(index.flatMap { $0 < 9 ? String(format: "%02d", $0 + 1) : nil } ?? "")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(selected ? Color.signal : Look.faint)
                    .frame(width: 3 * ListLook.ch, alignment: .leading)
                Text(twig).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Look.line)
                    .padding(.leading, CGFloat(depth) * 2 * ListLook.ch)
                    .frame(minWidth: 3 * ListLook.ch, alignment: .leading)
            }
            // The mark's column keeps its width also for a row without a mark (an earlier session in the pixel look).
            Color.clear.frame(width: look.isClassic ? 24 : 2.4 * ListLook.ch, height: 1)
                .overlay(alignment: look.isClassic ? .center : .leading) { mark }
            name.frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    var body: some View {
        HStack(spacing: 0) {
            if let selectRow {
                rowLabel.onTapGesture(count: 2) { renameRow?() }.onTapGesture(perform: selectRow)
            } else { rowLabel }
            // What the row says of itself, or does, keeps its width: the name gives way.
            Group { if hovering { actions } else { meta } }
                .fixedSize()
                .padding(.leading, look.isClassic ? 8 : 10)
        }
        .lineLimit(1)
        .padding(.leading, look.isClassic ? 8 : 10)
        .padding(.trailing, look.isClassic ? 8 : 12)
        .frame(height: look.isClassic ? 28 : 22)
        .background(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous)
            .fill(selected ? (look.isClassic ? Color.signal.opacity(0.18) : ListLook.selected) : hovering ? ListLook.hover : Color.clear))
        .overlay(alignment: .leading) { if selected, !look.isClassic { Rectangle().fill(Color.signal).frame(width: 3) } }
        .opacity(dimmed ? 0.6 : 1)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

private struct TerminalRow: View {
    let terminal: TerminalInfo
    let twig: String
    let depth: Int
    let index: Int?
    let model: TerminalsModel
    @Environment(\.interfaceLook) private var look

    private var selected: Bool { model.current?.id == terminal.id }
    private var out: Bool { !model.here(terminal.id) }

    var body: some View {
        RowFrame(index: index, twig: twig, depth: depth, selected: model.selecting ? picked : selected,
                 selectRow: {
                     if model.selecting { return model.pick(terminal, range: model.clickFlags.contains(.shift)) }
                     model.open(.terminal(terminal.id), beside: model.clickFlags.contains(.command))
                 },
                 renameRow: { model.startRename(terminal.id) }) {
            if model.selecting { pickMark } else { statusMark }
        } name: {
            if model.renaming == terminal.id { renameField } else {
                Text(ListLook.marked(terminal.name, query: model.query, classic: look.isClassic))
                    .font(look.isClassic ? .system(size: 13, weight: selected || terminal.status == "waiting" ? .medium : .regular)
                                         : .system(size: 12.5, weight: selected || terminal.status == "waiting" ? .bold : .regular, design: .monospaced))
                    // An ended terminal's name in the second ink, whole: dithered, as it was in the pixel look, it could
                    // hardly be read (lead #2812); its hollow mark and Exit say it ended.
                    .foregroundStyle(terminal.running ? Look.ink : look.isClassic ? Look.faint : Look.ink2)
                    .truncationMode(.tail)
            }
        } meta: {
            HStack(spacing: look.isClassic ? 6 : 8) {
                // Under a profile other than the Mac's own, while it runs: that profile's lit dot.
                if terminal.running, let color = terminal.profileColor { ProfileDot(color: color) }
                meta
                if let badge = paneBadge { badge }
                if out { Text("↗").font(.system(size: 12, design: .monospaced)).foregroundStyle(Look.ink2).help("In Its Own Window") }
            }
        } actions: {
            Button { model.close(terminal) } label: {
                Group { if look.isClassic { Image(systemName: "xmark").font(.system(size: 9.5, weight: .semibold)) } else { PixelIconView(icon: .close) } }
                    .foregroundStyle(Look.ink2).frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(look.isClassic ? "Close (⌘W)" : "Close ⌘W")
        }
        .onDrag {
            guard !out else { return NSItemProvider() }
            model.dragging = .terminal(terminal.id)
            return NSItemProvider(object: terminal.id as NSString)
        }
        .contextMenu { menu }
        // It flashes once as it starts waiting for you or ends with an error, and flickers now and then while it works.
        .glitch(on: model.flashes[terminal.id] ?? 0)
        .flickers(while: terminal.status == "working")
        .help("\(TerminalListText.agentName(terminal.harness))\(terminal.profileName.map { " · \($0)" } ?? "")\(index.flatMap { $0 < 9 ? " · ⌘\($0 + 1)" : nil } ?? "")")
    }

    @ViewBuilder
    private var statusMark: some View {
        switch terminal.status {
        case "working": BrailleSpinner(size: 12).foregroundStyle(Color.busy)
        case "waiting": TaskMark(level: .warning, waiting: true)
        case "exited": StatusMark(level: .off)
        default: StatusMark(level: .ok)
        }
    }

    @ViewBuilder
    private var meta: some View {
        switch terminal.status {
        case "waiting":
            if look.isClassic {
                Text(ClassicWords.word("Waiting", in: look)).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Color.waiting)
                    .padding(.horizontal, 7).padding(.vertical, 1.5).background(Capsule().fill(Color.waiting.opacity(0.2)))
            } else {
                Text("Waiting").font(.system(size: 11, design: .monospaced)).foregroundStyle(Color.waiting)
            }
        case "exited":
            if let code = terminal.exitCode, code != 0 {
                Text("Exit \(code)").font(.system(size: 11, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Color.failed)
            } else {
                Text(ClassicWords.word("Exited", in: look)).font(.system(size: 11, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Look.faint)
            }
        default:
            AgentSprite(harness: terminal.harness).opacity(look.isClassic ? 0.75 : 1)
        }
    }

    /// The pane it is shown in, among several: its number (the one in focus in the signal colour).
    private var paneBadge: PaneNumber? {
        let all = model.paneList
        guard all.count > 1, let at = all.firstIndex(where: { $0.term == terminal.id }) else { return nil }
        return PaneNumber(number: at + 1, focused: all[at].id == model.focusPane)
    }

    private var renameField: some View {
        @Bindable var model = model
        return PlainField(text: $model.renameText,
                          font: look.isClassic ? .systemFont(ofSize: 13, weight: .medium) : .monospacedSystemFont(ofSize: 12.5, weight: .bold),
                          focusRequests: model.renameFocus, takesFocusAtFirst: true,
                          onSubmit: { model.finishRename(save: true) }, onCancel: { model.finishRename(save: false) },
                          onFocus: { if !$0 { model.finishRename(save: true) } })
            .padding(.horizontal, 4)
            .background(RoundedRectangle(cornerRadius: look.isClassic ? 5 : 0).fill(look.isClassic ? Look.ink.opacity(0.07) : Look.ground))
            .overlay(RoundedRectangle(cornerRadius: look.isClassic ? 5 : 0).strokeBorder(Color.signal.opacity(look.isClassic ? 0.45 : 1), lineWidth: look.isClassic ? 1.5 : 1))
    }

    private var picked: Bool { model.selecting && model.picked.contains(TerminalsModel.pickID(terminal)) }

    /// While rows are picked from, the row's mark is its box.
    @ViewBuilder
    private var pickMark: some View {
        if look.isClassic {
            Image(systemName: picked ? "checkmark.circle.fill" : "circle").font(.system(size: 12.5)).foregroundStyle(picked ? Color.signal : Look.faint)
        } else {
            Text(picked ? "■" : "□").font(.system(size: 12.5, design: .monospaced)).foregroundStyle(picked ? Color.signal : Look.faint)
        }
    }

    @ViewBuilder
    private var menu: some View {
        if picked, model.pickedTerminals.count > 1 {
            // Several picked: the menu is for all of them (user #494).
            if let all = model.pickedContinuable {
                Menu("Continue \(all.terminals.count) As") {
                    ForEach(all.profiles) { profile in
                        Button(ProfileWords.line(profile)) { model.continueAs(all.terminals, profile: profile) }
                    }
                }
            } else {
                Button("Continue As — 所选终端须是同一种 agent，且都已开始会话") {}.disabled(true)
            }
            Button("Done Selecting") { model.endSelecting() }
        } else {
            singleMenu
        }
    }

    @ViewBuilder
    private var singleMenu: some View {
        Button("Rename") { model.startRename(terminal.id) }
        if terminal.running, terminal.restartPending {
            Button(RestartWords.cancel) { model.cancelRestart(terminal) }
        } else if terminal.running, terminal.outdated {
            Button(RestartWords.one) { model.restart([terminal]) }.disabled(!model.restarting.isEmpty)
        }
        if ["claude-code", "codex", "agy"].contains(terminal.harness), terminal.agentSessionId != nil,
           let choices = model.profiles[terminal.harness], choices.several {
            Menu("Continue As") {
                ForEach(choices.profiles.filter { $0.id != (terminal.profileId ?? "default") }) { profile in
                    Button(ProfileWords.line(profile)) { model.continueAs(terminal, profile: profile) }
                }
            }
        }
        if TerminalRewind.agents.contains(terminal.harness), terminal.agentSessionId != nil, terminal.status != "exited" {
            Button("Rewind…") { model.startRewind(terminal) }
        }
        if model.canHandOffToChatGPT(terminal) {
            Button(model.isHandingOff(terminal: terminal) ? "Handing off to ChatGPT…" : "Hand off to ChatGPT") {
                model.handOffToChatGPT(terminal)
            }
            .disabled(model.isHandingOff(terminal: terminal))
        }
        Button("Show in Files") { model.files?.show(folder: terminal.workdir) }
        // What was attached to it, in the system's temporary folder (user #1015).
        if model.files?.local == true, let folder = TerminalAttachments.existing(of: terminal.id) {
            Button("Show Attachments in Files") { model.files?.show(folder: folder) }
        }
        if out {
            Button("Move Back Here") { model.onAttach(terminal.id) }
        } else {
            Button("Open in New Window") { model.onDetach(terminal.id) }
        }
        Button("Open in \(CodeEditor.load(.standard).short)") { model.openInEditor(terminal) }
        if !model.selecting { Button("Select") { model.startSelecting(terminal) } }
        Divider()
        Button("Close", role: .destructive) { model.close(terminal) }
            .keyboardShortcut("w", modifiers: .command)
    }
}

/// A pane's number in a small box, as on the pane's own header.
struct PaneNumber: View {
    let number: Int
    let focused: Bool
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Text(String(number))
            .font(.system(size: 10.5, design: look.isClassic ? .default : .monospaced))
            .foregroundStyle(focused ? (look.isClassic ? Color.white : Color.signal) : (look.isClassic ? Look.ink2 : Look.faint))
            .padding(.horizontal, look.isClassic ? 4 : 3)
            .frame(height: 13)
            .background(RoundedRectangle(cornerRadius: look.isClassic ? 4 : 0).fill(focused && look.isClassic ? Color.signal : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: look.isClassic ? 4 : 0)
                .strokeBorder(focused ? (look.isClassic ? Color.clear : Color.signal) : Look.faint, lineWidth: look.isClassic ? 0.5 : 1))
    }
}

/// A terminal's sub-agent at work, a step under it: what it was sent to do, what it is doing now, its kind.
private struct SubagentRow: View {
    let agent: TerminalSubagent
    let terminal: String
    let twig: String
    let depth: Int
    let model: TerminalsModel
    @Environment(\.interfaceLook) private var look

    var body: some View {
        RowFrame(twig: twig, depth: look.isClassic ? depth + 1 : depth) {
            BrailleSpinner(size: 12).foregroundStyle(Color.busy)
        } name: {
            HStack(spacing: look.isClassic ? 8 : ListLook.ch) {
                Text(agent.name).foregroundStyle(Look.ink2)
                if !agent.doing.isEmpty { Text(agent.doing).foregroundStyle(Look.faint) }
            }
            .font(look.isClassic ? .system(size: 13) : .system(size: 12.5, design: .monospaced))
        } meta: {
            Text(agent.type).font(.system(size: 11, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Look.faint)
        } actions: {
            Text(agent.type).font(.system(size: 11, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Look.faint)
        }
        .onTapGesture { model.openSubagent(agent.id, in: terminal) }
        .help([agent.type, agent.doing].filter { !$0.isEmpty }.joined(separator: " · "))
    }
}

/// An earlier session: its name, its agent, when it was last written; under the pointer `Resume` and `Delete`.
private struct SessionRow: View {
    let session: SessionSummary
    let twig: String
    let depth: Int
    let model: TerminalsModel
    @Environment(\.interfaceLook) private var look

    private var resumable: Bool { TerminalListText.resumable.contains(session.harness) }
    private var opening: Bool { model.opening == session.sessionId }
    private var picked: Bool { model.selecting && model.picked.contains(session.recordID) }
    private var viewingReadOnly: Bool { !model.creating && model.focused?.readOnly?.summary.recordID == session.recordID }

    var body: some View {
        RowFrame(twig: twig, depth: depth, selected: model.selecting ? picked : viewingReadOnly, dimmed: opening) {
            // While sessions are picked from, the row's mark is its box.
            if model.selecting {
                if look.isClassic {
                    Image(systemName: picked ? "checkmark.circle.fill" : "circle").font(.system(size: 12.5)).foregroundStyle(picked ? Color.signal : Look.faint)
                } else {
                    Text(picked ? "■" : "□").font(.system(size: 12.5, design: .monospaced)).foregroundStyle(picked ? Color.signal : Look.faint)
                }
            } else if look.isClassic { Image(systemName: "clock").font(.system(size: 11.5)).foregroundStyle(Look.faint) }
        } name: {
            Text(ListLook.marked(session.title.isEmpty ? "(Untitled)" : session.title, query: model.query, classic: look.isClassic))
                .font(look.isClassic ? .system(size: 13) : .system(size: 12.5, design: .monospaced))
                .foregroundStyle(Look.ink2).truncationMode(.tail)
        } meta: {
            rowMeta
        } actions: {
            if model.selecting { rowMeta } else {
                HStack(spacing: look.isClassic ? 4 : 2) {
                    if resumable { RowButton(word: "Resume", primary: true) { model.resume(session) } }
                    RowButton(word: "Delete", destructive: true) { model.delete(session) }
                }
            }
        }
        .onTapGesture {
            if model.selecting { return model.pick(session, range: model.clickFlags.contains(.shift)) }
            if resumable { model.open(.session(session), beside: model.clickFlags.contains(.command)) }
        }
        .onDrag {
            guard resumable else { return NSItemProvider() }
            model.dragging = .session(session)
            return NSItemProvider(object: session.sessionId as NSString)
        }
        .allowsHitTesting(!opening)
        .contextMenu { menu }
        .help("\(TerminalListText.agentName(session.harness)) · \(TerminalTree.tilde(session.cwd))\(own.map { " · \($0.name)" } ?? "")")
    }

    /// Its agent, and when it was last written.
    private var rowMeta: some View {
        HStack(spacing: look.isClassic ? 6 : 8) {
            AgentSprite(harness: session.harness).opacity(look.isClassic ? 0.75 : 1)
            Text(opening ? "Opening" : session.active ? ClassicWords.word("Busy", in: look) : TerminalListText.age(since: session.updatedAt, classic: look.isClassic))
                .font(.system(size: 11, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Look.faint)
        }
    }

    /// The agent's profiles, when there is more than the Mac's own, and the one this session last ran under.
    private var choices: [AgentProfile] { model.profiles[session.harness].flatMap { $0.several ? $0.profiles : nil } ?? [] }
    private var own: AgentProfile? { session.profile.flatMap { id in choices.first { $0.id == id } } }

    /// `Resume` goes on under the profile it last ran under; `Resume As` under another (docs/profiles-v0.md §3.3).
    @ViewBuilder
    private var menu: some View {
        if resumable {
            Button("Resume") { model.resume(session) }
            if !choices.isEmpty {
                Menu("Resume As") {
                    Picker("Resume As", selection: Binding(get: { own?.id ?? "default" }, set: { model.resume(session, as: $0) })) {
                        ForEach(choices) { profile in
                            Label { Text(ProfileWords.line(profile)) } icon: { if let tint = profile.tint { Image(nsImage: ProfileSwatch.image(tint)) } }.tag(profile.id)
                        }
                    }
                    .pickerStyle(.inline)
                }
            }
            if model.canHandOffToChatGPT(session) {
                Button(model.isHandingOff(sessionId: session.sessionId) ? "Handing off to ChatGPT…" : "Hand off to ChatGPT") {
                    model.handOffToChatGPT(session)
                }
                .disabled(model.isHandingOff(sessionId: session.sessionId))
            }
            Divider()
        }
        Button("Show in Files") { model.files?.show(folder: session.cwd) }
        Divider()
        if model.selecting, picked, model.pickedSessions.count > 1 {
            Button(SessionDeleteWords.delete(model.pickedSessions.count), role: .destructive) { model.deletePicked() }
        } else {
            if !model.selecting { Button("Select") { model.startSelecting(session) } }
            Button("Delete", role: .destructive) { model.delete(session) }
        }
    }
}

/// A word on a row under the pointer: `Resume`, `Delete`.
private struct RowButton: View {
    let word: String
    var primary = false
    var destructive = false
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button(action: action) {
            Text(word)
                .font(.system(size: 11.5, design: look.isClassic ? .default : .monospaced))
                .foregroundStyle(foreground)
                .padding(.horizontal, look.isClassic ? 8 : 4)
                .frame(height: look.isClassic ? 20 : 18)
                .background(RoundedRectangle(cornerRadius: look.isClassic ? 6 : 0).fill(ground))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var foreground: Color {
        if look.isClassic { return primary || (destructive && hovering) ? .white : Look.ink }
        if hovering { return .black }
        return primary ? Look.ink : Look.ink2
    }

    private var ground: Color {
        if look.isClassic { return destructive && hovering ? .failed : primary ? Color.signal.opacity(hovering ? 0.88 : 1) : Look.raised }
        guard hovering else { return .clear }
        return destructive ? .failed : Look.ink
    }
}

/// `▸ 3 More` / `▴ Less` under a folder's first sessions.
private struct MoreRow: View {
    let cwd: String
    let twig: String
    let depth: Int
    let hidden: Int
    let all: Bool
    let model: TerminalsModel
    @Environment(\.interfaceLook) private var look

    var body: some View {
        RowFrame(twig: twig, depth: depth) {
            if look.isClassic { Image(systemName: all ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Look.faint) }
        } name: {
            if look.isClassic {
                Text(all ? "Less" : "\(hidden) More")
                    .font(.system(size: 13))
                    .foregroundStyle(Look.ink2)
            } else {
                HStack(spacing: 4) {
                    PixelIconView(icon: all ? .chevronUp : .chevronRight, color: Look.faint)
                    Text(verbatim: all ? "Less" : "\(hidden) More")
                }
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(Look.faint)
            }
        } meta: { EmptyView() } actions: { EmptyView() }
        .onTapGesture { model.toggleMore(cwd) }
    }
}

/// A search's words around the match, under the row they were said in.
private struct HitRow: View {
    let text: String
    let twig: String
    let terminal: String?
    let session: SessionSummary?
    let model: TerminalsModel
    @Environment(\.interfaceLook) private var look

    var body: some View {
        RowFrame(twig: twig, depth: look.isClassic ? 1 : 0) { EmptyView() } name: {
            Text(marked).font(.system(size: look.isClassic ? 12 : 11.5, design: look.isClassic ? .default : .monospaced)).truncationMode(.tail)
        } meta: { EmptyView() } actions: { EmptyView() }
        .onTapGesture {
            if let terminal { model.select(terminal) } else if let session, TerminalListText.resumable.contains(session.harness) { model.resume(session) }
        }
    }

    /// The words, the match marked in the signal colour.
    private var marked: AttributedString {
        var out = ListLook.marked(text, query: model.query, classic: look.isClassic)
        out.foregroundColor = look.isClassic ? Look.ink2 : Look.faint
        if !look.isClassic, let range = TerminalSearch.match(model.query, in: text), let hit = Range(range, in: out) { out[hit].foregroundColor = .black }
        return out
    }
}

private struct FoundLine: View {
    let text: String
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Text(look.isClassic ? String(text.dropFirst(3)) : text)
            .font(look.isClassic ? .system(size: 11.5, weight: .semibold) : .system(size: 11, design: .monospaced))
            .foregroundStyle(look.isClassic ? Look.ink2 : Look.faint)
            .padding(.horizontal, look.isClassic ? 8 : 12)
            .padding(.vertical, look.isClassic ? 4 : 2)
    }
}

private struct NoteLine: View {
    let text: String
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(look.isClassic ? Look.ink2 : Look.faint).lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, look.isClassic ? 8 : 14)
            .padding(.vertical, 12)
    }
}
