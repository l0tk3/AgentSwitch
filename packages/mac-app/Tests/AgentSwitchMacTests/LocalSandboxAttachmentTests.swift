import AppKit
import XCTest
@testable import AgentSwitchMac
@testable import AgentSwitchMacCore

private actor StubSandboxTransport: HTTPTransport {
    struct RequestRecord: Sendable {
        let method: String
        let path: String
        let body: Data?
    }

    private(set) var requests: [RequestRecord] = []
    private var roomUploadPath: String = "/Users/you/Library/Application Support/AgentSwitch/room-files/r1/staged.png"

    func setRoomUploadPath(_ path: String) { roomUploadPath = path }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        requests.append(RequestRecord(method: method, path: path, body: request.httpBody))

        let payload: Data
        let status: Int
        if method == "PUT", path.hasSuffix("/files/content") {
            payload = try JSONSerialization.data(withJSONObject: ["path": roomUploadPath])
            status = 201
        } else if method == "POST", path == "/uploads" {
            payload = try JSONSerialization.data(withJSONObject: [
                "files": [["id": "up-1", "name": "img.png", "size": 100, "type": "image/png"]]
            ])
            status = 200
        } else if method == "POST", path.hasSuffix("/attach") {
            payload = try JSONSerialization.data(withJSONObject: [
                "files": [["name": "drop.png", "path": "/staged/drop.png", "size": 100]],
                "reusable": true
            ])
            status = 200
        } else {
            payload = Data("{}".utf8)
            status = 200
        }
        return (payload, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor
final class LocalSandboxAttachmentTests: XCTestCase {
    private var tmpHome: URL!

    override func setUp() async throws {
        // Use /tmp (outside /var/folders/) so normal paths like Desktop/note.txt are not classified as ephemeral drag folders.
        tmpHome = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("mac-5620-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpHome, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tmpHome)
    }

    private func makeTinyPNG() -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        return rep.representation(using: .png, properties: [:])!
    }

    private func writeFile(_ rel: String, data: Data) throws -> URL {
        let url = tmpHome.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    private func makeLocalRoomModel(transport: StubSandboxTransport) throws -> RoomsModel {
        let m = RoomsModel()
        m.demo = true
        m.pinned = "r1"
        m.nodeId = nil // local Mac
        m.sandboxHome = tmpHome.path
        let json = #"{"room":{"id":"r1","name":"room","topic":"","folder":"/Users/you/Library/Application Support/AgentSwitch/room-files/r1","paused":false,"lastSeq":1,"readSeq":1},"messages":[],"seats":[],"reads":{}}"#
        m.show(demo: [], room: try JSONDecoder().decode(Room.self, from: Data(json.utf8)))
        m.client = { DaemonClient(port: 4711, transport: transport) }
        return m
    }

    private func makeLocalPaneRecord(transport: StubSandboxTransport) -> PaneRecord {
        let rec = PaneRecord()
        rec.sandboxHome = tmpHome.path
        let info = TerminalInfo(
            id: "t1", harness: "claude-code", cwd: tmpHome.path, workdir: tmpHome.path,
            name: "term", status: "running", cols: 80, rows: 24, createdAt: 0
        )
        rec.follow(info, client: { DaemonClient(port: 4711, transport: transport) }) { _, _ in }
        return rec
    }

    private func waitUntil(_ condition: @escaping @MainActor () async -> Bool) async {
        for _ in 0..<50 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: - A. Chat Room

    func testRoomLocalDropStagesSandboxFileAndKeepsNormalFileZeroCopy() async throws {
        let transport = StubSandboxTransport()
        let stagedPath = "/Users/you/Library/Application Support/AgentSwitch/room-files/r1/wechat.png"
        await transport.setRoomUploadPath(stagedPath)
        let model = try makeLocalRoomModel(transport: transport)

        let normal = try writeFile("Desktop/note.txt", data: Data("hello".utf8))
        let sandbox = try writeFile("Library/Containers/com.tencent.xinWeChat/Data/wechat.png", data: makeTinyPNG())

        model.attach(urls: [normal, sandbox])

        await waitUntil { model.files.contains(stagedPath) }

        XCTAssertTrue(model.files.contains(normal.path), "Normal Desktop file stays zero-copy direct path")
        XCTAssertTrue(model.files.contains(stagedPath), "WeChat container image is staged into room shared folder")
        XCTAssertFalse(model.files.contains(sandbox.path), "Unreadable container path must never be attached directly")

        let reqs = await transport.requests
        XCTAssertEqual(reqs.filter { $0.method == "PUT" && $0.path == "/rooms/r1/files/content" }.count, 1)
    }

    func testRoomLocalPasteFallsBackToClipboardImageWhenSandboxURLUnreadable() async throws {
        let transport = StubSandboxTransport()
        let stagedPath = "/Users/you/Library/Application Support/AgentSwitch/room-files/r1/pasted.png"
        await transport.setRoomUploadPath(stagedPath)
        let model = try makeLocalRoomModel(transport: transport)

        let board = NSPasteboard.withUniqueName()
        board.clearContents()
        let unreadableContainerURL = tmpHome.appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data/missing.jpg")
        board.writeObjects([unreadableContainerURL as NSURL])
        board.setData(makeTinyPNG(), forType: .png)

        model.pasteFromClipboard(from: board)

        await waitUntil { model.files.contains(stagedPath) }

        XCTAssertEqual(model.files, [stagedPath])
        XCTAssertNil(model.problem)
    }

    // MARK: - B. Simple View (PaneRecord)

    func testSimpleViewStagesSandboxFileAsInMemoryUploadAndPreservesSensitivePrompt() throws {
        let transport = StubSandboxTransport()
        let record = makeLocalPaneRecord(transport: transport)

        let normal = try writeFile("Desktop/readme.md", data: Data("ok".utf8))
        let sandboxImg = try writeFile("Library/Containers/com.tencent.xinWeChat/Data/photo.png", data: makeTinyPNG())
        let sandboxSecret = try writeFile("Library/Containers/com.example.app/Data/.env", data: Data("SECRET=1".utf8))

        var offered: [FilesPick] = []
        record.onFiles = { picks in offered = picks }

        record.attach(urls: [normal, sandboxImg, sandboxSecret])

        XCTAssertEqual(offered.count, 3)
        // Normal file: not staged in memory, direct path.
        XCTAssertNil(offered[0].staged)
        XCTAssertFalse(offered[0].sensitive)
        // Sandbox image: pre-read immediately while drag permission is active.
        XCTAssertNotNil(offered[1].staged)
        XCTAssertFalse(offered[1].sensitive)
        // Sensitive file inside container: NOT read before user confirmation!
        XCTAssertTrue(offered[2].sensitive)
        XCTAssertNil(offered[2].staged, "Sensitive file must not be read before user confirmation")

        // User confirms all 3 picks:
        record.attach(picks: offered)
        XCTAssertEqual(record.draftFiles.count, 3)
        XCTAssertEqual(record.draftFiles[0].path, normal.path)
        XCTAssertNil(record.draftFiles[0].pasted)
        XCTAssertNil(record.draftFiles[1].path, "Staged sandbox image uses nil path so send() uploads via /uploads")
        XCTAssertNotNil(record.draftFiles[1].pasted)
        XCTAssertNil(record.draftFiles[2].path, "Confirmed sensitive container file is staged via /uploads instead of raw container path")
        XCTAssertNotNil(record.draftFiles[2].pasted)
    }

    func testSimpleViewPasteFallsBackToClipboardImageOnUnreadableSandboxURL() {
        let transport = StubSandboxTransport()
        let record = makeLocalPaneRecord(transport: transport)

        let board = NSPasteboard.withUniqueName()
        board.clearContents()
        let unreadableContainerURL = tmpHome.appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data/missing.jpg")
        board.writeObjects([unreadableContainerURL as NSURL])
        board.setData(makeTinyPNG(), forType: .png)

        record.pasteFromClipboard(from: board)

        XCTAssertEqual(record.draftFiles.count, 1)
        XCTAssertNil(record.draftFiles[0].path)
        XCTAssertNotNil(record.draftFiles[0].pasted)
        XCTAssertNil(record.error)
    }

    // MARK: - C. Raw Terminal (TerminalScreenController)

    func testRawTerminalDropStagesLocalSandboxFileAndPasteInterceptsSandboxClipboard() async throws {
        let transport = StubSandboxTransport()
        let screen = TerminalScreenController(client: { DaemonClient(port: 4711, transport: transport) })
        screen.sandboxHome = tmpHome.path
        screen.attachmentCache = TerminalAttachmentCache()
        screen.show("t1", keyboard: false)

        // 1. Local sandbox drop stages via /uploads + /terminals/t1/attach.
        let pngBytes = makeTinyPNG()
        let sandboxImg = try writeFile("Library/Containers/com.tencent.xinWeChat/Data/drop.png", data: pngBytes)
        let dropBoard = NSPasteboard.withUniqueName()
        dropBoard.clearContents()
        dropBoard.writeObjects([sandboxImg as NSURL])
        XCTAssertTrue(screen.drop(dropBoard))

        let clientScope = TerminalAttachmentCache.Scope(client: DaemonClient(port: 4711, transport: transport), terminalId: "t1")
        let sha = TerminalAttachmentCache.sha256Hex(pngBytes)
        await waitUntil {
            screen.attachmentCache.lookup(scope: clientScope, name: "drop.png", sha256: sha) != nil
        }
        let afterDrop = await transport.requests
        XCTAssertEqual(afterDrop.filter { $0.method == "POST" && $0.path == "/uploads" }.count, 1)
        XCTAssertEqual(afterDrop.filter { $0.method == "POST" && $0.path == "/terminals/t1/attach" }.count, 1)

        // 1b. Dropping the exact same sandbox image again reuses #5378 attachmentCache (no second /uploads call).
        XCTAssertTrue(screen.drop(dropBoard))
        await waitUntil {
            let reqs = await transport.requests
            return reqs.filter { $0.method == "POST" && $0.path == "/terminals/t1/attach" }.count >= 2
        }
        let afterRepeatDrop = await transport.requests
        XCTAssertEqual(afterRepeatDrop.filter { $0.method == "POST" && $0.path == "/uploads" }.count, 1, "Repeat drop reuses cached upload")
        XCTAssertEqual(afterRepeatDrop.filter { $0.method == "POST" && $0.path == "/terminals/t1/attach" }.count, 2)

        // 2. Normal Finder copy pasteSent returns false (preserves standard text paste).
        let normalFile = try writeFile("Desktop/hello.txt", data: Data("hi".utf8))
        let normalBoard = NSPasteboard.withUniqueName()
        normalBoard.clearContents()
        normalBoard.writeObjects([normalFile as NSURL])
        normalBoard.setString("hello.txt", forType: .string)
        XCTAssertFalse(screen.pasteSent(from: normalBoard))

        // 3. WeChat ⌘C/⌘V with unreadable container URL + PNG bytes intercepts and falls back to clipboard PNG!
        let wechatBoard = NSPasteboard.withUniqueName()
        wechatBoard.clearContents()
        let missingURL = tmpHome.appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data/cant-read.jpg")
        wechatBoard.writeObjects([missingURL as NSURL])
        wechatBoard.setString("cant-read.jpg", forType: .string)
        wechatBoard.setData(makeTinyPNG(), forType: .png)
        XCTAssertTrue(screen.pasteSent(from: wechatBoard))

        await waitUntil {
            let reqs = await transport.requests
            return reqs.filter { $0.method == "POST" && $0.path == "/terminals/t1/attach" }.count >= 3
        }
        let afterPaste = await transport.requests
        XCTAssertGreaterThanOrEqual(afterPaste.filter { $0.method == "POST" && $0.path == "/terminals/t1/attach" }.count, 3)

        // 4. Sensitive file inside container asks via onFiles without pre-reading!
        let sensitiveFile = try writeFile("Library/Containers/com.app/Data/.env", data: Data("KEY=1".utf8))
        var asked: [FilesPick] = []
        screen.onFiles = { picks in asked = picks }
        let secretBoard = NSPasteboard.withUniqueName()
        secretBoard.clearContents()
        secretBoard.writeObjects([sensitiveFile as NSURL])
        XCTAssertTrue(screen.drop(secretBoard))
        XCTAssertEqual(asked.count, 1)
        XCTAssertTrue(asked[0].sensitive)
        XCTAssertNil(asked[0].staged, "Sensitive file inside container must never be read before confirmation")
    }
}
