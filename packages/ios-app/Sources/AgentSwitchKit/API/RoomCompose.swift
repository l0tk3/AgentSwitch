import Foundation
import Observation

/// What stands in the message box for a file it comes with (the Mac's `RoomAttachTokens`, 2026-11-23): `[Image #1]`
/// for a picture, `[File name.ext]` for anything else, put in the box when the file is picked. Deleting the token takes
/// the file off; taking the file off deletes the token. The tokens go out with the text, so the reader sees where each
/// file belongs. A file is known by a key (its path on the Mac, or the id of a picture picked on the phone).
public struct RoomAttachTokens: Equatable, Sendable {
    public static let pictureKinds: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp"]

    /// Key → its token.
    public private(set) var tokens: [String: String] = [:]
    /// The tokens the box has shown: one not yet put in is not "deleted".
    private var shown: Set<String> = []

    public init() {}

    public static func isPicture(_ name: String) -> Bool { pictureKinds.contains((name as NSString).pathExtension.lowercased()) }

    /// A new token for `key` (named `name`, by default the key's last part), unlike any the box has now.
    public mutating func add(_ key: String, name: String? = nil) -> String {
        if let had = tokens[key] { return had }
        let name = name ?? (key as NSString).lastPathComponent
        let used = Set(tokens.values)
        var token: String
        if Self.isPicture(name) {
            var n = 1
            repeat { token = "[Image #\(n)]"; n += 1 } while used.contains(token)
        } else {
            token = "[File \(name)]"
            var n = 2
            while used.contains(token) { token = "[File \(name) #\(n)]"; n += 1 }
        }
        tokens[key] = token
        return token
    }

    /// The box now says `draft`: the keys whose token was there and is gone.
    public mutating func gone(in draft: String) -> [String] {
        var out: [String] = []
        for (key, token) in tokens {
            if draft.contains(token) { shown.insert(token) } else if shown.contains(token) { out.append(key) }
        }
        for key in out { forget(key) }
        return out.sorted()
    }

    /// `key` taken off: its token, to be cut from the box.
    @discardableResult public mutating func forget(_ key: String) -> String? {
        guard let token = tokens.removeValue(forKey: key) else { return nil }
        shown.remove(token)
        return token
    }

    public mutating func clear() { tokens = [:]; shown = [] }

    /// What goes in the box for new tokens: a space before them unless the box is empty or ends in one.
    public static func appended(_ new: [String], to draft: String) -> String {
        guard !new.isEmpty else { return draft }
        let lead = draft.isEmpty || draft.hasSuffix(" ") || draft.hasSuffix("\n") ? "" : " "
        return draft + lead + new.joined(separator: " ") + " "
    }

    /// The box without `token` (and the space after it).
    public static func removing(_ token: String, from draft: String) -> String {
        draft.replacingOccurrences(of: token + " ", with: "").replacingOccurrences(of: token, with: "")
    }
}

/// A file waiting in a box to go with the next message: known by its token's key, named as its token says.
public protocol RoomDraftItem {
    var key: String { get }
    var name: String { get }
}

/// What waits to go with the next message, in a room's box or a topic's (user #3113): the files picked, as many as a
/// message takes (`RoomMessage.maxFiles`), each standing in the box as its token (`RoomAttachTokens`); and how many lots
/// of them are still being read. A count, not a flag: a lot pasted while another is read keeps the box from sending
/// till both are in (review #3135, #3136, found on Android; the room's box had it too).
public struct RoomDraftFiles<Item: RoomDraftItem> {
    public private(set) var items: [Item] = []
    private var tokens = RoomAttachTokens()
    /// Lots being read, not yet in.
    public private(set) var reading = 0
    /// What did not join of the lots read together since the last pick made with none being read (review #3272): one
    /// lot's failure is still said when another comes in after it.
    private var unreadTogether = 0
    private var overTogether = false

    public init() {}

    /// Some are still being read: nothing goes.
    public var busy: Bool { reading > 0 }
    /// How many more the message takes.
    public var room: Int { max(0, RoomMessage.maxFiles - items.count) }

    /// A lot is being read; picked with none being read, it starts afresh what is said of them.
    public mutating func startReading() {
        if reading == 0 {
            unreadTogether = 0
            overTogether = false
        }
        reading += 1
    }

