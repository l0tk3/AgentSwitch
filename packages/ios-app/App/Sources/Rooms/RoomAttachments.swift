import AgentSwitchKit
import AgentSwitchLive
import AgentSwitchLiveUI
import PhotosUI
import QuickLook
import SwiftUI
import UIKit

// The files of a room as a chat shows them (docs/chatroom-v0.md §3 附件, §9): a picture a message came with is drawn
// under it, any other file is a card — its kind's icon, its name, its size — and a tap opens one whole with the
// system's Quick Look. A file of the room's shared folder is read through the room's own route; one elsewhere on the
// Mac through the Files routes, as far as this phone may read there. And the pictures picked here for the next
// message, waiting above the box.

/// One file of a room: where it is on the Mac, and — when it is in the room's shared folder — where under it.
struct RoomFileRef: Hashable {
    let room: String
    let path: String
    /// Under the shared folder; nil for a file elsewhere on the Mac.
    let under: String?
    /// The Mac it is on, as the page it is on has it: the same room and path on another is another file (Android's
    /// #4518), and only that one is asked for it (review #4569).
    let mac: String?

    init(mac: String?, room: String, path: String, folder: String) {
        self.mac = mac
        self.room = room
        self.path = path
        under = RoomFiles.relative(path, in: folder)
    }

    var key: String { Self.key(mac, room, path) }
    /// Its room, on its Mac.
    var place: String { Self.key(mac, room, "") }
    static func key(_ mac: String?, _ room: String, _ path: String) -> String { "\(mac ?? "")|\(room)|\(path)" }
    var name: String { RoomMessage.fileName(path) }
    var isPicture: Bool { RoomMessage.isPicture(path) }
    /// Its Mac is the one shown, whose API is at hand.
    var isHere: Bool { mac == YourName.mac }
}

/// What has been read of the rooms' files: the pictures small (a file a message came with is not asked for again as
/// the timeline scrolls), how big the others are, and one whole in a file for the system's viewer.
@MainActor
final class RoomFileStore {
    static let shared = RoomFileStore()
    private let pictures = NSCache<NSString, UIImage>()
    /// The Mac answered and gave no picture (refused, too large, gone): drawn as a card, not asked again.
    private var missing = Set<String>()
    private var sizes: [String: Int64] = [:]
    private var unsized = Set<String>()
    /// When each room's shared folder was last listed for its sizes.
    private var listed: [String: Date] = [:]

    /// The longest side a picture is kept at, in pixels.
    private static let side = 900

    init() { pictures.countLimit = 120 }

    /// The pictures held, by room; and the times each room was cleared (`forget(room:)`).
    private var keys: [String: Set<String>] = [:]
    private var eras: [String: Int] = [:]

    /// Its messages were cleared (user #4555): the pictures held of them go, and one asked for before is not kept when
    /// it comes.
    func forget(room: String, mac: String?) {
        let place = RoomFileRef.key(mac, room, "")
        eras[place, default: 0] += 1
        for key in keys.removeValue(forKey: place) ?? [] {
            pictures.removeObject(forKey: key as NSString)
            large.removeObject(forKey: key as NSString)
        }
    }

    /// What is read for `ref` is kept, and shown: its Mac is still the one in use (review #4620), its room not cleared
    /// since `era`.
    func era(_ ref: RoomFileRef) -> Int { eras[ref.place, default: 0] }
    private func keeps(_ ref: RoomFileRef, _ era: Int) -> Bool { ref.isHere && self.era(ref) == era }

    private func keep(_ image: UIImage, _ ref: RoomFileRef, in cache: NSCache<NSString, UIImage>) {
        cache.setObject(image, forKey: ref.key as NSString)
        keys[ref.place, default: []].insert(ref.key)
    }

    func held(_ ref: RoomFileRef) -> UIImage? { pictures.object(forKey: ref.key as NSString) }
    func isMissing(_ ref: RoomFileRef) -> Bool { missing.contains(ref.key) }
    func size(of ref: RoomFileRef) -> Int64? { sizes[ref.key] }

    private enum Read {
        case bytes(Data)
        /// The Mac answered: not this file, not to this phone.
        case refused
        case unreachable
    }

