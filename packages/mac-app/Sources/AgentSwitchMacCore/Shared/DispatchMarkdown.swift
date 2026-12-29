import Foundation

// Model output as Markdown blocks, ported from the iPhone Kit (Feed/Markdown.swift): results and answers on the Dispatch
// page are laid out as Markdown (docs/dispatch-v0.md §2).

/// One block of model output. Executors and the router write Markdown; the page shows it by blocks, with Foundation's
/// inline parser (bold, italics, code, links) inside each. Images are never loaded: only their alt text.
public enum DispatchMarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    /// Single line breaks are kept: model output uses them on purpose.
    case paragraph(String)
    case listItem(depth: Int, ordinal: Int?, text: String)
    case quote(String)
    case code(language: String?, text: String)
    case table(header: [String], rows: [[String]])
    case rule
}

public enum DispatchMarkdown {
    /// The blocks of `source`: line based, the subset models write (ATX headings, `-`/`*`/`+` and `1.`/`1)` lists
    /// nested by indentation, fenced code, `>` quotes, pipe tables with a separator row, rules, paragraphs).
    public static func blocks(_ source: String) -> [DispatchMarkdownBlock] {
        var parser = DispatchBlockParser(lines: source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n"))
        return parser.parse()
    }

    /// Blocks of a stored text as the page shows it: the sealer's legend cut off, ciphertexts as locks.
    public static func readableBlocks(_ source: String) -> [DispatchMarkdownBlock] {
        blocks(DispatchMessageDisplay.readable(source))
    }

    /// Inline Markdown of one block; the text as is when it does not parse. Only http(s) links stay links: a model
    /// could otherwise put this app's own `agentswitch://pair` link (or any other scheme) behind friendly text.
    /// `base`: the folder of the Markdown file shown (user #1764) — a link to another Markdown file beside it, by its
    /// place (`other.md`, `../docs/a.md#part`), stays, as that file's file URL; one to a file any other way (`/abs/z.md`,
    /// `file://…`, `//host/…`) leads to `refusedLink` (lead #1809).
    public static func inline(_ text: String, base: URL? = nil) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        var out = chineseMarkdown(text, options: options) ?? AttributedString(text)
        for run in out.runs {
            guard let link = run.link, !isWebLink(link) else { continue }
            out[run.range].link = base.flatMap { fileLink(link, from: $0) }
        }
        return out
    }

    /// Single-line inline Markdown preview for list rows (mentions, room summaries, topic previews): strips fenced code
    /// delimiter lines first (`stripFenceLines`, #6460), flattens line breaks, closes dangling inline code/bold
    /// delimiters on truncated (`…`) strings, parses inline emphasis/code, and strips all `.link` attributes so clicking
    /// the row never opens an external URL (#5186, #5333).
    public static func preview(_ text: String) -> AttributedString {
        var flat = stripFenceLines(text)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if flat.hasSuffix("…") {
            if flat.components(separatedBy: "`").count % 2 == 0 { flat += "`" }
            if flat.replacingOccurrences(of: "`[^`]*`", with: "", options: .regularExpression).components(separatedBy: "**").count % 2 == 0 { flat += "**" }
        }
        var out = inline(flat)
        for run in out.runs where run.link != nil {
            out[run.range].link = nil
        }
        return out
    }

    /// `markdown` with bold beside Chinese punctuation read as bold (`cjkEmphasis`), the zero-width spaces that took
    /// out again — unless the text had its own. A room's lines too (user #3826).
    public static func chineseMarkdown(_ text: String, options: AttributedString.MarkdownParsingOptions) -> AttributedString? {
        let source = cjkEmphasis(text)
        guard var out = markdown(source, options: options) else { return nil }
        if source.contains(zeroWidthSpace), !text.contains(zeroWidthSpace) {
            while let space = out.range(of: zeroWidthSpace) { out.removeSubrange(space) }
        }
        return out
    }

