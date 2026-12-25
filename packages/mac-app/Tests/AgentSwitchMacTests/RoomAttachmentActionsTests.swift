import AgentSwitchMacCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import AgentSwitchMac

private actor StubRoomAssetTransport: HTTPTransport {
    private var payload: Data

    init(payload: Data) { self.payload = payload }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        (payload, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

/// Regression tests for `#5626`, `#5630`, and `#5633`:
/// - Local node `Save As…` for room images & files
/// - Drag-out (`NSItemProvider`) for local files/images, remote cached files, and remote loaded images
/// - `Copy Image` to clipboard
/// - `RoomPictureViewer` & bubble image `.contextMenu` items and macOS 27 icon visibility
@MainActor
final class RoomAttachmentActionsTests: XCTestCase {
    private var tmp: URL!

    override func setUp() async throws {
        tmp = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("mac-5626-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    private func makeTinyPNG(width: Int = 16, height: Int = 16) -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    private func makeModel(onThisMac: Bool, nodeId: String? = nil, transport: StubRoomAssetTransport? = nil,
                           folder: String? = nil, cache: RoomOpenFileCache = RoomOpenFileCache()) throws -> RoomsModel {
        let m = RoomsModel()
        m.demo = true
        m.pinned = "r1"
        m.onThisMac = onThisMac
        m.nodeId = nodeId
        let roomFolder = folder ?? (onThisMac ? tmp.path : "/remote/room")
        let json = #"{"room":{"id":"r1","name":"dev","topic":"","folder":"\#(roomFolder)","paused":false,"lastSeq":1,"readSeq":1},"messages":[],"seats":[],"reads":{}}"#
        m.show(demo: [], room: try JSONDecoder().decode(Room.self, from: Data(json.utf8)))
        if let transport {
            m.client = { DaemonClient(port: 4711, transport: transport) }
        }
        m.openFileCache = cache
        m.openDownloadsFolder = { [tmp] in tmp! }
        m.demo = false
        return m
    }

    private func waitUntil(_ label: String, _ check: @escaping @MainActor () async -> Bool) async throws {
        for _ in 0..<150 {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(label)")
    }

    private func hostWindow<V: View>(_ root: V, size: NSSize = NSSize(width: 640, height: 480)) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let sized = root.frame(width: size.width, height: size.height, alignment: .topLeading)
        let host = NSHostingView(rootView: sized)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func rightClickEvent(at pointInWindow: NSPoint, window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: pointInWindow,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
    }

    // MARK: - 1. Local Save As…

    func testLocalSaveAsCopiesFileOverwritesSafelyRevealsAndHandlesMissing() throws {
        let model = try makeModel(onThisMac: true)
        var revealed: [URL] = []
        model.revealWorkspaceFile = { revealed.append($0) }

        let src = tmp.appendingPathComponent("diagram.png")
        let png = makeTinyPNG()
        try png.write(to: src)

        // 1. Copy to new destination
        let dest = tmp.appendingPathComponent("exported.png")
        var offeredName: String?
        model.pickSaveDestination = { name in
            offeredName = name
            return dest
        }
        model.saveAs(file: src.path)
        XCTAssertEqual(offeredName, "diagram.png")
        XCTAssertEqual(try Data(contentsOf: dest), png)
        XCTAssertEqual(revealed, [dest])
        XCTAssertNil(model.problem)

        // 2. Overwrite existing destination safely
        try Data("stale-old-content".utf8).write(to: dest)
        model.saveAs(file: src.path)
        XCTAssertEqual(try Data(contentsOf: dest), png)
        XCTAssertEqual(revealed.count, 2)
        XCTAssertNil(model.problem)

        // 3. Saving onto the source itself reveals without deleting the source
        model.pickSaveDestination = { _ in src }
        model.saveAs(file: src.path)
        XCTAssertEqual(try Data(contentsOf: src), png)
        XCTAssertEqual(revealed.count, 3)

        // 4. Missing source reports problem without opening save panel
        var pickerCalled = false
        model.pickSaveDestination = { _ in pickerCalled = true; return dest }
        model.saveAs(file: tmp.appendingPathComponent("missing.png").path)
        XCTAssertFalse(pickerCalled)
        XCTAssertNotNil(model.problem)
    }

    // MARK: - 2. Drag-out Providers (Images & Ordinary Files, Local & Remote)

    func testDragProviderCoversLocalFilesRemoteCachedFilesAndRemoteLoadedImages() async throws {
        // Local node: image & ordinary file
        let localModel = try makeModel(onThisMac: true)
        let localDoc = tmp.appendingPathComponent("spec.pdf")
        try Data("pdf-data".utf8).write(to: localDoc)
        let localImg = tmp.appendingPathComponent("shot.png")
        try makeTinyPNG().write(to: localImg)

        XCTAssertTrue(localModel.canDragFile(localDoc.path))
        XCTAssertTrue(localModel.canDragFile(localImg.path))
        XCTAssertFalse(localModel.canDragFile(tmp.appendingPathComponent("absent.txt").path))
        XCTAssertNil(localModel.dragProvider(for: tmp.appendingPathComponent("absent.txt").path))

        let docProvider = try XCTUnwrap(localModel.dragProvider(for: localDoc.path))
        XCTAssertTrue(docProvider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier))
        let imgProvider = try XCTUnwrap(localModel.dragProvider(for: localImg.path))
        XCTAssertTrue(imgProvider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier))

        // Remote node: uncached non-image file is not draggable until downloaded into cache
        let transport = StubRoomAssetTransport(payload: Data("remote-report".utf8))
        let cache = RoomOpenFileCache()
        let remoteModel = try makeModel(onThisMac: false, nodeId: "node-b", transport: transport, cache: cache)
        var revealed: [URL] = []
        remoteModel.revealWorkspaceFile = { revealed.append($0) }
        remoteModel.notifyDownloadFinished = { _ in }

        let remoteDoc = "/remote/room/report.pdf"
        XCTAssertFalse(remoteModel.canDragFile(remoteDoc))
        XCTAssertNil(remoteModel.dragProvider(for: remoteDoc))

        let stampBefore = remoteModel.cachedFilesStamp
        remoteModel.fetch(file: remoteDoc, as: .download)
        try await waitUntil("remote doc cached") { revealed.count == 1 }
        XCTAssertGreaterThan(remoteModel.cachedFilesStamp, stampBefore)
        XCTAssertTrue(remoteModel.canDragFile(remoteDoc))
        let cachedDocProvider = try XCTUnwrap(remoteModel.dragProvider(for: remoteDoc))
        XCTAssertTrue(cachedDocProvider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier))

        // Remote image: before local file download, falls back to loaded NSImage + public.png
        let remotePngBytes = makeTinyPNG(width: 24, height: 24)
        let imgTransport = StubRoomAssetTransport(payload: remotePngBytes)
        let imgCache = RoomOpenFileCache()
        let remoteImgModel = try makeModel(onThisMac: false, nodeId: "node-c", transport: imgTransport, cache: imgCache)
        var imgRevealed: [URL] = []
        remoteImgModel.revealWorkspaceFile = { imgRevealed.append($0) }
        remoteImgModel.notifyDownloadFinished = { _ in }

        let remoteImg = "/remote/room/preview.png"
        _ = remoteImgModel.picture(remoteImg)
        try await waitUntil("remote picture thumb loaded") { remoteImgModel.loadedPicture(for: remoteImg) != nil }

        XCTAssertTrue(remoteImgModel.canDragFile(remoteImg))
        let memProvider = try XCTUnwrap(remoteImgModel.dragProvider(for: remoteImg))
        XCTAssertEqual(memProvider.suggestedName, "preview")
        XCTAssertTrue(memProvider.hasItemConformingToTypeIdentifier(UTType.png.identifier))
        XCTAssertFalse(memProvider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier))

        // Once downloaded into openFileCache, dragProvider upgrades to the real cached file URL
        remoteImgModel.fetch(file: remoteImg, as: .download)
        try await waitUntil("remote image cached to disk") { imgRevealed.count == 1 }
        let fileProvider = try XCTUnwrap(remoteImgModel.dragProvider(for: remoteImg))
        XCTAssertTrue(fileProvider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier))
    }

    // MARK: - 3. Copy Image

    func testCopyImageWritesPNGAndTIFFForLocalAndRemoteImages() throws {
        let localModel = try makeModel(onThisMac: true)
        let imgURL = tmp.appendingPathComponent("copy-me.png")
        let png = makeTinyPNG(width: 12, height: 12)
        try png.write(to: imgURL)

        let localBoard = NSPasteboard.withUniqueName()
        XCTAssertTrue(localModel.copyImage(at: imgURL.path, to: localBoard))
        XCTAssertEqual(localBoard.data(forType: .png), png)
        XCTAssertNotNil(NSImage(pasteboard: localBoard))

        let missingBoard = NSPasteboard.withUniqueName()
        XCTAssertFalse(localModel.copyImage(at: tmp.appendingPathComponent("gone.png").path, to: missingBoard))
        XCTAssertNotNil(localModel.problem)

        let remoteModel = try makeModel(onThisMac: false, nodeId: "node-b")
        let fallback = try XCTUnwrap(NSImage(data: png))
        let remoteBoard = NSPasteboard.withUniqueName()
        XCTAssertTrue(remoteModel.copyImage(at: "/remote/room/shot.png", fallback: fallback, to: remoteBoard))
        XCTAssertNotNil(remoteBoard.data(forType: .png))
        XCTAssertNotNil(NSImage(pasteboard: remoteBoard))
    }

    // MARK: - 4. Context Menus (`RoomPictureViewer` & Bubble Images)

    func testRoomPictureViewerContextMenuItemsAndIconsForLocalAndRemote() async throws {
        let png = makeTinyPNG(width: 120, height: 120)
        let imgURL = tmp.appendingPathComponent("viewer.png")
        try png.write(to: imgURL)

        // Local viewer menu
        let localModel = try makeModel(onThisMac: true)
        let localSet = RoomPictureSet(items: [.init(path: imgURL.path, from: "daemon", at: Date(), seq: 1)], index: 0)
        let (win1, host1) = hostWindow(
            RoomPictureViewer(model: localModel, set: localSet)
                .environment(\.interfaceLook, .classic)
        )
        defer { win1.close() }
        try await Task.sleep(for: .milliseconds(60))
        host1.layoutSubtreeIfNeeded()

        let center1 = NSPoint(x: host1.bounds.midX, y: host1.bounds.midY)
        let localMenu = try XCTUnwrap(host1.menu(for: try rightClickEvent(at: center1, window: win1)))
        let localTitles = localMenu.items.map(\.title)
        for title in ["Copy Image", "Save As…", "Open in Default App", "Show in Finder", "Copy Path"] {
            let item = try XCTUnwrap(localMenu.items.first(where: { $0.title == title }), "missing \(title) in \(localTitles)")
            XCTAssertNotNil(item.image, "expected SF Symbol on \(title)")
            if item.responds(to: NSSelectorFromString("preferredImageVisibility")) {
                XCTAssertEqual(item.value(forKey: "preferredImageVisibility") as? Int, 1, "expected visible icon on \(title)")
            }
        }
        XCTAssertFalse(localTitles.contains("Download"))
        XCTAssertFalse(localTitles.contains("Download and Open"))

        // Remote viewer menu
        let transport = StubRoomAssetTransport(payload: png)
        let remoteModel = try makeModel(onThisMac: false, nodeId: "node-r", transport: transport)
        let remotePath = "/remote/room/viewer.png"
        _ = remoteModel.largePicture(remotePath)
        try await waitUntil("remote large picture loaded") { remoteModel.loadedPicture(for: remotePath) != nil }

        let remoteSet = RoomPictureSet(items: [.init(path: remotePath, from: "daemon", at: Date(), seq: 2)], index: 0)
        let (win2, host2) = hostWindow(
            RoomPictureViewer(model: remoteModel, set: remoteSet)
                .environment(\.interfaceLook, .classic)
        )
        defer { win2.close() }
        try await Task.sleep(for: .milliseconds(60))
        host2.layoutSubtreeIfNeeded()

        let center2 = NSPoint(x: host2.bounds.midX, y: host2.bounds.midY)
        let remoteMenu = try XCTUnwrap(host2.menu(for: try rightClickEvent(at: center2, window: win2)))
        let remoteTitles = remoteMenu.items.map(\.title)
        for title in ["Copy Image", "Save As…", "Download", "Download and Open", "Copy Path"] {
            let item = try XCTUnwrap(remoteMenu.items.first(where: { $0.title == title }), "missing \(title) in \(remoteTitles)")
            XCTAssertNotNil(item.image, "expected SF Symbol on \(title)")
            if item.responds(to: NSSelectorFromString("preferredImageVisibility")) {
                XCTAssertEqual(item.value(forKey: "preferredImageVisibility") as? Int, 1, "expected visible icon on \(title)")
            }
        }
        XCTAssertFalse(remoteTitles.contains("Show in Finder"))
        XCTAssertFalse(remoteTitles.contains("Open in Default App"))
    }

    func testLocalBubbleImageContextMenuHasCopyImageSaveAsAndIcons() async throws {
        let png = makeTinyPNG(width: 120, height: 80)
        let imgURL = tmp.appendingPathComponent("bubble.png")
        try png.write(to: imgURL)

        let model = try makeModel(onThisMac: true)
        let encodedFiles = String(data: try JSONEncoder().encode([imgURL.path]), encoding: .utf8)!
        let json = """
        {"room":{"id":"r1","name":"dev","topic":"","paused":false,"lastSeq":1,"readSeq":1},
         "seats":[
           {"handle":"you","kind":"user","terminal":null,"face":null,"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null},
           {"handle":"daemon","kind":"session","terminal":"t1","face":null,"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":"idle","card":null}
         ],
         "messages":[
           {"seq":1,"from":"daemon","to":["you"],"text":"","at":1700000000000,"files":\(encodedFiles)}
         ],
         "receipts":{},"reads":{},"tasks":[],"claims":[]}
        """
        let room = try JSONDecoder().decode(Room.self, from: Data(json.utf8))
        let row = RoomRow(message: room.messages[0], continues: false, day: nil, forYou: false)
        let actions = RoomRowActions().withFiles(of: model)

        let (window, host) = hostWindow(
            ScrollView {
                RoomMessageRow(row: row, room: room, actions: actions)
            }
            .environment(\.interfaceLook, .classic),
            size: NSSize(width: 560, height: 260)
        )
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()

        // Hit the bubble image area below the sender header line (top-left of the row in non-flipped window coords).
        let imgPt = NSPoint(x: 90, y: 205)
        let menu = try XCTUnwrap(host.menu(for: try rightClickEvent(at: imgPt, window: window)))
        let titles = menu.items.map(\.title)
        for title in ["Copy Image", "Quick Look", "Open in Default App", "Show in Finder", "Save As…", "Copy Path"] {
            let item = try XCTUnwrap(menu.items.first(where: { $0.title == title }), "missing \(title) in \(titles)")
            XCTAssertNotNil(item.image, "expected SF Symbol on \(title)")
            if item.responds(to: NSSelectorFromString("preferredImageVisibility")) {
                XCTAssertEqual(item.value(forKey: "preferredImageVisibility") as? Int, 1, "expected visible icon on \(title)")
            }
        }
    }
}