    /// What came of a lot (`unread`: how many of it could not be read or were too big), or files taken as they are
    /// (the Mac's, `reading: false`): as many as the message still takes join; each one's token, to go at the end of
    /// the box; and why not all of them, if not — for a lot read, of all the lots read with it.
    public mutating func add(_ new: [Item], unread: Int = 0, reading wasRead: Bool = true) -> (tokens: [String], why: String?) {
        let taken = Array(new.prefix(room))
        items += taken
        let added = taken.map { tokens.add($0.key, name: $0.name) }
        var unread = unread, over = taken.count < new.count
        if wasRead {
            reading = max(0, reading - 1)
            unreadTogether += unread
            overTogether = overTogether || over
            unread = unreadTogether
            over = overTogether
        }
        // Both, when both (review #3274): some not read, and some over what a message takes.
        var said: [String] = []
        if unread > 0 { said.append("有 \(unread) 个文件读不出来或超过 25 MB，没有加上。") }
        if over { said.append("一条消息最多带 \(RoomMessage.maxFiles) 个文件，多出的没有加上。") }
        return (added, said.isEmpty ? nil : said.joined())
    }

    /// One taken off: its token, to be cut from the box.
    public mutating func remove(_ key: String) -> String? {
        items.removeAll { $0.key == key }
        return tokens.forget(key)
    }

    /// The box now says `draft`: those whose token was deleted from it are taken off.
    public mutating func follow(_ draft: String) {
        if draft.isEmpty && items.isEmpty { tokens.clear(); return }
        let gone = Set(tokens.gone(in: draft))
        if !gone.isEmpty { items.removeAll { gone.contains($0.key) } }
    }

    /// Sent: none left.
    public mutating func clear() {
        items = []
        tokens.clear()
    }
}

extension RoomDraftFiles: Sendable where Item: Sendable {}

/// A box that takes files, a room's or a topic's: its words, what waits to go with them, and what is said above it when
/// some did not join.
@MainActor
public protocol RoomFilesBox: AnyObject {
    associatedtype Item: RoomDraftItem
    var draft: String { get set }
    var files: RoomDraftFiles<Item> { get set }
    var sendError: String? { get set }
}

extension RoomFilesBox {
    /// A lot picked (Photos, the Files app, the camera, the clipboard): the box waits for it from the moment it is
    /// picked, not once its bytes are in (review #3241: words sent meanwhile went alone, the picture into the next
    /// message). `load` reads it into items and says how many could not be. Let go of once, whatever comes of it — the
    /// items, none, a failure; their tokens join the end of the words.
    @discardableResult
    public func attach(loading load: @escaping @MainActor () async -> (items: [Item], unread: Int)) -> Task<Void, Never> {
        files.startReading()
        return Task { @MainActor in
            let got = await load()
            let (tokens, why) = self.files.add(got.items, unread: got.unread)
            self.draft = RoomAttachTokens.appended(tokens, to: self.draft)
            self.sendError = why
        }
    }
}

/// What is being written in a topic's box: the words, what goes with them, whether the room hears it too, and what is
/// said above it (lead #3215, as Android's 3153069d). The room's page keeps one for each topic (`RoomTopicBoxes`): a
/// topic left and opened again has it as it was; a lot read after it was left lands in it all the same.
@MainActor
@Observable
public final class RoomTopicBox<Item: RoomDraftItem>: RoomFilesBox {
    /// A file's token deleted from the words takes the file off, as in the room's box.
    public var draft = "" { didSet { if draft != oldValue { files.follow(draft) } } }
    public var files = RoomDraftFiles<Item>()
    public var sendError: String?
    /// The reply goes to the room's own talk as well (「同时发送到群」; user #573: 默认不勾).
    public var alsoRoom = false

    public init() {}
}

/// Each topic's box by the topic's number, for as long as the room's page is open: gone with it, as the room's own box
/// is.
@MainActor
public final class RoomTopicBoxes<Item: RoomDraftItem> {
    private var boxes: [Int: RoomTopicBox<Item>] = [:]

    public init() {}

    /// Topic `n`'s box: the one it was left with, else a new one.
    public func box(_ n: Int) -> RoomTopicBox<Item> {
        if let box = boxes[n] { return box }
        let box = RoomTopicBox<Item>()
        boxes[n] = box
        return box
    }

