import Foundation

/// A folder path completed the way zsh does it (2026-12-10, user #310: 任何需要输入路径的地方都应该加上zsh级别的目录补全和
/// 提示; docs/files-v0.md §15). The pure part: what is typed split into the folder to list and the word being completed,
/// the folders that match it, and what Tab writes. The folders come from the node's own `GET /files`.
public enum PathCompletion {
    /// What is typed, split at its last `/`.
    public struct Split: Equatable, Sendable {
        /// Kept in the field as it is: everything up to and with the last `/` (`~/` where nothing was).
        public let head: String
        /// The folder listed for it, as the service takes it (`/…`, `~` or `~/…`).
        public let folder: String
        /// The word being completed.
        public let word: String
    }

    /// `~/Desktop/Pro` → head `~/Desktop/`, folder `~/Desktop/`, word `Pro`. `Des` and `~` → the home folder, written
    /// `~/` before what is taken; a relative `a/b` is under the home folder too.
    public static func split(_ typed: String) -> Split {
        let text = String(typed.drop(while: { $0 == " " }))
        if text == "~" { return Split(head: "~/", folder: "~", word: "") }
        guard let slash = text.lastIndex(of: "/") else {
            return Split(head: "~/", folder: "~", word: text)
        }
        let head = String(text[...slash])
        let word = String(text[text.index(after: slash)...])
        if head.hasPrefix("/") || head.hasPrefix("~/") { return Split(head: head, folder: head, word: word) }
        return Split(head: "~/" + head, folder: "~/" + head, word: word)
    }

    /// The names that match `word`, in zsh's order: starting with it as typed; else starting with it whatever the case;
    /// else holding it whatever the case. Sorted without regard to case.
    public static func matches(_ names: [String], word: String) -> [String] {
        let sorted = names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        if word.isEmpty { return sorted }
        let exact = sorted.filter { $0.hasPrefix(word) }
        if !exact.isEmpty { return exact }
        let lower = word.lowercased()
        let folded = sorted.filter { $0.lowercased().hasPrefix(lower) }
        if !folded.isEmpty { return folded }
        return sorted.filter { $0.lowercased().contains(lower) }
    }

    /// The longest start the names share, compared without regard to case and written as the first one has it.
    public static func commonPrefix(_ names: [String]) -> String {
        guard let first = names.first else { return "" }
        var length = first.count
        for name in names.dropFirst() {
            var n = 0
            for (a, b) in zip(first.lowercased(), name.lowercased()) { if a == b { n += 1 } else { break } }
            length = min(length, n)
        }
        return String(first.prefix(length))
    }

    /// What Tab does.
    public enum Tab: Equatable, Sendable {
        /// The text becomes this (one folder taken, with `/`; or the start they share).
        case write(String)
        /// Nothing shared to add: the folders are gone through one at a time.
        case cycle
        /// No folder matches.
        case none
    }

    /// What the first Tab does to `typed`, given the folders matching it.
    public static func tab(_ typed: String, matches: [String]) -> Tab {
        let s = split(typed)
        if matches.count == 1 { return .write(s.head + matches[0] + "/") }
        guard !matches.isEmpty else { return .none }
        let prefix = commonPrefix(matches)
        // The start they share, where it adds to the word or puts its case right (`do` → `Do`).
        if prefix.count >= s.word.count, prefix != s.word, matches.allSatisfy({ $0.lowercased().hasPrefix(prefix.lowercased()) }) {
            return .write(s.head + prefix)
        }
        return .cycle
    }

    /// A folder taken: the head with its name and `/`, ready for the next level.
    public static func taken(_ name: String, head: String) -> String { head + name + "/" }

    /// The part of `name` that matched `word` (for showing it in full ink), or nil.
    public static func matchedRange(_ name: String, word: String) -> Range<String.Index>? {
        guard !word.isEmpty else { return nil }
        return name.range(of: word, options: [.caseInsensitive])
    }
}
