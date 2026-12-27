import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

private actor CrossNodeRoomsTransport: HTTPTransport {
    private(set) var calls: [(method: String, path: String, body: String)] = []
    private var responses: [String: (Int, String)] = [:]

    func respond(_ key: String, status: Int = 200, body: String) {
        responses[key] = (status, body)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let body = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""
        calls.append((method, path, body))
        let (status, res) = responses["\(method) \(path)"] ?? (200, #"{"ok":true}"#)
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

    func testRemoteSeatModelGuardsBlockAdminEndResumeAndLocalSettings() async throws {
        let transport = CrossNodeRoomsTransport()
        let roomJSON = #"""
        {
          "room":{"id":"r1","name":"Cross-Node Dev","topic":"","paused":false,"lastSeq":1,"readSeq":1},
          "messages":[],
          "seats":[
            {"handle":"studio-claude","kind":"session","terminal":"t-r1","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle","from":"Mac Studio","kit":true,"card":{"agent":"claude-code","name":"studio-claude","cwd":"/w","model":"claude-sonnet-4-6","node":"Mac Studio","sets":true}}
          ],
          "reads":{}
        }
        """#
        let model = RoomsModel()
        model.demo = true
        model.pinned = "r1"
        model.show(demo: [], room: try JSONDecoder().decode(Room.self, from: Data(roomJSON.utf8)))
        model.client = { DaemonClient(port: 4711, transport: transport) }
        model.demo = false

        // All local-only / forbidden actions on a remote seat must be ignored without firing HTTP calls.
        model.setCanAdd(true, seat: "studio-claude")
        model.end(seat: "studio-claude", delete: false)
        model.end(seat: "studio-claude", delete: true)
        model.resume(seat: "studio-claude")
        model.setSeatModel("other", seat: "studio-claude")
        model.setSeatEffort("low", seat: "studio-claude")
        try await Task.sleep(for: .milliseconds(50))
        let blockedCalls = await transport.calls
        XCTAssertTrue(blockedCalls.isEmpty, "Forbidden actions on remote seat must not fire requests: \(blockedCalls)")

        // Kick (DELETE without close=) IS allowed on a remote seat.
        model.kick(seat: "studio-claude")
        try await waitUntil("kick posted") {
            await transport.calls.contains { $0.method == "DELETE" && $0.path == "/rooms/r1/seats/studio-claude" }
        }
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
}
