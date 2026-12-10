import AgentSwitchKit
import SwiftUI

/// The folders a typed path may go on into, as zsh offers them (path-completion/brief.md, user #310): asked of the Mac
/// (`GET /files`) one level at a time, a level kept while the sheet is open, typing waited out for 150 ms. A refusal
/// (Files off, outside this phone's scope, no such folder) offers nothing and says nothing.
@MainActor @Observable
final class FolderCompletion {
    private(set) var split: PathCompletion.Split?
    private(set) var candidates: [PathCompletion.Candidate] = []
    /// How many more the Mac had than it listed.
    private(set) var more = 0
    /// Levels by `listed|hidden`; nil where the Mac refused.
    @ObservationIgnored private var levels: [String: MacFolder?] = [:]
    @ObservationIgnored private var asking: Task<Void, Never>?

    func update(_ text: String, source: (any MacFileSource)?) {
        asking?.cancel()
        guard let split = PathCompletion.split(text), let source else { show(nil, split: nil); return }
        let key = "\(split.listed)|\(split.hidden)"
        if let level = levels[key] { show(level, split: split); return }
        // Another folder: what was offered for the last one is not this one's.
        if self.split?.listed != split.listed || self.split?.hidden != split.hidden { show(nil, split: nil) }
        asking = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            do {
                let level = try await source.folder(split.listed, hidden: split.hidden, etag: nil)?.folder
                guard !Task.isCancelled, let self else { return }
                self.levels[key] = .some(level)
                self.show(level, split: split)
            } catch {
                guard !Task.isCancelled, let self else { return }
                // A refusal stays one while the sheet is open; the network may answer next time.
                if FileRefusal.of(error) != nil { self.levels[key] = .some(nil) }
                self.show(nil, split: nil)
            }
        }
    }

    func stop() { asking?.cancel() }

    private func show(_ level: MacFolder?, split: PathCompletion.Split?) {
        guard let level, let split else {
            self.split = nil
            candidates = []
            more = 0
            return
        }
        self.split = split
        candidates = PathCompletion.match(PathCompletion.folders(level.entries, hidden: split.hidden), word: split.word)
        more = level.more
    }
}

/// A strip of folders over the keyboard while a path field is typed in: a tap writes `folder/name/` and the strip goes on to
/// that folder's own. Nothing is shown where nothing matches, or the text is a folder with none inside.
struct FolderSuggestions: View {
    @Binding var text: String
    /// The field is being typed in.
    let active: Bool
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @State private var completion = FolderCompletion()

    var body: some View {
        // Over the keyboard, where the field's own line would be hidden under it: the bar's chips (the brief's
        // accessory bar). Only the field being typed in adds its own.
        Color.clear.frame(height: 0)
            .toolbar {
                if active, let split = completion.split, !completion.candidates.isEmpty {
                    ToolbarItem(placement: .keyboard) { strip(split) }
                }
            }
        .onChange(of: text, initial: true) { if active { completion.update(text, source: app.fileSource) } }
        .onChange(of: active) { if active { completion.update(text, source: app.fileSource) } else { completion.stop() } }
        .onDisappear { completion.stop() }
    }

    private func strip(_ split: PathCompletion.Split) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(completion.candidates) { c in
                    Button { text = PathCompletion.accept(c.name, in: split) } label: { chip(c) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(c.name)
                        .accessibilityHint("填入 \(split.dir)\(c.name)/")
                }
                if completion.more > 0 {
                    Text("+\(completion.more)").code(12).foregroundStyle(Theme.inkDim).padding(.horizontal, 4)
                }
            }
            .padding(.vertical, 2)
        }
        .frame(maxWidth: .infinity)
    }

    private func chip(_ c: PathCompletion.Candidate) -> some View {
        HStack(spacing: 5) {
            LookGlyph(glyph: "▸", symbol: "folder", size: 12).foregroundStyle(Theme.inkDim)
            name(c).code(13).lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .grounded(look.isClassic ? Theme.panel : Color.clear, radius: 8)
        .framed(look.isClassic ? Color.clear : Theme.line, radius: 8)
        .contentShape(Rectangle())
    }

    /// The part that matched in full ink, the rest in second ink; a hidden folder all in second ink.
    private func name(_ c: PathCompletion.Candidate) -> Text {
        let chars = Array(c.name)
        guard !c.hidden, let m = c.matched, m.upperBound <= chars.count else {
            return Text(c.name).foregroundColor(c.hidden ? Theme.secondaryInk : (c.matched == nil ? Theme.ink : Theme.secondaryInk))
        }
        return Text(String(chars[..<m.lowerBound])).foregroundColor(Theme.secondaryInk)
            + Text(String(chars[m])).foregroundColor(Theme.ink)
            + Text(String(chars[m.upperBound...])).foregroundColor(Theme.secondaryInk)
    }
}
