import XCTest
@testable import AgentSwitchMac
@testable import AgentSwitchMacCore

private actor StubFileTransport: HTTPTransport {
    private(set) var requests: [String] = []
    private var payload: Data = Data("pdf-bytes".utf8)
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func setPayload(_ data: Data) { payload = data }
    func hold() { held = true }
    func release() {
        held = false
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
    func waiterCount() -> Int { waiters.count }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        requests.append("\(request.httpMethod ?? "GET") \(path)")
        if held {
            await withCheckedContinuation { waiters.append($0) }
        }
        return (payload, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

/// Regression tests for `#5248`: remote room attachments and Files remote open cache & in-flight deduplication.
@MainActor
final class RoomsAttachmentFetchTests: XCTestCase {
    private var tmp: URL!

    override func setUp() async throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agentswitch-attach-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    private func makeModel(transport: StubFileTransport, nodeId: String = "node-a", roomId: String = "r1",
                           cache: RoomOpenFileCache, opened: @escaping (URL) -> Void) throws -> RoomsModel {
        let m = RoomsModel()
        m.demo = true
        m.pinned = roomId
        m.nodeId = nodeId
        let json = #"{"room":{"id":"\#(roomId)","name":"room","topic":"","folder":"/remote/proj","paused":false,"lastSeq":1,"readSeq":1},"messages":[],"seats":[],"reads":{}}"#
        m.show(demo: [], room: try JSONDecoder().decode(Room.self, from: Data(json.utf8)))
        m.client = { DaemonClient(port: 4711, transport: transport) }
        m.openFileCache = cache
        m.openDownloadsFolder = { [tmp] in tmp! }
        m.openWorkspaceFile = opened
        m.demo = false
        return m
    }

    private func waitUntil(_ label: String, _ check: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(label)")
    }

    func testRoomOpenReusesCachedDownloadAndRedownloadsAfterDeletion() async throws {
        let transport = StubFileTransport()
        let cache = RoomOpenFileCache()
        var opened: [URL] = []
        let m = try makeModel(transport: transport, cache: cache, opened: { opened.append($0) })

        // First click downloads once and opens report.pdf
        m.fetch(file: "/remote/proj/report.pdf", as: .open)
        try await waitUntil("first open") { opened.count == 1 }
        let firstURL = opened[0]
        XCTAssertEqual(firstURL.lastPathComponent, "report.pdf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))
        let countAfterFirst = await transport.requests.count
        XCTAssertEqual(countAfterFirst, 1)

        // Second click on same (node, room, path) reopens cached URL without network or duplicate file
        m.fetch(file: "/remote/proj/report.pdf", as: .open)
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(opened[1], firstURL)
        try await Task.sleep(for: .milliseconds(50))
        let countAfterSecond = await transport.requests.count
        XCTAssertEqual(countAfterSecond, 1)
        let filesInDir = try FileManager.default.contentsOfDirectory(atPath: tmp.path)
        XCTAssertEqual(filesInDir, ["report.pdf"])

        // If the user removes the file from Downloads, clicking again downloads it fresh
        try FileManager.default.removeItem(at: firstURL)
        m.fetch(file: "/remote/proj/report.pdf", as: .open)
        try await waitUntil("re-download after deletion") { opened.count == 3 }
        let countAfterDelete = await transport.requests.count
        XCTAssertEqual(countAfterDelete, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: opened[2].path))
    }

    func testRoomOpenDeduplicatesConcurrentClicksAndSeparatesNodes() async throws {
        let transport = StubFileTransport()
        await transport.hold()
        let cache = RoomOpenFileCache()
        var opened: [URL] = []
        let m = try makeModel(transport: transport, nodeId: "node-a", cache: cache, opened: { opened.append($0) })

        // Three rapid clicks while download is in flight -> only 1 request & 1 file
        m.fetch(file: "/remote/proj/spec.pdf", as: .open)
        m.fetch(file: "/remote/proj/spec.pdf", as: .open)
        m.fetch(file: "/remote/proj/spec.pdf", as: .open)
        try await waitUntil("request held") { await transport.waiterCount() == 1 }
        try await Task.sleep(for: .milliseconds(40))
        let reqsWhileHeld = await transport.requests.count
        XCTAssertEqual(reqsWhileHeld, 1)

        await transport.release()
        try await waitUntil("opened once") { opened.count == 1 }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(opened.count, 1)

        // Different node with same filename does NOT reuse node-a's cached copy
        let other = try makeModel(transport: transport, nodeId: "node-b", cache: cache, opened: { opened.append($0) })
        other.fetch(file: "/remote/proj/spec.pdf", as: .open)
        try await waitUntil("second node open") { opened.count == 2 }
        XCTAssertNotEqual(opened[0], opened[1])
        XCTAssertEqual(opened[1].lastPathComponent, "spec-2.pdf")
        let totalReqs = await transport.requests.count
        XCTAssertEqual(totalReqs, 2)
    }

    func testFilesColumnOpenCachesByVersionAndDeduplicatesConcurrentClicks() async throws {
        let transport = StubFileTransport()
        await transport.hold()
        let column = FilesColumn(node: "node-a", nodeName: "Node A", client: { DaemonClient(port: 4711, transport: transport) }, defaults: nil)
        defer { column.stop() }
        var opened: [URL] = []
        column.openWorkspaceFile = { opened.append($0) }

        let entryV1 = FileEntry(name: "notes.txt", kind: .file, size: 9, mtime: 1000, hidden: false, dim: false, locked: false, fixed: false, link: nil)
        column.stage(root: "/remote", levels: [FileLevel(path: "/remote", parent: "/", home: "/remote", entries: [entryV1])])

        // Two rapid open clicks on same file -> only 1 download and 1 open
        column.open("/remote/notes.txt")
        column.open("/remote/notes.txt")
        try await waitUntil("files request held") { await transport.waiterCount() == 1 }
        try await Task.sleep(for: .milliseconds(40))
        let heldReqs = await transport.requests.count
        XCTAssertEqual(heldReqs, 1)

        await transport.release()
        try await waitUntil("files first open") { opened.count == 1 }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(opened.count, 1)

        // Clicking open again with unchanged size/mtime reuses cached file with 0 new requests
        column.open("/remote/notes.txt")
        try await waitUntil("files cached reopen") { opened.count == 2 }
        XCTAssertEqual(opened[1], opened[0])
        let afterCacheReqs = await transport.requests.count
        XCTAssertEqual(afterCacheReqs, 1)

        // When remote file changes (mtime changes), cache misses and fetches updated file
        let entryV2 = FileEntry(name: "notes.txt", kind: .file, size: 9, mtime: 2000, hidden: false, dim: false, locked: false, fixed: false, link: nil)
        column.stage(root: "/remote", levels: [FileLevel(path: "/remote", parent: "/", home: "/remote", entries: [entryV2])])
        column.open("/remote/notes.txt")
        try await waitUntil("files updated open") { opened.count == 3 }
        XCTAssertNotEqual(opened[2], opened[0])
        let afterUpdateReqs = await transport.requests.count
        XCTAssertEqual(afterUpdateReqs, 2)
    }
}