    /// Inline Markdown where only `~~a~~` strikes through (lead #1778: `~/Downloads … host:~/agentswitch-relay` came
    /// out struck between the two). Each lone `~` is read as a stand-in (`loneTilde`: punctuation too, so emphasis
    /// around it reads as before, and nothing Markdown acts on), then put back as `~` in the words and in the links;
    /// nothing is worked out backwards from what came out struck (review #1805, #1806).
    public static func markdown(_ source: String, options: AttributedString.MarkdownParsingOptions) -> AttributedString? {
        guard source.contains("~"), !standInMet(source) else { return try? AttributedString(markdown: source, options: options) }
        guard let read = try? AttributedString(markdown: standIns(source), options: options) else { return nil }
        // Run by run, each as it was but its words and where it leads (indexes do not outlive a change: no replacing
        // in place).
        var out = AttributedString()
        for run in read.runs {
            let words = String(read[run.range].characters)
            var part = AttributedString(words.replacingOccurrences(of: String(loneTilde), with: "~"), attributes: run.attributes)
            if let link = run.link, link.absoluteString.contains(loneTildeInLink) {
                part.link = URL(string: link.absoluteString.replacingOccurrences(of: loneTildeInLink, with: "~")) ?? link
            }
            out.append(part)
        }
        return out
    }

    /// A stand-in for a lone `~` while parsing: Unicode punctuation (as `~` counts for emphasis), not one Markdown
    /// acts on, and not met in real text.
    static let loneTilde: Character = "\u{2E2E}"
    private static let loneTildeInLink = "%E2%B8%AE"