    /// The picture small; nil when there is none to draw. `failed`: the Mac said so — not reaching it is not that,
    /// and the picture is asked for again when its row shows next.
    func picture(_ ref: RoomFileRef, api: AgentSwitchAPI?, files: (any MacFileSource)?) async -> (image: UIImage?, failed: Bool) {
        if let image = held(ref) { return (image, false) }
        if missing.contains(ref.key) { return (nil, true) }
        guard ref.isHere else { return (nil, false) }
        let era = era(ref)
        let got = await small(ref, api: api, files: files)
        guard keeps(ref, era) else { return (nil, false) }
        switch got {
        case .bytes(let data):
            if ref.under != nil { sizes[ref.key] = Int64(data.count) }
            guard let image = RecordPictureStore.image(data, side: Self.side) else { missing.insert(ref.key); return (nil, true) }
            keep(image, ref, in: pictures)
            return (image, false)
        case .refused:
            missing.insert(ref.key)
            return (nil, true)
        case .unreachable:
            return (nil, false)
        }
    }

    /// A picture's bytes for drawing it small: the file itself from the shared folder, the Files routes' small copy
    /// from elsewhere.
    private func small(_ ref: RoomFileRef, api: AgentSwitchAPI?, files: (any MacFileSource)?) async -> Read {
        #if DEBUG
        if api == nil, DemoRooms.isDemo, let data = DemoRooms.bytes(ref.path) { return .bytes(data) }
        #endif
        do {
            if let under = ref.under {
                guard let api else { return .unreachable }
                return .bytes(try await api.roomFile(ref.room, path: under))
            }
            // Elsewhere: through the room first — a file a message came with, or one under a member's folder, which the
            // room gives whatever this phone may read of the Mac's other files (§9.3, user #934) — then the Files routes.
            if let api, let data = try? await api.roomFile(ref.room, path: ref.path) { return .bytes(data) }
            guard let files, ref.isHere else { return .unreachable }
            return .bytes(try await files.fileThumbnail(ref.path))
        } catch APIError.http {
            return .refused
        } catch {
            return .unreachable
        }
    }

    /// How big a file is, when that can be told: from the shared folder's list, or from the Files routes.
    func size(_ ref: RoomFileRef, api: AgentSwitchAPI?, files: (any MacFileSource)?) async -> Int64? {
        if let known = sizes[ref.key] { return known }
        if unsized.contains(ref.key) { return nil }
        guard ref.isHere else { return nil }
        if ref.under != nil {
            // One list tells of every file of the folder; asked again only for a file that came after it.
            let folderKey = RoomFileRef.key(ref.mac, ref.room, "")
            if let at = listed[folderKey], Date().timeIntervalSince(at) < 10 { return nil }
            listed[folderKey] = Date()
            var list: RoomFiles?
            #if DEBUG
            if api == nil, DemoRooms.isDemo { list = DemoRooms.files }
            #endif
            if list == nil, let api { list = try? await api.roomFiles(ref.room) }
            guard ref.isHere else { return nil }
            for file in list?.files ?? [] {
                sizes[RoomFileRef.key(ref.mac, ref.room, RoomFiles.whole(file.path, in: list?.folder ?? ""))] = file.size
                if let under = ref.under, file.path == under { sizes[ref.key] = file.size }
            }
            return sizes[ref.key]
        }
        guard let files else { return nil }
        do {
            let size = try await files.fileDetails(ref.path).size
            guard ref.isHere else { return nil }
            sizes[ref.key] = size
            return size
        } catch APIError.http {
            guard ref.isHere else { return nil }
            unsized.insert(ref.key)
            return nil
        } catch {
            return nil
        }
    }

    /// The file whole, in the app's caches (emptied at each start), for the system's viewer. Given up, said of nobody,
    /// once another Mac is shown: `api` and `files` are that one's.
    func file(_ ref: RoomFileRef, api: AgentSwitchAPI?, files: (any MacFileSource)?) async throws -> URL {
        guard ref.isHere else { throw CancellationError() }
        let url = try FilePreviewPage.cacheURL(ref.key)
        // Held until the viewer closes (`forget`); let go here when it never opens.
        do {
            let got = try await fetch(ref, to: url, api: api, files: files)
            guard ref.isHere else { throw CancellationError() }
            try FilePreviewPage.stillThere(got)
            return got
        } catch {
            FilePreviewPage.letGo(url)
            throw ref.isHere ? error : CancellationError()
        }
    }

