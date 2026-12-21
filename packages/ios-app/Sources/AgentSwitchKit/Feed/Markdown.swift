import Foundation

/// One block of model output. Agents write Markdown; the phone shows it by blocks, with
/// Foundation's inline parser (bold, italics, code, links) inside each. Images are never loaded: only their alt text.
public enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    /// Single line breaks are kept: model output uses them on purpose.
    case paragraph(String)
    case listItem(depth: Int, ordinal: Int?, text: String)
    case quote(String)
    case code(language: String?, text: String)
    case table(header: [String], rows: [[String]])
    case rule
}

public enum Markdown {
    /// The blocks of `source`: line based, the subset models write (ATX headings, `-`/`*`/`+` and `1.`/`1)` lists
    /// nested by indentation, fenced code, `>` quotes, pipe tables with a separator row, rules, paragraphs).
    public static func blocks(_ source: String) -> [MarkdownBlock] {
        var parser = BlockParser(lines: source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n"))
        return parser.parse()
    }

    /// Blocks of a stored text as the phone shows it: the sealer's legend cut off, ciphertexts as locks.
    public static func readableBlocks(_ source: String) -> [MarkdownBlock] {
        blocks(MessageDisplay.readable(source))
    }

    /// Inline Markdown of one block; the text as is when it does not parse. Only http(s) links stay links: a model
    /// could otherwise put this app's own `agentswitch://pair` link (or any other scheme) behind friendly text.
    /// `keeping`: other links kept than the web's — a Markdown file's to another beside it (MarkdownFile, user #1764).
    public static func inline(_ text: String, keeping: ((URL) -> Bool)? = nil) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        let marks = tildeMarks(for: text)
        let source = cjkEmphasis(marks.map { singleTildes(text, marks: $0) } ?? text)
        var out = (try? AttributedString(markdown: source, options: options)) ?? AttributedString(text)
        if let marks { out = tildesBack(out, marks: marks) }
        for run in out.runs {
            if let link = run.link, !isWebLink(link), !(keeping?(link) ?? false) { out[run.range].link = nil }
        }
        out = relinked(out)
        if source != text {
            while let space = out.range(of: zeroWidthSpace) { out.removeSubrange(space) }
        }
        return out
    }

    /// The stand-ins for a lone `~` while a text is parsed (`singleTildes`): `inLink` in a link's address written out
    /// (`[x](…)`), `word` everywhere else — so an address found in the words, which a `word` one can only be part of, is
    /// told from one written out, and loses a `~` at its end as an address in the words does (review #1826).
    public struct TildeMarks: Sendable {
        public let inLink: Character, word: Character
    }

