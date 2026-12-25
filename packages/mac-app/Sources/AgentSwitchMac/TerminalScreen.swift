import AgentSwitchMacCore
import AppKit
import OSLog
import SwiftTerm
import UniformTypeIdentifiers

/// `log show --predicate 'subsystem == "com.agentswitch.mac" && category == "terminal-screen"'`
private let screenLog = Logger(subsystem: "com.agentswitch.mac", category: "terminal-screen")

/// The Terminals page's screen (docs/terminal-v0.md §1 Mac): SwiftTerm's own view, under the page, where the page
/// leaves the screen's area clear. It takes the keyboard as a Mac terminal does — the input method (Pinyin's candidates,
/// punctuation, Shift symbols), the kitty keyboard protocol, Option as Meta —, the mouse and the wheel (reported to a
/// program that tracks them, else its own scrollback), selection and copy, links. It reads the terminal's stream
/// itself and sends what it types in order; Shift+Enter goes by name, the service encoding it as the program asked.
final class NativeTerminalView: TerminalView {
    weak var owner: TerminalScreenController?

    /// A menu bar app has no Edit menu: ⌘C / ⌘V / ⌘A act here, the page's own shortcuts (⌘T, ⌘W, ⌘B, ⌘F, ⌘1–9, ⌘⇧V, ⌘↩
    /// and ⌘⌫ on a request) go to the page.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        // ⌘⌥ arrows: the focus to the pane next door (the page's, docs/terminal-v0.md §1 分屏).
        if mods == [.command, .option], let arrow = [123: "ArrowLeft", 124: "ArrowRight", 125: "ArrowDown", 126: "ArrowUp"][event.keyCode] {
            owner?.pageShortcut(arrow, shift: false, alt: true)
            return true
        }
        guard mods.contains(.command), !mods.contains(.control), !mods.contains(.option), let key = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        let shift = mods.contains(.shift)
        if !shift {
            switch key {
            case "c": copy(self); return true
            // A picture, or another node's terminal and this Mac's files: sent there (TerminalPaste); else text.
            case "v": if owner?.pasteSent() != true { paste(self) }; return true
            case "a": selectAll(self); return true
            default: break
            }
        }
        let name = event.keyCode == 36 ? "Enter" : event.keyCode == 51 ? "Backspace" : key
        // ⌘D / ⌘⇧D split the pane in focus, ⌘⇧↩ shows it alone (2026-10-03).
        let page = shift ? ["v", "d", "e", "Enter"] : ["t", "w", "b", "f", "d", "Enter", "Backspace", "1", "2", "3", "4", "5", "6", "7", "8", "9"]
        guard page.contains(name) else { return super.performKeyEquivalent(with: event) }
        owner?.pageShortcut(name, shift: shift)
        return true
    }

    /// ⌘C with nothing selected here leaves the clipboard as it is. SwiftTerm's own `copy` empties it first and writes
    /// the selection's text, which is "" when there is none — and a program that tracks the mouse (Claude Code's
    /// fullscreen view, OpenCode) selects by itself and has just put its selection there (OSC 52): the ⌘C pressed after
    /// it, by habit, threw that away (2026-11-11, user: 有几个用户反馈终端复制不了).
    override func copy(_ sender: Any) {
        guard selectionActive, let text = getSelection(), !text.isEmpty else { return }
        super.copy(sender)
    }

    override func mouseDown(with event: NSEvent) {
        owner?.userActed()
        owner?.onClick()
        super.mouseDown(with: event)
    }

    /// macOS 15's key for a context menu (⌃↩ unless changed in System Settings): the screen has no menu to show from
    /// the keyboard, and passed on to the views above it the list's row showed its own over the screen (2026-10-11,
    /// user: 我的ctrl+enter打开的是这东西，立即发送的快捷键被吃了). While the screen has the keyboard the key is the
    /// program's, as every other key is.
    @available(macOS 15.0, *)
    override func showContextMenuForSelection(_ sender: Any?) {
        guard let event = NSApp.currentEvent, event.type == .keyDown, event.window === window else { return }
        keyDown(with: event)
    }

    // MARK: seen or not (docs/app-v0.md §4, 2026-10-03)

    /// The screen is seen: its window on screen (not covered entirely, not minimised, the app not hidden) and the
    /// Terminals page shown. AppKit draws a window nobody sees all the same, so while the screen is not seen SwiftTerm's
    /// redraws are held back, and it is drawn whole once it is seen again; its owner holds the output back too.
    private(set) var seen = true
    private var heldBack = false
    private lazy var watcher = SeenWatcher(view: self) { [weak self] seen in self?.seenChanged(seen) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        watcher.windowChanged()
    }

    override func viewDidHide() {
        super.viewDidHide()
        watcher.check()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        watcher.check()
    }

    private func seenChanged(_ seen: Bool) {
        var seen = seen
        #if DEBUG
        if MainWindowController.probing { seen = true }   // TerminalProbe: behind every other window on purpose
        #endif
        guard seen != self.seen else { return }
        self.seen = seen
        if seen, heldBack {
            heldBack = false
            super.setNeedsDisplay(bounds)
        }
        owner?.screenSeen(seen)
    }

    override func setNeedsDisplay(_ invalidRect: NSRect) {
        guard seen else { heldBack = true; return }
        super.setNeedsDisplay(invalidRect)
    }

    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            guard seen || !newValue else { heldBack = true; return }
            super.needsDisplay = newValue
        }
    }

    /// The cell of the click SwiftTerm is handling, while it does (a ⌘-click's link opens inside `mouseUp`).
    private(set) var click: Position?

    override func mouseUp(with event: NSEvent) {
        click = calculateMouseHit(with: event).grid
        defer { click = nil }
        super.mouseUp(with: event)
    }

    /// The screen's rows around the click, a character a cell, for a path broken over lines (`WrappedPath`):
    /// `WrappedPath.reach` rows each way that are on screen, and the clicked row's index in them.
    func rowsAroundClick() -> (rows: [[Character]], row: Int, column: Int)? {
        guard let click else { return nil }
        let terminal = getTerminal()
        let row = click.row - terminal.getTopVisibleRow()
        guard row >= 0, row < terminal.rows else { return nil }
        let first = max(0, row - WrappedPath.reach), last = min(terminal.rows - 1, row + WrappedPath.reach)
        let rows = (first...last).map { r -> [Character] in
            guard let line = terminal.getLine(row: r) else { return [] }
            return (0..<line.count).map { col in
                col > 0 && line[col - 1].width == 2 ? WrappedPath.wideTail : terminal.getCharacter(for: line[col])
            }
        }
        return (rows, row - first, click.col)
    }
}