    private func fetch(_ ref: RoomFileRef, to url: URL, api: AgentSwitchAPI?, files: (any MacFileSource)?) async throws -> URL {
        #if DEBUG
        if api == nil, DemoRooms.isDemo, let data = DemoRooms.bytes(ref.path) {
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return url
        }
        #endif
        if let under = ref.under {
            guard let api else { throw APIError.transport("未连接 Mac。") }
            if let size = sizes[ref.key], size > RoomFiles.maxFileBytes { throw APIError.http(status: 413, message: FileRefusal.tooLarge.rawValue) }
            let data = try await api.roomFile(ref.room, path: under)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return url
        }
        if let api, let data = try? await api.roomFile(ref.room, path: ref.path) {
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return url
        }
        guard ref.isHere else { throw CancellationError() }
        guard let files else { throw APIError.transport("未连接 Mac。") }
        try await files.downloadFile(ref.path, to: url) { _ in }
        return url
    }

    /// Settings › Storage cleared: the pictures held go, read again as they show (user #1032).
    func forgetPictures() {
        pictures.removeAllObjects()
        large.removeAllObjects()
    }

    /// Pictures whole for the viewer (user #813), the few last looked at.
    private let large: NSCache<NSString, UIImage> = { let c = NSCache<NSString, UIImage>(); c.countLimit = 6; return c }()

    func heldLarge(_ ref: RoomFileRef) -> UIImage? { large.object(forKey: ref.key as NSString) }

    /// The picture whole, for the viewer: as fine as zooming in shows it (its longest side 3000 px at most), read off
    /// this thread; the copy fetched for it is deleted once read.
    func large(_ ref: RoomFileRef, api: AgentSwitchAPI?, files: (any MacFileSource)?) async throws -> UIImage {
        if let image = heldLarge(ref) { return image }
        let era = era(ref)
        let url = try await file(ref, api: api, files: files)
        let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            guard let data = try? Data(contentsOf: url) else { return nil }
            return RoomPictureDecode.image(data, side: 3000)
        }.value
        guard keeps(ref, era) else { throw CancellationError() }
        guard let image else { throw APIError.transport("这张图打不开。") }
        keep(image, ref, in: large)
        return image
    }

    /// Why a file could not be opened, in a sentence.
    static func sentence(_ error: Error, mac: String) -> String {
        if case APIError.http(let status, _) = error, status == 413 { return "文件超过 25 MB，手机上不预览。" }
        if let refusal = FileRefusal.of(error), refusal != .unsupported { return refusal.sentence(mac: mac) }
        return error.localizedDescription
    }

    /// What Quick Look was given is deleted once it closes: the copy was for looking at only.
    static func forget(_ url: URL) { FilePreviewPage.letGo(url) }
}

