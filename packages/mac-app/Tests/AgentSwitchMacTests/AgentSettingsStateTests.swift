import XCTest
@testable import AgentSwitchMac
@testable import AgentSwitchMacCore

/// A made-up service with pi's profiles: it answers `GET /profiles` as the list was when it was asked, held back if told to.
private actor Service: HTTPTransport {
    var names: [String]
    private var holding = false
    /// Health checks asked for.
    private var asked = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(_ names: [String]) { self.names = names }

    func hold() { holding = true }
    func letGo() { holding = false; let all = waiting; waiting = []; for w in all { w.resume() } }
    var isWaiting: Bool { !waiting.isEmpty }

    private func answer() -> Data {
        let list = names.map { #"{"id":"\#($0)","name":"\#($0)","kind":"subscription","createdAt":0}"# }.joined(separator: ",")
        return Data(#"{"agents":{"pi":{"current":"default","creatable":true,"profiles":[\#(list)]}}}"#.utf8)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        func reply(_ data: Data, _ status: Int = 200) -> (Data, HTTPURLResponse) { (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!) }
        if request.url?.path == "/profiles/health" { return reply(Data(#"{"health":{}}"#.utf8)) }
        if request.url?.lastPathComponent == "health" {
            asked += 1
            let n = asked
            if holding { await withCheckedContinuation { waiting.append($0) } }
            return reply(Data(#"{"status":"healthy","checkedAt":1,"message":"answer \#(n)","windows":[]}"#.utf8))
        }
        if request.httpMethod == "DELETE" {
            let id = request.url!.lastPathComponent
            guard names.contains(id) else { return reply(Data(#"{"error":"no such profile"}"#.utf8), 404) }
            names.removeAll { $0 == id }
            return reply(answer())
        }
        let was = answer()
        if holding { await withCheckedContinuation { waiting.append($0) } }
        return reply(was)
    }
}

/// Settings › Agents as it is gone through (user #4704): the node goes along, and a late answer is put over nothing newer.
@MainActor
final class AgentSettingsStateTests: XCTestCase {
    private func names(_ state: AgentSettingsState) -> [String] { state.profiles["pi"]?.profiles.map(\.name) ?? [] }
    private func untilWaiting(_ service: Service) async throws {
        for _ in 0..<400 { if await service.isWaiting { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("nothing was asked")
    }

    func testAListAskedForBeforeANodeWasPickedIsNotShownUnderIt() async throws {
        let mine = Service(["default", "mine"]), theirs = Service(["default", "theirs"]), state = AgentSettingsState()
        await mine.hold()
        let late = Task { await state.loadProfiles(DaemonClient(port: 1, transport: mine)) }
        try await untilWaiting(mine)
        state.pick("n2")
        await state.loadProfiles(DaemonClient(port: 1, transport: theirs))
        await mine.letGo()
        await late.value
        XCTAssertEqual(names(state), ["default", "theirs"])
    }

    func testAListAskedForBeforeAChangeIsNotPutOverIt() async throws {
        let service = Service(["default", "old"]), client = DaemonClient(port: 1, transport: service), state = AgentSettingsState()
        await state.loadProfiles(client)
        await service.hold()
        let late = Task { await state.loadProfiles(client) }
        try await untilWaiting(service)
        await state.change("pi", client) { try await $0.deleteProfile(agent: "pi", id: "old") }.value
        XCTAssertEqual(names(state), ["default"])
        await service.letGo()
        await late.value
        XCTAssertEqual(names(state), ["default"], "the deleted one does not come back")
    }

    func testTheProfileLookedAtBeingDeletedGoesBackToItsAgent() async {
        let service = Service(["default", "old"]), client = DaemonClient(port: 1, transport: service), state = AgentSettingsState()
        await state.loadProfiles(client)
        state.go(.profile(agent: "pi", id: "old"))
        XCTAssertEqual(state.title, "old")
        XCTAssertEqual(state.backTitle, "pi")
        await state.change("pi", client) { try await $0.deleteProfile(agent: "pi", id: "old") }.value
        XCTAssertEqual(state.place, .agent("pi"))
    }

    func testAHealthAnswerOfTheKeyBeforeIsNotPutOverTheNewOnes() async throws {
        let service = Service(["default"]), client = DaemonClient(port: 1, transport: service), state = AgentSettingsState()
        await state.loadProfiles(client)
        await service.hold()
        state.checkHealth("pi", "default", client)
        try await untilWaiting(service)
        // Another key saved meanwhile, and asked about.
        state.forgetHealth("pi", "default")
        state.checkHealth("pi", "default", client)
        await service.letGo()
        for _ in 0..<400 where !state.checkingHealth.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(state.health["pi.default"]?.message, "answer 2")
        state.forgetHealth("pi", "default")
        XCTAssertNil(state.health["pi.default"])
    }

    func testAChangeThatWasRefusedIsSaidAndGoneFromTheNextPage() async {
        let client = DaemonClient(port: 1, transport: Service(["default"])), state = AgentSettingsState()
        await state.loadProfiles(client)
        await state.change("pi", client) { try await $0.deleteProfile(agent: "pi", id: "nobody") }.value
        XCTAssertNotNil(state.changeProblem["pi"])
        XCTAssertEqual(names(state), ["default"])
        state.go(.agent("pi"))
        XCTAssertNil(state.changeProblem["pi"])
    }

    func testAgentsOpensAtItsBeginningAndTheChecklistOpensOneOfThisMacs() {
        let navigation = SettingsNavigation(wizardStore: SetupWizardStore(defaults: nil))
        navigation.agents.pick("n2")
        navigation.openAgent("codex")
        XCTAssertEqual(navigation.tab, .agents)
        XCTAssertNil(navigation.agents.node)
        XCTAssertEqual(navigation.title, "Codex")
        navigation.select(.agents)
        XCTAssertEqual(navigation.title, "Agents & Profiles", "clicked again, it is the list")
        navigation.agents.go(.agent("codex"))
        navigation.select(.general)
        XCTAssertEqual(navigation.title, "General")
    }

    func testOpenDeskSelectsDeskTabAndTargetNode() {
        let navigation = SettingsNavigation(wizardStore: SetupWizardStore(defaults: nil))
        XCTAssertNil(navigation.deskNode)
        navigation.openDesk(node: "n2")
        XCTAssertEqual(navigation.tab, .desk)
        XCTAssertEqual(navigation.deskNode, "n2")
        XCTAssertEqual(navigation.title, "Dispatch")
        navigation.openDesk(node: nil)
        XCTAssertEqual(navigation.tab, .desk)
        XCTAssertNil(navigation.deskNode)
    }
}