/// Owns the native screen: which terminal it shows, its stream, what it sends, its size and look.
@MainActor
final class TerminalScreenController: NSObject {
    let view: NativeTerminalView
    /// Over the screen (the page puts it there, above the screen and under the web page): another terminal is drawn in
    /// from the top, quickly (`ScanRefresh.terminal`; docs/terminal-v0.md §1 Mac).
    let refresh = ScanRefreshView()
    /// The window's page is being drawn in over this one (its own refresh, which this one gives way to).
    var pageRefreshing: () -> Bool = { false }
    /// The next snapshot is another terminal's first: drawn in.
    private var refreshNext = false
    /// The page (its shortcuts, the grid it starts terminals with).
    var evaluate: (String) -> Void = { _ in }
    /// The pane of the page this screen fills (docs/terminal-v0.md §1 分屏): what it tells the page says which.
    var pane = 0
    /// Clicked: its pane takes the focus.
    var onClick: () -> Void = {}
    /// The screen's ground in the user's colours, told whenever they are put on.
    var onGround: (NSColor) -> Void = { _ in }
    /// A window without the page (a terminal in a window of its own, docs/dispatch-v0.md §1 单独的窗口) takes what the
    /// page would: every message of the stream by its name (the requests, the status, the name) and the window's
    /// shortcuts.
    var onMessage: ((_ event: String, _ data: String) -> Void)?
    /// The terminal's size is taken as it is opened here, whether or not the window is in front by then (a window made
    /// for this one terminal); one in use on the phone or the web is still followed.
    var takesOnOpen = false
    var onShortcut: ((_ key: String, _ shift: Bool, _ alt: Bool) -> Void)?
    /// The grid the view fits, whenever it changes (a new terminal starts at it; a pane being sized says it).
    var onGrid: ((_ cols: Int, _ rows: Int) -> Void)?
    /// Files dropped from Finder, one of which may hold a password (docs/files-v0.md §4): the pane asks first and
    /// gives back what is to be typed (`type(paths:)`). Nil (a terminal's own window): the window's alert asks.
    var onFiles: (([FilesPick]) -> Void)?
    private let client: () -> DaemonClient
    private var id: String?
    /// Where the terminal's agent works now (the page says it): a relative path ⌘-clicked on the screen starts there.
    var workdir: String?
    private var lastSeq = 0
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var parser = SSEParser()
    private var reconnect: DispatchWorkItem?
    /// Bytes typed since the last send, sent a few milliseconds later together, one request after another.
    /// What was typed, on its way to the service: a request at a time (TerminalWriteQueue).
    private var writes = TerminalWriteQueue()
    private var flushScheduled = false
    private var sending: Task<Void, Never>?
    private var resizeWork: DispatchWorkItem?
    /// This screen, to the service: the size it takes is this one's until another screen takes it or this stream ends
    /// (docs/terminal-v0.md §1 "尺寸有主").
    let screenId: String
    /// Who has the shown terminal's size, as its stream last said (nil: nobody, or not heard yet).
    private var owner: String? { didSet { tellSize() } }
    /// The terminal's size as the service has it: what this screen draws at while another has it.
    private var service: (cols: Int, rows: Int)? { didSet { tellSize() } }
    /// The shown terminal's grid as the service has it (nil: not heard yet, none shown) and where it is in use when not
    /// here (`iphone`, `web`, `mac`), told on every change: the window's status bar (2026-10-03) says them at once,
    /// where the page's list only catches up every few seconds.
    var onSize: (_ grid: (cols: Int, rows: Int)?, _ away: String?) -> Void = { _, _ in }
    /// The terminal was just opened here while the page is in use: the size is taken once the stream says nobody else
    /// has it.
    private var claimOnConnect = false
    /// A claim on its way: the stream may still say the size is another screen's (what it replays on connecting).
    private var claiming = false
    private var mine: Bool { owner == screenId }
    /// Where the terminal was taken to from this screen (`iphone`, `web`, `mac`), until it is taken back here by hand —
    /// a click, a key, `[ Use Here ]`. Its owner leaving does not bring it back by itself (2026-10-05, user: 在iPhone上
    /// 接管了一个session退出去之后mac就自动接管了，不应该这样，应该在mac上手动点击接管才能接管回来): the placeholder stays,
    /// and the terminal keeps the size it was left at.
    private var takenTo: String? { didSet { if takenTo != oldValue { tellSize() } } }
    /// The user's look, put back after every reset (a reset takes the terminal's colours back to its defaults).
    private var style: TerminalStyle = .fallback
    private var keyMonitor: Any?
    /// Output on its way in: as it comes while the screen is seen, together (a few times a second) while it is not.
    private var batcher = TerminalFeedBatcher()
    private var flushWork: DispatchWorkItem?