/// The files a message came with, and those its words name (RoomTextFiles), under its words: pictures drawn, the rest
/// as cards. A tap opens one whole — read through the room, or else the Files routes; one neither gives is shown in
/// its folder on the Files page.
struct RoomMessageFiles<ExtraMenu: View>: View {
    let room: String
    /// The room's shared folder on the Mac.
    let folder: String
    let paths: [String]
    /// The message they came with: where the viewer opens out of (`RoomPictureSet.zoomID`).
    var seq = 0
    /// A file by where it is on the Mac: the folder it is in, on the Files page.
    let showInFiles: (String) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @Environment(\.roomMac) private var mac
    /// A picture tapped, by its path: opened in the room's viewer, to page through the others (user #813); nil, in
    /// the system's.
    var viewPicture: ((String) -> Void)? = nil
    /// The message is being swiped to answer it: a tap that ends the swipe opens nothing.
    var swiping: () -> Bool = { false }
    /// Appended after a divider on attachment-only messages so long-pressing a picture still exposes message actions
    /// without nesting `.contextMenu` inside another `.contextMenu` (user #5687, #5692).
    var hasExtraMenu = false
    @ViewBuilder var extraMenu: () -> ExtraMenu
    @State private var preview: URL?
    @State private var opening: String?
    @State private var problem: String?
    /// A Markdown file tapped: shown rendered (user #1764).
    @State private var markdown: RoomMarkdownOpen?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(paths, id: \.self) { path in
                let ref = RoomFileRef(mac: mac, room: room, path: path, folder: folder)
                RoomFileTile(ref: ref, zoomID: RoomPictureSet.zoomID(seq: seq, path: path), opening: opening == path, open: { drawn in open(ref, drawn: drawn) })
                    .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: look.isClassic ? 12 : 0, style: .continuous))
                    .contextMenu {
                        Button("Show in Files", systemImage: "folder") { showInFiles(path) }
                        Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = path }
                        if hasExtraMenu {
                            Divider()
                            extraMenu()
                        }
                    }
            }
            if let problem { Text(problem).font(.footnote).foregroundStyle(Theme.failed).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(.top, 4)
        .padding(.bottom, 2)
        .quickLookPreview($preview)
        .onChange(of: preview) { old, new in if new == nil, let old { RoomFileStore.forget(old) } }
        .sheet(item: $markdown) { RoomMarkdownSheet(first: $0.ref, folder: $0.folder).followsLook() }
    }

    /// `drawn`: it is on the page as a picture, so this phone can read it.
    private func open(_ ref: RoomFileRef, drawn: Bool) {
        guard !swiping() else { return }
        if drawn, let viewPicture { viewPicture(ref.path); return }
        if MarkdownFile.isMarkdown(ref.path) { markdown = RoomMarkdownOpen(ref: ref, folder: folder); return }
        guard opening == nil else { return }
        opening = ref.path
        problem = nil
        Task {
            defer { opening = nil }
            do {
                preview = try await RoomFileStore.shared.file(ref, api: app.api, files: app.fileSource)
            } catch is CancellationError {
            } catch {
                // Elsewhere on the Mac, the Files page says what there is to say of it.
                if ref.under == nil { showInFiles(ref.path) } else { problem = RoomFileStore.sentence(error, mac: app.profile?.name ?? "Mac") }
            }
        }
    }
}

/// One file of a message: the picture it is, or its card.
private struct RoomFileTile: View {
    let ref: RoomFileRef
    /// Where the viewer opens out of, as a picture.
    let zoomID: String
    /// Being fetched whole for the viewer.
    let opening: Bool
    /// Tapped; true when it is drawn as a picture.
    let open: (Bool) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @Environment(\.roomPictureZoom) private var zoom
    @State private var image: UIImage?
    @State private var failed = false
    @State private var size: Int64?

    /// The room a picture is given: no wider than a message's words on a small phone, no taller than half a screen.
    private static let most = CGSize(width: 240, height: 280)

