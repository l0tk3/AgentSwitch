import AgentSwitchMacCore
import AppKit
import SwiftUI

/// A key a path field passes to its completion before acting on it itself.
enum PathKey { case tab, backtab, up, down, right, enter, escape }

/// The folder completion of one path field (2026-12-10, user #310; docs/files-v0.md §15): the folders matching what is
/// typed, read from the node the field is for, shown under it as it is typed; Tab, ↑↓, ↩ and Esc as zsh has them.
@MainActor @Observable
final class PathCompleter {
    /// The node whose folders these are (this Mac's, or the one being looked at).
    @ObservationIgnored var client: (() -> DaemonClient)?
    private(set) var candidates: [String] = []
    private(set) var word = ""
    private(set) var more = 0
    /// The row lit (↑↓, or Tab going through them).
    private(set) var highlight: Int?
    /// The field has the keyboard.
    var focused = false
    /// Closed with Esc until the text changes again.
    private(set) var dismissed = false
    /// Tab going through the folders: the text they are written after, kept while each is written in turn.
    @ObservationIgnored private var cycling: (head: String, names: [String])?
    /// What this completion wrote last (a change to it is not the user's typing).
    @ObservationIgnored private var wrote: String?
    @ObservationIgnored private var cache: [String: (names: [String], more: Int)] = [:]
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var typed = ""

    init(client: (() -> DaemonClient)? = nil) { self.client = client }

    var shown: Bool { focused && !dismissed && !candidates.isEmpty }

    /// The text changed (typed, or written by this completion).
    func changed(_ text: String) {
        typed = text
        if text == wrote { return }
        wrote = nil
        cycling = nil
        highlight = nil
        dismissed = false
        refresh(text, delay: true)
    }

    /// The field got or lost the keyboard.
    func focus(_ on: Bool, text: String) {
        focused = on
        // Read afresh each time: the folders may have changed, or the field be for another node now.
        if on { typed = text; cache = [:]; refresh(text, delay: false) } else { highlight = nil; cycling = nil }
    }

    /// A key, before the field acts on it: true when the completion took it. `write` changes the field's text.
    func key(_ key: PathKey, text: String, write: (String) -> Void) -> Bool {
        let split = PathCompletion.split(text)
        switch key {
        case .tab, .backtab:
            if let cycling {
                let count = cycling.names.count
                let next = ((highlight ?? (key == .tab ? -1 : 0)) + (key == .tab ? 1 : -1) + count) % count
                highlight = next
                put(cycling.head + cycling.names[next], write)
                return true
            }
            let matches = currentMatches(for: text)
            switch PathCompletion.tab(text, matches: matches) {
            case .write(let new):
                put(new, write)
                refresh(new, delay: false)
            case .cycle:
                cycling = (split.head, matches)
                candidates = matches
                dismissed = false
                let first = key == .tab ? 0 : matches.count - 1
                highlight = first
                put(split.head + matches[first], write)
            case .none:
                NSSound.beep()
            }
            return true
        case .up, .down:
            guard shown else { return false }
            let count = candidates.count
            highlight = highlight.map { ($0 + (key == .down ? 1 : -1) + count) % count } ?? (key == .down ? 0 : count - 1)
            return true
        case .right, .enter:
            guard shown, let highlight, candidates.indices.contains(highlight) else { return false }
            take(candidates[highlight], text: text, write: write)
            return true
        case .escape:
            guard shown else { return false }
            dismissed = true
            highlight = nil
            cycling = nil
            return true
        }
    }

    /// A row clicked, or a lit one taken: the folder with `/`, its own folders listed next.
    func take(_ name: String, text: String, write: (String) -> Void) {
        let head = cycling?.head ?? PathCompletion.split(text).head
        cycling = nil
        highlight = nil
        let new = PathCompletion.taken(name, head: head)
        put(new, write)
        refresh(new, delay: false)
    }

    private func put(_ text: String, _ write: (String) -> Void) {
        wrote = text
        typed = text
        write(text)
    }

