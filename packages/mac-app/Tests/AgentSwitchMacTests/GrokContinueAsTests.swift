import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac
@testable import AgentSwitchMacCore

/// Regression tests for `#8181` / `#8203` / `#8394`: Grok enabled across Mac `Continue As` entry points,
/// `Changes of the Last Turn`, and `AcpRow`, while keeping `TerminalRewind` unchanged.
@MainActor
final class GrokContinueAsTests: XCTestCase {
    private actor StubTransport: HTTPTransport {
        private let respond: @Sendable (URLRequest) -> (Int, String)
        private var recorded: [(method: String, path: String, body: Data?)] = []

        init(_ respond: @escaping @Sendable (URLRequest) -> (Int, String)) {
            self.respond = respond
        }

        func requests() -> [(method: String, path: String, body: Data?)] { recorded }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            recorded.append((request.httpMethod ?? "GET", request.url?.path ?? "", request.httpBody))
            let (status, body) = respond(request)
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
        }
    }

    func testContinueAsAgentsIncludeGrokAndKeepRewindUnchanged() {
        XCTAssertEqual(ContinueAsWords.agents, ["claude-code", "codex", "agy", "grok"])
        XCTAssertTrue(ContinueAsWords.agents.contains("grok"))
        XCTAssertFalse(ContinueAsWords.agents.contains("opencode"))
        XCTAssertFalse(ContinueAsWords.agents.contains("pi"))

        // #8394: Grok ACP (`grok agent stdio`) is enabled in Settings › Agents › Options; TerminalRewind stays disabled.
        XCTAssertFalse(TerminalRewind.agents.contains("grok"))
        XCTAssertTrue(AcpRow.agents.contains("grok"))
        XCTAssertEqual(AcpRow.agents, ["claude-code", "codex", "opencode", "pi", "agy", "grok"])

        // #8221: Last Turn Changes supports claude-code, codex, and grok (agy/opencode/pi excluded).
        XCTAssertEqual(TerminalRecordPane.changesAgents, ["claude-code", "codex", "grok"])
        XCTAssertTrue(TerminalRecordPane.changesAgents.contains("grok"))
        XCTAssertFalse(TerminalRecordPane.changesAgents.contains("agy"))
        XCTAssertFalse(TerminalRecordPane.changesAgents.contains("opencode"))
        XCTAssertFalse(TerminalRecordPane.changesAgents.contains("pi"))
    }

    func testGrokContinueAsBatchSingleAndRoomLocalAndRemoteSeats() async throws {
        let profilesJSON = #"""
        {"agents":{
          "grok":{"current":"default","creatable":true,"profiles":[
            {"id":"default","name":"Default","kind":"subscription","createdAt":0},
            {"id":"p2","name":"xAI Key","kind":"api","createdAt":1}
          ]},
          "opencode":{"current":"default","creatable":true,"profiles":[
            {"id":"default","name":"Default","kind":"subscription","createdAt":0},
            {"id":"p2","name":"Alt","kind":"api","createdAt":1}
          ]},
          "codex":{"current":"default","creatable":true,"profiles":[
            {"id":"default","name":"Default","kind":"subscription","createdAt":0},
            {"id":"p2","name":"Work","kind":"api","createdAt":1}
          ]}
        }}
        """#
        let roomJSON = #"""
        {
          "room":{"id":"r1","name":"Team","topic":"","paused":false,"lastSeq":1,"readSeq":1},
          "seats":[{"handle":"grok-peer","kind":"session","terminal":"t-rem","nodeId":"node-b","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle","from":"Studio","kit":true,"card":{"agent":"grok","name":"grok-peer","cwd":"/tmp/demo","profile":"Default","profileId":"default","node":"Studio"}}],
          "messages":[],
          "reads":{}
        }
        """#
        let remoteModelsJSON = #"""
        {
          "terminal":{"id":"t-rem","harness":"grok","cwd":"/tmp/demo","name":"Peer Grok","status":"idle","createdAt":10,"agentSessionId":"s-rem","profileId":"default"},
          "models":{},
          "efforts":{},
          "profileModels":{}
        }
        """#
        let startedTerminalJSON = #"""
        {"terminal":{"id":"t-grok-next","harness":"grok","cwd":"/tmp/demo","name":"demo","status":"idle","createdAt":20,"agentSessionId":"s-grok-2","profile":{"id":"p2","name":"xAI Key"}}}
        """#
        let planJSON = #"{"moves":[{"id":"t-grok","name":"demo"}],"skipped":[],"confirm":"Move 1 terminal?"}"#
        let batchResultJSON = #"{"results":[{"id":"t-grok","name":"demo","ok":true,"terminal":"t-grok-next"}]}"#

        let transport = StubTransport { req in
            let path = req.url?.path ?? ""
            switch (req.httpMethod ?? "GET", path) {
            case ("GET", "/profiles"):
                return (200, profilesJSON)
            case ("GET", "/terminals"):
                return (200, #"{"terminals":[],"agents":["grok"]}"#)
            case ("POST", "/terminals/resume"):
                return (200, startedTerminalJSON)
            case ("POST", "/terminals/continue-as"):
                let body = req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let confirmed = (body?["confirmed"] as? Bool) == true
                return (200, confirmed ? batchResultJSON : planJSON)
            case ("GET", "/rooms"):
                return (200, #"{"rooms":[{"id":"r1","name":"Team","topic":"","paused":false,"lastSeq":1,"readSeq":1,"unread":0,"seats":[]}]}"#)
            case ("GET", "/rooms/r1"):
                return (200, roomJSON)
            case ("GET", "/rooms/r1/seats/grok-peer/models"):
                return (200, remoteModelsJSON)
            case ("GET", "/rooms/r1/seats/grok-peer/profiles"):
                return (200, profilesJSON)
            case ("GET", "/sessions/grok/s-grok/changes"):
                return (200, #"{"files":[{"path":"src/app.ts","added":4,"removed":1,"hunks":[{"header":"@@ -1,1 +1,4 @@","lines":["+hello"]}]}]}"#)
            case ("GET", "/sessions/grok/s-grok/subagents/sub-1/changes"):
                return (200, #"{"files":[{"path":"src/sub.ts","added":2,"removed":0,"hunks":[]}]}"#)
            default:
                return (200, "{}")
            }
        }
        let client = DaemonClient(port: 1, transport: transport)

        // 1) TerminalsModel batch `pickedContinuable` supports grok (with session) and rejects missing session / unsupported / mixed harness.
        let grokReady = TerminalInfo(id: "t-grok", harness: "grok", cwd: "/tmp/demo", name: "demo", status: "idle", agentSessionId: "s-grok")
        let grokNoSession = TerminalInfo(id: "t-grok-empty", harness: "grok", cwd: "/tmp/demo", name: "empty", status: "idle", agentSessionId: nil)
        let opencodeReady = TerminalInfo(id: "t-oc", harness: "opencode", cwd: "/tmp/demo", name: "oc", status: "idle", agentSessionId: "s-oc")
        let codexReady = TerminalInfo(id: "t-cx", harness: "codex", cwd: "/tmp/demo", name: "cx", status: "idle", agentSessionId: "s-cx")

        let tm = TerminalsModel(client: { client }, defaults: nil)
        defer { tm.stop() }
        tm.take(TerminalList(terminals: [grokReady, grokNoSession, opencodeReady, codexReady], agents: ["grok", "opencode", "codex"]))
        await tm.refreshProfiles()

        tm.startSelecting(grokReady)
        let batch = try XCTUnwrap(tm.pickedContinuable)
        XCTAssertEqual(batch.harness, "grok")
        XCTAssertEqual(batch.profiles.map(\.id), ["default", "p2"])

        tm.startSelecting(grokNoSession)
        XCTAssertNil(tm.pickedContinuable, "grok terminal without session cannot continue as")

        tm.startSelecting(opencodeReady)
        XCTAssertNil(tm.pickedContinuable, "opencode remains unsupported for Continue As")

        tm.startSelecting(grokReady)
        tm.pick(codexReady)
        XCTAssertNil(tm.pickedContinuable, "mixed harnesses cannot batch Continue As")

        // 2) Single-terminal Continue As sends POST /terminals/resume with harness=grok, switchFrom, profile, allowContextTransfer=true.
        let p2 = try XCTUnwrap(tm.profiles["grok"]?.profiles.first { $0.id == "p2" })
        tm.continueAs(grokReady, profile: p2)
        for _ in 0..<200 {
            if tm.sheet != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(tm.sheet)
        tm.answerSheet(ok: true)
        for _ in 0..<200 {
            let calls = await transport.requests()
            if calls.contains(where: { $0.path == "/terminals/resume" }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let recordedCalls = await transport.requests()
        let resumeCall = try XCTUnwrap(recordedCalls.last { $0.path == "/terminals/resume" })
        let resumeBody = try XCTUnwrap(resumeCall.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(resumeBody["harness"] as? String, "grok")
        XCTAssertEqual(resumeBody["profile"] as? String, "p2")
        XCTAssertEqual(resumeBody["switchFrom"] as? String, "t-grok")
        XCTAssertEqual(resumeBody["allowContextTransfer"] as? Bool, true)

        // 3) Batch Settings › Profile Continue As plan & confirm route carry harness="grok".
        let plan = try await client.continueAsPlan(harness: "grok", from: "default", to: "p2")
        XCTAssertEqual(plan.moves.map(\.id), ["t-grok"])
        let results = try await client.continueAs(harness: "grok", from: "default", to: "p2", ids: ["t-grok"])
        XCTAssertEqual(results.first?.ok, true)

        // 4) RoomsModel local `continueChoices` and remote `remoteContinueChoices` support grok and exclude opencode.
        let rm = RoomsModel()
        rm.client = { client }
        rm.loadProfiles()
        for _ in 0..<200 {
            if rm.profiles["grok"] != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(rm.continueChoices(grokReady).map(\.id), ["p2"])
        XCTAssertEqual(rm.continueChoices(grokNoSession), [])
        XCTAssertEqual(rm.continueChoices(opencodeReady), [])

        rm.demo = true
        rm.pinned = "r1"
        rm.show(demo: [], room: try JSONDecoder().decode(Room.self, from: Data(roomJSON.utf8)))
        rm.demo = false
        rm.loadRemoteSeat("grok-peer")
        for _ in 0..<200 {
            if rm.remoteSeatModels["grok-peer"] != nil && rm.remoteSeatProfiles["grok-peer"] != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let remoteSeat = try XCTUnwrap(rm.room?.seat("grok-peer"))
        XCTAssertEqual(rm.remoteContinueChoices(for: remoteSeat).map(\.id), ["p2"])

        // 5) Grok sessionChanges & subagentChanges routes decode FileDiff cleanly (#8221).
        let sessionDiffs = try await client.sessionChanges(harness: "grok", id: "s-grok", work: nil)
        XCTAssertEqual(sessionDiffs.map(\.path), ["src/app.ts"])
        let subDiffs = try await client.subagentChanges(harness: "grok", id: "s-grok", subId: "sub-1", work: nil)
        XCTAssertEqual(subDiffs.map(\.path), ["src/sub.ts"])
    }

    func testGrokAcpSettingsLocalRemoteAndOlderDaemonDegradation() async throws {
        let readyAnswer = #"{"agents":{"grok":{"on":true,"ready":true,"needs":null,"version":null},"agy":{"on":false,"ready":true,"needs":null,"version":null}}}"#
        let missingAnswer = #"{"agents":{"grok":{"on":false,"ready":false,"needs":"agent","version":null}}}"#
        let olderAnswer = #"{"agents":{"agy":{"on":true,"ready":true,"needs":null,"version":null}}}"#

        let transport = StubTransport { req in
            switch (req.httpMethod ?? "GET", req.url?.path ?? "") {
            case ("GET", "/settings/acp"), ("PUT", "/settings/acp"), ("PUT", "/nodes/mini/settings/acp"):
                return (200, readyAnswer)
            default:
                return (200, "{}")
            }
        }
        let local = DaemonClient(port: 4711, transport: transport)
        let settings = try await local.acpSettings()
        XCTAssertEqual(settings.agents["grok"], AcpAgent(on: true, ready: true, needs: nil, version: nil))
        XCTAssertFalse(settings.agents["grok"]!.needsInstall)

        _ = try await local.setAcp(agent: "grok", on: true)
        _ = try await local.onNode("mini").setAcp(agent: "grok", on: false)
        let calls = await transport.requests()
        XCTAssertEqual(calls.map { "\($0.method) \($0.path)" }, [
            "GET /settings/acp",
            "PUT /settings/acp",
            "PUT /nodes/mini/settings/acp",
        ])
        let localPut = try XCTUnwrap(calls[1].body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(localPut["agent"] as? String, "grok")
        XCTAssertEqual(localPut["on"] as? Bool, true)
        let remotePut = try XCTUnwrap(calls[2].body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(remotePut["agent"] as? String, "grok")
        XCTAssertEqual(remotePut["on"] as? Bool, false)

        let missing = try JSONDecoder().decode(AcpSettings.self, from: Data(missingAnswer.utf8))
        XCTAssertEqual(missing.agents["grok"], AcpAgent(on: false, ready: false, needs: "agent", version: nil))
        XCTAssertFalse(missing.agents["grok"]!.needsInstall)

        // Older daemon (< v1.8.10) omits `grok` from `/settings/acp` -> AcpRow degrades to "Not Available on This Node".
        let older = try JSONDecoder().decode(AcpSettings.self, from: Data(olderAnswer.utf8))
        XCTAssertNil(older.agents["grok"])
    }

    #if DEBUG
    /// `#8403`: Switching the selected node while staying on Settings › Agents › Grok must reset and reload `AcpRow`
    /// for each node (`local -> mini -> local`) rather than keeping the previous node's ACP state.
    func testGrokAcpRowReloadsOnNodeSwitchWithoutLeavingAgentPage() async throws {
        _ = NSApplication.shared
        let stub = StubTransport { req in
            let path = req.url?.path ?? ""
            if path == "/settings/acp" {
                return (200, #"{"agents":{"grok":{"on":true,"ready":true,"needs":null,"version":null}}}"#)
            }
            if path == "/nodes/mini/settings/acp" {
                return (200, #"{"agents":{}}"#)
            }
            return (200, "{}")
        }

        let model = AppModel()
        let nav = SettingsNavigation()
        nav.select(.agents)
        let state = nav.agents
        model.loadDemo()
        model.stageTransportForTests(stub)
        state.go(.agent("grok"))

        let root = AgentsSettingsView()
            .environment(nav)
            .environment(model)
            .frame(width: 740, height: 880)
        let view = NSHostingView(rootView: root)
        let window = NSWindow(
            contentRect: NSRect(x: -8000, y: 0, width: 740, height: 880),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }

        for (idx, node) in ([nil, "mini", nil] as [String?]).enumerated() {
            state.pick(node)
            XCTAssertEqual(state.place, .agent("grok"))
            for _ in 0..<40 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                let acpCount = await stub.requests().filter { $0.path.hasSuffix("/settings/acp") }.count
                if acpCount > idx { break }
            }
        }
        let acpPaths = await stub.requests().filter { $0.path.hasSuffix("/settings/acp") }.map(\.path)
        XCTAssertEqual(acpPaths, ["/settings/acp", "/nodes/mini/settings/acp", "/settings/acp"])
    }
    #endif
}