    var body: some View {
        let store = RoomFileStore.shared
        let picture = image ?? store.held(ref)
        Group {
            if ref.isPicture, let picture {
                Button { open(true) } label: { drawn(picture) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Image \(ref.name)")
            } else if ref.isPicture, !failed, !store.isMissing(ref) {
                waiting
            } else {
                Button { open(false) } label: { card }
                    .buttonStyle(.plain)
                    .accessibilityLabel(ref.path)
            }
        }
        .task(id: ref.key) {
            if ref.isPicture {
                var era = store.era(ref)
                var got = await store.picture(ref, api: app.api, files: app.fileSource)
                // Its room was cleared meanwhile and it is still here, so it was sent after that: asked for again.
                while got.image == nil, !got.failed, !Task.isCancelled, ref.isHere, store.era(ref) != era {
                    era = store.era(ref)
                    got = await store.picture(ref, api: app.api, files: app.fileSource)
                }
                image = got.image
                failed = got.failed
                guard got.failed else { return }
            }
            size = await store.size(ref, api: app.api, files: app.fileSource)
        }
    }

    private func drawn(_ picture: UIImage) -> some View {
        let radius: CGFloat = look.isClassic ? 12 : 0
        let fit = Self.fit(picture.size)
        return Image(uiImage: picture).resizable().interpolation(.medium).aspectRatio(contentMode: .fill)
            .frame(width: fit.width, height: fit.height)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay { if opening { ZStack { Color.black.opacity(0.35); BrailleSpinner(color: .white) }.clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous)) } }
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
            .contentShape(Rectangle())
            .roomPictureSource(zoomID, in: zoom, radius: radius)
    }

    /// The picture's own shape within the room it is given; a small one is not blown up, a sliver is still a thing
    /// to tap.
    static func fit(_ size: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return CGSize(width: 160, height: 120) }
        // What was read is kept at twice the points it is drawn at.
        let scale = min(most.width / size.width, most.height / size.height, 0.5)
        return CGSize(width: max(44, (size.width * scale).rounded()), height: max(44, (size.height * scale).rounded()))
    }

    /// Not read yet: its place is kept.
    private var waiting: some View {
        let radius: CGFloat = look.isClassic ? 12 : 0
        return ZStack { BrailleSpinner(color: .secondary) }
            .frame(width: 160, height: 120)
            .background(Theme.raised.opacity(look.isClassic ? 1 : 0), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.line, lineWidth: look.isClassic ? 0 : 1))
            .accessibilityLabel("Loading \(ref.name)")
    }

    private var card: some View {
        let radius: CGFloat = look.isClassic ? 12 : 0
        return HStack(spacing: 10) {
            ZStack {
                if opening {
                    BrailleSpinner(color: .secondary)
                } else if look.isClassic {
                    Image(systemName: FileIcon.symbol(for: ref.name)).font(.system(size: 20, weight: .light)).foregroundStyle(Theme.signal)
                } else {
                    PixelIconView(icon: .doc, tier: .bar, color: Theme.ink)
                }
            }
            .frame(width: 38, height: 38)
            .background(look.isClassic ? Theme.signal.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(ref.name).font(.system(size: 14, weight: .medium, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Theme.ink)
                    .lineLimit(1).truncationMode(.middle)
                Text(Self.facts(ref.name, size: size ?? RoomFileStore.shared.size(of: ref))).mono(11.5).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: 260, alignment: .leading)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.line, lineWidth: look.isClassic ? 0 : 1))
        .contentShape(Rectangle())
    }

    /// What kind by its name, and how big when that is known: `MD · 4.7 KB`.
    static func facts(_ name: String, size: Int64?) -> String {
        let ext = (name as NSString).pathExtension.uppercased()
        return [ext.isEmpty ? "File" : ext, size.map(FileSize.short)].compactMap { $0 }.joined(separator: " · ")
    }
}

/// A file for the next message (user #924: the room's `+` as the simple view's): a picture or a file of this phone, as
/// it will be sent, and where it is on the Mac once it has been put into the room's shared folder (a send that failed
/// after that does not put it there twice); or a file or folder already on the Mac (`+` › Files on Mac), which goes by
/// its own path, as the Mac's room attaches one.
struct RoomAttachment: Identifiable {
    let id = UUID()
    let name: String
    let data: Data
    let thumbnail: UIImage?
    var path: String?
    /// On the Mac already: its path is what the message comes with, nothing is put.
    var onMac = false
    var isFolder = false

    /// A file or folder of the Mac's, as it is.
    static func mac(_ pick: MacPick) -> RoomAttachment {
        RoomAttachment(name: pick.name, data: Data(), thumbnail: nil, path: pick.path, onMac: true, isFolder: pick.isFolder)
    }

    /// Files as they are sent: a picture shrunk and upright, JPEG or PNG (`ImagePrep`), named by when it was picked;
    /// any other file as it is, under its own name. `unread`: how many could not be read, or are too big for the room
    /// to take.
    nonisolated static func prepared(_ files: [UploadFile], at date: Date = Date()) -> (ready: [RoomAttachment], unread: Int) {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = format.string(from: date)
        var ready: [RoomAttachment] = [], unread = 0, pictures = 0
        for file in files {
            guard let made = ImagePrep.prepare(file), !made.data.isEmpty, Int64(made.data.count) <= RoomFiles.maxFileBytes else { unread += 1; continue }
            guard ImagePrep.isImage(file) else {
                ready.append(RoomAttachment(name: made.name, data: made.data, thumbnail: nil))
                continue
            }
            let ext = (made.name as NSString).pathExtension.lowercased()
            let name = "photo-\(stamp)\(pictures == 0 ? "" : "-\(pictures + 1)").\(ext.isEmpty ? "jpg" : ext)"
            pictures += 1
            ready.append(RoomAttachment(name: name, data: made.data, thumbnail: UIImage(data: made.data)?.preparingThumbnail(of: CGSize(width: 168, height: 168))))
        }
        return (ready, unread)
    }
}