    private func currentMatches(for text: String) -> [String] {
        let split = PathCompletion.split(text)
        guard let level = cache[key(split)] else { return candidates }
        return PathCompletion.matches(level.names, word: split.word)
    }

    private func key(_ split: PathCompletion.Split) -> String { split.folder + (split.word.hasPrefix(".") ? "\u{0}h" : "") }

    /// The folders for `text`: at once from what was read, else read from the node (a moment after typing stops).
    private func refresh(_ text: String, delay: Bool) {
        let split = PathCompletion.split(text)
        let key = key(split)
        loading?.cancel()
        if let level = cache[key] {
            show(level, split: split)
            return
        }
        guard let client = client?() else { return }
        loading = Task { [weak self] in
            if delay { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            let level: (names: [String], more: Int)
            do {
                guard let got = try await client.fileLevel(path: split.folder, hidden: split.word.hasPrefix(".")) else { return }
                level = (NodeFolders.folders(of: got.value).map(\.name), got.value.more)
            } catch {
                // Not a folder, not one the node lets this Mac read: nothing to offer.
                level = ([], 0)
            }
            guard let self, !Task.isCancelled else { return }
            self.cache[key] = level
            if PathCompletion.split(self.typed).folder == split.folder { self.show(level, split: PathCompletion.split(self.typed)) }
        }
    }

    private func show(_ level: (names: [String], more: Int), split: PathCompletion.Split) {
        if cycling != nil { return }
        let matches = PathCompletion.matches(level.names, word: split.word)
        candidates = matches
        word = split.word
        more = split.word.isEmpty ? level.more : 0
        if let highlight, highlight >= candidates.count { self.highlight = nil }
    }
}

/// The folders under a path field: a row each (the part matched in full ink), eight showing, the rest scrolled.
struct PathCompletionList: View {
    let completer: PathCompleter
    let text: String
    let write: (String) -> Void
    @State private var hovered: String?

    var body: some View {
        if completer.shown {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        // A row is its folder, never its place: with `.id(index)` the lazy stack kept the rows of the listing before.
                        ForEach(Array(completer.candidates.enumerated()), id: \.element) { index, name in
                            Button { completer.take(name, text: text, write: write) } label: {
                                HStack(spacing: 8) {
                                    LookGlyph(glyph: "▸", symbol: "folder", size: 11).foregroundStyle(Look.ink2).frame(width: 14)
                                    label(name).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 8).frame(height: 22)
                                .background(completer.highlight == index ? Color.signal.opacity(0.22) : hovered == name ? ListLook.selected : Color.clear)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .onHover { hovered = $0 ? name : (hovered == name ? nil : hovered) }
                        }
                        if completer.more > 0 {
                            Text("+\(completer.more)").font(.system(size: 11, design: .monospaced)).foregroundStyle(Look.faint).padding(.horizontal, 8).frame(height: 20)
                        }
                    }
                    .padding(.vertical, 3)
                }
                .frame(height: min(CGFloat(completer.candidates.count + (completer.more > 0 ? 1 : 0)), 8) * 22 + 6)
                .onChange(of: completer.highlight) { _, lit in if let lit, completer.candidates.indices.contains(lit) { proxy.scrollTo(completer.candidates[lit]) } }
            }
            .background(Look.panel)
            .overlay(RoundedRectangle(cornerRadius: Look.controlRadius).strokeBorder(Look.line, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: Look.controlRadius))
        }
    }

    private func label(_ name: String) -> Text {
        let dim = name.hasPrefix(".")
        guard let range = PathCompletion.matchedRange(name, word: completer.word) else {
            return Text(name).foregroundColor(dim ? Look.ink2 : Look.ink)
        }
        return Text(name[..<range.lowerBound]).foregroundColor(Look.ink2)
            + Text(name[range]).foregroundColor(Look.ink)
            + Text(name[range.upperBound...]).foregroundColor(Look.ink2)
    }
}
