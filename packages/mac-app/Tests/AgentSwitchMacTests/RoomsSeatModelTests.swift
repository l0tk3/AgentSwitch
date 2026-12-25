import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac
@testable import AgentSwitchMacCore

private actor SeatSettingsTransport: HTTPTransport {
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

/// Regression tests for `#5259` & `#5260`: room member card live Model/Effort menus, profile-aware options,
/// and state lock rules (idle vs busy vs Claude Code busy).
@MainActor
final class RoomsSeatModelTests: XCTestCase {
    private func waitUntil(_ label: String, _ check: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(label)")
    }

    func testLoadTerminalsPopulatesModelsAndSeatCardSwitchesModelAndEffort() async throws {
        let transport = SeatSettingsTransport()
        let terminalsJSON = #"""
        {
          "terminals": [
            {"id":"t-agy","harness":"agy","cwd":"/work","model":"gemini-4-neon-high","modelNow":"gemini-4-neon-high","effort":"high","name":"agy","status":"idle","createdAt":1,"sets":true}
          ],
          "agents": ["agy"],
          "models": {
            "agy": [
              {"id":"gemini-4-neon-high","name":"Gemini 4 Neon","efforts":["low","medium","high","xhigh"]},
              {"id":"gemini-4-carbon-high","name":"Gemini 4 Carbon","efforts":["low","medium","high"]}
            ]
          },
          "efforts": {"agy": ["low","medium","high","xhigh"]},
          "profileModels": {
            "agy": {
              "key-prof": {
                "models": [
                  {"id":"custom-neon-high","name":"Custom Neon","efforts":["medium","xhigh"]}
                ]
              }
            }
          }
        }
        """#
        let roomJSON = #"""
        {
          "room":{"id":"r1","name":"dev","topic":"","paused":false,"lastSeq":1,"readSeq":1},
          "messages":[],
          "seats":[
            {
              "handle":"mac-agy","kind":"session","terminal":"t-agy","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle",
              "card":{"agent":"agy","name":"agy","cwd":"/work","model":"gemini-4-neon-high","effort":"xhigh","profile":"Default","profileId":"default","sets":true}
            },
            {
              "handle":"key-agy","kind":"session","terminal":"t-key","joinedAt":2,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle",
              "card":{"agent":"agy","name":"key","cwd":"/work","model":"custom-neon-high","effort":"medium","profile":"API","profileId":"key-prof","sets":true}
            }
          ],
          "reads":{}
        }
        """#
        await transport.respond("GET /terminals", body: terminalsJSON)
        await transport.respond("GET /rooms", body: #"{"rooms":[{"id":"r1","name":"dev"}]}"#)
        await transport.respond("GET /rooms/r1", body: roomJSON)

        let model = RoomsModel()
        model.demo = true
        model.pinned = "r1"
        model.show(demo: [], room: try JSONDecoder().decode(Room.self, from: Data(roomJSON.utf8)))
        model.client = { DaemonClient(port: 4711, transport: transport) }
        model.demo = false

        model.loadTerminals()
        try await waitUntil("models loaded") { !model.models.isEmpty }

        let seat = try XCTUnwrap(model.room?.seat("mac-agy"))
        let opts = model.seatModelOptions(for: seat)
        XCTAssertEqual(opts.map(\.name), ["Gemini 4 Neon", "Gemini 4 Carbon"])
        XCTAssertEqual(RecordDisplay.modelLabel(seat.card?.model, in: opts), "Gemini 4 Neon")
        XCTAssertEqual(model.seatEffortLevels(for: seat), ["low", "medium", "high", "xhigh"])

        // Per-profile models are resolved from SeatCard.profileId
        let keySeat = try XCTUnwrap(model.room?.seat("key-agy"))
        XCTAssertEqual(model.seatModelOptions(for: keySeat).map(\.name), ["Custom Neon"])
        XCTAssertEqual(model.seatEffortLevels(for: keySeat), ["medium", "xhigh"])

        // Switching model and effort hits POST /terminals/:id/model and /effort
        model.setSeatModel("gemini-4-carbon-high", seat: "mac-agy")
        try await waitUntil("set model posted") {
            await transport.calls.contains { $0.method == "POST" && $0.path == "/terminals/t-agy/model" } && !model.seatChanging.contains("mac-agy")
        }
        model.setSeatEffort("low", seat: "mac-agy")
        try await waitUntil("set effort posted") {
            await transport.calls.contains { $0.method == "POST" && $0.path == "/terminals/t-agy/effort" } && !model.seatChanging.contains("mac-agy")
        }

        let modelCall = await transport.calls.first { $0.path == "/terminals/t-agy/model" }
        let effortCall = await transport.calls.first { $0.path == "/terminals/t-agy/effort" }
        XCTAssertTrue(modelCall?.body.contains("gemini-4-carbon-high") == true)
        XCTAssertTrue(effortCall?.body.contains("low") == true)
    }

    func testMemberCardLockRulesDisableWhenBusyExceptClaudeCodeEffort() {
        // idle: both model and effort unlocked
        XCTAssertNil(RoomMemberCard.settingLock(harness: "agy", state: .idle, whileWorking: false))
        XCTAssertNil(RoomMemberCard.settingLock(harness: "agy", state: .idle, whileWorking: false))

        // agy busy: both model and effort locked
        XCTAssertNotNil(RoomMemberCard.settingLock(harness: "agy", state: .busy, whileWorking: false))

        // claude-code busy: model locked, effort still allowed (#5265)
        XCTAssertNotNil(RoomMemberCard.settingLock(harness: "claude-code", state: .busy, whileWorking: false))
        XCTAssertNil(RoomMemberCard.settingLock(harness: "claude-code", state: .busy, whileWorking: true))

        // waiting / offline / exited: locked even for claude-code effort
        XCTAssertNotNil(RoomMemberCard.settingLock(harness: "claude-code", state: .waiting, whileWorking: true))
        XCTAssertNotNil(RoomMemberCard.settingLock(harness: "claude-code", state: .offline, whileWorking: true))
        XCTAssertNotNil(RoomMemberCard.settingLock(harness: "claude-code", state: .exited, whileWorking: true))
    }

    func testMemberCardRendersInClassicAndPixelWithModelAndEffortControls() throws {
        let card = SeatCard(
            agent: "agy", name: "mac-agy", cwd: "/Users/you/WorkSpace/AgentSwitch",
            model: "gemini-4-neon-high", effort: "xhigh", profile: "Default",
            profileId: "default", color: "blue", mode: "auto", node: nil, sets: true
        )
        let seat = RoomSeat(
            handle: "mac-agy", kind: "session", terminal: "t-agy",
            joinedAt: 1, addedBy: Room.you, canAdd: false, byAgent: false,
            state: .idle, card: card, kit: true
        )
        let options = [
            TerminalModelOption(id: "gemini-4-neon-high", name: "Gemini 4 Neon", efforts: ["low", "medium", "high", "xhigh"]),
            TerminalModelOption(id: "gemini-4-carbon-high", name: "Gemini 4 Carbon", efforts: ["low", "medium", "high"])
        ]

        let shotsDir = ProcessInfo.processInfo.environment["AGENTSWITCH_CARD_SHOTS"]
        let savedAppearance = UserDefaults.standard.object(forKey: InterfaceLook.key)
        defer {
            if let savedAppearance { UserDefaults.standard.set(savedAppearance, forKey: InterfaceLook.key) }
            else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
        }
        for (look, name) in [(InterfaceLook.classic, "member-card-classic.png"), (InterfaceLook.pixel, "member-card-pixel.png")] {
            UserDefaults.standard.set(look.rawValue, forKey: InterfaceLook.key)

            let view = RoomMemberCard(
                seat: seat,
                home: "/Users/you",
                setCanAdd: { _ in },
                setMuted: { _ in },
                resume: {},
                thinking: {},
                stage: { _ in },
                mention: {},
                kick: {},
                openTerminal: {},
                modelOptions: options,
                baseModels: options,
                effortLevels: ["low", "medium", "high", "xhigh"],
                setModel: { _ in },
                setEffort: { _ in }
            )
            .padding(20)
            .background(Look.ground)
            .environment(\.interfaceLook, look)

            let host = NSHostingView(rootView: view)
            let size = host.fittingSize
            XCTAssertGreaterThan(size.width, 300)
            XCTAssertGreaterThan(size.height, 200)
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()

            if let shotsDir {
                let dir = URL(fileURLWithPath: shotsDir, isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try data.write(to: dir.appendingPathComponent(name))
            }
        }
    }

    @MainActor
    func testDeskMemberCardHidesAdminToggleForStoppedDispatch() throws {
        let json = """
        {
          "handle": "captain",
          "kind": "session",
          "joinedAt": 1700000000000,
          "addedBy": "you",
          "canAdd": true,
          "byAgent": false,
          "state": "exited",
          "card": {
            "agent": "claude-code",
            "cwd": "/Users/you/Projects/AgentSwitch",
            "model": "claude-sonnet-4-6"
          }
        }
        """
        let seat = try JSONDecoder().decode(RoomSeat.self, from: Data(json.utf8))
        XCTAssertNil(seat.terminal)
        XCTAssertTrue(seat.here)
        XCTAssertTrue(seat.canAdd)

        for look in [InterfaceLook.classic, .pixel] {
            let normal = NSHostingView(rootView: RoomMemberCard(
                seat: seat,
                home: "/Users/you",
                isDesk: false,
                setCanAdd: { _ in },
                setMuted: { _ in },
                resume: {},
                mention: {},
                kick: {},
                avatar: {}
            ).environment(\.interfaceLook, look))

            let desk = NSHostingView(rootView: RoomMemberCard(
                seat: seat,
                home: "/Users/you",
                isDesk: true,
                setCanAdd: { _ in },
                setMuted: { _ in },
                resume: {},
                mention: {},
                kick: {},
                avatar: {}
            ).environment(\.interfaceLook, look))

            let normalSize = normal.fittingSize
            let deskSize = desk.fittingSize
            XCTAssertGreaterThan(deskSize.width, 280)
            XCTAssertGreaterThan(deskSize.height, 180)
            XCTAssertLessThan(deskSize.height, normalSize.height, "Desk card should omit the interactive Admin toggle row in \(look)")
        }
    }
}
