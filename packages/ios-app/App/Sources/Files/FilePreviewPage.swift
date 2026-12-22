import AgentSwitchKit
import AgentSwitchLive
import AgentSwitchLiveUI
import CryptoKit
import QuickLook
import SwiftUI

/// A file of the Mac's, opened from the browser (docs/files-v0.md §5 预览): a text file's first 64 KB shown here
/// (monospaced, long lines wrapped, numbered in the pixel look), a Markdown one rendered (user #1764); a picture's small copy, then `Open Preview`
/// fetches the whole of it for the system's Quick Look, as for a PDF and the rest; a file over 25 MB is not fetched.
/// Under it `Add to Reply` (`Add to Reply…` on the Files tab) and `Copy Path`; in the bar `Share` (fetched, then the
/// system's share sheet: Save to Files keeps it on the phone) and `⋯` with `Rename…` and `Move to Trash` (files-v0 §12.3).
/// What Quick Look was given is deleted once it closes.
struct FilePreviewPage: View {
    let path: String
    let session: FilesSession
    var onPick: ([MacPick]) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @State private var details: MacFileDetails?
    @State private var preview: MacFilePreview?
    @State private var thumbnail: UIImage?
    @State private var refusal: FileRefusal?
    @State private var failure: String?
    /// How far the whole file has come for Quick Look.
    @State private var downloading: Double?
    @State private var quickLook: URL?
    @State private var copied = false
    /// A Markdown file's whole text, to be shown rendered (user #1764); nil for another, or one too large.
    @State private var markdown: String?
    @State private var show = MarkdownShow.rendered

    private var mac: String { model.profile?.name ?? "Mac" }
    private var tooLarge: Bool { (details?.size ?? 0) > AgentSwitchAPI.maxFileDownload }