    /// A lone `~` as it is (lead #1778): `~/a 和 ~/b` is two paths, not struck through between them — only `~~x~~` is.
    /// Each `~` alone, outside code spans and `<…>` addresses (shown as written anyway), stands in as one of `marks`
    /// while the text is parsed — not escaped: a backslash stays in a bare address (review #1820) — and is a `~` again
    /// after (`tildesBack`), in the words and in the links.
    static func singleTildes(_ text: String, marks: TildeMarks) -> String {
        guard text.contains("~") else { return text }
        let chars = Array(text)
        var out = ""
        var i = 0
        /// Inside a link's address written out (`](…)`): how many brackets are open in it; `begun`, past the space
        /// before it (`]( https://…)`, review #1842); `angled`, one in `<…>` (`](<a b>)`), which runs to its `>`.
        var inLink: Int?
        var begun = false, angled = false
        func run(_ c: Character, from j: Int) -> Int { var k = j; while k < chars.count, chars[k] == c { k += 1 }; return k - j }
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count {
                out.append(c); out.append(chars[i + 1]); i += 2
            } else if c == "`" {
                // A code span: through the next run of as many backticks; none, the backticks are text.
                let n = run("`", from: i)
                var j = i + n, end: Int?
                while j < chars.count {
                    if chars[j] == "`" { let m = run("`", from: j); if m == n { end = j + m; break }; j += m } else { j += 1 }
                }
                let stop = end ?? i + n
                out.append(contentsOf: chars[i..<stop]); i = stop
            } else if c == "<", inLink == nil, let end = autolinkEnd(chars, from: i) {
                // `<https://…/~u>`, `<a~b@example.com>`: taken whole by the parser, a `~` in it never a strike's.
                out.append(contentsOf: chars[i...end]); i = end + 1
            } else if c == "~" {
                let n = run("~", from: i)
                if n == 1 { out.append(inLink == nil ? marks.word : marks.inLink) } else { out += String(repeating: "~", count: n) }
                if inLink != nil { begun = true }
                i += n
            } else {
                if angled {
                    if c == ">" { angled = false; inLink = nil }
                } else if let open = inLink {
                    if c.isWhitespace && !begun {
                        // The space before the address is not its end.
                    } else if c == "<" && !begun {
                        angled = true
                    } else if c == "(" { inLink = open + 1 } else if c == ")" { inLink = open == 0 ? nil : open - 1 } else if c.isWhitespace && open == 0 { inLink = nil }
                    if !c.isWhitespace { begun = true }
                } else if c == "]", i + 1 < chars.count, chars[i + 1] == "(" {
                    out.append("]("); i += 2; inLink = 0; begun = false; continue
                }
                out.append(c); i += 1
            }
        }
        return out
    }

    /// Where a `<…>` address that starts at `start` ends (its `>`): a scheme's (`<https://…>`) or an email's, as
    /// CommonMark takes them; nil where it is not one.
    static func autolinkEnd(_ chars: [Character], from start: Int) -> Int? {
        var j = start + 1
        while j < chars.count, chars[j] != ">" {
            if chars[j] == "<" || chars[j].isWhitespace || chars[j].asciiValue.map({ $0 < 0x20 }) ?? false { return nil }
            j += 1
        }
        guard j < chars.count else { return nil }
        let inside = String(chars[(start + 1)..<j])
        let range = NSRange(inside.startIndex..., in: inside)
        return autolinkScheme.firstMatch(in: inside, range: range) != nil || autolinkEmail.firstMatch(in: inside, range: range) != nil ? j : nil
    }

    private static let autolinkScheme = try! NSRegularExpression(pattern: #"^[A-Za-z][A-Za-z0-9+.\-]{1,31}:[^<>\x00-\x20]*$"#)
    private static let autolinkEmail = try! NSRegularExpression(
        pattern: #"^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~\-]+@[A-Za-z0-9](?:[A-Za-z0-9\-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9\-]{0,61}[A-Za-z0-9])?)*$"#)

    /// Two private-use characters `text` has in no form — as themselves, percent-encoded, or as an HTML entity, leading
    /// zeros and all (review #1817, #1826: one the text has would come out a `~` too); nil where too few are free.
    static func tildeMarks(for text: String) -> TildeMarks? {
        guard text.contains("~") else { return nil }
        let lower = text.lowercased()
        var named = Set<Int>()
        for m in entity.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let r = Range(m.range(at: 1), in: text), let v = Int(text[r], radix: 16) { named.insert(v) }
            if let r = Range(m.range(at: 2), in: text), let v = Int(text[r]) { named.insert(v) }
        }
        var free: [Character] = []
        for value in 0xE000...0xE0FF where free.count < 2 {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let c = Character(scalar)
            let encoded = String(c).addingPercentEncoding(withAllowedCharacters: .alphanumerics)?.lowercased() ?? ""
            if text.contains(c) || lower.contains(encoded) || named.contains(value) { continue }
            free.append(c)
        }
        return free.count == 2 ? TildeMarks(inLink: free[0], word: free[1]) : nil
    }

    /// `&#x0E000;`, `&#057344;`: a character named by its number.
    private static let entity = try! NSRegularExpression(pattern: #"&#(?:[xX]0*([0-9A-Fa-f]{1,8})|0*([0-9]{1,10}));"#)

    /// The stand-ins for a lone `~` (`singleTildes`) made `~` again: in the words, keeping their look, and in the
    /// links' addresses. An address found in the words loses a `~` at its end, and what prose puts after one, as
    /// `LinkText.trimmed` takes them off (review #1826); one written out (`[…](…x~)`, `<…x~>`) keeps it.
    static func tildesBack(_ input: AttributedString, marks: TildeMarks) -> AttributedString {
        var out = input
        let encoded = [marks.inLink, marks.word].map { String($0).addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
        let trailing: Set<Character> = [".", ",", ";", ":", "!", "?", "'", "*", "_", "~", marks.word]
        for run in out.runs.reversed() {
            guard let link = run.link else { continue }
            var address = link.absoluteString
            var range = run.range
            // A `~` of the words at the end of an address found in them: neither the address's nor linked.
            let text = Array(out[range].characters)
            var keep = text.count
            while keep > 0, trailing.contains(text[keep - 1]) { keep -= 1 }
            if keep > 0, keep < text.count, text[keep...].contains(marks.word) {
                var tail = ""
                for c in text[keep...] { tail += c == marks.word ? encoded[1] : String(c) }
                if let cut = address.range(of: tail, options: [.anchored, .backwards, .caseInsensitive]) {
                    address.removeSubrange(cut)
                    let at = out.characters.index(range.lowerBound, offsetBy: keep)
                    out[at..<range.upperBound].link = nil
                    range = range.lowerBound..<at
                }
            }
            for form in encoded + encoded.map({ $0.lowercased() }) + [String(marks.inLink), String(marks.word)] {
                address = address.replacingOccurrences(of: form, with: "~")
            }
            if address != link.absoluteString { out[range].link = URL(string: address) }
        }
        // The words, a run at a time with its look (review #1841: a stand-in at a time read the text again from its start).
        guard out.characters.contains(where: { $0 == marks.inLink || $0 == marks.word }) else { return out }
        var words = AttributedString()
        for run in out.runs {
            let text = String(out[run.range].characters.map { $0 == marks.inLink || $0 == marks.word ? "~" : $0 })
            words += AttributedString(text, attributes: run.attributes)
        }
        return words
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

    public static func isWebLink(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }

    /// Addresses written out, linked where they stand (2026-10-03, user: 手机上现在点击和复制链接还是费劲). Foundation's
    /// parser links a bare address up to the next space, and Chinese text has none after it: `https://example.com/a。然后`
    /// came out as one link to an address nobody wrote, the next address inside it. Such a link is cut at the first
    /// character that is not an address's and what follows is read again. An address in backticks is a link too.
    static func relinked(_ input: AttributedString) -> AttributedString {
        var out = input
        let runs = out.runs.map { (range: $0.range, linked: $0.link != nil, code: $0.inlinePresentationIntent?.contains(.code) == true) }
        for run in runs {
            let text = String(out[run.range].characters)
            let written = LinkText.schemeStart(in: Array(text)) == 0
            if run.linked {
                // `[说明](https://…)` is as its writer made it; only an address standing as its own text is read again.
                guard written, text.contains(where: { !LinkText.inAddress($0) }) else { continue }
                out[run.range].link = nil
            } else {
                guard run.code, written, LinkText.webAddresses(in: text).first?.address == text else { continue }
            }
            for found in LinkText.webAddresses(in: text) {
                let lower = out.characters.index(run.range.lowerBound, offsetBy: text.distance(from: text.startIndex, to: found.range.lowerBound))
                let upper = out.characters.index(lower, offsetBy: found.address.count)
                out[lower..<upper].link = URL(string: found.address)
            }
        }
        return out
    }

    /// The web addresses in a text as the phone shows it, in the order they stand, each once: what a long press on it
    /// offers to open or copy. Those in code are read too (a command's address is as good to open).
    public static func links(in source: String, limit: Int = 6) -> [TappedLink] {
        var out: [TappedLink] = []
        func add(_ address: String) {
            guard let link = TappedLink(address: address), case .web = link, !out.contains(link) else { return }
            out.append(link)
        }
        func read(_ text: String) { for run in inline(text).runs { if let link = run.link { add(link.absoluteString) } } }
        for block in readableBlocks(source) {
            switch block {
            case .heading(_, let text), .paragraph(let text), .quote(let text), .listItem(_, _, let text): read(text)
            case .code(_, let text): for found in LinkText.webAddresses(in: text) { add(found.address) }
            case .table(let header, let rows): for cell in header + rows.flatMap({ $0 }) { read(cell) }
            case .rule: break
            }
        }
        return Array(out.prefix(limit))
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

    private static func flat(_ block: MarkdownBlock) -> AttributedString {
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

private struct BlockParser {
    let lines: [String]
    private var i = 0
    private var out: [MarkdownBlock] = []
    private var paragraph: [String] = []
    /// The open list item: its depth, ordinal, text lines and the column its marker starts at.
    private var item: (depth: Int, ordinal: Int?, lines: [String], indent: Int)?
    /// Marker columns of the enclosing list items, outermost first.
    private var listIndents: [Int] = []

    init(lines: [String]) { self.lines = lines }

    mutating func parse() -> [MarkdownBlock] {
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = MarkdownFence(opening: line) { fence(open); continue }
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

    /// A fenced block (MarkdownFence): to a bare fence of the same mark and at least its length, or to the end.
    private mutating func fence(_ open: MarkdownFence) {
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
    private static let separatorCell = try! NSRegularExpression(pattern: "^:?-{3,}:?$")

    private static func heading(_ trimmed: String) -> MarkdownBlock? {
        guard let m = headingPattern.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let hashes = Range(m.range(at: 1), in: trimmed), let text = Range(m.range(at: 2), in: trimmed) else { return nil }
        return .heading(level: trimmed[hashes].count, text: String(trimmed[text]))
    }

    private static func isRule(_ trimmed: String) -> Bool {
        let chars = trimmed.filter { !$0.isWhitespace }
        guard let first = chars.first, "-*_".contains(first), chars.count >= 3 else { return false }
        return chars.allSatisfy { $0 == first }
    }

    private static func isTableSeparator(_ line: String) -> Bool {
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