extension RoomAttachment: RoomDraftItem {
    /// Its token's key: the id it was picked with.
    var key: String { id.uuidString }
}

/// A box that takes files: the room's, a topic's (user #3113). `+`, a picture pasted and the strip above work on
/// either, with the same rules (`RoomDraftFiles`, `RoomFilesBox`); `sendError`: why a file was not taken, or the last
/// message did not go, said above the box.
protocol RoomAttaching: RoomFilesBox where Item == RoomAttachment {}

extension RoomAttaching {
    /// The pictures and files picked here to go with the next message.
    var attachments: [RoomAttachment] { files.items }
    /// Picked pictures are being read and shrunk: nothing goes meanwhile.
    var preparing: Bool { files.busy }
    /// How many more the next message may take.
    var attachmentRoom: Int { files.room }

    /// Files and folders of the Mac's (`+` › Files on Mac) join what waits above the box, by their paths.
    func attach(mac picks: [MacPick]) {
        let new = picks.filter { pick in !attachments.contains { $0.onMac && $0.path == pick.path } }
        let (tokens, why) = files.add(new.map(RoomAttachment.mac), reading: false)
        draft = RoomAttachTokens.appended(tokens, to: draft)
        sendError = why
    }

    /// Pictures and files picked here join what waits above the box, as far as a message takes them; each stands in
    /// the box as its token, at the end of what is written. The box waits for them from the pick (review #3241):
    /// `load` gets their bytes, and how many it could not, then they are made small off the main thread.
    @discardableResult
    func attach(reading load: @escaping @MainActor () async -> (files: [UploadFile], unread: Int)) -> Task<Void, Never> {
        attach(loading: {
            let got = await load()
            let picked = got.files
            guard !picked.isEmpty else { return ([], got.unread) }
            let made = await Task.detached(priority: .userInitiated) { RoomAttachment.prepared(picked) }.value
            return (made.ready, made.unread + got.unread)
        })
    }

    /// Files had at once: the camera's photo, pictures pasted (`unread`: those that could not be made files).
    @discardableResult
    func attach(_ picked: [UploadFile], unread: Int = 0) -> Task<Void, Never> {
        attach(reading: { (picked, unread) })
    }

    /// Pictures pasted into the box (its Paste, the keyboard's), as JPEG.
    func attach(pasted images: [UIImage]) {
        let made = PickedFiles.files(from: images)
        attach(made, unread: images.count - made.count)
    }

    func removeAttachment(_ id: UUID) {
        if let token = files.remove(id.uuidString) { draft = RoomAttachTokens.removing(token, from: draft) }
    }
}

extension RoomPageModel: RoomAttaching {}
extension RoomTopicModel: RoomAttaching {}

/// The files waiting to go with the next message, above the box: small, each with its `×`; while they are being
/// put on the Mac, how far that is.
struct RoomAttachmentStrip<Model: RoomAttaching & Observable>: View {
    let model: Model
    @Environment(\.interfaceLook) private var look

    private static var side: CGFloat { 56 }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !model.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.attachments) { item in tile(item) }
                    }
                    .padding(.top, 6).padding(.trailing, 6)
                }
            }
            if model.preparing {
                HStack(spacing: 6) { BrailleSpinner(color: .secondary); Text("Preparing").mono(11.5).foregroundStyle(.secondary) }
            }
        }
    }

    private func tile(_ item: RoomAttachment) -> some View {
        let radius: CGFloat = look.isClassic ? 9 : 0
        return ZStack {
            if let thumbnail = item.thumbnail {
                Image(uiImage: thumbnail).resizable().scaledToFill()
            } else {
                // A file: its kind and its name.
                VStack(spacing: 3) {
                    LookGlyph(icon: item.isFolder ? .folder : .doc, symbol: item.isFolder ? "folder" : item.onMac ? FileIcon.symbol(for: item.name) : "doc", size: 17, weight: .regular, tier: .bar).foregroundStyle(Theme.secondaryInk)
                    Text(item.name).mono(9).foregroundStyle(Theme.secondaryInk).lineLimit(1).truncationMode(.middle)
                }
                .padding(.horizontal, 3)
            }
        }
        .frame(width: Self.side, height: Self.side)
        .background(Theme.raised)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
        .overlay(alignment: .topTrailing) {
            Button { model.removeAttachment(item.id) } label: {
                LookGlyph(glyph: "×", symbol: "xmark", size: 11).fontWeight(.bold).foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: look.isClassic ? 10 : 0))
                    .frame(width: 32, height: 32, alignment: .topTrailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .offset(x: 6, y: -6)
            .accessibilityLabel("Remove \(item.name)")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.name)
    }
}