    /// The topics up to `upTo` went with the room's messages, and what was being written to them.
    public func clearedUpTo(_ upTo: Int) { boxes = boxes.filter { !RoomClear.gone($0.key, upTo) } }
}

/// The sessions to seat, searched (the Mac's add-sessions search, 2026-11-23): by name, agent, model, profile and
/// folder at once, case aside.
public enum RoomSessionSearch {
    /// What a session is searched by.
    public static func words(_ t: TerminalInfo) -> String {
        [t.name, t.harness, ModelName.harness(t.harness), t.model, t.model.map(ModelName.display), t.modelNow, t.modelNow.map(ModelName.display),
         t.profile?.name, t.workdir, t.cwd].compactMap { $0 }.joined(separator: "  ")
    }

    public static func filter(_ terminals: [TerminalInfo], query: String) -> [TerminalInfo] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return terminals }
        return terminals.filter { words($0).range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

/// The Markdown of a stretch of a message's plain text (the Mac's `RoomRich.markdown`, 2026-11-23): bold, italic,
/// strikethrough and links as they read; a heading's line bold; a list's `-` / `*` / `+` a bullet. Lines stay as
/// written (no reflowing), and what does not parse is shown as typed. `lineStart`: the stretch begins a line.
public enum RoomMarkdown {
    public static func attributed(_ s: String, lineStart: Bool) -> AttributedString {
        var out = AttributedString()
        for (i, raw) in s.components(separatedBy: "\n").enumerated() {
            if i > 0 { out += AttributedString("\n") }
            var line = Substring(raw)
            var heading = false
            if i > 0 || lineStart {
                if let rest = headingRest(line) {
                    line = rest
                    heading = true
                } else if let (indent, rest) = bulletRest(line) {
                    out += AttributedString(indent + "• ")
                    line = rest
                }
            }
            // A lone `~` is a character (lead #1778), in a bare address too (review #1820); a `**` next to Chinese
            // punctuation closes, as in an agent's answer (Markdown.cjkEmphasis: `**未解决。**本次`, lead #2553).
            let marks = Markdown.tildeMarks(for: String(line))
            let tilded = marks.map { Markdown.singleTildes(String(line), marks: $0) } ?? String(line)
            let source = Markdown.cjkEmphasis(tilded)
            var run = (try? AttributedString(markdown: source,
                                             options: .init(allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                            failurePolicy: .returnPartiallyParsedIfPossible))) ?? AttributedString(line)
            if source != tilded { while let space = run.range(of: "\u{200B}") { run.removeSubrange(space) } }
            if let marks { run = Markdown.tildesBack(run, marks: marks) }
            if heading {
                for r in run.runs { run[r.range].inlinePresentationIntent = (r.inlinePresentationIntent ?? []).union(.stronglyEmphasized) }
            }
            // An address ends where an address's characters end: Chinese text and its brackets follow one without a
            // space (user #458, of `…/passwords-v2.html（经典暗夜` linked as one: html链接标注的不对).
            out += Markdown.relinked(run)
        }
        return out
    }

    /// Strips fenced code-block opener/closer lines (`MarkdownFence`: `` ``` ``, `` ```lang ``, `~~~`, including
    /// truncated/unclosed fences and fence-first messages) BEFORE flattening newlines into a single line (`#6460`).
    /// Keeps code body text and inline `` `code` `` / `` ```ls``` `` spans intact.
    public static func stripFences(_ s: String) -> String {
        let lines = s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var out: [String] = []
        var open: MarkdownFence?
        for line in lines {
            if let fence = open {
                if fence.closes(line) {
                    open = nil
                    continue
                }
                let trimmed = fence.body(line).trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { out.append(trimmed) }
            } else if let fence = MarkdownFence(opening: line) {
                open = fence
            } else {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { out.append(trimmed) }
            }
        }
        return out.joined(separator: " ")
    }

    /// Single/two-line list preview: strips fenced code-block delimiter lines before flattening newlines (`#6460`),
    /// parses inline Markdown (`**bold**`, `*italic*`, `` `code` ``), and strips every `.link` attribute so tapping a
    /// row never opens an external link (`#5186`).
    public static func preview(_ s: String) -> AttributedString {
        let flat = stripFences(s)
        var out = attributed(flat, lineStart: false)
        for r in out.runs where r.link != nil { out[r.range].link = nil }
        return out
    }

    /// `# Title` → `Title`.
    static func headingRest(_ line: Substring) -> Substring? {
        let hashes = line.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count) else { return nil }
        let after = line.dropFirst(hashes.count)
        let space = after.prefix { $0 == " " || $0 == "\t" }
        guard !space.isEmpty else { return nil }
        return after.dropFirst(space.count)
    }

    /// `  - item` → (`  `, `item`).
    static func bulletRest(_ line: Substring) -> (String, Substring)? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }
        let after = line.dropFirst(indent.count)
        guard let mark = after.first, "-*+".contains(mark) else { return nil }
        let rest = after.dropFirst()
        let space = rest.prefix { $0 == " " || $0 == "\t" }
        guard !space.isEmpty else { return nil }
        return (String(indent), rest.dropFirst(space.count))
    }
}