    var body: some View {
        content
            .background { Theme.base.ignoresSafeArea() }
            .safeAreaInset(edge: .bottom, spacing: 0) { bar }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(session.inTab ? .hidden : .automatic, for: .tabBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text(MacPath.name(path)).font(.headline).lineLimit(1).truncationMode(.middle)
                        if let details { Text(Self.facts(details)).mono(11).foregroundStyle(.secondary).lineLimit(1) }
                    }
                }
                // Share (HIG Activity views: the Share button opens the system's sheet), and what else may be done to it.
                if markdown != nil { ToolbarItem(placement: .primaryAction) { MarkdownShowPicker(show: $show) } }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { session.share([path], session.source(model)) } label: {
                        if look.isClassic { Image(systemName: "square.and.arrow.up") } else { PixelSprite(rows: PixelArt.share, pixel: 2, color: Theme.ink, strength: 1, shadow: false) }
                    }
                    .tint(look.isClassic ? Theme.signal : Theme.ink)
                    .accessibilityLabel("Share")
                    .disabled(details == nil || (details?.size ?? 0) > AgentSwitchAPI.maxFileShare)
                    if let details, !details.fixed {
                        Menu {
                            Section { Button("Rename…", systemImage: "pencil") { session.naming = FilesSession.Naming(kind: .rename(path), taken: [], value: details.name) } }
                            Section { Button("Move to Trash", systemImage: "trash", role: .destructive) { session.trashing = FilesSession.Trashing(paths: [path]) } }
                        } label: { LookGlyph.more }
                        .accessibilityLabel("More")
                        .tint(look.isClassic ? Theme.signal : Theme.ink)
                    }
                }
            }
            .quickLookPreview($quickLook)
            // The copy was for looking at only (files-v0 §12.3; the Mac keeps the file, Share keeps one on the phone).
            .onChange(of: quickLook) { old, new in if new == nil, let old { Self.letGo(old) } }
            .task { await load() }
    }

    @ViewBuilder private var content: some View {
        if let refusal {
            note(refusal.sentence(mac: mac))
        } else if let failure, details == nil {
            note(failure)
        } else if let preview {
            textView(preview)
        } else if let details {
            other(details)
        } else {
            HStack(spacing: 8) { BrailleSpinner(color: .secondary); Text("Loading").mono(12).foregroundStyle(.secondary) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func note(_ words: String) -> some View {
        Text(words).font(.subheadline).foregroundStyle(.secondary).padding(Theme.Space.l)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// The text, or a Markdown file rendered (user #1764) — its whole read where it is not over a megabyte, the source
    /// a switch away; a larger one, its first 64 KB as text.
    @ViewBuilder private func textView(_ p: MacFilePreview) -> some View {
        if let markdown, show == .rendered {
            MarkdownFileBody(text: markdown, path: path) { session.stack.append(.file($0)) }
        } else {
            SourceLines(text: markdown ?? p.text, cut: markdown == nil && p.truncated ? "Only the first 64 KB of \(FileSize.short(p.size)) is shown." : nil)
        }
    }

    private func other(_ d: MacFileDetails) -> some View {
        VStack(spacing: Theme.Space.l) {
            if let thumbnail {
                // The frame on the picture itself, not on the room it is given.
                Image(uiImage: thumbnail).resizable().scaledToFit()
                    .overlay(Rectangle().strokeBorder(Theme.line, lineWidth: look.isClassic ? 0 : 1))
                    .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? 10 : 0))
                    .frame(maxHeight: 360)
            } else {
                if look.isClassic {
                    Image(systemName: FileIcon.symbol(for: d.name)).font(.system(size: 54, weight: .ultraLight)).foregroundStyle(Theme.secondaryInk)
                } else {
                    PixelIconView(icon: .doc, tier: .hero, color: Theme.secondaryInk)
                }
            }
            Text(Self.facts(d)).mono(12).foregroundStyle(.secondary)
            if tooLarge {
                Text(FileRefusal.tooLarge.sentence(mac: mac)).font(.footnote).foregroundStyle(.secondary)
            } else if let downloading {
                VStack(spacing: 6) {
                    if look.isClassic {
                        ProgressView(value: downloading).tint(Theme.signal).frame(maxWidth: 220)
                    } else {
                        CharMeter(fraction: downloading, cells: 16)
                    }
                    Text("Downloading \(Int(downloading * 100))%").mono(11).foregroundStyle(.secondary)
                }
            } else {
                Button { Task { await openPreview() } } label: { ButtonWord("Open Preview") }
                    .buttonStyle(SquareButtonStyle(expand: false))
            }
            if let failure { Text(failure).font(.footnote).foregroundStyle(Theme.failed) }
        }
        .padding(Theme.Space.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var bar: some View {
        VStack(spacing: 0) {
            HairRule()
            HStack(spacing: Theme.Space.m) {
                Button { give() } label: { ButtonWord(session.asksTerminal ? "Add to Reply…" : "Add to Reply") }
                    .buttonStyle(SquareButtonStyle(prominent: true, expand: false))
                    .disabled(details == nil || session.checking)
                Button { copyPath() } label: { ButtonWord(copied ? "Copied" : "Copy Path") }
                    .buttonStyle(SquareButtonStyle(expand: false))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, 10)
        }
        .background(Theme.base)
    }

    /// What kind, how big, how many lines.
    static func facts(_ d: MacFileDetails) -> String {
        let kind: String
        switch d.type {
        case .text: kind = "Text"
        case .image: kind = "Image"
        case .pdf: kind = "PDF"
        case .audio: kind = "Audio"
        case .video: kind = "Video"
        case .archive: kind = "Archive"
        case .binary, .none: kind = "Document"
        }
        let size = FileSize.short(d.size)
        return [kind, size, d.lines.map { "\($0) Lines" }].compactMap { $0 }.joined(separator: " · ")
    }

    /// Read again each time the page shows (back from a file it links to): what it showed before goes with what it
    /// is now, not left over from a read before (review #1835); a read the page has left behind writes nothing.
    private func load() async {
        guard let source = session.source(model) else { return }
        // The file's details stand where they came and its preview did not (not text after all: shown as a document).
        var told: MacFileDetails?
        do {
            let d = try await source.fileDetails(path)
            told = d
            var got: MacFilePreview?, text: String?, picture: UIImage?
            switch d.type {
            case .text:
                let p = try await source.filePreview(path)
                got = p
                // Rendered only where every size told of it is within the limit, and what came is too (review #1821).
                if MarkdownFile.isMarkdown(path), d.size <= MarkdownFile.renderedUpTo, p.size <= MarkdownFile.renderedUpTo {
                    text = p.truncated ? await whole(source) : p.text
                }
            case .image: picture = (try? await source.fileThumbnail(path)).flatMap(UIImage.init(data:))
            default: break
            }
            guard !Task.isCancelled else { return }
            details = d; preview = got; markdown = text; thumbnail = picture; refusal = nil; failure = nil
        } catch {
            guard !Task.isCancelled else { return }
            details = told; preview = nil; markdown = nil; thumbnail = nil
            if let r = FileRefusal.of(error), r != .notText { refusal = r; failure = nil } else { refusal = nil; failure = error.localizedDescription }
        }
    }

    /// A Markdown file's whole text, read into the app's caches and the copy let go; nil where it could not be read or
    /// came larger than `renderedUpTo` (its first 64 KB shown as text then).
    private func whole(_ source: any MacFileSource) async -> String? {
        guard let url = try? Self.cacheURL(path) else { return nil }
        defer { Self.letGo(url) }
        guard (try? await source.downloadFile(path, to: url) { _ in }) != nil, let data = try? Data(contentsOf: url),
              data.count <= MarkdownFile.renderedUpTo else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The whole file into the app's caches (emptied at each start), then the system's Quick Look.
    private func openPreview() async {
        guard let source = session.source(model), !tooLarge else { return }
        var file: URL?
        do {
            let url = try Self.cacheURL(path)
            file = url
            downloading = 0
            defer { downloading = nil }
            try await source.downloadFile(path, to: url) { p in Task { @MainActor in downloading = p } }
            try Self.stillThere(url)
            failure = nil
            quickLook = url
        } catch {
            if let file { Self.letGo(file) }
            failure = FileRefusal.of(error)?.sentence(mac: mac) ?? error.localizedDescription
        }
    }

    /// Where the whole of `path` is put for the system's viewer — a folder of this opening's own, so the same file
    /// opened twice is two copies, each let go alone (review #1311) — held in use (`PhoneStorage.hold`) before it is
    /// made, so Settings › Storage clearing meanwhile leaves it (review #1116, #1299). Let go with `letGo`.
    static func cacheURL(_ path: String) throws -> URL {
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let dir = try FileCache.root().appendingPathComponent("mac", isDirectory: true).appendingPathComponent(digest, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        PhoneStorage.hold(dir)
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch { PhoneStorage.release(dir); throw error }
        return dir.appendingPathComponent(MacPath.name(path))
    }

    /// Done with a file `cacheURL` gave: its own folder let go and gone.
    static func letGo(_ file: URL) { PhoneStorage.release(file.deletingLastPathComponent(), removing: true) }

    /// Checked before it is shown: a file not there is said so, not handed to the viewer (review #1116).
    static func stillThere(_ file: URL) throws {
        guard FileManager.default.fileExists(atPath: file.path) else { throw APIError.transport("文件在打开前被清掉了，请再打开一次。") }
    }

    private func give() {
        let pick = MacPick(path: path, isFolder: false, sensitive: details?.sensitive != nil)
        if session.asksTerminal { session.choosing = [pick]; return }
        session.land([pick]) { landed in onPick(landed) }
    }

    private func copyPath() {
        UIPasteboard.general.string = path
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
    }
}
