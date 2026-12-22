import AgentSwitchKit
import SwiftUI

/// A Markdown file shown rendered or as its source (user #1764, lead #1765): the Files tab's preview, a room's file
/// card, a room's Files list.
enum MarkdownShow: String, CaseIterable, Hashable {
    case rendered = "Rendered", source = "Source"
}

/// The switch at the bar's right: what is shown now, the other a tap away.
struct MarkdownShowPicker: View {
    @Binding var show: MarkdownShow

    var body: some View {
        Picker("Show", selection: $show) {
            ForEach(MarkdownShow.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.menu)
        .fixedSize()
    }
}

/// A Markdown file rendered with the app's renderer (headings, lists, code with `Copy`, tables, quotes): a web link
/// opens in the system's browser; one to another Markdown file within its folder, `open` with that one's path; pictures are
/// not drawn, their words show.
struct MarkdownFileBody: View {
    let text: String
    /// Where the file is: its links are from there.
    let path: String
    let open: (String) -> Void
    /// A Markdown file's link not opened (absolute, `file://`, `//host`, up out of the folder), told why (lead #1809).
    @State private var refused = false

    var body: some View {
        ScrollView(.vertical) {
            MarkdownView(text: text)
                .padding(Theme.Space.m)
        }
        .environment(\.markdownFileLinks, true)
        .environment(\.openURL, OpenURLAction { url in
            if Markdown.isWebLink(url) { UIApplication.shared.open(url); return .handled }
            if let target = MarkdownFile.target(url, from: path) { open(target); return .handled }
            // Neither opened here nor given to the system.
            if MarkdownFile.isFileLink(url) { refused = true; return .handled }
            return .discarded
        })
        .alert(MarkdownFile.onlyBeside, isPresented: $refused) { Button("OK", role: .cancel) {} }
    }
}

/// A text a line to a row, long lines wrapped to the page's width (a minified file is one line); in the pixel look each
/// row's number beside its first row, in a column as wide as the largest number. `cut`: what is said under it of what
/// is not shown.
struct SourceLines: View {
    let text: String
    var cut: String? = nil
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let body = text.hasSuffix("\n") ? String(text.dropLast()) : text
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
        let digits = String(lines.count).count
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                    HStack(alignment: .top, spacing: 12) {
                        if !look.isClassic {
                            Text(String(repeating: " ", count: digits - String(i + 1).count) + String(i + 1)).code(11.5).foregroundStyle(Theme.inkDim)
                        }
                        Text(line.isEmpty ? " " : String(line)).code(11.5).foregroundStyle(Theme.ink)
                            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }
                }
                if let cut {
                    Text(cut).font(.footnote).foregroundStyle(.secondary).padding(.top, Theme.Space.m)
                }
            }
            .padding(Theme.Space.m)
        }
    }
}

/// A room's Markdown file over its page (a file card, the room's Files): read whole, shown rendered; a link to another
/// beside it opens that one on top, `Done` closes them all.
struct RoomMarkdownSheet: View {
    let first: RoomFileRef
    /// The room's shared folder: where the files linked to are looked for.
    let folder: String
    @State private var stack: [RoomFileRef] = []
    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLook) private var look

    var body: some View {
        NavigationStack(path: $stack) {
            page(first)
                .navigationDestination(for: RoomFileRef.self) { page($0) }
        }
    }

    private func page(_ ref: RoomFileRef) -> some View {
        RoomMarkdownPage(ref: ref) { path in stack.append(RoomFileRef(mac: ref.mac, room: ref.room, path: path, folder: folder)) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { if look.isClassic { Text("Done") } else { Text("Done").mono(15) } }
                        .tint(look.isClassic ? Theme.signal : Theme.ink)
                }
            }
    }
}

/// One room file of the sheet: read whole into the app's caches, its text kept, the copy let go.
private struct RoomMarkdownPage: View {
    let ref: RoomFileRef
    let open: (String) -> Void
    @Environment(AppModel.self) private var app
    @State private var text: String?
    @State private var size: Int64 = 0
    @State private var problem: String?
    @State private var show = MarkdownShow.rendered

    private var large: Bool { size > MarkdownFile.renderedUpTo }

    var body: some View {
        Group {
            if let text {
                if show == .rendered && !large { MarkdownFileBody(text: text, path: ref.path, open: open) } else { SourceLines(text: text) }
            } else if let problem {
                Text(problem).font(.subheadline).foregroundStyle(.secondary).padding(Theme.Space.l)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                HStack(spacing: 8) { BrailleSpinner(color: .secondary); Text("Loading").mono(12).foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background { Theme.base.ignoresSafeArea() }
        .navigationTitle(ref.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // A large one is its source only (lead #1765): rendered, it would hold the page up.
            if text != nil && !large { ToolbarItem(placement: .primaryAction) { MarkdownShowPicker(show: $show) } }
        }
        .task { await load() }
    }

    /// Read again each time the page shows (back from a file it links to): a read that fails leaves no text of the
    /// one before (review #1835); one the page has left behind writes nothing.
    private func load() async {
        do {
            let url = try await RoomFileStore.shared.file(ref, api: app.api, files: app.fileSource)
            defer { RoomFileStore.forget(url) }
            let data = try Data(contentsOf: url)
            guard !Task.isCancelled else { return }
            size = Int64(data.count)
            text = String(decoding: data, as: UTF8.self)
            problem = nil
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            text = nil; size = 0
            problem = RoomFileStore.sentence(error, mac: app.profile?.name ?? "Mac")
        }
    }
}
