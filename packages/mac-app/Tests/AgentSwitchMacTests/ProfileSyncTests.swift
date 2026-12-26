import XCTest
@testable import AgentSwitchMac
@testable import AgentSwitchMacCore

/// Stubbed `/profiles` backend for `#5881` (immediate profile sync from Settings to Terminals & Rooms).
private actor ProfileBackend: HTTPTransport {
    private var entries: [(id: String, name: String)]
    private(set) var requests = 0

    init(_ entries: [(String, String)]) {
        self.entries = entries
    }

    func set(_ next: [(String, String)]) {
        entries = next
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let reply = { (data: Data) in
            (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        if request.url?.path == "/profiles" {
            requests += 1
            let list = entries.map {
                #"{"id":"\#($0.id)","name":"\#($0.name)","kind":"subscription","createdAt":0}"#
            }.joined(separator: ",")
            return reply(Data(#"{"agents":{"claude-code":{"current":"default","creatable":true,"profiles":[\#(list)]}}}"#.utf8))
        }
        if request.url?.path == "/profiles/health" {
            return reply(Data(#"{"health":{}}"#.utf8))
        }
        return reply(Data("{}".utf8))
    }
}

@MainActor
final class ProfileSyncTests: XCTestCase {
    private func until(_ condition: @escaping () async -> Bool) async {
        for _ in 0..<200 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testSettingsMutationNotifiesOnlyMatchingNodeRevision() {
        let app = AppModel()
        let controller = SettingsWindowController(model: app)
        let state = controller.navigation.agents
        XCTAssertEqual(app.profilesRevision(for: nil), 0)
        XCTAssertEqual(app.profilesRevision(for: "node-b"), 0)

        // Mutating local profiles bumps only local revision (`nil`).
        state.take([:])
        XCTAssertEqual(app.profilesRevision(for: nil), 1)
        XCTAssertEqual(app.profilesRevision(for: "node-b"), 0)

        // Switching to a remote node and mutating bumps only that remote node's revision.
        state.pick("node-b")
        state.take([:])
        XCTAssertEqual(app.profilesRevision(for: nil), 1)
        XCTAssertEqual(app.profilesRevision(for: "node-b"), 1)
    }

    func testTerminalsModelPickedProfileUpdatesImmediatelyAfterAddAndDelete() async {
        let backend = ProfileBackend([("default", "Default")])
        let client = DaemonClient(port: 1, transport: backend)
        let model = TerminalsModel(client: { client }, defaults: nil)
        model.pickedAgent = "claude-code"

        await model.refreshProfiles()
        XCTAssertNil(model.pickedProfile, "single Default profile hides Profile picker")

        // User adds a second profile in Settings -> immediately visible in `pickedProfile`.
        await backend.set([("default", "Default"), ("work", "Work")])
        await model.refreshProfiles()
        XCTAssertEqual(model.pickedProfile?.id, "default")
        XCTAssertEqual(model.profiles["claude-code"]?.profiles.map(\.id), ["default", "work"])

        // User picks "work", then deletes it in Settings -> `pickedProfiles` prunes stale ID cleanly.
        model.pickedProfiles["claude-code"] = "work"
        XCTAssertEqual(model.pickedProfile?.id, "work")

        await backend.set([("default", "Default"), ("personal", "Personal")])
        await model.refreshProfiles()
        XCTAssertNil(model.pickedProfiles["claude-code"])
        XCTAssertEqual(model.pickedProfile?.id, "default")

        // Deleting back down to 1 profile hides the picker again.
        await backend.set([("default", "Default")])
        await model.refreshProfiles()
        XCTAssertNil(model.pickedProfile)
    }

    func testNativeTerminalsPageSyncsProfilesOnRevisionAndIgnoresOtherNodes() async {
        let backend = ProfileBackend([("default", "Default")])
        let client = DaemonClient(port: 1, transport: backend)
        let app = AppModel()
        let page = NativeTerminalsPage(model: app, node: nil, client: { client })
        defer { page.stop() }
        page.model.pickedAgent = "claude-code"

        await page.model.refreshProfiles()
        XCTAssertNil(page.model.pickedProfile)
        let baselineRequests = await backend.requests

        // Notification for another node does not trigger a redundant fetch on this Mac's page.
        app.notifyProfilesChanged(node: "other-node")
        try? await Task.sleep(for: .milliseconds(60))
        let afterOtherNode = await backend.requests
        XCTAssertEqual(afterOtherNode, baselineRequests)

        // Adding a profile on this Mac triggers an immediate automatic refresh even while create panel stays open.
        await backend.set([("default", "Default"), ("work", "Work")])
        app.notifyProfilesChanged(node: nil)
        await until { page.model.pickedProfile != nil }
        XCTAssertEqual(page.model.profiles["claude-code"]?.profiles.map(\.id), ["default", "work"])
        XCTAssertNotNil(page.model.pickedProfile)

        // Becoming key window while on screen also refreshes profiles.
        await backend.set([("default", "Default"), ("work", "Work"), ("lab", "Lab")])
        page.onScreen = true
        page.windowKeyChanged(true)
        await until { page.model.profiles["claude-code"]?.profiles.count == 3 }
        XCTAssertEqual(page.model.profiles["claude-code"]?.profiles.map(\.id), ["default", "work", "lab"])
    }
}
