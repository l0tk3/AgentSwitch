import XCTest
@testable import AgentSwitchMacCore

/// Settings › Agents (user #4704): where one is in it, what each agent's row says, and what a profile's address, key,
/// API and model need before they are sent.
final class AgentPagesTests: XCTestCase {
    private func board(_ agents: [AgentReport] = [], releases: [String: AgentChannels] = [:], use: [String: String] = [:], extras: [AgentExtra]? = nil, jobs: [String: AgentJob] = [:]) -> AgentsBoard {
        AgentsBoard(home: "/Users/u", store: "/s", storeExists: true, agents: agents, releases: AgentReleaseInfo(channels: releases), checking: false, use: use, applied: [:],
                    running: false, jobs: jobs, pathNotes: [], uninstallPaths: [:], extras: extras)
    }
    private func install(_ agent: AgentCLI, _ source: AgentSource, _ version: String) -> AgentInstall {
        let key = source == .pinned ? AgentInstall.pinnedKey(version) : source.rawValue
        return AgentInstall(agent: agent, source: source, key: key, binary: "/x/\(key)", location: "/x/\(key)", version: version)
    }
    private func profiles(_ list: AgentProfile..., current: String = "default") -> AgentProfiles { AgentProfiles(current: current, profiles: list, creatable: true) }
    private let own = AgentProfile(id: "default", name: "Default")
    private func row(_ id: String, _ board: AgentsBoard, _ list: AgentProfiles?, signedIn: Bool? = nil) -> AgentOverview {
        AgentOverview.row(id, title: id, board: board, profiles: list, signedIn: signedIn)
    }

    func testBackGoesOnePageUpAndAnotherNodeKeepsTheAgent() {
        let profile = AgentPlace.profile(agent: "pi", id: "p1")
        XCTAssertEqual(profile.parent, .agent("pi"))
        XCTAssertEqual(AgentPlace.addons("pi").parent, .agent("pi"))
        XCTAssertEqual(AgentPlace.agent("pi").parent, .list)
        XCTAssertNil(AgentPlace.list.parent)
        // Another node's profiles are others; its add-ons cannot be read.
        XCTAssertEqual(profile.onAnotherNode, .agent("pi"))
        XCTAssertEqual(AgentPlace.addons("pi").onAnotherNode, .agent("pi"))
        XCTAssertEqual(AgentPlace.agent("pi").onAnotherNode, .agent("pi"))
    }

    func testARowSaysTheVersionInUseAndHowManyProfiles() {
        let b = board([AgentReport(agent: .claude, installs: [install(.claude, .stable, "2.1.291"), install(.claude, .pinned, "2.1.280")])], use: ["claude-code": "pinned:2.1.280"])
        let one = row("claude-code", b, profiles(own), signedIn: true)
        XCTAssertEqual(one.detail, "2.1.280 · 1 Profile")
        XCTAssertNil(one.signIn)
        XCTAssertEqual(one.level, .ok)
        // Default being signed out or paying by API key never adds an overview label or amber warning (#5201).
        let signedOutRow = row("claude-code", b, profiles(own), signedIn: false)
        XCTAssertNil(signedOutRow.signIn)
        XCTAssertEqual(signedOutRow.level, .ok)
        let relay = AgentProfile(id: "r", name: "Relay", kind: "api")
        let apiRow = row("claude-code", b, profiles(own, relay, current: "r"), signedIn: false)
        XCTAssertNil(apiRow.signIn)
        XCTAssertEqual(apiRow.level, .ok)
        XCTAssertEqual(row("claude-code", b, profiles(own, AgentProfile(id: "a", name: "A"))).detail, "2.1.280 · 2 Profiles")
        XCTAssertEqual(row("claude-code", b, nil).detail, "2.1.280")
    }

    func testOneThatIsNotThereSaysSoAndOffersNothing() {
        let b = board([AgentReport(agent: .codex, installs: [])], releases: ["codex": AgentChannels(stable: "0.160.1")], extras: [AgentExtra(id: "agy", title: "Antigravity", command: "agy")])
        for id in ["codex", "agy"] {
            let it = row(id, b, profiles(own), signedIn: false)
            XCTAssertEqual(it.detail, "Not Installed")
            XCTAssertNil(it.signIn)
            XCTAssertNil(it.update)
            XCTAssertEqual(it.level, .off)
        }
        XCTAssertEqual(row("pi", board(), nil).detail, "Unknown", "a node whose app has not said yet")
    }

    func testTheUpdateIsOfTheOneInUseThenOfTheVendorsOwn() {
        let channels = ["codex": AgentChannels(stable: "0.161.0", beta: "0.162.0-alpha.16")]
        let installs = [install(.codex, .stable, "0.160.1"), install(.codex, .beta, "0.162.0-alpha.15")]
        let beta = row("codex", board([AgentReport(agent: .codex, installs: installs)], releases: channels, use: ["codex": "beta"]), nil)
        XCTAssertEqual(beta.update?.version, "0.162.0-alpha.16")
        XCTAssertEqual(beta.update?.action, AgentsAction(.update, agent: .codex, key: "beta", version: "0.162.0-alpha.16"))
        XCTAssertEqual(beta.level, .warning)
        let stable = row("codex", board([AgentReport(agent: .codex, installs: installs)], releases: channels, use: ["codex": "stable"]), nil)
        XCTAssertEqual(stable.update?.action.key, "stable")
        let grok = row("grok", board(extras: [AgentExtra(id: "grok", title: "Grok", command: "grok", binary: "/x/grok", version: "1.0.92", latest: "1.0.93", canCheck: true)]), nil)
        XCTAssertEqual(grok.update?.action, AgentsAction(.update, extra: "grok"))
    }

