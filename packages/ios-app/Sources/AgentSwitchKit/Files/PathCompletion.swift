import Foundation

// zsh-like completion of a folder path as it is typed (path-completion/brief.md, user #310): the text split into the
// folder already written and the word being completed, the folder the Mac is asked for (`GET /files`), its folders
// matched in zsh's order, and what accepting one writes. The same rules on the Mac, the web page and Android.

public enum PathCompletion {
    /// What is typed, split: `dir` is written before an accepted name, `word` is matched, `listed` is the folder asked for.
    public struct Split: Equatable, Sendable {
        public let dir: String
        public let word: String
        public let listed: String
        public init(dir: String, word: String, listed: String) { self.dir = dir; self.word = word; self.listed = listed }

        /// Hidden folders are asked for only when the word starts with `.`.
        public var hidden: Bool { word.hasPrefix(".") }
    }

    /// One folder offered, and where the word matched it (the part drawn in full ink).
    public struct Candidate: Equatable, Sendable, Identifiable {
        public let name: String
        public let hidden: Bool
        /// The matched part, as character offsets into `name`; nil when the word is empty.
        public let matched: Range<Int>?
        public var id: String { name }
        public init(name: String, hidden: Bool = false, matched: Range<Int>? = nil) {
            self.name = name
            self.hidden = hidden
            self.matched = matched
        }
    }

    /// What Tab does with the candidates (a hardware keyboard's; the phones accept by a tap).
    public enum Tab: Equatable, Sendable {
        /// The only candidate, accepted: `dir + name + "/"`.
        case accept(String)
        /// The candidates' common prefix, longer than the word: `dir + prefix`.
        case extend(String)
        /// Neither: each Tab writes the next candidate.
        case cycle
        /// Nothing to complete.
        case none
    }

    /// The text split as the brief says; nil where nothing is completed (`~user`).
    public static func split(_ text: String) -> Split? {
        let t = String(text.drop { $0 == " " || $0 == "\t" })
        if t == "~" { return Split(dir: "~/", word: "", listed: "~/") }
        guard let slash = t.lastIndex(of: "/") else {
            if t.hasPrefix("~") { return nil }
            return Split(dir: "~/", word: t, listed: "~/")
        }
        let dir = String(t[...slash])
        let word = String(t[t.index(after: slash)...])
        if dir.hasPrefix("/") || dir.hasPrefix("~/") { return Split(dir: dir, word: word, listed: dir) }
        if dir.hasPrefix("~") { return nil }
        return Split(dir: dir, word: word, listed: "~/" + dir)
    }

    /// The names that may be offered from a level: folders and links to folders, never a locked one; hidden ones only
    /// when asked for.
    public static func folders(_ entries: [MacFileEntry], hidden: Bool) -> [MacFileEntry] {
        entries.filter { $0.isFolder && !$0.locked && (hidden || !$0.hidden) }
    }

    /// The folders that match `word`, in zsh's order: those starting with it as typed; else starting with it in any
    /// case; else containing it in any case. Sorted without regard to case.
    public static func match(_ entries: [MacFileEntry], word: String) -> [Candidate] {
        let sorted = entries.sorted { a, b in
            let c = a.name.caseInsensitiveCompare(b.name)
            return c == .orderedSame ? a.name < b.name : c == .orderedAscending
        }
        let n = word.count
        if word.isEmpty { return sorted.map { Candidate(name: $0.name, hidden: $0.hidden) } }
        let exact = sorted.filter { $0.name.hasPrefix(word) }
        if !exact.isEmpty { return exact.map { Candidate(name: $0.name, hidden: $0.hidden, matched: 0..<n) } }
        let folded = sorted.filter { $0.name.lowercased().hasPrefix(word.lowercased()) }
        if !folded.isEmpty { return folded.map { Candidate(name: $0.name, hidden: $0.hidden, matched: 0..<n) } }
        return sorted.compactMap { e in
            guard let r = e.name.range(of: word, options: .caseInsensitive) else { return nil }
            let start = e.name.distance(from: e.name.startIndex, to: r.lowerBound)
            return Candidate(name: e.name, hidden: e.hidden, matched: start..<(start + e.name.distance(from: r.lowerBound, to: r.upperBound)))
        }
    }

    /// The longest prefix every name shares, compared without regard to case, in the first name's casing.
    public static func commonPrefix(_ names: [String]) -> String {
        guard var prefix = names.first.map(Array.init) else { return "" }
        for name in names.dropFirst() {
            let other = Array(name)
            var i = 0
            while i < prefix.count, i < other.count, String(prefix[i]).lowercased() == String(other[i]).lowercased() { i += 1 }
            prefix = Array(prefix[..<i])
        }
        return String(prefix)
    }

    /// What accepting `name` writes: the folder, the name and a `/`, so the next level is offered.
    public static func accept(_ name: String, in split: Split) -> String { split.dir + name + "/" }

    /// What a Tab writes for these candidates.
    public static func tab(_ split: Split, _ candidates: [Candidate]) -> Tab {
        if candidates.isEmpty { return .none }
        if candidates.count == 1 { return .accept(accept(candidates[0].name, in: split)) }
        let prefix = commonPrefix(candidates.map(\.name))
        // Only a prefix the word grows into: one from a "containing" match need not start with it.
        if prefix.count > split.word.count, prefix.lowercased().hasPrefix(split.word.lowercased()) { return .extend(split.dir + prefix) }
        return .cycle
    }
}
