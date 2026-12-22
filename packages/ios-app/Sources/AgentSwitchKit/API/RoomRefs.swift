import Foundation

/// A message named by its number in another's words (`#1572`, lead #1582: 消息里的编号找不到，要做成超链接): a link a
/// tap follows to it. Only a `#` standing alone: not after a letter, a digit, `/`, `&` or `_` (`C#`, an address's
/// `/#123`, HTML's `&#123;`, `foo_#1`), the digits not followed by a letter or a digit — Latin ones: Chinese is written
/// right against it (`见#12里说的`); at most 9 of them, not starting with 0 (`#0`, `#012`); not in code (`inline`, a ```
/// block); only a number the room has (lead #1586); not an agent's prompt's `[Image #4]` or `[Pasted text #1 +12 lines]`,
/// nor a file's `[File #1]`.
public enum RoomRefs {
    /// The links' own scheme: the page's open-URL action takes them, nothing outside it does.
    public static let scheme = "roommsg"

    public static func url(_ seq: Int) -> URL { URL(string: "\(scheme):\(seq)")! }

    /// The number a link of this kind is to; nil for any other link.
    public static func seq(from url: URL) -> Int? {
        guard url.scheme == scheme, let n = Int(url.absoluteString.dropFirst(scheme.count + 1)), n > 0 else { return nil }
        return n
    }

    /// What numbers a room has: up to its last, those it is known to have deleted or cleared left out.
    public struct Known: Equatable, Sendable {
        public var last: Int
        public var deleted: Set<Int>
        /// The last one cleared (Clear Messages); nil: none.
        public var cleared: Int?

        public init(last: Int, deleted: Set<Int> = [], cleared: Int? = nil) {
            self.cleared = cleared
            self.last = last
            self.deleted = deleted
        }

        public func has(_ seq: Int) -> Bool { seq >= 1 && seq <= last && !deleted.contains(seq) && !RoomClear.gone(seq, cleared) }
    }

    /// The numbers written alone in `text` — where each stands, and which.
    public static func refs(in text: String) -> [(range: Range<String.Index>, seq: Int)] {
        var out: [(Range<String.Index>, Int)] = []
        var i = text.startIndex
        var before: Character?
        while i < text.endIndex {
            let c = text[i]
            if c == "#", !(before.map { latin($0) || "/&_".contains($0) } ?? false) {
                let digits = text.index(after: i)
                var j = digits
                while j < text.endIndex, let d = text[j].wholeNumberValue, d < 10, text[j].isASCII { j = text.index(after: j) }
                let after = j < text.endIndex ? text[j] : nil
                if j > digits, text[digits] != "0", text.distance(from: digits, to: j) <= 9, !(after.map(latin) ?? false), let n = Int(text[digits..<j]),
                   !placeholder(text, hash: i, end: j) {
                    out.append((i..<j, n))
                    before = text[text.index(before: j)]
                    i = j
                    continue
                }
            }
            before = c
            i = text.index(after: i)
        }
        return out
    }

    private static func latin(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }

    /// A number of what was pasted into an agent's prompt, not a message's (helper #1718, lead #1720): `[Image #4]`,
    /// `[Pasted text #1 +12 lines]` — exactly so, case and all, both sides there. A file's too (user #3222, lead #3223):
    /// the terminal's `[File #1]`, and a room's `[File 周报.pdf #2]` (a second of that name), the `[File ` on the line.
    private static func placeholder(_ text: String, hash: String.Index, end: String.Index) -> Bool {
        let head = text[..<hash], tail = text[end...]
        if head.hasSuffix("[Image "), tail.hasPrefix("]") { return true }
        if tail.hasPrefix("]") {
            // Back to the `[` it is in: no further than a `]` or the line's start, so a long line is not walked
            // again for each number in it (review #3235).
            var k = hash
            while k > text.startIndex {
                k = text.index(before: k)
                let c = text[k]
                if c == "[" { if text[k...].hasPrefix("[File ") { return true }; break }
                if c == "]" || c.isNewline { break }
            }
        }
        guard head.hasSuffix("[Pasted text "), tail.hasPrefix(" +") else { return false }
        let count = tail.dropFirst(2).prefix { $0.isASCII && $0.isNumber }
        return !count.isEmpty && tail.dropFirst(2 + count.count).hasPrefix(" lines]")
    }

    /// `text` in stretches of whole lines, each in a ``` block or not; `fenced`: whether the first line is in one, and
    /// after, whether the next would be. The stretches together are `text` as it was.
    public static func stretches(_ text: String, fenced: inout Bool) -> [(text: String, code: Bool)] {
        var groups: [(lines: [Substring], code: Bool)] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let fence = line.drop { $0 == " " || $0 == "\t" }.hasPrefix("```")
            // A fence line is the block's, opening or closing it.
            let code = fenced || fence
            if fence { fenced.toggle() }
            if let last = groups.last, last.code == code { groups[groups.count - 1].lines.append(line) } else { groups.append(([line], code)) }
        }
        return groups.enumerated().map { i, g in (g.lines.joined(separator: "\n") + (i < groups.count - 1 ? "\n" : ""), g.code) }
    }

    /// The numbers alone in `run` linked, where they are not code and not a link already, and the room has them.
    public static func linked(_ run: AttributedString, known: Known) -> AttributedString {
        var out = run
        let plain = String(run.characters)
        for ref in refs(in: plain) where known.has(ref.seq) {
            let lower = plain.distance(from: plain.startIndex, to: ref.range.lowerBound)
            let count = plain.distance(from: ref.range.lowerBound, to: ref.range.upperBound)
            let start = out.characters.index(out.startIndex, offsetBy: lower)
            let end = out.characters.index(start, offsetBy: count)
            let range = start..<end
            guard !out[range].runs.contains(where: { $0.link != nil || $0.inlinePresentationIntent?.contains(.code) == true }) else { continue }
            out[range].link = url(ref.seq)
        }
        return out
    }
}