    /// The stand-in already in the text, written as itself, escaped in an address or as an entity (`&#x2E2E;`,
    /// `&#11822;`, leading zeros or not): the text is parsed as written, so that what was written is not turned into
    /// `~` (review #1817, #1848).
    static func standInMet(_ source: String) -> Bool {
        source.contains(loneTilde) || source.range(of: "%E2%B8%AE", options: .caseInsensitive) != nil
            || (source.contains("&#") && source.range(of: #"&#(?:[xX]0*2[eE]2[eE]|0*11822);"#, options: .regularExpression) != nil)
    }

    /// `source` with each `~` that has no `~` beside it as `loneTilde`. Not an escaped one (`\~`), one in a `<…>`
    /// autolink (an address with a stand-in in it would no longer be one), nor one in a written-out address
    /// (`https://…`, `www.…`, any case, to a space or a `<`; a link's place or words to its bracket): Foundation reads those as written, where the address
    /// ends included (`https://a.com/x~` leads to `https://a.com/x`), and strikes nothing there (review #1806, #1817).
    /// One pass.
    static func standIns(_ source: String) -> String {
        let chars = Array(source)
        var out = ""
        out.reserveCapacity(source.utf8.count)
        var i = 0
        var address = false
        // An address that is a link's place (`](https://…)`) or words (`[https://…]`) ends at the bracket closing
        // it; one written out on its own only at a space or a `<`.
        var closing: Character?
        var open = 0
        while i < chars.count {
            let c = chars[i]
            if address, closing == ")", c == "(" { open += 1 }
            if address, c == closing { if open == 0 { address = false } else { open -= 1 } }
            if c.isWhitespace || c == "<" { address = false }
            if !address, "hHwW".contains(c) {
                let ahead = String(chars[i..<min(chars.count, i + 8)]).lowercased()
                address = ahead.hasPrefix("http://") || ahead.hasPrefix("https://") || ahead.hasPrefix("www.")
                closing = i >= 2 && chars[i - 2] == "]" && chars[i - 1] == "(" ? ")" : i >= 1 && chars[i - 1] == "[" ? "]" : nil
                open = 0
            }
            if c == "\\", i + 1 < chars.count { out.append(c); out.append(chars[i + 1]); i += 2; continue }
            // An autolink: `<scheme:…>` or `<a@b>`, no space nor `<` in it (the search ends at either: one pass).
            if c == "<", let close = chars[(i + 1)...].firstIndex(where: { $0 == ">" || $0 == "<" || $0.isWhitespace }), chars[close] == ">",
               chars[(i + 1)..<close].contains(where: { $0 == ":" || $0 == "@" }) {
                out += String(chars[i...close])
                i = close + 1
                continue
            }
            let alone = c == "~" && !address && (i == 0 || chars[i - 1] != "~") && (i + 1 == chars.count || chars[i + 1] != "~")
            out.append(alone ? loneTilde : c)
            i += 1
        }
        return out
    }

    private static let zeroWidthSpace = "\u{200B}"
    /// `**未解决阻塞。**本次`: CommonMark does not close a `**` that follows punctuation and precedes a letter (or open
    /// one the other way round), which Chinese text does all the time. A zero-width space between the punctuation and
    /// the `**` makes it count (it is neither space nor punctuation); inline() takes it out again.
    /// Punctuation as CommonMark has it: Unicode's, and all of ASCII's — `$+<=>^`|~` are symbols to Unicode, and a
    /// backtick read as a letter put a space after `**`…`code`**` before `；` and broke a bold that was fine (user #3826).
    private static let closingAfterPunctuation = try! NSRegularExpression(pattern: #"([\p{P}$+<=>^`|~])(\*\*)(?=[^\s\p{P}$+<=>^`|~*])"#)
    private static let openingBeforePunctuation = try! NSRegularExpression(pattern: #"(?<=[^\s\p{P}$+<=>^`|~*])(\*\*)([\p{P}$+<=>^`|~])"#)

    static func cjkEmphasis(_ text: String) -> String {
        guard text.contains("**") else { return text }
        var out = text
        for (regex, template) in [(closingAfterPunctuation, "$1\u{200B}$2"), (openingBeforePunctuation, "$1\u{200B}$2")] {
            out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
        }
        return out
    }

    /// A link by place to a Markdown file, from the folder `base` (a file URL): that file's URL, its `#part` let go;
    /// nil for anything else (a scheme of its own, another kind of file, nothing after the place). By its place from
    /// there only (lead #1809): not from `/`, nor on a host (`//host/a.md`); and in that folder or one under it once
    /// laid out (lead #1871, as the iPhone: `sub/../c.md` is, `../c.md` is not). Its place read once (review #1798:
    /// `a%2520b.md` is the file named `a%20b.md`).
    public static func markdownFile(_ link: URL, from base: URL) -> URL? {
        let place = link.path
        guard link.scheme == nil, link.host == nil, !place.isEmpty, !place.hasPrefix("/"), MarkdownFile.named(place) else { return nil }
        let folder = (base.hasDirectoryPath ? base : base.appendingPathComponent("", isDirectory: true)).standardizedFileURL
        let target = URL(fileURLWithPath: place, relativeTo: folder).standardizedFileURL
        let inside = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        return target.path.hasPrefix(inside) ? target : nil
    }

    /// Where a link in a Markdown file shown leads that is not a web one: the Markdown file beside it
    /// (`markdownFile`); `refusedLink` for one to a file any other way — from `/`, `file://`, on a host — which is
    /// neither opened there nor handed to the system (lead #1809); nil (no link) for anything else.
    public static func fileLink(_ link: URL, from base: URL) -> URL? {
        if let file = markdownFile(link, from: base) { return file }
        let scheme = link.scheme?.lowercased()
        if scheme == "file" || (scheme == nil && (link.host != nil || link.path.hasPrefix("/") || link.absoluteString.hasPrefix("//"))) { return refusedLink }
        // By its place, out of the folder (`../c.md`): told about too (lead #1871).
        if scheme == nil, MarkdownFile.named(link.path) { return refusedLink }
        return nil
    }

    /// A link the page tells about rather than follows: "只能打开同一文件夹里的相对链接".
    public static let refusedLink = URL(string: "agentswitch-refused:link")!

    public static func isWebLink(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }

    /// One attributed text for a preview or an event line (a `Text` with a line limit): list markers, bold headings,
    /// monospaced code, table rows joined with " · ".
    public static func flattened(_ source: String) -> AttributedString {
        var out = AttributedString()
        for (i, block) in readableBlocks(source).enumerated() {
            if i > 0 { out.append(AttributedString("\n")) }
            out.append(flat(block))
        }
        return out
    }

    private static func flat(_ block: DispatchMarkdownBlock) -> AttributedString {
        switch block {
        case .heading(_, let text):
            var heading = inline(text)
            heading.inlinePresentationIntent = .stronglyEmphasized
            return heading
        case .paragraph(let text), .quote(let text):
            return inline(text)
        case .listItem(let depth, let ordinal, let text):
            var item = AttributedString(String(repeating: "  ", count: depth) + (ordinal.map { "\($0). " } ?? "• "))
            item.append(inline(text))
            return item
        case .code(_, let text):
            var code = AttributedString(text)
            code.inlinePresentationIntent = .code
            return code
        case .table(let header, let rows):
            var table = AttributedString()
            for (r, row) in ([header] + rows).enumerated() {
                if r > 0 { table.append(AttributedString("\n")) }
                for (c, cell) in row.enumerated() {
                    if c > 0 { table.append(AttributedString(" · ")) }
                    table.append(inline(cell))
                }
            }
            return table
        case .rule:
            return AttributedString("—")
        }
    }
}

struct DispatchBlockParser {
    let lines: [String]
    private var i = 0
    private var out: [DispatchMarkdownBlock] = []
    private var paragraph: [String] = []
    /// The open list item: its depth, ordinal, text lines and the column its marker starts at.
    private var item: (depth: Int, ordinal: Int?, lines: [String], indent: Int)?
    /// Marker columns of the enclosing list items, outermost first.
    private var listIndents: [Int] = []

    init(lines: [String]) { self.lines = lines }

    mutating func parse() -> [DispatchMarkdownBlock] {
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = DispatchFence(opening: line) { fence(open); continue }
            if trimmed.isEmpty { flush(); i += 1; continue }
            if let heading = Self.heading(trimmed) { endList(); out.append(heading); i += 1; continue }
            if Self.isRule(trimmed) { endList(); out.append(.rule); i += 1; continue }
            if trimmed.contains("|"), i + 1 < lines.count, Self.isTableSeparator(lines[i + 1]) { table(); continue }
            if trimmed.hasPrefix(">") { quote(); continue }
            if let marker = Self.listMarker(line) { startItem(marker); i += 1; continue }
            if let open = item, Self.indent(of: line) > open.indent {
                item?.lines.append(trimmed)
            } else {
                if item != nil { endList() }
                paragraph.append(trimmed)
            }
            i += 1
        }
        flush()
        return out
    }

    private mutating func flush() {
        if !paragraph.isEmpty { out.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
        if let open = item { out.append(.listItem(depth: open.depth, ordinal: open.ordinal, text: open.lines.joined(separator: "\n"))); item = nil }
    }

    private mutating func endList() {
        flush()
        listIndents = []
    }

    private mutating func startItem(_ marker: (indent: Int, ordinal: Int?, text: String)) {
        if !paragraph.isEmpty { endList() } else { flush() }
        while let last = listIndents.last, last > marker.indent { listIndents.removeLast() }
        if listIndents.last != marker.indent { listIndents.append(marker.indent) }
        item = (depth: listIndents.count - 1, ordinal: marker.ordinal, lines: [marker.text], indent: marker.indent)
    }

    /// A fenced block (DispatchFence): to a bare fence of the same mark and at least its length, or to the end.
    private mutating func fence(_ open: DispatchFence) {
        endList()
        var body: [String] = []
        i += 1
        while i < lines.count, !open.closes(lines[i]) {
            body.append(open.body(lines[i]))
            i += 1
        }
        i += 1   // the closing fence, or past the end
        while body.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { body.removeLast() }
        out.append(.code(language: open.language, text: body.joined(separator: "\n")))
    }

    private mutating func table() {
        endList()
        let header = Self.cells(lines[i])
        i += 2
        var rows: [[String]] = []
        while i < lines.count, lines[i].contains("|"), !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
            rows.append(Self.cells(lines[i]))
            i += 1
        }
        out.append(.table(header: header, rows: rows))
    }

    private mutating func quote() {
        endList()
        var body: [String] = []
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(">") else { break }
            let rest = trimmed.dropFirst()
            body.append(String(rest.hasPrefix(" ") ? rest.dropFirst() : rest))
            i += 1
        }
        out.append(.quote(body.joined(separator: "\n")))
    }

    // MARK: - line tests

    private static let headingPattern = try! NSRegularExpression(pattern: "^(#{1,6})\\s+(.*?)\\s*#*$")
    private static let listPattern = try! NSRegularExpression(pattern: "^([ \\t]*)([-*+]|(\\d{1,9})[.)])\\s+(.*)$")
    /// One dash or more, as GitHub takes it (`:--:`, `-`): models write them short (user #191).
    private static let separatorCell = try! NSRegularExpression(pattern: "^:?-+:?$")

    private static func heading(_ trimmed: String) -> DispatchMarkdownBlock? {
        guard let m = headingPattern.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let hashes = Range(m.range(at: 1), in: trimmed), let text = Range(m.range(at: 2), in: trimmed) else { return nil }
        return .heading(level: trimmed[hashes].count, text: String(trimmed[text]))
    }

    private static func isRule(_ trimmed: String) -> Bool {
        let chars = trimmed.filter { !$0.isWhitespace }
        guard let first = chars.first, "-*_".contains(first), chars.count >= 3 else { return false }
        return chars.allSatisfy { $0 == first }
    }

    static func isTableSeparator(_ line: String) -> Bool {
        let cells = cells(line)
        return !cells.isEmpty && cells.allSatisfy { separatorCell.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
    }

    private static func cells(_ line: String) -> [String] {
        var row = line.trimmingCharacters(in: .whitespaces)
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|") { row.removeLast() }
        return row.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func listMarker(_ line: String) -> (indent: Int, ordinal: Int?, text: String)? {
        guard let m = listPattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let lead = Range(m.range(at: 1), in: line), let text = Range(m.range(at: 4), in: line) else { return nil }
        let ordinal = Range(m.range(at: 3), in: line).flatMap { Int(line[$0]) }
        return (indent: indent(of: String(line[lead])), ordinal: ordinal, text: String(line[text]))
    }

    /// Leading columns, a tab counting as four.
    private static func indent(of line: String) -> Int {
        var n = 0
        for ch in line {
            if ch == " " { n += 1 } else if ch == "\t" { n += 4 } else { break }
        }
        return n
    }
}

/// A Markdown file shown as it reads (user #1764: 打开 md 文件时显示渲染后的效果), with its source a switch away.
public enum MarkdownFile {
    /// Past this the source is shown, not laid out (lead #1765: 免得卡住).
    public static let renderLimit: Int64 = 1_048_576
    /// What of a larger one's source is shown.
    public static let sourceLimit = 256 * 1024

    /// `.md` or `.markdown`, any case.
    public static func named(_ name: String) -> Bool {
        ["md", "markdown"].contains((name as NSString).pathExtension.lowercased())
    }

    /// Bytes as text: UTF-8 (a character cut at the end let go), else Latin-1; nil for none.
    public static func text(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8) { return s }
        for cut in 1...3 where data.count > cut {
            if let s = String(data: data.dropLast(cut), encoding: .utf8) { return s }
        }
        return String(data: data, encoding: .isoLatin1)
    }

    /// What of a file `size` long is read: whole up to `renderLimit`, the start of a larger one.
    public static func readLimit(_ size: Int64) -> Int { size > renderLimit ? sourceLimit : Int(renderLimit) }

    /// What a file read for its preview came to: its text, its whole size, or why there is none.
    public struct Read: Equatable, Sendable {
        public var text: String?
        public var size: Int64
        public var problem: String?
        public init(text: String? = nil, size: Int64 = 0, problem: String? = nil) { self.text = text; self.size = size; self.problem = problem }
    }

    /// This Mac's file, as opened (a link followed): its size the opened file's (review #1800: a link's own was 42),
    /// a regular file only, read up to `readLimit`.
    public static func read(_ url: URL) -> Read {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Read(problem: "读不到这个文件") }
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return Read(problem: "读不到这个文件") }
        guard info.st_mode & S_IFMT == S_IFREG else { return Read(problem: "这不是一个普通文件") }
        let size = Int64(info.st_size)
        guard let data = try? handle.read(upToCount: readLimit(size)) ?? Data() else { return Read(size: size, problem: "读不到这个文件") }
        guard let text = text(data) else { return Read(size: size, problem: "这个文件不是文本") }
        return Read(text: text, size: size)
    }

    /// The start of another node's file as `/files/content` gave it for `Range: bytes=0-…`: whole up to `renderLimit`,
    /// else its start; `size` the whole one as the service says (`Content-Range`), the bytes come when it says none.
    public static func read(_ data: Data, size said: Int64?) -> Read {
        let size = said ?? Int64(data.count)
        let start = data.prefix(readLimit(size))
        guard let text = text(Data(start)) else { return Read(size: size, problem: "这个文件不是文本") }
        return Read(text: text, size: size)
    }
}