/// Default collapse rules for the `Mentions` section on the Rooms list (#5219): keep urgent items first, show at most
/// `defaultVisible` (3) rows until expanded, and report how many remain hidden.
public enum RoomMentionsLimit {
    public static let defaultVisible = 3

    /// Stably places urgent items before non-urgent items while preserving relative order within each bucket.
    public static func ordered<T>(_ items: [T], isUrgent: (T) -> Bool) -> [T] {
        items.filter(isUrgent) + items.filter { !isUrgent($0) }
    }

    /// Returns the rows to render and the hidden count (`0` when expanded or `items.count <= limit`).
    public static func slice<T>(_ items: [T], expanded: Bool, limit: Int = defaultVisible) -> (shown: [T], hidden: Int) {
        guard !expanded, items.count > limit else { return (items, 0) }
        return (Array(items.prefix(limit)), items.count - limit)
    }
}

/// A message's text in stretches, its fenced code blocks (`MarkdownFence`, CommonMark `` ``` `` / `~~~`, `#6411`) and
/// pipe tables (user `#191`) apart: inside a fenced block neither pipe tables nor `@mention`/`#ref`/inline Markdown are
/// parsed; an unclosed fence runs to the end; inline `` ```ls``` `` is not a fence. Outside fences, a line holding `|`
/// whose next line is a separator (`|---|:--:|`) starts a table, and every line after it holding `|` is a row of it.
public enum RoomTable {
    public enum Stretch: Equatable, Sendable {
        case text(String)
        case table(header: [String], rows: [[String]])
        case code(language: String?, text: String)
    }

    public static func stretches(_ text: String) -> [Stretch] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var out: [Stretch] = []
        var plain: [String] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if let fence = MarkdownFence(opening: line) {
                while plain.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { plain.removeLast() }
                if !plain.isEmpty { out.append(.text(plain.joined(separator: "\n"))); plain = [] }
                var body: [String] = []
                i += 1
                while i < lines.count, !fence.closes(lines[i]) {
                    body.append(fence.body(lines[i]))
                    i += 1
                }
                if i < lines.count { i += 1 } // consume closing fence
                while body.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { body.removeLast() }
                out.append(.code(language: fence.language, text: body.joined(separator: "\n")))
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).isEmpty { i += 1 }
                continue
            }
            if line.contains("|"), i + 1 < lines.count, isSeparator(lines[i + 1]) {
                if !plain.isEmpty { out.append(.text(plain.joined(separator: "\n"))); plain = [] }
                let header = cells(line)
                var rows: [[String]] = []
                i += 2
                while i < lines.count, lines[i].contains("|") { rows.append(cells(lines[i])); i += 1 }
                out.append(.table(header: header, rows: rows))
                continue
            }
            plain.append(line)
            i += 1
        }
        if !plain.isEmpty { out.append(.text(plain.joined(separator: "\n"))) }
        return out
    }

    /// `|---|:--:|`, `--- | ---`; not a bare `---` (a rule).
    static func isSeparator(_ line: String) -> Bool {
        guard line.contains("|"), line.contains("-") else { return false }
        let row = cells(line)
        return !row.isEmpty && row.allSatisfy { cell in
            var c = Substring(cell)
            if c.hasPrefix(":") { c = c.dropFirst() }
            if c.hasSuffix(":") { c = c.dropLast() }
            return !c.isEmpty && c.allSatisfy { $0 == "-" }
        }
    }

    static func cells(_ line: String) -> [String] {
        var row = line.trimmingCharacters(in: .whitespaces)
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|") { row.removeLast() }
        return row.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