    func testHowItSignsInIsThatOfTheProfileANewTerminalIsOffered() {
        let relay = AgentProfile(id: "r", name: "Relay", kind: "api"), work = AgentProfile(id: "w", name: "Work", account: "w@example.com"), new = AgentProfile(id: "n", name: "New")
        XCTAssertEqual(AgentOverview.signIn(profiles(own, relay, current: "r"), signedIn: true), "API Key")
        XCTAssertEqual(AgentOverview.signIn(profiles(own, work, current: "w"), signedIn: false), "Signed In")
        XCTAssertEqual(AgentOverview.signIn(profiles(own, new, current: "n"), signedIn: true), "Signed Out")
        XCTAssertEqual(AgentOverview.signIn(profiles(own), signedIn: false), "Signed Out")
        XCTAssertNil(AgentOverview.signIn(profiles(own), signedIn: nil), "not known is not said to be signed out")
    }

    func testAProfilesLine() {
        XCTAssertEqual(ProfileWords.detail(own, agent: "Pi", onNode: false), "Pi’s Own Settings · This Mac")
        XCTAssertEqual(ProfileWords.detail(own, agent: "Pi", onNode: true), "Pi’s Own Settings · This Node")
        let relay = AgentProfile(id: "r", name: "Relay", kind: "api", api: ProfileApiInfo(baseUrl: "https://relay.example.com/v1", model: "model-a", wire: "chat"))
        XCTAssertEqual(ProfileWords.detail(relay, agent: "Pi", onNode: false), "API Key · relay.example.com · model-a · This Mac")
    }

    // MARK: the address, the key, the API and the model

    func testTheAgentsThatSpeakAnyAPINeedAModelAndTwoOfThemAnAddress() {
        for agent in ["opencode", "pi"] {
            var draft = ApiKeyDraft()
            draft.name = "Relay"; draft.key = "sk-made-up-0001"; draft.model = "model-a"
            XCTAssertFalse(draft.canSave(agent: agent, new: true), "\(agent) has no address of a vendor's own")
            draft.baseUrl = "https://relay.example.com/v1"
            XCTAssertTrue(draft.canSave(agent: agent, new: true))
            draft.model = " "
            XCTAssertFalse(draft.canSave(agent: agent, new: true), "\(agent) needs a model")
        }
        var grok = ApiKeyDraft()
        grok.name = "Key"; grok.key = "xai-made-up-0001"
        XCTAssertFalse(grok.canSave(agent: "grok", new: true))
        grok.model = "grok-a"
        XCTAssertTrue(grok.canSave(agent: "grok", new: true), "xAI's own address when none is typed")
        XCTAssertEqual(grok.site(agent: "grok"), "https://api.x.ai/")
    }

    func testThereIsSomethingToSaveOnlyWhenSomethingWasChanged() {
        let info = ProfileApiInfo(baseUrl: "https://relay.example.com/v1", model: "model-a", wire: "responses")
        var draft = ApiKeyDraft(info)
        XCTAssertEqual(draft.wire, .responses)
        XCTAssertFalse(draft.differs(from: info))
        draft.baseUrl += " "
        XCTAssertFalse(draft.differs(from: info), "a space is not another address")
        draft.wire = .messages
        XCTAssertTrue(draft.differs(from: info))
        draft = ApiKeyDraft(info)
        draft.key = "sk-made-up-0002"
        XCTAssertTrue(draft.differs(from: info))
    }

    func testWhatIsSentForAKey() async throws {
        let fake = DispatchFakeTransport { _, _ in (200, Data(#"{"agents":{},"models":["m"]}"#.utf8)) }
        let client = DaemonClient(port: 1, transport: fake)
        var draft = ApiKeyDraft()
        draft.wire = .messages
        _ = try await client.setProfileApi(agent: "pi", id: "default", ciphertext: "enc:v1:x", baseUrl: "https://relay.example.com", model: "model-a", wire: draft.wire(for: "pi"))
        _ = try await client.setProfileApi(agent: "codex", id: "default", ciphertext: nil, baseUrl: nil, model: nil, wire: draft.wire(for: "codex"))
        _ = try await client.clearDefaultApi(agent: "pi")
        _ = try await client.profileModels(agent: "grok", id: nil, ciphertext: "enc:v1:x", baseUrl: nil, wire: draft.wire(for: "grok"))
        XCTAssertEqual(fake.lines, ["PUT /profiles/pi/default/api", "PUT /profiles/codex/default/api", "PUT /profiles/pi/default/api", "POST /profiles/models"])
        let sent = try fake.requests.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0.httpBody ?? Data()) as? [String: Any]) }
        XCTAssertEqual(sent[0]["wire"] as? String, "messages")
        XCTAssertEqual(sent[0]["key"] as? String, "enc:v1:x")
        XCTAssertNil(sent[1]["wire"], "Codex speaks one API alone and is not asked")
        XCTAssertNil(sent[1]["key"], "nothing typed: the key it has")
        XCTAssertEqual(sent[2] as? [String: Bool], ["off": true])
        XCTAssertEqual(sent[3]["wire"] as? String, "messages")
    }

    func testWhetherDefaultCanHaveAKeyIsTheServicesToSay() throws {
        func read(_ more: String) throws -> AgentProfiles { try JSONDecoder().decode(AgentProfiles.self, from: Data(#"{"current":"default","creatable":true,"profiles":[]\#(more)}"#.utf8)) }
        XCTAssertEqual(try read(#","defaultKey":true"#).defaultKey, true)
        XCTAssertNil(try read("").defaultKey)
    }
}