    init(client: @escaping () -> DaemonClient) {
        self.client = client
        // On another node's terminal the screen is named after this Mac's device there (docs/mesh-v0.md §5.2).
        screenId = TerminalSizeHolder.screen(onNodeAs: client().screenOwner)
        view = NativeTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500), font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular))
        super.init()
        view.owner = self
        // Layer-backed from the start: SwiftTerm paints the default background as the layer's colour.
        view.wantsLayer = true
        view.terminalDelegate = self
        view.optionAsMetaKey = true
        view.allowMouseReporting = true
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = NSColor(white: 0.9, alpha: 1)
        view.isHidden = true
        // SwiftTerm's keyDown cannot be overridden from here: the keys it should not see are taken before it does.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            nonisolated(unsafe) let key = event
            let taken = MainActor.assumeIsolated { self?.takes(key) ?? false }
            return taken ? nil : event
        }
        loadStyle()
    }

    /// The window closes: nothing more to show or watch.
    func stop() {
        show(nil)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// A key for this screen: Shift+Enter is a new line by name (the service encodes it as the program asked), taken
    /// from SwiftTerm; Control+Enter is handed to SwiftTerm here, before AppKit can make a context menu of it; any key
    /// makes this window the one that sets the size.
    private func takes(_ event: NSEvent) -> Bool {
        guard let window = view.window, event.window === window, window.firstResponder === view else { return false }
        userActed()
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        // Return (or the keypad's Enter) with Control alone is a key of the program's own. macOS 15 takes ⌃↩ for the
        // context menu of what is selected, which here was the list's row (NativeTerminalView.showContextMenuForSelection):
        // the screen gets the key first and sends it as the program asked (`CSI 13;5u` under the kitty protocol).
        if event.keyCode == 36 || event.keyCode == 76, mods == .control, !view.hasMarkedText() {
            view.keyDown(with: event)
            return true
        }
        // Return with Shift alone, not while an input method composes (its Return picks the candidate).
        guard event.keyCode == 36, mods == .shift, !view.hasMarkedText() else { return false }
        namedKey("shift-enter")
        return true
    }

    /// The terminal it shows.
    var shown: String? { id }

    #if DEBUG
    var probeOwner: String? { owner }
    var probeShown: String? { id }
    var probeSeq: Int { lastSeq }
    #endif

    // MARK: what it shows

    /// Where the screen is in the page (its coordinates, top left origin); its grid follows from it. Also while no
    /// terminal is shown, so a new one starts at this size.
    func place(_ rect: CGRect?) {
        guard let rect, rect.width > 20, rect.height > 20 else { return }
        if view.frame != rect { view.frame = rect }
        if refresh.frame != rect { refresh.frame = rect }
        let t = view.getTerminal()
        onGrid?(t.cols, t.rows)
        evaluate("window.agentswitch?.grid(\(t.cols), \(t.rows), \(pane))")
    }

    /// Show terminal `id` (nil: none, the page shows its new-terminal panel there). `keyboard`: this screen takes the
    /// keyboard as it shows the terminal (among several panes only the one in focus does).
    func show(_ id: String?, keyboard: Bool = true) {
        guard id != self.id else {
            view.isHidden = id == nil
            return
        }
        disconnect()
        dropHeld()
        // What was typed for the terminal shown until now still goes to it, not to the next one.
        if let was = self.id, let data = writes.drain() { inOrder { try await $0.writeTerminal(id: was, data: data) } }
        self.id = id
        view.isHidden = id == nil
        refresh.cancel()
        // Shown by a page change (the window's own refresh draws the page in): the next snapshot is not drawn in again
        // right after it.
        refreshNext = id != nil && !pageRefreshing()
        owner = nil
        service = nil
        claiming = false
        takenTo = nil
        tellAway(nil)
        guard let id else { return }
        clear()
        lastSeq = 0
        // Only a page in use takes the size on opening (the web page's `inUse()`): hidden under Dispatch or in a window
        // in the background, it follows; brought forward, `windowBecameKey` takes the size if nobody has it.
        // A window opened for this one terminal (`takesOnOpen`) takes it whether or not it is in front by then.
        claimOnConnect = inUse || takesOnOpen
        connect(id, after: nil)
        if keyboard { focus() }
    }

    /// The keyboard to the screen, while it is seen (not under the Dispatch page).
    func focus() {
        guard id != nil, let window = view.window, window.isKeyWindow || Self.probeAsKey, !view.isHiddenOrHasHiddenAncestor else { return }
        window.makeFirstResponder(view)
    }

    #if DEBUG
    /// The probe's window is never the key one: it says the keyboard may move as in a window in use.
    static var probeAsKey = false
    #else
    private static let probeAsKey = false
    #endif

    /// Home directory root used when classifying macOS app-sandbox paths (overridable in unit tests, `#5620`).
    var sandboxHome: String = NSHomeDirectory()

    /// Something dropped on the screen (docs/terminal-v0.md §1 Mac): files' paths (escaped, as iTerm types them), else the
    /// text or the web address, pasted into the program; local app-sandbox container files (e.g. WeChat) are read
    /// synchronously inside the drop callback and staged into readable terminal attachment storage (`#5620`).
    func drop(_ pasteboard: NSPasteboard) -> Bool {
        guard id != nil else { return false }
        let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let text: String
        if !files.isEmpty, client().isRemote {
            // A path of this Mac's means nothing on another node: the files are sent there and their paths pasted
            // (2026-10-15; before, the drop was refused and pointed at the reply box).
            sendFiles(urls: files, fallbackImage: { DispatchModel.pastedImage(pasteboard) })
            view.window?.makeFirstResponder(view)
            return true
        } else if !files.isEmpty {
            return handleLocalDrop(files, fallbackImage: { DispatchModel.pastedImage(pasteboard) }, allowCompactDirectPaste: true)
        } else if let string = pasteboard.string(forType: .string), !string.isEmpty {
            text = string
        } else if let links = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !links.isEmpty {
            text = links.map(\.absoluteString).joined(separator: " ")
        } else {
            return false
        }
        userActed()
        typed(ArraySlice(Array(TerminalDrop.pasted(text, bracketed: view.getTerminal().bracketedPasteMode).utf8)))
        view.window?.makeFirstResponder(view)
        return true
    }

    /// ⌘V (docs/terminal-v0.md §1 Mac "粘贴图片"): true when the clipboard was sent to the terminal's node instead of
    /// pasted as text — a picture alone, remote files, or local app-sandbox container files (`#5620`).
    func pasteSent() -> Bool {
        pasteSent(from: .general)
    }

    func pasteSent(from board: NSPasteboard) -> Bool {
        guard id != nil else { return false }
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let text = !(board.string(forType: .string) ?? "").isEmpty
        let picture = board.canReadObject(forClasses: [NSImage.self], options: nil)
        let hasSandbox = files.contains { url in
            url.isFileURL && AppContainerPath.needsLocalCopy(url.standardizedFileURL.path, home: sandboxHome) && !SandboxFileReader.isDirectory(url)
        }
        switch TerminalPaste.of(files: files.count, text: text, picture: picture, remote: client().isRemote, sandboxFiles: hasSandbox) {
        case .text:
            return false
        case .files:
            if client().isRemote {
                sendFiles(urls: files, fallbackImage: { DispatchModel.pastedImage(board) })
                return true
            }
            return handleLocalDrop(files, fallbackImage: { DispatchModel.pastedImage(board) }, allowCompactDirectPaste: false)
        case .picture:
            guard let png = DispatchModel.pastedImage(board) else { return false }
            sendFiles([png])
            return true
        }
    }

    /// Handles local macOS file drops/pastes: checks `FilesSensitive` first, reads non-sensitive app-sandbox container
    /// files immediately while drag permissions are active (falling back to clipboard image on `EPERM`), stages sandbox
    /// files via `sendFiles`, and keeps ordinary local files zero-copy.
    private func handleLocalDrop(_ files: [URL], fallbackImage: (() -> DispatchUploadFile?)?, allowCompactDirectPaste: Bool) -> Bool {
        var picks: [FilesPick] = []
        var unreadableSandbox: [String] = []
        var problems: [String] = []
        var stagedSandboxCount = 0

        for url in files where url.isFileURL {
            let path = url.standardizedFileURL.path
            let name = url.lastPathComponent
            let sensitive = FilesSensitive.reason(path, home: sandboxHome) != nil

            if AppContainerPath.needsLocalCopy(path, home: sandboxHome) {
                if sensitive {
                    picks.append(FilesPick(path: path, name: name, folder: SandboxFileReader.isDirectory(url), sensitive: true, onNode: false))
                    continue
                }
                switch SandboxFileReader.readImmediately(url, maxBytes: DispatchUploadFile.maxFileBytes) {
                case .directory:
                    picks.append(FilesPick(path: path, name: name, folder: true, sensitive: false, onNode: false))
                case .data(let data, let mime, let fileName):
                    stagedSandboxCount += 1
                    let uploadFile = DispatchUploadFile(name: fileName, type: mime, data: data)
                    picks.append(FilesPick(path: path, name: fileName, folder: false, sensitive: false, onNode: false, staged: uploadFile))
                case .tooLarge(let fileName):
                    problems.append("\(fileName) 超过 50 MB")
                case .unreadable(let fileName):
                    unreadableSandbox.append(fileName)
                }
            } else {
                picks.append(FilesPick(path: path, name: name, folder: url.hasDirectoryPath, sensitive: sensitive, onNode: false))
            }
        }

        if !unreadableSandbox.isEmpty {
            if stagedSandboxCount == 0, let picture = fallbackImage?() {
                if picture.data.count <= DispatchUploadFile.maxFileBytes {
                    picks.append(FilesPick(path: "", name: picture.name, folder: false, sensitive: false, onNode: false, staged: picture))
                } else {
                    problems.append("图片超过 50 MB")
                }
            } else {
                problems.append(contentsOf: unreadableSandbox.map { "\($0) 无法读取" })
            }
        }

        if !problems.isEmpty { note(problems.joined(separator: "；")) }
        guard !picks.isEmpty else {
            view.window?.makeFirstResponder(view)
            return true
        }
        if picks.contains(where: \.sensitive) {
            if let onFiles { onFiles(picks) } else { askThenGive(picks) }
            return true
        }
        if allowCompactDirectPaste, picks.allSatisfy({ $0.staged == nil }) {
            let text = TerminalDrop.paths(picks.map(\.path))
            userActed()
            typed(ArraySlice(Array(TerminalDrop.pasted(text, bracketed: view.getTerminal().bracketedPasteMode).utf8)))
            view.window?.makeFirstResponder(view)
            return true
        }
        give(picks)
        return true
    }

    /// Files of this Mac sent to a remote terminal's node: non-sensitive app-sandbox files are captured synchronously
    /// before drag permissions expire; sensitive files are never read until confirmed via `FilesAsking`.
    private func sendFiles(urls offered: [URL], fallbackImage: (() -> DispatchUploadFile?)? = nil) {
        var preloaded: [URL: DispatchUploadFile] = [:]
        var unreadableSandbox: [String] = []
        var immediateProblems: [String] = []
        var remaining: [URL] = []
        let home = sandboxHome

        for url in offered where url.isFileURL {
            let path = url.standardizedFileURL.path
            let sensitive = FilesSensitive.reason(path, home: home) != nil
            if !sensitive && AppContainerPath.needsLocalCopy(path, home: home) {
                switch SandboxFileReader.readImmediately(url, maxBytes: DispatchUploadFile.maxFileBytes) {
                case .directory:
                    immediateProblems.append("\(url.lastPathComponent) 是文件夹，无法发送到另一个节点")
                case .tooLarge(let name):
                    immediateProblems.append("\(name) 超过 50 MB")
                case .data(let data, let mime, let name):
                    preloaded[url] = DispatchUploadFile(name: name, type: mime, data: data)
                    remaining.append(url)
                case .unreadable(let name):
                    unreadableSandbox.append(name)
                }
            } else {
                remaining.append(url)
            }
        }

        var fallbackUpload: DispatchUploadFile?
        if !unreadableSandbox.isEmpty {
            if preloaded.isEmpty, let picture = fallbackImage?() {
                if picture.data.count <= DispatchUploadFile.maxFileBytes {
                    fallbackUpload = picture
                } else {
                    immediateProblems.append("图片超过 50 MB")
                }
            } else {
                immediateProblems.append(contentsOf: unreadableSandbox.map { "\($0) 无法读取" })
            }
        }

        if !immediateProblems.isEmpty { note(immediateProblems.joined(separator: "；")) }
        if remaining.isEmpty {
            if let fallbackUpload { sendFiles([fallbackUpload]) }
            return
        }

        let capturedPreloaded = preloaded
        let capturedFallback = fallbackUpload
        let capturedRemaining = remaining
        Task { [weak self] in
            let urls = await FilesAsking.kept(capturedRemaining)
            guard !urls.isEmpty || capturedFallback != nil else { return }
            let read = await Task.detached { [capturedPreloaded, capturedFallback] () -> (files: [DispatchUploadFile], problems: [String]) in
                var files: [DispatchUploadFile] = []
                var problems: [String] = []
                for url in urls {
                    let file: DispatchUploadFile
                    if let cached = capturedPreloaded[url] {
                        file = cached
                    } else {
                        switch SandboxFileReader.readImmediately(url, maxBytes: DispatchUploadFile.maxFileBytes) {
                        case .directory:
                            problems.append("\(url.lastPathComponent) 是文件夹，无法发送到另一个节点")
                            continue
                        case .tooLarge(let name):
                            problems.append("\(name) 超过 50 MB")
                            continue
                        case .unreadable(let name):
                            problems.append("\(name) 无法读取")
                            continue
                        case .data(let data, let mime, let name):
                            file = DispatchUploadFile(name: name, type: mime, data: data)
                        }
                    }
                    if let problem = DispatchUploadFile.problem(adding: file, to: files) { problems.append(problem); continue }
                    files.append(file)
                }
                if let capturedFallback {
                    if let problem = DispatchUploadFile.problem(adding: capturedFallback, to: files) { problems.append(problem) }
                    else { files.append(capturedFallback) }
                }
                return (files, problems)
            }.value
            guard let self else { return }
            if !read.problems.isEmpty { self.note(read.problems.joined(separator: "；")) }
            if !read.files.isEmpty { self.sendFiles(read.files) }
        }
    }

    /// At most this many files a paste (`POST /terminals/:id/attach`).
    private static let attachMax = 10
    /// Shared attachment reuse cache for avoiding redundant `/uploads` on repeat drags/pastes (`#5378`).
    var attachmentCache: TerminalAttachmentCache = .shared

    /// `files` staged on the terminal's node (or reused from `attachmentCache` when already stored there, `#5378`),
    /// then their paths pasted into it after what was typed before. The size is this window's, as a drop's.
    private func sendFiles(_ files: [DispatchUploadFile]) {
        guard let id else { return }
        userActed()
        if files.count > Self.attachMax { note("每次最多粘贴 \(Self.attachMax) 个文件，其余的没有发送") }
        let sent = Array(files.prefix(Self.attachMax))
        let c = client()
        let cache = attachmentCache
        Task { [weak self] in
            do {
                let prepared = try await c.prepareTerminalAttachments(id: id, files: sent, cache: cache)
                guard let self, self.id == id else { return }
                if let data = self.writes.drain() { self.inOrder { try await $0.writeTerminal(id: id, data: data) } }
                self.inOrder({ _ in try await c.finishTerminalAttach(id: id, prepared: prepared, cache: cache) }, failed: { [weak self] error in
                    self?.note("文件未能粘贴：\((error as? DaemonError)?.reason ?? error.localizedDescription)")
                })
            } catch {
                guard let self, self.id == id else { return }
                self.note("文件未能发送：\((error as? DaemonError)?.reason ?? error.localizedDescription)")
            }
        }
    }

    /// Delivers confirmed picks to the terminal: normal local paths are typed directly, while staged or confirmed
    /// app-sandbox container files are uploaded into readable terminal attachment storage (`#5620`).
    func give(_ picks: [FilesPick]) {
        guard id != nil, !picks.isEmpty else { return }
        var directPaths: [String] = []
        var stagedFiles: [DispatchUploadFile] = []
        var problems: [String] = []

        for pick in picks {
            if let staged = pick.staged {
                if let problem = DispatchUploadFile.problem(adding: staged, to: stagedFiles) { problems.append(problem) }
                else { stagedFiles.append(staged) }
            } else if !client().isRemote && !pick.folder && AppContainerPath.needsLocalCopy(pick.path, home: sandboxHome) {
                switch SandboxFileReader.readImmediately(URL(fileURLWithPath: pick.path), maxBytes: DispatchUploadFile.maxFileBytes) {
                case .data(let data, let mime, let name):
                    let file = DispatchUploadFile(name: name, type: mime, data: data)
                    if let problem = DispatchUploadFile.problem(adding: file, to: stagedFiles) { problems.append(problem) }
                    else { stagedFiles.append(file) }
                case .tooLarge(let name):
                    problems.append("\(name) 超过 50 MB")
                case .unreadable(let name):
                    problems.append("\(name) 无法读取")
                case .directory:
                    directPaths.append(pick.path)
                }
            } else {
                directPaths.append(pick.path)
            }
        }

        if !problems.isEmpty { note(problems.joined(separator: "；")) }
        if !directPaths.isEmpty { type(paths: directPaths) }
        if !stagedFiles.isEmpty { sendFiles(stagedFiles) }
        view.window?.makeFirstResponder(view)
    }

    /// Paths typed at the terminal's cursor as a drop types them (the Files column's `Add to Reply` on a terminal's
    /// screen): escaped, a space after, no Enter.
    func type(paths: [String]) {
        guard id != nil, !paths.isEmpty else { return }
        userActed()
        typed(ArraySlice(Array(TerminalDrop.pasted(TerminalDrop.paths(paths) + " ", bracketed: view.getTerminal().bracketedPasteMode).utf8)))
        view.window?.makeFirstResponder(view)
    }

    /// Without a pane to ask over: the window's alert, then the kept picks typed or staged.
    private func askThenGive(_ picks: [FilesPick]) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Add to Reply?"
        alert.informativeText = FilesSensitive.question(names: picks.filter(\.sensitive).map(\.name)).replacingOccurrences(of: "`", with: "")
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] answer in
            let kept = answer == .alertFirstButtonReturn ? picks : picks.filter { !$0.sensitive }
            self?.give(kept)
        }
    }

    /// A line of the page's own under the program's output ("1 secret sealed").
    func note(_ text: String) {
        flushHeld()
        view.feed(text: "\r\n\u{1b}[2m[\(text)]\u{1b}[0m\r\n")
    }

    /// The user typed or clicked here (the placeholder's [ take over ] too): the size is this window's.
    func userActed() { if !mine { claim() } }

    /// The window came to the front: the size is this window's only when nobody else has it and nobody took it from
    /// here (in use on the phone, or left there, the placeholder stays until the user takes it over).
    func windowBecameKey() { if owner == nil, takenTo == nil, !claimOnConnect { claim() } }

    /// Takes the size: the grid this view fits, told to the service with this screen's id (also when it is the same
    /// size: the owner changes); the placeholder goes.
    func claim() {
        guard let id else { return }
        // Taken back from where it was in use: the placeholder goes and the screen is drawn in from the top.
        let back = takenTo != nil || (owner != nil && owner != screenId)
        takenTo = nil
        owner = screenId
        claiming = true
        tellAway(nil)
        if back { drawIn() }
        refit()
        let t = view.getTerminal()
        scheduleResize(id: id, cols: t.cols, rows: t.rows)
    }

    /// SwiftTerm fits its grid to the frame when the frame is set: after following another screen's size, setting the
    /// same frame brings the grid back to this view's (and sizeChanged says so).
    private func refit() { view.setFrameSize(view.frame.size) }

    /// The page draws the placeholder over this screen: where the terminal is in use ("mac", "iphone", "web"), or none.
    private func tellAway(_ place: String?) {
        evaluate("window.agentswitch?.away(\(place.map { "\"\($0)\"" } ?? "null"), \(pane))")
    }

    private func tellSize() {
        // Left where it was taken to: still said to be there, until it is taken back.
        onSize(service, owner.map { $0 == screenId ? nil : Self.place(of: $0) } ?? takenTo)
    }

    private static func place(of screen: String) -> String { TerminalSizeHolder.place(of: screen) }

    /// The Terminals page is shown in the key window: the user is at this screen.
    private var inUse: Bool {
        guard let window = view.window, window.isKeyWindow else { return false }
        return visible
    }

    /// Nobody has the size (its owner left): a window someone can see takes it back (not while Dispatch covers it).
    private var visible: Bool {
        guard let window = view.window, !view.isHiddenOrHasHiddenAncestor else { return false }
        #if DEBUG
        if MainWindowController.probing { return true }   // TerminalProbe: behind every other window on purpose
        #endif
        return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    // MARK: the stream

    private func connect(_ id: String, after: Int?) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60 * 60 * 24
        config.timeoutIntervalForResource = 60 * 60 * 24 * 7
        let session = URLSession(configuration: config, delegate: StreamDelegate(self), delegateQueue: .main)
        self.session = session
        parser = SSEParser()
        let task = session.dataTask(with: client().terminalStreamRequest(id: id, after: after, screen: screenId))
        self.task = task
        task.resume()
    }

    private func disconnect() {
        reconnect?.cancel()
        reconnect = nil
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    fileprivate func received(_ data: Data, from task: URLSessionDataTask) {
        guard task === self.task else { return }
        for message in parser.feed(data) {
            if let event = TerminalStreamEvent.decode(event: message.event, data: message.data) { handle(event) }
            onMessage?(message.event, message.data)
        }
    }

    fileprivate func ended(_ task: URLSessionTask, error: Error?) {
        guard task === self.task, let id else { return }
        screenLog.notice("stream of \(id, privacy: .public) ended: \(error?.localizedDescription ?? "closed", privacy: .public)")
        // Its session is done with: a session keeps its delegate (and its connections) until it is invalidated.
        session?.finishTasksAndInvalidate()
        session = nil
        self.task = nil
        // The service restarted or the connection dropped: again, from what this screen already has.
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.id == id else { return }
            self.connect(id, after: self.lastSeq > 0 ? self.lastSeq : nil)
        }
        reconnect = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func handle(_ event: TerminalStreamEvent) {
        let terminal = view.getTerminal()
        switch event {
        case .snapshot(let seq, let cols, let rows, let data):
            // The whole screen again: output still waiting is in it.
            dropHeld()
            clear()
            service = (cols, rows)
            follow(cols: cols, rows: rows)
            view.feed(text: data)
            lastSeq = seq
            if refreshNext {
                refreshNext = false
                drawIn()
            }
            // Drawn at the size it had. Just opened here, the size is decided when the stream says whose it is (next);
            // else the agent draws again (a snapshot drops what it drew as links).
            if !claimOnConnect, let id {
                let c = client()
                Task { try? await c.redrawTerminal(id: id) }
            }
        case .output(let seq, let data):
            guard seq > lastSeq else { return }
            lastSeq = seq
            take(data)
        case .resize(let cols, let rows, let named):
            // A size, the end, the terminal gone: after the output before them.
            flushHeld()
            service = (cols, rows)
            // Another screen of this Mac that the service still names has let the terminal go: nobody holds it.
            let by = TerminalSizeHolder.holder(named, seenFrom: screenId)
            if claimOnConnect {
                // Just opened here: this window's size unless another screen is in use (then the placeholder says where).
                claimOnConnect = false
                if by == nil || by == screenId {
                    let before = (terminal.cols, terminal.rows)
                    claim()
                    if let id, (terminal.cols, terminal.rows) == before {
                        let c = client()
                        Task { try? await c.redrawTerminal(id: id) }
                    }
                    return
                }
            }
            if claiming, by != screenId { return }
            owner = by
            if let by, by != screenId {
                takenTo = Self.place(of: by)
                follow(cols: cols, rows: rows)
                tellAway(Self.place(of: by))
            } else if by == nil, let takenTo {
                // Its owner left: it stays as it was left until it is taken back here by hand.
                follow(cols: cols, rows: rows)
                tellAway(takenTo)
            } else if by == nil, visible, !claimOnConnect {
                claim()
            } else {
                if by == nil { follow(cols: cols, rows: rows) }
                tellAway(nil)
            }
        case .exit(let code):
            flushHeld()
            view.feed(text: "\r\n\u{1b}[2m[exited · code \(code.map(String.init) ?? "?")]\u{1b}[0m\r\n")
        case .removed:
            flushHeld()
            disconnect()
        case .status:
            break
        }
    }

    /// Output from the stream: into the screen now while it is seen, else held with the rest (TerminalFeedBatcher).
    private func take(_ text: String) {
        switch batcher.receive(text, seen: view.seen, at: .now) {
        case .feed(let all):
            flushWork?.cancel()
            flushWork = nil
            view.feed(text: all)
        case .wait(let until):
            let work = DispatchWorkItem { [weak self] in self?.flushHeld() }
            flushWork = work
            let delay = ContinuousClock.now.duration(to: until).components
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(delay.seconds) + Double(delay.attoseconds) / 1e18, execute: work)
        case .waiting:
            break
        }
    }

    /// Whatever output waits, into the screen.
    private func flushHeld() {
        flushWork?.cancel()
        flushWork = nil
        if let text = batcher.flush() { view.feed(text: text) }
    }

    private func dropHeld() {
        flushWork?.cancel()
        flushWork = nil
        batcher.drop()
    }

    /// The screen came into sight (what waited goes in, and it is drawn whole) or went out of it.
    fileprivate func screenSeen(_ seen: Bool) {
        if seen { flushHeld() }
    }

    /// Another screen's size (or the one the snapshot was drawn at): the buffer takes it, the view stays.
    private func follow(cols: Int, rows: Int) {
        let terminal = view.getTerminal()
        guard cols != terminal.cols || rows != terminal.rows else { return }
        terminal.resize(cols: cols, rows: rows)
        view.needsDisplay = true
    }

    // MARK: what it sends

    fileprivate func typed(_ bytes: ArraySlice<UInt8>) {
        guard id != nil else { return }
        writes.add(bytes)
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.004) { [weak self] in self?.flush() }
    }

    /// What was typed, to the service: one request under way at a time; what is typed meanwhile (a pointer crossing an
    /// agent's screen with mouse tracking on reports every cell) goes together in the next, as that one ends.
    private func flush() {
        flushScheduled = false
        guard let id else { return writes.drop() }
        guard let data = writes.next() else { return }
        inOrder({ try await $0.writeTerminal(id: id, data: data) }, then: { [weak self] in
            self?.writes.sent()
            self?.flush()
        })
    }

    /// A key the service encodes as the program asked (keys.ts), after what was typed before it.
    func namedKey(_ name: String) {
        guard let id else { return }
        if let data = writes.drain() { inOrder { try await $0.writeTerminal(id: id, data: data) } }
        inOrder { try await $0.terminalKeys(id: id, [name]) }
    }

    /// One request after another, in the order asked; `then` once this one is over, however it ended; `failed` with
    /// what went wrong.
    private func inOrder(_ send: @escaping @Sendable (DaemonClient) async throws -> Void, then: (@MainActor () -> Void)? = nil,
                         failed: (@MainActor (Error) -> Void)? = nil) {
        let before = sending
        let c = client()
        sending = Task {
            await before?.value
            do { try await send(c) } catch {
                screenLog.error("send: \(error.localizedDescription, privacy: .public)")
                failed?(error)
            }
            then?()
        }
    }

    func pageShortcut(_ key: String, shift: Bool, alt: Bool = false) {
        if let onShortcut { return onShortcut(key, shift, alt) }
        let arg = (try? JSONEncoder().encode(key)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        evaluate("window.agentswitch?.shortcut(\(arg), \(shift), \(alt))")
    }

    /// The view's grid changed (the window, the font, the page's layout): the owner tells the service; another screen's
    /// size stays in the buffer, whatever this view's is.
    fileprivate func sized(cols: Int, rows: Int) {
        onGrid?(cols, rows)
        evaluate("window.agentswitch?.grid(\(cols), \(rows), \(pane))")
        guard let id else { return }
        if mine {
            scheduleResize(id: id, cols: cols, rows: rows)
        } else if let service, (cols, rows) != service {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.mine, self.id == id, let size = self.service else { return }
                self.follow(cols: size.cols, rows: size.rows)
            }
        }
    }

    /// One request for a burst of changes (a window being dragged larger).
    private func scheduleResize(id: String, cols: Int, rows: Int) {
        resizeWork?.cancel()
        let c = client()
        let screen = screenId
        let work = DispatchWorkItem {
            Task { @MainActor [weak self] in
                try? await c.resizeTerminal(id: id, cols: cols, rows: rows, screen: screen)
                self?.claiming = false
            }
        }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    /// The window draws the Terminals page in (a page change), this screen with it: the screen's own refresh, under way
    /// or due with the next snapshot, does not play after it.
    func pageDrawsIn() {
        refreshNext = false
        refresh.cancel()
    }

    /// Another terminal's first picture comes in from the top, a scan line ahead — while it is seen, not under the
    /// page's own refresh, not in the classic look, not under Reduce Motion.
    private func drawIn() {
        guard visible, !pageRefreshing(), ScanRefresh.playsNow else { return }
        refresh.play(.terminal, ground: view.nativeBackgroundColor, line: view.nativeForegroundColor.withAlphaComponent(0.9))
    }

    // MARK: the look

    /// The user's iTerm profile, as the page and the phone draw it (`GET /terminals/style`).
    private func loadStyle() {
        let c = client()
        Task { [weak self] in
            let style = (try? await c.terminalStyle()) ?? .fallback
            self?.apply(style)
        }
    }

    #if DEBUG
    /// RoomPreview: the user's look put on a screen that has no service to ask (`loadStyle`).
    func probeStyle(_ style: TerminalStyle) { apply(style) }
    #endif

    private func apply(_ style: TerminalStyle) {
        self.style = style
        view.font = Self.font(style.families, size: CGFloat(style.fontSize))
        colors()
        refit()
    }

    /// Empty, in the user's colours.
    private func clear() {
        view.getTerminal().resetToInitialState()
        colors()
    }

    private func colors() {
        let color = { (text: String?) -> NSColor? in
            text.flatMap(TerminalStyle.rgba).map { NSColor(srgbRed: $0.red, green: $0.green, blue: $0.blue, alpha: $0.alpha) }
        }
        if let bg = color(style.theme.background) { view.nativeBackgroundColor = bg }
        onGround(view.nativeBackgroundColor)
        if let fg = color(style.theme.foreground) { view.nativeForegroundColor = fg }
        if let cursor = color(style.theme.cursor) { view.caretColor = cursor }
        if let selection = color(style.theme.selectionBackground) { view.selectedTextBackgroundColor = selection }
        if let ansi = style.theme.ansi?.compactMap(TerminalStyle.rgba), ansi.count == 16 {
            view.installColors(ansi.map { SwiftTerm.Color(red: UInt16($0.red * 65535), green: UInt16($0.green * 65535), blue: UInt16($0.blue * 65535)) })
        }
        view.needsDisplay = true
    }

    /// The first family of the stack this Mac has (`ui-monospace`, `monospace`: the system's).
    static func font(_ families: [String], size: CGFloat) -> NSFont {
        for family in families {
            switch family.lowercased() {
            case "ui-monospace", "monospace", "sf mono": return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            default:
                if let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size) ?? NSFont(name: family, size: size) { return font }
            }
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

extension TerminalScreenController: @preconcurrency TerminalViewDelegate {
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { sized(cols: newCols, rows: newRows) }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    /// What the screen types, reports or answers: to the program.
    func send(source: TerminalView, data: ArraySlice<UInt8>) { typed(data) }
    func scrolled(source: TerminalView, position: Double) {}
    /// ⌘-click: web links in the browser, folders in Finder, documents in their app; what could run only shown in Finder.
    /// A plain path counts as a file link, a relative one from where the agent works now; one the agent's screen broke
    /// over indented lines is joined back from the rows around the click (WrappedPath).
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        // Another node's files are not on this Mac's disk: only what is a web address opens.
        if client().isRemote, !(link.hasPrefix("http://") || link.hasPrefix("https://")) { return }
        let around = view.rowsAroundClick()
        let wrapped = around.map { WrappedPath.joins(rows: $0.rows, row: $0.row, column: $0.column) } ?? []
        guard let target = LinkPolicy.target(link: link, wrapped: wrapped, workdir: workdir) else { return }
        LinkOpener.open(target)
    }
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// The stream's delegate (URLSession keeps it strongly; it keeps the screen weakly). Called on the main queue.
private final class StreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    weak var screen: TerminalScreenController?

    init(_ screen: TerminalScreenController) { self.screen = screen }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        MainActor.assumeIsolated { screen?.received(data, from: dataTask) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated { screen?.ended(task, error: error) }
    }
}
