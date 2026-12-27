import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

private actor CrossNodeRoomsTransport: HTTPTransport {
    private(set) var calls: [(method: String, path: String, body: String)] = []
    private var responses: [String: (Int, String)] = [:]
    private var gatedPaths: Set<String> = []
    private var gateContinuations: [String: CheckedContinuation<Void, Never>] = [:]
    private var gateArrived: [String: CheckedContinuation<Void, Never>] = [:]

    func respond(_ key: String, status: Int = 200, body: String) {
        responses[key] = (status, body)
    }

    func gate(_ key: String) {
        gatedPaths.insert(key)
    }

    func waitUntilEntered(_ key: String) async {
        if gateContinuations[key] != nil { return }
        await withCheckedContinuation { cont in
            if gateContinuations[key] != nil { cont.resume() } else { gateArrived[key] = cont }
        }
    }

    func release(_ key: String) {
        gatedPaths.remove(key)
        gateContinuations.removeValue(forKey: key)?.resume()
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let body = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let key = "\(method) \(path)"
        calls.append((method, path, body))
        if gatedPaths.contains(key) {
            await withCheckedContinuation { cont in
                gateContinuations[key] = cont
                gateArrived.removeValue(forKey: key)?.resume()
            }
        }
        let (status, res) = responses[key] ?? (200, #"{"ok":true}"#)
        return (Data(res.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

/// Cross-node channel UI, state, and real-component render tests (`#6064`).
@MainActor
final class RoomsCrossNodeTests: XCTestCase {
    private func waitUntil(_ label: String, _ check: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(label)")
    }

    func testOpenAddLoadsPeersAndFinishSeatsRemoteTerminalsWithNodeId() async throws {
        let transport = CrossNodeRoomsTransport()
        let roomJSON = #"""
        {
          "room":{"id":"r1","name":"Cross-Node Dev","topic":"Ship #6064","paused":false,"lastSeq":1,"readSeq":1},
          "messages":[],
          "seats":[
            {"handle":"you","kind":"user","terminal":null,"joinedAt":1,"addedBy":"you","canAdd":true,"byAgent":false,"muted":false,"state":null,"card":null}
          ],
          "reads":{}
        }
        """#
        let peersJSON = #"""
        {
          "peers":[
            {
              "id":"peer-studio",
              "name":"Mac Studio",
              "kind":"mac",
              "online":true,
              "terminals":[
                {"id":"t-r1","name":"studio-claude","harness":"claude-code","workdir":"/Users/you/Projects/API","status":"idle","model":"claude-sonnet-4-6"}
              ]
            },
            {
              "id":"peer-mini",
              "name":"Mac mini",
              "kind":"mac",
              "online":false,
              "terminals":[]
            }
          ]
        }
        """#
        await transport.respond("GET /rooms/peers", body: peersJSON)
        await transport.respond("GET /terminals", body: #"{"terminals":[{"id":"t-local","harness":"agy","cwd":"/work","name":"local-agy","status":"idle","createdAt":1}],"agents":["agy"]}"#)
        await transport.respond("GET /rooms", body: #"{"rooms":[{"id":"r1","name":"Cross-Node Dev"}]}"#)
        await transport.respond("GET /rooms/r1", body: roomJSON)
        await transport.respond("POST /rooms/r1/seats", status: 201, body: #"{"ok":true}"#)
        await transport.respond("POST /rooms", status: 201, body: #"{"room":{"id":"r2","name":"New Cross","topic":"","paused":false,"lastSeq":0,"readSeq":0},"problems":[]}"#)
        await transport.respond("POST /rooms/r2/seats", status: 201, body: #"{"ok":true}"#)
        await transport.respond("GET /rooms/r2", body: roomJSON.replacingOccurrences(of: "\"r1\"", with: "\"r2\""))

        let model = RoomsModel()
        model.demo = true
        model.pinned = "r1"
        model.show(demo: [], room: try JSONDecoder().decode(Room.self, from: Data(roomJSON.utf8)))
        model.client = { DaemonClient(port: 4711, transport: transport) }
        model.demo = false

        model.open(.add)
        try await waitUntil("peers loaded") { model.peers.count == 2 && !model.loadingPeers }
        XCTAssertEqual(model.peers.map(\.name), ["Mac Studio", "Mac mini"])
        XCTAssertEqual(model.peers.map(\.online), [true, false])

        // Finish `.add` with one local and one remote terminal.
        model.finish(
            name: "",
            topic: "",
            picked: ["t-local"],
            pickedRemote: [.init(nodeId: "peer-studio", terminal: "t-r1")]
        )
        try await waitUntil("both seats posted") {
            let posts = await transport.calls.filter { $0.method == "POST" && $0.path == "/rooms/r1/seats" }
            return posts.count == 2
        }
        let addPosts = await transport.calls.filter { $0.method == "POST" && $0.path == "/rooms/r1/seats" }
        XCTAssertEqual(addPosts.count, 2)
        XCTAssertTrue(addPosts[0].body.contains("\"t-local\""))
        XCTAssertFalse(addPosts[0].body.contains("nodeId"))
        XCTAssertTrue(addPosts[1].body.contains("\"t-r1\""))
        XCTAssertTrue(addPosts[1].body.contains("\"peer-studio\""))
        XCTAssertFalse(addPosts[1].body.contains("canAdd"))

        // Finish `.new` with a remote terminal also seats it after room creation.
        model.open(.new)
        model.finish(
            name: "New Cross",
            topic: "",
            picked: [],
            pickedRemote: [.init(nodeId: "peer-studio", terminal: "t-r1")]
        )
        try await waitUntil("new room remote seat posted") {
            await transport.calls.contains { $0.method == "POST" && $0.path == "/rooms/r2/seats" && $0.body.contains("peer-studio") }
        }

        // Switching nodes (`reset()`) clears cached peers cleanly.
        model.reset()
        XCTAssertTrue(model.peers.isEmpty)
        XCTAssertFalse(model.loadingPeers)
    }

    func testRemoteSeatModelGuardsBlockAdminEndResumeAndProxySettings() async throws {
        let transport = CrossNodeRoomsTransport()
        let roomJSON = #"""
        {
          "room":{"id":"r1","name":"Cross-Node Dev","topic":"","paused":false,"lastSeq":1,"readSeq":1},
          "messages":[],
          "seats":[
            {"handle":"studio-claude","kind":"session","terminal":"t-r1","nodeId":"peer-studio","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle","from":"Mac Studio","kit":true,"failed":{"at":555,"line":"502","session":"sess-1"},"card":{"agent":"claude-code","name":"studio-claude","cwd":"/w","model":"claude-sonnet-4-6","effort":"medium","profile":"Default","profileId":"default","node":"Mac Studio","sets":true}}
          ],
          "reads":{}
        }
        """#
        await transport.respond("GET /rooms/r1/seats/studio-claude/models", body: #"""
        {
          "terminal":{"id":"t-r1","harness":"claude-code","cwd":"/w","name":"studio-claude","status":"idle","createdAt":1,"agentSessionId":"sess-1","profileId":"default","sets":true},
          "models":{"claude-code":[{"id":"claude-sonnet-4-6","name":"Sonnet 4.6","efforts":["low","medium","high"]},{"id":"claude-opus-4-6","name":"Opus 4.6","efforts":["medium","high"]}]},
          "efforts":{"claude-code":["low","medium","high"]},
          "profileModels":{}
        }
        """#)
        await transport.respond("GET /rooms/r1/seats/studio-claude/profiles", body: #"""
        {"agents":{"claude-code":{"current":"default","creatable":true,"profiles":[{"id":"default","name":"Default","kind":"subscription","color":"blue"},{"id":"work","name":"Work","kind":"subscription","color":"mint"}]}}}
        """#)
        await transport.respond("GET /rooms/r1", body: roomJSON)
        await transport.respond("GET /rooms", body: #"{"rooms":[{"id":"r1","name":"Cross-Node Dev"}]}"#)

        let model = RoomsModel()
        model.demo = true
        model.pinned = "r1"
        model.show(demo: [], room: try JSONDecoder().decode(Room.self, from: Data(roomJSON.utf8)))
        model.client = { DaemonClient(port: 4711, transport: transport) }
        model.demo = false

        // Forbidden actions (Admin / End / Delete / Resume) MUST still be blocked with zero HTTP calls.
        model.setCanAdd(true, seat: "studio-claude")
        model.end(seat: "studio-claude", delete: false)
        model.end(seat: "studio-claude", delete: true)
        model.resume(seat: "studio-claude")
        try await Task.sleep(for: .milliseconds(50))
        let blockedCalls = await transport.calls
        XCTAssertTrue(blockedCalls.isEmpty, "Forbidden actions on remote seat must not fire requests: \(blockedCalls)")

        // Stage 2 (#6229): loadRemoteSeat populates model/effort options and Continue As choices via Host A proxy.
        model.loadRemoteSeat("studio-claude")
        try await waitUntil("remote seat models and profiles loaded") {
            model.remoteSeatModels["studio-claude"] != nil && model.remoteSeatProfiles["studio-claude"] != nil
        }
        let seat = try XCTUnwrap(model.room?.seat("studio-claude"))
        XCTAssertEqual(model.seatModelOptions(for: seat).map(\.id), ["claude-sonnet-4-6", "claude-opus-4-6"])
        XCTAssertEqual(model.seatEffortLevels(for: seat), ["low", "medium", "high"])
        let choices = model.remoteContinueChoices(for: seat)
        XCTAssertEqual(choices.map(\.id), ["work"])
        let targetProfile = try XCTUnwrap(choices.first)

        // Model, Effort, Continue As (omitting mode), Retry, and Kick all route through room-scoped endpoints.
        model.setSeatModel("claude-opus-4-6", seat: "studio-claude")
        try await waitUntil("remote model posted") {
            await transport.calls.contains { $0.method == "POST" && $0.path == "/rooms/r1/seats/studio-claude/model" } && !model.seatChanging.contains("studio-claude")
        }
        model.setSeatEffort("high", seat: "studio-claude")
        try await waitUntil("remote effort posted") {
            await transport.calls.contains { $0.method == "POST" && $0.path == "/rooms/r1/seats/studio-claude/effort" } && !model.seatChanging.contains("studio-claude")
        }
        model.continueAsRemote(seat: "studio-claude", profile: targetProfile)
        try await waitUntil("remote continue-as posted") {
            await transport.calls.contains { $0.method == "POST" && $0.path == "/rooms/r1/seats/studio-claude/continue-as" }
        }
        let continueCall = await transport.calls.first { $0.path == "/rooms/r1/seats/studio-claude/continue-as" }
        XCTAssertTrue(continueCall?.body.contains("\"work\"") == true)
        XCTAssertFalse(continueCall?.body.contains("\"mode\"") == true, "remote continue-as must omit mode")

        model.retry([seat])
        try await waitUntil("remote retry posted") {
            await transport.calls.contains { $0.method == "POST" && $0.path == "/rooms/r1/seats/studio-claude/retry" }
        }

        // Kick (DELETE without close=) IS allowed on a remote seat.
        model.kick(seat: "studio-claude")
        try await waitUntil("kick posted") {
            await transport.calls.contains { $0.method == "DELETE" && $0.path == "/rooms/r1/seats/studio-claude" }
        }
    }

    func testContinueAsRemoteRefreshesRemoteSeatOnlyAfterSwitchAndRoomLoadComplete() async throws {
        let transport = CrossNodeRoomsTransport()
        let beforeRoomJSON = #"""
        {
          "room":{"id":"r1","name":"Cross-Node Dev","topic":"","paused":false,"lastSeq":1,"readSeq":1},
          "messages":[],
          "seats":[
            {"handle":"studio-claude","kind":"session","terminal":"t-r1","nodeId":"peer-studio","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle","from":"Mac Studio","kit":true,"card":{"agent":"claude-code","name":"studio-claude","cwd":"/w","model":"claude-sonnet-4-6","profile":"Default","profileId":"default","node":"Mac Studio","sets":true}}
          ],
          "reads":{}
        }
        """#
        let afterRoomJSON = #"""
        {
          "room":{"id":"r1","name":"Cross-Node Dev","topic":"","paused":false,"lastSeq":1,"readSeq":1},
          "messages":[],
          "seats":[
            {"handle":"studio-claude","kind":"session","terminal":"t-r2","nodeId":"peer-studio","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle","from":"Mac Studio","kit":true,"card":{"agent":"claude-code","name":"studio-claude","cwd":"/w","model":"claude-opus-4-6","profile":"Work","profileId":"work","node":"Mac Studio","sets":true}}
          ],
          "reads":{}
        }
        """#
        await transport.respond("GET /rooms/r1/seats/studio-claude/models", body: #"""
        {"terminal":{"id":"t-r1","harness":"claude-code","cwd":"/w","name":"studio-claude","status":"idle","createdAt":1,"agentSessionId":"sess-1","profileId":"default","sets":true},"models":{},"efforts":{},"profileModels":{}}
        """#)
        await transport.respond("GET /rooms/r1/seats/studio-claude/profiles", body: #"""
        {"agents":{"claude-code":{"current":"default","creatable":true,"profiles":[{"id":"default","name":"Default","kind":"subscription"},{"id":"work","name":"Work","kind":"subscription"}]}}}
        """#)
        await transport.respond("GET /rooms/r1", body: afterRoomJSON)
        await transport.respond("GET /rooms", body: #"{"rooms":[{"id":"r1","name":"Cross-Node Dev"}]}"#)

        let model = RoomsModel()
        model.demo = true
        model.pinned = "r1"
        model.show(demo: [], room: try JSONDecoder().decode(Room.self, from: Data(beforeRoomJSON.utf8)))
        model.client = { DaemonClient(port: 4711, transport: transport) }
        model.demo = false

        // Seed initial cache with t-r1.
        model.loadRemoteSeat("studio-claude")
        try await waitUntil("initial cache populated") { model.remoteSeatModels["studio-claude"]?.terminal?.id == "t-r1" }
        let callsBeforeSwitch = await transport.calls.count

        // Gate POST /continue-as so we can verify no premature /models or /profiles refresh runs while switching.
        await transport.gate("POST /rooms/r1/seats/studio-claude/continue-as")
        await transport.respond("GET /rooms/r1/seats/studio-claude/models", body: #"""
        {"terminal":{"id":"t-r2","harness":"claude-code","cwd":"/w","name":"studio-claude","status":"idle","createdAt":2,"agentSessionId":"sess-2","profileId":"work","sets":true},"models":{},"efforts":{},"profileModels":{}}
        """#)

        let target = AgentProfile(id: "work", name: "Work", color: "mint")
        model.continueAsRemote(seat: "studio-claude", profile: target)
        await transport.waitUntilEntered("POST /rooms/r1/seats/studio-claude/continue-as")
        try await Task.sleep(for: .milliseconds(40))

        let midCalls = Array((await transport.calls).dropFirst(callsBeforeSwitch))
        XCTAssertEqual(midCalls.map { "\($0.method) \($0.path)" }, ["POST /rooms/r1/seats/studio-claude/continue-as"],
                       "must NOT fetch /models or /profiles before continue-as completes (#6253)")

        // Release continue-as and verify load() + fresh t-r2 cache follow strictly in order.
        await transport.release("POST /rooms/r1/seats/studio-claude/continue-as")
        try await waitUntil("fresh remote seat cache loaded with t-r2") {
            model.remoteSeatModels["studio-claude"]?.terminal?.id == "t-r2"
        }
        let postCalls = Array((await transport.calls).dropFirst(callsBeforeSwitch)).map { "\($0.method) \($0.path)" }
        let idxSwitch = try XCTUnwrap(postCalls.firstIndex(of: "POST /rooms/r1/seats/studio-claude/continue-as"))
        let idxRoom = try XCTUnwrap(postCalls.firstIndex(of: "GET /rooms/r1"))
        let idxModels = try XCTUnwrap(postCalls.firstIndex(of: "GET /rooms/r1/seats/studio-claude/models"))
        XCTAssertLessThan(idxSwitch, idxRoom)
        XCTAssertLessThan(idxRoom, idxModels)
    }

    func testSplitTrustAskingSeparatesLocalAndRemoteAndExcludesElsewhere() throws {
        let json = #"""
        [
          {"handle":"local-ask","kind":"session","terminal":"t-1","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"waiting","asks":{"title":"Trust?","options":["Yes"],"trust":true}},
          {"handle":"remote-ask","kind":"session","terminal":"t-r1","nodeId":"peer-studio","from":"Mac Studio","joinedAt":2,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"waiting","asks":{"title":"Trust?","options":["Yes"],"trust":true}},
          {"handle":"elsewhere-ask","kind":"session","terminal":"t-r2","nodeId":"peer-studio","from":"Mac Studio","joinedAt":3,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"waiting","elsewhere":true,"asks":{"title":"Trust?","options":["Yes"],"trust":true}}
        ]
        """#
        let seats = try JSONDecoder().decode([RoomSeat].self, from: Data(json.utf8))
        let split = RoomView.splitTrustAsking(seats)
        XCTAssertEqual(split.local.map(\.handle), ["local-ask"], "remote seats must never enter local trustAll banner (#6253)")
        XCTAssertEqual(split.remote.map(\.handle), ["remote-ask"], "elsewhere seats must be excluded from both trust banners")
    }

    func testRemoteMemberCardOmitsAdminToggleInClassicAndPixel() throws {
        let localJSON = #"""
        {"handle":"local-agy","kind":"session","terminal":"t-1","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle","kit":true,"card":{"agent":"agy","name":"local-agy","cwd":"/Users/you/Projects/AgentSwitch","model":"gemini-4-neon-high","profile":"Default","node":null}}
        """#
        let remoteJSON = #"""
        {"handle":"studio-claude","kind":"session","terminal":"t-r1","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle","from":"Mac Studio","kit":true,"card":{"agent":"claude-code","name":"studio-claude","cwd":"/Users/you/Projects/API","model":"claude-sonnet-4-6","profile":"Work","node":"Mac Studio"}}
        """#
        let local = try JSONDecoder().decode(RoomSeat.self, from: Data(localJSON.utf8))
        let remote = try JSONDecoder().decode(RoomSeat.self, from: Data(remoteJSON.utf8))
        XCTAssertFalse(local.isRemote)
        XCTAssertTrue(remote.isRemote)
        XCTAssertEqual(remote.remoteNodeName, "Mac Studio")

        for look in [InterfaceLook.classic, .pixel] {
            let localHost = NSHostingView(rootView: RoomMemberCard(
                seat: local,
                home: "/Users/you",
                setCanAdd: { _ in },
                setMuted: { _ in },
                resume: {},
                mention: {},
                kick: {}
            ).environment(\.interfaceLook, look))

            let remoteHost = NSHostingView(rootView: RoomMemberCard(
                seat: remote,
                home: "/Users/you",
                setCanAdd: { _ in },
                setMuted: { _ in },
                resume: {},
                mention: {},
                kick: {}
            ).environment(\.interfaceLook, look))

            let localSize = localHost.fittingSize
            let remoteSize = remoteHost.fittingSize
            XCTAssertGreaterThan(remoteSize.width, 280)
            XCTAssertGreaterThan(remoteSize.height, 180)
            XCTAssertLessThan(remoteSize.height, localSize.height, "Remote seat card should hide the Admin toggle row in \(look)")
        }

        // Remote seat with `card == nil` still renders a taller card (with fallback `Node` row) than a cardless local seat.
        let cardlessRemoteJSON = #"""
        {"handle":"mini-codex","kind":"session","terminal":"t-r2","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"offline","from":"Mac mini","kit":true,"card":null}
        """#
        let cardlessRemote = try JSONDecoder().decode(RoomSeat.self, from: Data(cardlessRemoteJSON.utf8))
        XCTAssertNil(cardlessRemote.card)
        XCTAssertEqual(cardlessRemote.remoteNodeName, "Mac mini")
        let cardlessHost = NSHostingView(rootView: RoomMemberCard(
            seat: cardlessRemote,
            home: "/Users/you",
            setCanAdd: { _ in },
            setMuted: { _ in },
            resume: {},
            mention: {},
            kick: {}
        ).environment(\.interfaceLook, .classic))
        XCTAssertGreaterThan(cardlessHost.fittingSize.width, 280)
        XCTAssertGreaterThan(cardlessHost.fittingSize.height, 120)
    }

    // MARK: - Real Component UI Rendering & Visual Verification

    private func host<V: View>(_ view: V, appearance: NSAppearance.Name, size: NSSize) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let root = view.frame(width: size.width, height: size.height, alignment: .topLeading)
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: appearance)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    private func snapshot(_ view: NSView, to url: URL) throws {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: url)
        }
    }

    func testCrossNodeRealComponentPreviewsRenderCleanly() throws {
        let renderDir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_6064_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }

        let savedLook = UserDefaults.standard.string(forKey: InterfaceLook.key)
        let savedLight = PaletteStore.loadLightID()
        let savedDark = PaletteStore.loadDarkID()
        let savedHoliday = UserDefaults.standard.string(forKey: HolidayTheme.activeKey)
        defer {
            if let savedLook { UserDefaults.standard.set(savedLook, forKey: InterfaceLook.key) }
            else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
            PaletteStore.setLightID(savedLight)
            PaletteStore.setDarkID(savedDark)
            if let savedHoliday { UserDefaults.standard.set(savedHoliday, forKey: HolidayTheme.activeKey) }
            else { UserDefaults.standard.removeObject(forKey: HolidayTheme.activeKey) }
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        func configureLook(_ look: InterfaceLook) {
            UserDefaults.standard.set(look.rawValue, forKey: InterfaceLook.key)
            PaletteStore.setLightID(.default)
            PaletteStore.setDarkID(.default)
            UserDefaults.standard.set(HolidayTheme.none.rawValue, forKey: HolidayTheme.activeKey)
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        let roomJSON = #"""
        {
          "room":{"id":"r1","name":"AgentSwitch 开发组","topic":"Cross-node federation","paused":false,"lastSeq":12,"readSeq":12},
          "messages":[],
          "seats":[
            {"handle":"you","kind":"user","terminal":null,"joinedAt":1,"addedBy":"you","canAdd":true,"byAgent":false,"muted":false,"state":null,"card":null},
            {"handle":"mac-agy","kind":"session","terminal":"t-mac","joinedAt":2,"addedBy":"you","canAdd":true,"byAgent":false,"muted":false,"state":"idle","kit":true,"card":{"agent":"agy","name":"mac-agy","cwd":"/Users/you/Projects/AgentSwitch","model":"gemini-4-neon-high","profile":"Default","node":null}},
            {"handle":"studio-claude","kind":"session","terminal":"t-r1","joinedAt":3,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"busy","from":"Mac Studio","kit":true,"card":{"agent":"claude-code","name":"studio-claude","cwd":"/Users/you/Projects/API","model":"claude-sonnet-4-6","profile":"Work","node":"Mac Studio"}},
            {"handle":"mini-codex","kind":"session","terminal":"t-r2","joinedAt":4,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"offline","from":"Mac mini","kit":true,"card":{"agent":"codex","name":"mini-codex","cwd":"/Users/you/Projects/Worker","model":"gpt-5.4","profile":"Default","node":"Mac mini"}}
          ],
          "reads":{}
        }
        """#
        let room = try JSONDecoder().decode(Room.self, from: Data(roomJSON.utf8))
        let peers: [RoomPeer] = [
            RoomPeer(
                id: "peer-studio",
                name: "Mac Studio",
                kind: "mac",
                online: true,
                terminals: [
                    RoomPeerTerminal(id: "t-r3", name: "studio-review", harness: "claude-code", workdir: "/Users/you/Projects/AgentSwitch", status: "idle", model: "claude-sonnet-4-6"),
                    RoomPeerTerminal(id: "t-r4", name: "studio-codex", harness: "codex", workdir: "/Users/you/Projects/Daemon", status: "working", model: "gpt-5.4"),
                    RoomPeerTerminal(id: "t-r5", name: "studio-agy", harness: "agy", workdir: "/Users/you/Projects/Mobile", status: "waiting", model: "gemini-4-neon-high"),
                ]
            ),
            RoomPeer(
                id: "peer-mini",
                name: "Mac mini",
                kind: "mac",
                online: false,
                terminals: []
            ),
        ]

        let appModel = AppModel()
        let model = RoomsModel()
        model.demo = true
        model.show(demo: [], room: room)
        model.stagePeers(peers)

        // 1. Classic Light: Add Sessions sheet on online peer tab ("Mac Studio") with offline "Mac mini" grayed out.
        configureLook(.classic)
        do {
            let view = RoomSheet(model: model, kind: .add, initialPeerId: "peer-studio")
                .padding(18)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Look.ground)
                .environment(appModel)
                .environment(\.interfaceLook, .classic)
                .environment(\.colorScheme, .light)
            let (win, hosting) = host(view, appearance: .aqua, size: NSSize(width: 600, height: 420))
            defer { win.close() }
            XCTAssertGreaterThan(hosting.bounds.width, 500)
            if let renderDir { try snapshot(hosting, to: renderDir.appendingPathComponent("mac-6064-classic-light-add-remote.png")) }
        }

        // 2. Classic Light: Member list with remote node labels + Remote MemberCard (no Admin toggle, Node: Mac Studio).
        do {
            let remoteSeat = try XCTUnwrap(room.seat("studio-claude"))
            let view = HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 2) {
                    PartLabel("Members").padding(.horizontal, 8).padding(.bottom, 6)
                    ForEach(room.seats.filter(\.here)) { seat in
                        RoomMemberRow(seat: seat, action: {})
                    }
                }
                .padding(12)
                .frame(width: 260, alignment: .topLeading)
                .background(Look.panel)
                .clipShape(RoundedRectangle(cornerRadius: Look.panelRadius))
                .overlay(RoundedRectangle(cornerRadius: Look.panelRadius).stroke(Look.line, lineWidth: 1))

                RoomMemberCard(
                    seat: remoteSeat,
                    home: "/Users/you",
                    setCanAdd: { _ in },
                    setMuted: { _ in },
                    resume: {},
                    mention: {},
                    kick: {},
                    avatar: {},
                    messages: {}
                )
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Look.ground)
            .environment(appModel)
            .environment(\.interfaceLook, .classic)
            .environment(\.colorScheme, .light)
            let (win, hosting) = host(view, appearance: .aqua, size: NSSize(width: 620, height: 420))
            defer { win.close() }
            XCTAssertGreaterThan(hosting.bounds.width, 500)
            if let renderDir { try snapshot(hosting, to: renderDir.appendingPathComponent("mac-6064-classic-light-members.png")) }
        }

        // 3. Classic Dark: Add Sessions sheet on remote peer tab.
        do {
            let view = RoomSheet(model: model, kind: .add, initialPeerId: "peer-studio")
                .padding(18)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Look.ground)
                .environment(appModel)
                .environment(\.interfaceLook, .classic)
                .environment(\.colorScheme, .dark)
            let (win, hosting) = host(view, appearance: .darkAqua, size: NSSize(width: 600, height: 420))
            defer { win.close() }
            XCTAssertGreaterThan(hosting.bounds.width, 500)
            if let renderDir { try snapshot(hosting, to: renderDir.appendingPathComponent("mac-6064-classic-dark-add-remote.png")) }
        }

        // 4. Pixel Dark: Add Sessions sheet + remote Member rows.
        configureLook(.pixel)
        do {
            let view = HStack(alignment: .top, spacing: 18) {
                RoomSheet(model: model, kind: .add, initialPeerId: "peer-studio")
                VStack(alignment: .leading, spacing: 2) {
                    PartLabel("Members").padding(.horizontal, 8).padding(.bottom, 6)
                    ForEach(room.seats.filter(\.here)) { seat in
                        RoomMemberRow(seat: seat, action: {})
                    }
                }
                .padding(12)
                .frame(width: 260, alignment: .topLeading)
                .background(Look.panel)
                .overlay(Rectangle().stroke(Look.line, lineWidth: 1))
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Look.ground)
            .environment(appModel)
            .environment(\.interfaceLook, .pixel)
            .environment(\.colorScheme, .dark)
            let (win, hosting) = host(view, appearance: .darkAqua, size: NSSize(width: 880, height: 430))
            defer { win.close() }
            XCTAssertGreaterThan(hosting.bounds.width, 800)
            if let renderDir { try snapshot(hosting, to: renderDir.appendingPathComponent("mac-6064-pixel-dark-add-remote.png")) }
        }
    }

    func testStage2RemoteControlsAndElsewherePreviewsRenderCleanly() throws {
        let renderDir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_6229_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }

        let savedLook = UserDefaults.standard.string(forKey: InterfaceLook.key)
        let savedLight = PaletteStore.loadLightID()
        let savedDark = PaletteStore.loadDarkID()
        let savedHoliday = UserDefaults.standard.string(forKey: HolidayTheme.activeKey)
        defer {
            if let savedLook { UserDefaults.standard.set(savedLook, forKey: InterfaceLook.key) }
            else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
            PaletteStore.setLightID(savedLight)
            PaletteStore.setDarkID(savedDark)
            if let savedHoliday { UserDefaults.standard.set(savedHoliday, forKey: HolidayTheme.activeKey) }
            else { UserDefaults.standard.removeObject(forKey: HolidayTheme.activeKey) }
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        func configureLook(_ look: InterfaceLook) {
            UserDefaults.standard.set(look.rawValue, forKey: InterfaceLook.key)
            PaletteStore.setLightID(.default)
            PaletteStore.setDarkID(.default)
            UserDefaults.standard.set(HolidayTheme.none.rawValue, forKey: HolidayTheme.activeKey)
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        let roomJSON = #"""
        {
          "room":{"id":"r1","name":"Cross-Node Dev","topic":"#6229","paused":false,"lastSeq":8,"readSeq":8},
          "messages":[],
          "seats":[
            {"handle":"you","kind":"user","terminal":null,"joinedAt":1,"addedBy":"you","canAdd":true,"byAgent":false,"muted":false,"state":null,"card":null},
            {"handle":"studio-claude","kind":"session","terminal":"t-r1","nodeId":"peer-studio","joinedAt":2,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle","from":"Mac Studio","kit":true,"card":{"agent":"claude-code","name":"studio-claude","cwd":"/Users/you/Projects/API","model":"claude-sonnet-4-6","effort":"high","profile":"Work","profileId":"work","color":"mint","mode":"auto","node":"Mac Studio","sets":true}},
            {"handle":"elsewhere-wait","kind":"session","terminal":"t-r2","nodeId":"peer-studio","joinedAt":3,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"waiting","elsewhere":true,"from":"Mac Studio","kit":true,"sayBlocked":"等你确认权限","asks":{"title":"Trust?","options":["Yes"],"trust":true},"card":{"agent":"codex","name":"elsewhere-wait","cwd":"/Users/you/Projects/Daemon","model":"gpt-5.4","node":"Mac Studio"}},
            {"handle":"idle-draft","kind":"session","terminal":"t-3","joinedAt":4,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle","elsewhere":true,"sayBlocked":"输入框里有字","kit":true,"card":{"agent":"agy","name":"idle-draft","cwd":"/Users/you/Projects/App","model":"gemini-4-neon-high"}}
          ],
          "reads":{}
        }
        """#
        let room = try JSONDecoder().decode(Room.self, from: Data(roomJSON.utf8))
        let remoteSeat = try XCTUnwrap(room.seat("studio-claude"))
        let modelOpts = [
            TerminalModelOption(id: "claude-sonnet-4-6", name: "Sonnet 4.6", efforts: ["low", "medium", "high"]),
            TerminalModelOption(id: "claude-opus-4-6", name: "Opus 4.6", efforts: ["medium", "high"]),
        ]
        let continueProfiles = [
            AgentProfile(id: "default", name: "Default", color: "blue")
        ]

        func composite(look: InterfaceLook) -> some View {
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 2) {
                    PartLabel("Members").padding(.horizontal, 8).padding(.bottom, 6)
                    ForEach(room.seats.filter(\.here)) { seat in
                        RoomMemberRow(seat: seat, action: {})
                    }
                }
                .padding(12)
                .frame(width: 270, alignment: .topLeading)
                .background(Look.panel)
                .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? Look.panelRadius : 0))
                .overlay(RoundedRectangle(cornerRadius: look.isClassic ? Look.panelRadius : 0).stroke(Look.line, lineWidth: 1))

                RoomMemberCard(
                    seat: remoteSeat,
                    home: "/Users/you",
                    setCanAdd: { _ in },
                    setMuted: { _ in },
                    resume: {},
                    thinking: {},
                    stage: { _ in },
                    mention: {},
                    kick: {},
                    openTerminal: {},
                    avatar: {},
                    messages: {},
                    continueChoices: continueProfiles,
                    continueAs: { _ in },
                    modelOptions: modelOpts,
                    baseModels: modelOpts,
                    effortLevels: ["low", "medium", "high"],
                    setModel: { _ in },
                    setEffort: { _ in }
                )
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Look.ground)
            .environment(\.interfaceLook, look)
        }

        let cases: [(InterfaceLook, ColorScheme, NSAppearance.Name, String)] = [
            (.classic, .light, .aqua, "mac-6229-classic-light-remote-controls.png"),
            (.classic, .dark, .darkAqua, "mac-6229-classic-dark-remote-controls.png"),
            (.pixel, .dark, .darkAqua, "mac-6229-pixel-dark-remote-controls.png"),
        ]
        for (look, scheme, appearance, filename) in cases {
            configureLook(look)
            let (win, hosting) = host(composite(look: look).environment(\.colorScheme, scheme), appearance: appearance, size: NSSize(width: 630, height: 500))
            defer { win.close() }
            XCTAssertGreaterThan(hosting.bounds.width, 550)
            if let renderDir { try snapshot(hosting, to: renderDir.appendingPathComponent(filename)) }
        }
    }
}