/// `+` beside a box that takes files, the room's or a topic's (user #924, #3113), with the same words in the same order
/// as the terminal's `+` (TerminalPage): Camera, Photos, Files of this phone, Files on Mac, Paste Image. What is picked
/// waits above the box and goes with the message: this phone's put into the room's shared folder, the Mac's by their
/// own paths (as the Mac's room attaches them).
struct RoomAttachMenu<Model: RoomAttaching & Observable>: View {
    let model: Model
    let room: String
    /// Who sits in the room: Files on Mac opens where the first of them works.
    let seats: [RoomSeat]
    @Binding var writing: Bool
    @Environment(AppModel.self) private var app
    @State private var pickingPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var pickingFiles = false
    @State private var takingPhoto = false
    @State private var browsingMac = false

    var body: some View {
        Menu {
            Button("Camera", systemImage: "camera") { writing = false; takingPhoto = true }
                .disabled(!CameraPicker.isAvailable)
            Button("Photos", systemImage: "photo.on.rectangle") { writing = false; pickingPhotos = true }
            Button("Files", systemImage: "folder") { writing = false; pickingFiles = true }
            Button("Files on Mac", systemImage: "laptopcomputer") { writing = false; browsingMac = true }
            Button("Paste Image", systemImage: "doc.on.clipboard") { pasteImages() }
        } label: {
            LookGlyph(glyph: "+", symbol: "plus", size: 19, weight: .medium, scale: 0.95)
                .foregroundStyle(Theme.secondaryInk).frame(width: 34, height: 34).contentShape(Rectangle())
        }
        .tint(Theme.ink)
        .disabled(model.preparing || model.attachmentRoom == 0)
        .opacity(model.attachmentRoom == 0 ? 0.4 : 1)
        .accessibilityLabel("attach")
        .photosPicker(isPresented: $pickingPhotos, selection: $photoItems, maxSelectionCount: max(1, model.attachmentRoom), matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            // Waited for from here, while Photos hands the bytes over (review #3241); those it does not, said.
            model.attach(reading: {
                let got = await PickedFiles.photos(items)
                return (got, items.count - got.count)
            })
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty else { return }
                // Those not read (too big, or unreadable) said with the rest that did not join (review #3248).
                model.attach(reading: {
                    let (files, skipped) = await Task.detached(priority: .userInitiated) { PickedFiles.read(urls) }.value
                    return (files, skipped.count)
                })
            case .failure(let failure): model.sendError = failure.localizedDescription
            }
        }
        .fullScreenCover(isPresented: $takingPhoto) {
            CameraPicker { data in
                takingPhoto = false
                if let data { model.attach([UploadFile(name: "photo.jpg", type: "image/jpeg", data: data)]) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $browsingMac) {
            MacFilesSheet(terminal: room, start: macStart) { picks in
                browsingMac = false
                model.attach(mac: picks)
            }
            .followsLook()
        }
    }

    /// Where Files on Mac opens: the folder the first local member seated works in, else where the Mac starts this phone.
    private var macStart: String? {
        let ids = seats.filter { !$0.isUser && !$0.isRemote && $0.left == nil }.compactMap(\.terminal)
        return ids.lazy.compactMap { id in app.terminals.terminals.first { $0.id == id }?.workdir }.first
    }

    private func pasteImages() {
        let images = PickedFiles.pastedImages()
        guard !images.isEmpty else { model.sendError = "剪贴板中无图片"; return }
        model.attach(images)
    }
}

/// A room's Markdown file to be shown rendered (user #1764): the file, and the shared folder its links are looked for in.
struct RoomMarkdownOpen: Identifiable {
    let ref: RoomFileRef
    let folder: String
    var id: String { ref.key }
}
