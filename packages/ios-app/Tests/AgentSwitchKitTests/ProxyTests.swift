import XCTest
@testable import AgentSwitchKit

/// Proxies from the phone (docs/clash-v0.md §9, docs/profiles-v0.md §4.2, docs/browser-v0.md §7.6): the Clash page's
/// models, the proxy form, the password the Mac seals, and the calls as the Mac's service takes them.
final class ProxyTests: XCTestCase {
    private let lan = APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)

    /// `GET /clash` as the service answers a phone (the address Clash Verge fetches by is empty).
    private static let clash = #"""
    {"found":true,"running":true,"version":"v1.19.31","mode":"rule","tun":false,
     "source":{"kind":"link","name":"Mine","host":"sub.example","updatedAt":1760000000000,"nodes":3,
               "providers":[{"name":"tgyun","host":"sub.example:9888","updatedAt":1,"nodes":3}],"traffic":{"used":3221225472,"total":107374182400,"expire":1893456000000}},
     "nodes":["🇯🇵 日本家宽-01","🇯🇵 日本家宽-02","🇺🇸 美国-01"],
     "profiles":[{"uid":"Lbw7BJYzpand","name":"mine.yaml","type":"local","file":"Lbw7BJYzpand.yaml"}],
     "settings":{"claude":{"nodes":["🇯🇵 日本家宽-01","gone"]},"openai":{"nodes":[]},"grok":{"nodes":["🇺🇸 美国-01"]},"agy":{"nodes":[]},
                 "direct":["5.102.107.254"],"autoUpdateHours":24,
                 "templates":{"domestic":{"on":true,"rules":null},"block":{"on":false,"rules":["DOMAIN-SUFFIX,ads.example"]}},"renameDefault":false,"dns":{"on":false,"text":null}},
     "services":{"claude":{"group":"Claude","auto":"Claude自动选择","live":true,"now":"Claude自动选择","autoNow":"🇯🇵 日本家宽-01","missing":["gone"]},
                 "openai":{"group":"OpenAI","auto":"OpenAI自动选择","live":false,"now":null,"autoNow":null,"missing":[]},
                 "grok":{"group":"Grok","auto":"Grok自动选择","live":true,"now":"🇺🇸 美国-01","autoNow":"🇺🇸 美国-01","missing":[]},
                 "agy":{"group":"Antigravity","auto":"Antigravity自动选择","live":true,"now":"Antigravity自动选择","autoNow":"🇯🇵 日本家宽-02","missing":[]}},
     "templates":{"domestic":{"on":true,"custom":false,"count":169},"block":{"on":false,"custom":true,"count":1}},
     "defaultGroup":null,"dns":{"on":false,"custom":false,"overridden":false},"active":true,"upToDate":false,"install":"","fetchedAt":null}
    """#

    func testTheClashPageIsReadAsTheServiceGivesIt() throws {
        let view = try JSONDecoder().decode(ClashView.self, from: Data(Self.clash.utf8))
        XCTAssertEqual(view.word, "Set Up")
        XCTAssertEqual(view.todo.count, 2)   // Clash Verge has to fetch again; TUN is off
        XCTAssertTrue(view.todo[1].contains("TUN"))
        XCTAssertEqual(view.nodes.count, 3)
        XCTAssertEqual(view.state(.claude)?.automatic, true)
        XCTAssertEqual(view.state(.claude)?.missing, ["gone"])
        XCTAssertEqual(view.state(.openai)?.live, false)
        // Grok and Agy (2026-11-26, user #508): a service each, beside the first two and named for the agent.
        XCTAssertEqual(ClashService.allCases.map(\.title), ["Claude", "OpenAI", "Grok", "Antigravity"])
        XCTAssertEqual(view.settings[.grok].nodes, ["🇺🇸 美国-01"])
        XCTAssertEqual(view.state(.agy)?.automatic, true)
        XCTAssertEqual(view.state(.agy)?.autoNow, "🇯🇵 日本家宽-02")
        XCTAssertEqual(view.state(.block)?.custom, true)
        XCTAssertEqual(view.settings.templates.block.rules, ["DOMAIN-SUFFIX,ads.example"])
        let source = try XCTUnwrap(view.source)
        XCTAssertEqual(ClashText.origin(source), "sub.example")
        XCTAssertEqual(source.traffic.map { ClashText.traffic($0, calendar: Calendar(identifier: .gregorian)) }?.hasPrefix("3 / 100 GB · Expires 20"), true)
        XCTAssertEqual(ClashText.delay(.some(.some(428))), "428 ms")
        XCTAssertEqual(ClashText.delay(.some(nil)), "Timeout")
        XCTAssertEqual(ClashText.interval(hours: 0), "Off")

        // Nothing found, not running, all in order.
        func state(_ change: (inout [String: Any]) -> Void) throws -> ClashView {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.clash.utf8)) as? [String: Any])
            change(&object)
            return try JSONDecoder().decode(ClashView.self, from: JSONSerialization.data(withJSONObject: object))
        }
        XCTAssertEqual(try state { $0["found"] = false }.word, "Not Found")
        XCTAssertEqual(try state { $0["running"] = false }.word, "Not Running")
        XCTAssertEqual(try state { $0["upToDate"] = true; $0["tun"] = true }.word, "Running")
        XCTAssertTrue(try XCTUnwrap(try state { $0["source"] = NSNull() }.todo.first).contains("订阅"))
    }

    func testSettingsGoBackWithNullsSaid() throws {
        var settings = try JSONDecoder().decode(ClashView.self, from: Data(Self.clash.utf8)).settings
        settings[.openai].nodes = ["🇺🇸 美国-01"]
        settings.templates[.block].rules = nil
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        XCTAssertEqual((sent["openai"] as? [String: [String]])?["nodes"], ["🇺🇸 美国-01"])
        let templates = try XCTUnwrap(sent["templates"] as? [String: [String: Any]])
        XCTAssertTrue(templates["block"]?["rules"] is NSNull)
        XCTAssertTrue((sent["dns"] as? [String: Any])?["text"] is NSNull)
        XCTAssertEqual(sent["autoUpdateHours"] as? Int, 24)
        // Only My Rules (§7.11) and Apply Changes at Once (§7.12): off when a Mac from before says nothing of them, sent either way.
        XCTAssertFalse(settings.ownRules)
        XCTAssertFalse(settings.applyNow)
        XCTAssertEqual(sent["ownRules"] as? Bool, false)
        XCTAssertEqual(sent["applyNow"] as? Bool, false)
        settings.ownRules = true
        settings.applyNow = true
        let again = try JSONDecoder().decode(ClashSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(again.ownRules && again.applyNow)

        // Grok and Agy go back with the rest; a Mac from before them says nothing of them, which is none.
        XCTAssertEqual((sent["grok"] as? [String: [String]])?["nodes"], ["🇺🇸 美国-01"])
        XCTAssertEqual((sent["agy"] as? [String: [String]])?["nodes"], [String](), "none chosen, said as none")
        let older = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.clash.utf8)) as? [String: Any])
        var oldSettings = try XCTUnwrap(older["settings"] as? [String: Any])
        oldSettings.removeValue(forKey: "grok")
        oldSettings.removeValue(forKey: "agy")
        let fromOld = try JSONDecoder().decode(ClashSettings.self, from: JSONSerialization.data(withJSONObject: oldSettings))
        XCTAssertTrue(fromOld[.grok].nodes.isEmpty && fromOld[.agy].nodes.isEmpty)
        XCTAssertEqual(fromOld[.claude].nodes, ["🇯🇵 日本家宽-01", "gone"])
    }

    /// Several subscriptions (docs/clash-v0.md §10): read as the Mac lists them, and each call as the service takes it.
    func testSeveralSubscriptionsAreReadAndChanged() async throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.clash.utf8)) as? [String: Any])
        let old = try JSONDecoder().decode(ClashView.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertFalse(old.keepsSeveral)
        XCTAssertNil(old.table)
        object["together"] = true
        object["subscriptions"] = [["id": "0", "kind": "link", "name": "Main", "host": "sub.example", "updatedAt": 1, "nodes": 2, "providers": [], "hours": 24],
                                   ["id": "3f9a12c0", "kind": "file", "name": "spare.yaml", "updatedAt": 2, "nodes": 1, "providers": [], "hours": 0, "error": "没有取到"]]
        object["table"] = [["name": "A", "sub": "0", "type": "vless", "off": false], ["name": "b", "sub": "0", "type": "ss", "off": true], ["name": "A · spare.yaml", "sub": "3f9a12c0", "type": "trojan", "off": false]]
        let answer = try JSONSerialization.data(withJSONObject: object)
        let view = try JSONDecoder().decode(ClashView.self, from: answer)
        XCTAssertTrue(view.keepsSeveral && view.ownRules)
        XCTAssertEqual(view.subscriptions?.map(\.origin), ["sub.example", "File"])
        XCTAssertEqual(view.subscriptions?.map(\.hours), [24, 0])
        let table = try XCTUnwrap(view.table)
        XCTAssertEqual(ClashText.filtered(table, subscription: "3f9a12c0", search: "").map(\.name), ["A · spare.yaml"])
        XCTAssertEqual(ClashText.filtered(table, subscription: nil, search: "B").map(\.name), ["b"])
        XCTAssertEqual([ClashText.nodeCount(shown: 3, off: 1), ClashText.nodeCount(shown: 1, off: 0)], ["3 Nodes · 1 Off", "1 Node"])

        let transport = FakeTransport { req, _ in
            if req.url?.path == "/clash/delays" { return (Data(#"{"delays":{"A":96,"b":null}}"#.utf8), httpResponse(req.url)) }
            return (answer, httpResponse(req.url))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        _ = try await api.addClashSubscription(link: "https://sub.example/a?token=s")
        _ = try await api.addClashSubscription(yaml: "proxies: []", name: "spare.yaml")
        _ = try await api.addClashSubscription(verge: "Lbw7BJYzpand")
        _ = try await api.editClashSubscription("3f9a12c0", name: "Spare")
        _ = try await api.editClashSubscription("0", hours: 6)
        _ = try await api.updateClashSubscription("0")
        _ = try await api.removeClashSubscription("3f9a12c0")
        _ = try await api.setClashNode("A · spare.yaml", off: true)
        let delays = try await api.clashDelays()
        XCTAssertEqual(delays["A"], .some(96))
        XCTAssertEqual(delays["b"], .some(nil))
        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" },
                       ["POST /clash/subscriptions", "POST /clash/subscriptions", "POST /clash/subscriptions", "PATCH /clash/subscriptions/3f9a12c0", "PATCH /clash/subscriptions/0",
                        "POST /clash/subscriptions/0/update", "DELETE /clash/subscriptions/3f9a12c0", "POST /clash/node", "POST /clash/delays"])
        func body(_ n: Int) throws -> NSDictionary { try XCTUnwrap(transport.requests[n].httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? NSDictionary }) }
        XCTAssertEqual(try body(0), ["link": "https://sub.example/a?token=s"])
        XCTAssertEqual(try body(3), ["name": "Spare"])   // only what is said goes
        XCTAssertEqual(try body(4), ["hours": 6])
        XCTAssertEqual(try body(7), ["name": "A · spare.yaml", "off": true])
        XCTAssertEqual(try body(8), ["service": "any", "scope": "all"])
    }

    func testClashCallsAreWhatTheServiceTakes() async throws {
        let transport = FakeTransport { req, _ in
            if req.url?.path == "/clash/delays" { return (Data(#"{"delays":{"a":428,"b":null}}"#.utf8), httpResponse(req.url)) }
            if req.url?.path == "/clash/check" { return (Data(#"{"rows":[{"id":"claude","title":"Claude","host":"claude.ai","expect":{"kind":"group","group":"Claude"},"observed":{"outcome":"proxied","rule":"RuleSet as-claude","path":["Claude","日本家宽-02"],"exit":{"ip":"126.36.1.2","loc":"JP"},"ms":362},"ok":true}]}"#.utf8), httpResponse(req.url)) }
            return (Data(Self.clash.utf8), httpResponse(req.url))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        _ = try await api.selectClash(.claude, node: nil)
        _ = try await api.selectClash(.openai, node: "🇺🇸 美国-01")
        _ = try await api.selectClash(.grok, node: "🇺🇸 美国-01")
        _ = try await api.selectClash(.agy, node: nil)
        _ = try await api.setClashSource(link: "https://sub.example/a?token=s")
        _ = try await api.setClashSource(verge: "Lbw7BJYzpand")
        _ = try await api.removeClashSource()
        _ = try await api.updateClash()
        let delays = try await api.clashDelays(.claude, all: true)
        let rows = try await api.checkClash()
        XCTAssertEqual(delays["a"], .some(428))
        XCTAssertEqual(delays["b"], .some(nil))
        XCTAssertEqual(rows.first?.route, "RuleSet as-claude → Claude → 日本家宽-02")
        XCTAssertEqual(rows.first?.seen, "JP 126.36.1.2 · 362 ms")
        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" },
                       ["POST /clash/select", "POST /clash/select", "POST /clash/select", "POST /clash/select", "POST /clash/source", "POST /clash/source",
                        "DELETE /clash/source", "POST /clash/update", "POST /clash/delays", "POST /clash/check"])
        func body(_ n: Int) throws -> [String: Any] { try XCTUnwrap(transport.requests[n].httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }) }
        XCTAssertTrue(try body(0)["node"] is NSNull)
        XCTAssertEqual(try body(1)["node"] as? String, "🇺🇸 美国-01")
        XCTAssertEqual(try body(2)["service"] as? String, "grok")
        XCTAssertEqual(try body(3)["service"] as? String, "agy")
        XCTAssertTrue(try body(3)["node"] is NSNull)
        XCTAssertEqual(try body(4) as? [String: String], ["link": "https://sub.example/a?token=s"])
        XCTAssertEqual(try body(8) as? [String: String], ["service": "claude", "scope": "all"])
    }

    /// Manual group, live Selector groups (#5045), `applyProblem`, and Phones toggle/renew (`POST /clash/phone`).
    func testClashManualGroupsApplyProblemAndPhoneRoutes() async throws {
        // Backward compatibility: older daemon omits `manual`, `groups`, `applyProblem`, `applyNow`, `phone`.
        let older = try JSONDecoder().decode(ClashView.self, from: Data(Self.clash.utf8))
        XCTAssertNil(older.manual)
        XCTAssertTrue(older.groups.isEmpty)
        XCTAssertNil(older.applyProblem)
        XCTAssertFalse(older.settings.applyNow)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.clash.utf8)) as? [String: Any])
        object["applyProblem"] = "proxy not found"
        object["manual"] = ["live": true, "now": "自动选择", "autoNow": "🇯🇵 日本家宽-01", "auto": "自动选择", "members": ["自动选择", "🇯🇵 日本家宽-01", "🇺🇸 美国-01"]]
        object["groups"] = [["name": "流媒体", "now": "🇯🇵 日本家宽-01", "members": ["自动选择", "🇯🇵 日本家宽-01", "🇺🇸 美国-01"]]]
        object["phone"] = ["on": true, "listening": true, "problem": NSNull(), "links": [["kind": "lan", "url": "http://192.168.1.20:4714/clash/phone.yaml?k=abc"]]]
        let payload = try JSONSerialization.data(withJSONObject: object)
        let view = try JSONDecoder().decode(ClashView.self, from: payload)

        XCTAssertTrue(view.todo.first?.contains("proxy not found") == true, "applyProblem surfaces in todo when !upToDate")
        XCTAssertFalse(view.todo.contains { $0.contains("。") }, "iOS todo copy has no trailing Chinese full stop")
        let manual = try XCTUnwrap(view.manual)
        XCTAssertTrue(manual.automatic)
        XCTAssertEqual(manual.nodes, ["🇯🇵 日本家宽-01", "🇺🇸 美国-01"])
        XCTAssertEqual(view.groups, [ClashGroup(name: "流媒体", now: "🇯🇵 日本家宽-01", members: ["自动选择", "🇯🇵 日本家宽-01", "🇺🇸 美国-01"])])
        XCTAssertEqual(view.phone?.links.first?.host, "192.168.1.20")

        let transport = FakeTransport { req, _ in (payload, httpResponse(req.url)) }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        _ = try await api.selectClashManual(node: nil)
        _ = try await api.selectClashManual(node: "🇺🇸 美国-01")
        _ = try await api.selectClashGroup("流媒体", choice: "🇺🇸 美国-01")
        _ = try await api.setClashPhone(on: false)
        _ = try await api.setClashPhone(renew: true)

        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" },
                       ["POST /clash/manual", "POST /clash/manual", "POST /clash/group", "POST /clash/phone", "POST /clash/phone"])
        func body(_ n: Int) throws -> [String: Any] { try XCTUnwrap(transport.requests[n].httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }) }
        XCTAssertTrue(try body(0)["node"] is NSNull)
        XCTAssertEqual(try body(1)["node"] as? String, "🇺🇸 美国-01")
        XCTAssertEqual(try body(2) as? [String: String], ["group": "流媒体", "choice": "🇺🇸 美国-01"])
        XCTAssertEqual(Set(try body(3).keys), ["on"])
        XCTAssertEqual(try body(3)["on"] as? Bool, false)
        XCTAssertEqual(Set(try body(4).keys), ["renew"])
        XCTAssertEqual(try body(4)["renew"] as? Bool, true)

        // Unified Proxy Groups single-line summaries (#5186)
        XCTAssertEqual(ClashText.manualSummary(manual, running: true).text, "Automatic → 🇯🇵 日本家宽-01")
        XCTAssertFalse(ClashText.manualSummary(manual, running: true).warning)
        let manualPicked = ClashManual(live: true, now: "🇺🇸 美国-01", autoNow: nil, auto: "自动选择", members: ["自动选择", "🇺🇸 美国-01"])
        XCTAssertEqual(ClashText.manualSummary(manualPicked, running: true).text, "🇺🇸 美国-01")
        let manualOffline = ClashManual(live: false, now: nil, autoNow: nil, auto: "自动选择", members: [])
        XCTAssertEqual(ClashText.manualSummary(manualOffline, running: true).text, "Not in Clash")
        XCTAssertTrue(ClashText.manualSummary(manualOffline, running: true).warning)
        XCTAssertEqual(ClashText.manualSummary(manualOffline, running: false).text, "")

        XCTAssertEqual(ClashText.serviceSummary(view, .claude).text, "Automatic → 🇯🇵 日本家宽-01")
        XCTAssertEqual(ClashText.serviceSummary(view, .openai).text, "Default")
        XCTAssertEqual(ClashText.serviceSummary(view, .grok).text, "🇺🇸 美国-01")
        XCTAssertEqual(ClashText.serviceSummary(view, .agy).text, "Default")
        var allGoneObj = object
        var allGoneSettings = try XCTUnwrap(allGoneObj["settings"] as? [String: Any])
        allGoneSettings["claude"] = ["nodes": ["gone"]]
        allGoneObj["settings"] = allGoneSettings
        let allGoneView = try JSONDecoder().decode(ClashView.self, from: JSONSerialization.data(withJSONObject: allGoneObj))
        XCTAssertEqual(ClashText.serviceSummary(allGoneView, .claude).text, "Gone")
        XCTAssertTrue(ClashText.serviceSummary(allGoneView, .claude).warning)
        var notLiveObj = object
        var notLiveSettings = try XCTUnwrap(notLiveObj["settings"] as? [String: Any])
        notLiveSettings["openai"] = ["nodes": ["🇺🇸 美国-01"]]
        notLiveObj["settings"] = notLiveSettings
        let notLiveView = try JSONDecoder().decode(ClashView.self, from: JSONSerialization.data(withJSONObject: notLiveObj))
        XCTAssertEqual(ClashText.serviceSummary(notLiveView, .openai).text, "Not in Clash")
        XCTAssertTrue(ClashText.serviceSummary(notLiveView, .openai).warning)
    }

    /// ClashPhone auto-selects the subscription link matching the phone's current connection (#5210).
    func testClashPhonePreferredLinkMatchesCurrentConnection() throws {
        let phone = try JSONDecoder().decode(ClashPhone.self, from: Data(#"""
        {"on":true,"listening":true,"problem":null,"links":[
          {"kind":"lan","url":"http://192.168.1.20:4714/clash/phone.yaml?k=a"},
          {"kind":"lan","url":"http://10.0.0.5:4714/clash/phone.yaml?k=a"},
          {"kind":"tailnet","url":"http://100.64.0.2:4714/clash/phone.yaml?k=a"}]}
        """#.utf8))

        // 1) Exact host match wins even when multiple LAN addresses exist
        let exact = phone.preferredLink(for: APIEndpoint(host: "10.0.0.5", port: 4713, kind: .lan))
        XCTAssertEqual(exact?.host, "10.0.0.5")
        XCTAssertEqual(phone.otherLinks(excluding: exact).map(\.host), ["192.168.1.20", "100.64.0.2"])

        // 2) Tailscale endpoint kind or Tailscale host (`100.x` / `.ts.net`) picks tailnet link
        let tsByKind = phone.preferredLink(for: APIEndpoint(host: "100.99.1.8", port: 4713, kind: .tailnet))
        XCTAssertEqual(tsByKind?.kind, "tailnet")
        XCTAssertEqual(tsByKind?.host, "100.64.0.2")
        let tsByMagicDNS = phone.preferredLink(for: APIEndpoint(host: "mac-mini.tail123.ts.net", port: 4713, kind: .lan))
        XCTAssertEqual(tsByMagicDNS?.kind, "tailnet")

        // 3) LAN / Bonjour endpoint picks LAN link
        let lanMatch = phone.preferredLink(for: APIEndpoint(host: "mac-mini.local", port: 4713, kind: .bonjour))
        XCTAssertEqual(lanMatch?.kind, "lan")
        XCTAssertEqual(lanMatch?.host, "192.168.1.20")

        // 4) Nil endpoint falls back to first link
        XCTAssertEqual(phone.preferredLink(for: nil)?.host, "192.168.1.20")

        // 5) Empty links returns nil
        let empty = try JSONDecoder().decode(ClashPhone.self, from: Data(#"{"on":false,"listening":false,"problem":null,"links":[]}"#.utf8))
        XCTAssertNil(empty.preferredLink(for: APIEndpoint(host: "192.168.1.20", port: 4713, kind: .lan)))
    }

    /// v1.5.36 Clash light redesign (#5263): optional `client` & `controller` decoding (backward-compatible),
    /// `POST /clash/tun` (`clashSetTun(on:)`), and bilingual `ClashHowItWorks` copy defaulting to EN.
    func testClashClientControllerTunRouteAndHowItWorksCopy() async throws {
        // 1) Older daemon omits `client` and `controller`: decodes cleanly and falls back to "Clash Core".
        let legacy = try JSONDecoder().decode(ClashView.self, from: Data(Self.clash.utf8))
        XCTAssertNil(legacy.client)
        XCTAssertEqual(legacy.clientName, "Clash Core")
        XCTAssertNil(legacy.controller)

        // 2) v1.5.36 daemon sends detected client + redacted/custom controller info.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.clash.utf8)) as? [String: Any])
        object["client"] = "Mihomo Party"
        object["controller"] = ["custom": false, "address": NSNull(), "hasSecret": false]
        object["tun"] = true
        let activePayload = try JSONSerialization.data(withJSONObject: object)
        let active = try JSONDecoder().decode(ClashView.self, from: activePayload)
        XCTAssertEqual(active.client, "Mihomo Party")
        XCTAssertEqual(active.clientName, "Mihomo Party")
        XCTAssertEqual(active.controller, ClashControllerInfo(custom: false, address: nil, hasSecret: false))
        XCTAssertEqual(active.tun, true)
        XCTAssertTrue(active.todo.first?.contains("Mihomo Party") == true)
        XCTAssertFalse(active.todo.contains { $0.contains("。") })

        var customObj = object
        customObj["client"] = "Custom"
        customObj["controller"] = ["custom": true, "address": "http://127.0.0.1:9090", "hasSecret": true]
        let custom = try JSONDecoder().decode(ClashView.self, from: JSONSerialization.data(withJSONObject: customObj))
        XCTAssertEqual(custom.clientName, "Custom")
        XCTAssertEqual(custom.controller, ClashControllerInfo(custom: true, address: "http://127.0.0.1:9090", hasSecret: true))

        // 3) POST /clash/tun sends exact `{"on": Bool}` and decodes updated ClashView.
        var tunOffObj = object
        tunOffObj["tun"] = false
        let tunOffPayload = try JSONSerialization.data(withJSONObject: tunOffObj)
        let transport = FakeTransport { req, _ in
            let body = req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let on = body?["on"] as? Bool ?? false
            return (on ? activePayload : tunOffPayload, httpResponse(req.url))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let enabled = try await api.clashSetTun(on: true)
        let disabled = try await api.clashSetTun(on: false)
        XCTAssertEqual(enabled.tun, true)
        XCTAssertEqual(disabled.tun, false)
        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" },
                       ["POST /clash/tun", "POST /clash/tun"])
        func body(_ n: Int) throws -> [String: Any] { try XCTUnwrap(transport.requests[n].httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }) }
        XCTAssertEqual(Set(try body(0).keys), ["on"])
        XCTAssertEqual(try body(0)["on"] as? Bool, true)
        XCTAssertEqual(Set(try body(1).keys), ["on"])
        XCTAssertEqual(try body(1)["on"] as? Bool, false)

        // 4) Shared bilingual How It Works copy defaults to EN and covers both languages cleanly.
        XCTAssertEqual(ClashHowItWorks.defaultLanguage, .en)
        for lang in ClashHowItWorks.Language.allCases {
            let sections = ClashHowItWorks.sections(for: lang)
            XCTAssertEqual(sections.map(\.items.count), [2, 4])
            for item in sections.flatMap(\.items) {
                XCTAssertFalse(item.title.isEmpty)
                XCTAssertFalse(item.body.isEmpty)
                XCTAssertNotNil(try? AttributedString(markdown: item.body))
            }
        }
    }

    /// Clash priority drag-to-reorder (`#8595`, `#8597`): `#1/#2` labels, optimistic non-flicker multi-drag buffer,
    /// no-op short-circuit, accessibility step move, delete/toggle interleaving, failure rollback, and atomic PUT serialization.
    @MainActor
    func testClashPriorityOrderBufferAndAtomicSaveSequence() async throws {
        // 1) `#1/#2` labels clamp cleanly
        XCTAssertEqual(ClashText.priorityLabel(rank: 1), "#1")
        XCTAssertEqual(ClashText.priorityLabel(rank: 2), "#2")
        XCTAssertEqual(ClashText.priorityLabel(rank: 10), "#10")
        XCTAssertEqual(ClashText.priorityLabel(rank: 0), "#1")

        var buffer = ClashNodeOrderBuffer()
        var committed = ["JP-1", "JP-2", "US-1", "SG-1"]

        // 2) No-op moves return nil (no pending preview, no token churn)
        XCTAssertNil(buffer.beginMove(for: .claude, from: IndexSet(integer: 0), to: 0, in: committed))
        XCTAssertNil(buffer.beginMove(for: .claude, from: IndexSet(integer: 0), to: 1, in: committed))
        XCTAssertNil(buffer.beginMove(for: .claude, from: IndexSet(integer: 3), to: 4, in: committed))
        XCTAssertFalse(buffer.isPending(for: .claude))
        XCTAssertEqual(buffer.displayed(for: .claude, committed: committed), committed)

        // 3) Back-to-back drags: Drag 1 in flight while Drag 2 arrives -> intermediate finish must NOT flicker preview
        let m1 = try XCTUnwrap(buffer.beginMove(for: .claude, from: IndexSet(integer: 2), to: 0, in: committed))
        XCTAssertEqual(m1.preview, ["US-1", "JP-1", "JP-2", "SG-1"])
        XCTAssertEqual(buffer.displayed(for: .claude, committed: committed), ["US-1", "JP-1", "JP-2", "SG-1"])
        XCTAssertTrue(buffer.isPending(for: .claude))

        let m2 = try XCTUnwrap(buffer.beginMove(for: .claude, from: IndexSet(integer: 3), to: 1, in: m1.preview))
        XCTAssertEqual(m2.preview, ["US-1", "SG-1", "JP-1", "JP-2"])
        XCTAssertEqual(buffer.displayed(for: .claude, committed: committed), ["US-1", "SG-1", "JP-1", "JP-2"])

        // Other services remain completely independent
        XCTAssertEqual(buffer.displayed(for: .openai, committed: ["A", "B"]), ["A", "B"])
        XCTAssertFalse(buffer.isPending(for: .openai))

        // Drag 1 server reply arrives: committed updates to m1, but displayed stays at m2 until m2 finishes
        m1.moved.apply(to: &committed)
        XCTAssertEqual(committed, ["US-1", "JP-1", "JP-2", "SG-1"])
        buffer.finish(for: .claude, token: m1.token)
        XCTAssertTrue(buffer.isPending(for: .claude))
        XCTAssertEqual(buffer.displayed(for: .claude, committed: committed), ["US-1", "SG-1", "JP-1", "JP-2"])

        // Drag 2 server reply arrives: committed matches m2, pending clears cleanly
        m2.moved.apply(to: &committed)
        XCTAssertEqual(committed, ["US-1", "SG-1", "JP-1", "JP-2"])
        buffer.finish(for: .claude, token: m2.token)
        XCTAssertFalse(buffer.isPending(for: .claude))
        XCTAssertEqual(buffer.displayed(for: .claude, committed: committed), ["US-1", "SG-1", "JP-1", "JP-2"])

        // 4) Failure rollback: when the latest save fails, finish releases pending and UI rolls back to committed
        let mFail = try XCTUnwrap(buffer.beginMove(for: .claude, from: IndexSet(integer: 3), to: 0, in: committed))
        XCTAssertEqual(buffer.displayed(for: .claude, committed: committed), ["JP-2", "US-1", "SG-1", "JP-1"])
        buffer.finish(for: .claude, token: mFail.token) // server rejected, `committed` unchanged
        XCTAssertFalse(buffer.isPending(for: .claude))
        XCTAssertEqual(buffer.displayed(for: .claude, committed: committed), ["US-1", "SG-1", "JP-1", "JP-2"])

        // 5) Accessibility step move (`Move Up` / `Move Down`) and boundary guards
        XCTAssertNil(buffer.beginStepMove(for: .claude, node: "US-1", delta: -1, in: committed))
        XCTAssertNil(buffer.beginStepMove(for: .claude, node: "JP-2", delta: 1, in: committed))
        XCTAssertNil(buffer.beginStepMove(for: .claude, node: "missing", delta: 1, in: committed))
        let stepDown = try XCTUnwrap(buffer.beginStepMove(for: .claude, node: "US-1", delta: 1, in: committed))
        XCTAssertEqual(stepDown.preview, ["SG-1", "US-1", "JP-1", "JP-2"])
        let stepUp = try XCTUnwrap(buffer.beginStepMove(for: .claude, node: "JP-2", delta: -1, in: stepDown.preview))
        XCTAssertEqual(stepUp.preview, ["SG-1", "US-1", "JP-2", "JP-1"])
        stepDown.moved.apply(to: &committed)
        stepUp.moved.apply(to: &committed)
        XCTAssertEqual(committed, ["SG-1", "US-1", "JP-2", "JP-1"])
        buffer.finish(for: .claude, token: stepDown.token)
        buffer.finish(for: .claude, token: stepUp.token)
        XCTAssertFalse(buffer.isPending(for: .claude))

        // 6) Interleaved remove + toggle stay consistent through `OneAtATime` atomic `PUT /clash/settings`
        let del = try XCTUnwrap(buffer.beginRemove(for: .claude, removing: ["JP-1"], in: committed))
        XCTAssertEqual(del.preview, ["SG-1", "US-1", "JP-2"])
        XCTAssertNil(buffer.beginRemove(for: .claude, removing: ["nonexistent"], in: del.preview))
        let addBack = buffer.beginToggle(for: .claude, node: "JP-1", in: del.preview)
        XCTAssertEqual(addBack.preview, ["SG-1", "US-1", "JP-2", "JP-1"])
        let removeAgain = buffer.beginToggle(for: .claude, node: "US-1", in: addBack.preview)
        XCTAssertEqual(removeAgain.preview, ["SG-1", "JP-2", "JP-1"])
        buffer.clearPending()
        XCTAssertFalse(buffer.isPending(for: .claude))

        // 7) End-to-end atomic `PUT /clash/settings` serialization over `OneAtATime` + `AgentSwitchAPI`
        var serverObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.clash.utf8)) as? [String: Any])
        var initSettings = try XCTUnwrap(serverObj["settings"] as? [String: Any])
        initSettings["claude"] = ["nodes": ["🇯🇵 日本家宽-01", "🇯🇵 日本家宽-02", "🇺🇸 美国-01"]]
        serverObj["settings"] = initSettings
        let basePayload = try JSONSerialization.data(withJSONObject: serverObj)
        var currentView = try JSONDecoder().decode(ClashView.self, from: basePayload)

        let sentOrders = LockedBox<[[String]]>([])
        let transport = FakeTransport { req, _ in
            if req.httpMethod == "PUT", req.url?.path == "/clash/settings", let body = req.httpBody,
               let parsed = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let claude = parsed["claude"] as? [String: Any],
               let nodes = claude["nodes"] as? [String],
               var nextObj = try? JSONSerialization.jsonObject(with: basePayload) as? [String: Any] {
                sentOrders.withLock { $0.append(nodes) }
                nextObj["settings"] = parsed
                return (try JSONSerialization.data(withJSONObject: nextObj), httpResponse(req.url))
            }
            return (basePayload, httpResponse(req.url))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let line = OneAtATime()
        var liveBuf = ClashNodeOrderBuffer()

        let shown1 = liveBuf.displayed(for: .claude, committed: currentView.settings[.claude].nodes)
        let move1 = try XCTUnwrap(liveBuf.beginMove(for: .claude, from: IndexSet(integer: 2), to: 0, in: shown1))
        let shown2 = liveBuf.displayed(for: .claude, committed: currentView.settings[.claude].nodes)
        let move2 = try XCTUnwrap(liveBuf.beginMove(for: .claude, from: IndexSet(integer: 2), to: 1, in: shown2))

        let t1 = Task { @MainActor in
            await line.run {
                defer { liveBuf.finish(for: .claude, token: move1.token) }
                var next = currentView.settings
                move1.moved.apply(to: &next[.claude].nodes)
                if let updated = try? await api.saveClash(next) { currentView = updated }
            }
        }
        let t2 = Task { @MainActor in
            await line.run {
                defer { liveBuf.finish(for: .claude, token: move2.token) }
                var next = currentView.settings
                move2.moved.apply(to: &next[.claude].nodes)
                if let updated = try? await api.saveClash(next) { currentView = updated }
            }
        }
        await t1.value
        await t2.value

        XCTAssertEqual(sentOrders.withLock { $0 }, [
            ["🇺🇸 美国-01", "🇯🇵 日本家宽-01", "🇯🇵 日本家宽-02"],
            ["🇺🇸 美国-01", "🇯🇵 日本家宽-02", "🇯🇵 日本家宽-01"],
        ])
        XCTAssertEqual(currentView.settings[.claude].nodes, ["🇺🇸 美国-01", "🇯🇵 日本家宽-02", "🇯🇵 日本家宽-01"])
        XCTAssertFalse(liveBuf.isPending(for: .claude))
    }

    func testAMacThatKeepsProxiesToItselfShowsNothing() async throws {
        for status in [403, 404] {
            let transport = FakeTransport { req, _ in (Data(#"{"error":"Clash is set up on the Mac"}"#.utf8), httpResponse(req.url, status: status)) }
            let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
            let clash = try await api.clash()
            let browser = try await api.browserProxy()
            XCTAssertNil(clash)
            XCTAssertNil(browser)
        }
    }

    // MARK: the form

    func testAProxyWrittenWholeIsTakenApart() {
        XCTAssertEqual(ProxyDraft(server: "http://me:p%40ss@proxy.example:8080/").split(), ProxyDraft(server: "http://proxy.example:8080", username: "me", password: "p@ss"))
        XCTAssertEqual(ProxyDraft(server: "proxy.example:8080:me:word").split(), ProxyDraft(server: "http://proxy.example:8080", username: "me", password: "word"))
        XCTAssertEqual(ProxyDraft(server: "SOCKS5://10.0.0.2:1080").split(), ProxyDraft(server: "socks5://10.0.0.2:1080"))
        XCTAssertEqual(ProxyDraft(server: "proxy.example:8080").split().server, "http://proxy.example:8080")
        XCTAssertEqual(ProxyDraft(server: "ftp://proxy.example:21").split().server, "ftp://proxy.example:21")
    }

    func testWhatStandsInTheWayOfApply() {
        XCTAssertNil(ProxyDraft().problem)
        XCTAssertFalse(ProxyDraft().canApply)
        XCTAssertEqual(ProxyDraft(server: "proxy.example").problem?.contains("scheme://host:port"), true)
        XCTAssertEqual(ProxyDraft(server: "http://proxy.example:8080", password: "x").problem, "带密码的代理需要用户名")
        for text in [ProxyText.passwordHint, ProxyText.browserHint, ProxyText.profileHint, ProxyText.restartHint,
                     AgentSwitchAPI.passwordsTooOld, PairingError.unreachable.errorDescription ?? ""] + Troubleshooting.causes {
            XCTAssertFalse(text.contains("。"), "settings copy must not contain Chinese full stop: \(text)")
        }
        XCTAssertTrue(ProxyDraft(server: " http://proxy.example:8080 ", username: "me", password: "x").canApply)
        XCTAssertNil(ProxyText.site("http://proxy.example:99999"))
        XCTAssertEqual(ProxyText.site("socks5://[fd7a::1]:1080"), "[fd7a::1]:1080")
    }

    func testThePasswordStaysWhenNoneIsTyped() throws {
        let current = ProxySetting(server: "http://proxy.example:8080", username: "me", sealed: true)
        let kept = ProxyDraft(current).request(ciphertext: nil, current: current)
        XCTAssertEqual(kept, ProxyRequest(server: "http://proxy.example:8080", username: "me", password: nil, keepPassword: true))
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(kept)) as? [String: Any])
        XCTAssertEqual(Set(sent.keys), ["server", "username", "keepPassword"])
        // A new one typed: it goes as the token the Mac sealed it into and nothing is kept.
        var typed = ProxyDraft(current)
        typed.password = "hunter2"
        XCTAssertEqual(typed.request(ciphertext: "asv:1:abc", current: current), ProxyRequest(server: "http://proxy.example:8080", username: "me", password: "asv:1:abc"))
        // No user: nobody's password to keep.
        XCTAssertNil(ProxyDraft(server: "http://proxy.example:8080").request(ciphertext: nil, current: current).keepPassword)
    }

    /// A typed password is sealed by the Mac (`POST /vault/seal`) and its token is what the proxy is set with.
    func testATypedPasswordIsSealedByTheMac() async throws {
        XCTAssertEqual(ProxyDraft(server: "http://Proxy.Example:8080", username: "me", password: "hunter2").passwordToSeal, "hunter2")
        XCTAssertNil(ProxyDraft(server: "http://proxy.example:8080", username: "me").passwordToSeal, "none typed")
        XCTAssertNil(ProxyDraft(server: "proxy.example", username: "me", password: "hunter2").passwordToSeal, "not a proxy's address")

        let transport = FakeTransport { req, _ in
            switch (req.httpMethod ?? "", req.url?.path ?? "") {
            case ("POST", "/vault/seal"): return (json(["token": "asv:1:sealed"]), httpResponse(req.url))
            default: return (json(["error": "not found"]), httpResponse(req.url, status: 404))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let token = try await api.vaultSeal("hunter2")
        XCTAssertEqual(token, "asv:1:sealed")
        let sent = try XCTUnwrap(transport.requests.first?.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: String] })
        XCTAssertEqual(sent, ["value": "hunter2"])
    }

    // MARK: whose proxy

    func testAProfilesProxyAndTheSharedBrowsersAreRead() throws {
        let reply = try JSONDecoder().decode(ProfileProxyReply.self, from: Data(#"""
        {"agents":{"claude-code":{"current":"default","creatable":true,"profiles":[
          {"id":"default","name":"Default","kind":"subscription","createdAt":0},
          {"id":"abc123def0","name":"Work","kind":"subscription","createdAt":1,"color":"violet","proxy":{"server":"http://proxy.example:8080","username":"me","sealed":true},"exit":{"ip":"203.0.113.9","place":"Tokyo","checkedAt":5}},
          {"id":"abc123def1","name":"Side","kind":"subscription","createdAt":2,"proxy":{"server":"socks5://10.0.0.2:1080","sealed":false}}]}},
         "problem":"代理是通的，但几个出口查询都没有给出地址，所以不知道从哪里出去。"}
        """#.utf8))
        let profiles = try XCTUnwrap(reply.agents["claude-code"]?.profiles)
        XCTAssertEqual(profiles.map(\.way), ["This Mac", "Tokyo 203.0.113.9", "10.0.0.2:1080"])
        XCTAssertEqual(profiles[1].proxy, ProxySetting(server: "http://proxy.example:8080", username: "me", sealed: true))
        XCTAssertEqual(reply.problem?.hasPrefix("代理是通的"), true)

        // The shared browser, as a phone is told it: the fingerprint in a line, without its text.
        let found = try JSONDecoder().decode(BrowserProxyState.self, from: Data(#"""
        {"fingerprint":{"summary":{"system":"macOS","browser":"Firefox 156","cores":8,"language":"en-US","timezone":null,"timezoneFrom":"exit"},"since":1,"source":"generated"},
         "proxy":{"server":"socks5://proxy.example.net:1080","username":"me","sealed":true},"exit":{"ip":"203.0.113.9","place":"Tokyo","timezone":"Asia/Tokyo","checkedAt":5},"restartNeeded":true}
        """#.utf8))
        XCTAssertEqual(found.fingerprint, "macOS · Firefox 156")
        XCTAssertEqual(found.way, "Tokyo 203.0.113.9")
        XCTAssertTrue(found.restartNeeded)
        let down = try JSONDecoder().decode(BrowserProxyState.self, from: Data(#"{"fingerprint":{"summary":{"system":"macOS","browser":"Firefox 156"}},"proxy":{"server":"http://proxy.example:8080","sealed":false},"exit":{"problem":"代理没有回应。"},"restartNeeded":false}"#.utf8))
        XCTAssertEqual(down.exit, .problem("代理没有回应。"))
        XCTAssertEqual(down.way, "proxy.example:8080")
        let direct = try JSONDecoder().decode(BrowserProxyState.self, from: Data(#"{"fingerprint":{"summary":{"system":"macOS","browser":"Firefox 156"}},"proxy":null,"exit":null,"restartNeeded":false}"#.utf8))
        XCTAssertEqual(direct.way, "Direct")
        XCTAssertNil(direct.proxy)
    }

    func testProxyCallsAreWhatTheServiceTakes() async throws {
        let transport = FakeTransport { req, _ in
            let path = req.url?.path ?? ""
            if path.hasPrefix("/profiles/") { return (Data(#"{"agents":{}}"#.utf8), httpResponse(req.url)) }
            return (Data(#"{"fingerprint":{"summary":{"system":"macOS","browser":"Firefox 156"}},"proxy":null,"exit":null,"restartNeeded":false}"#.utf8), httpResponse(req.url))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        _ = try await api.setProfileProxy(agent: "claude-code", id: "abc123def0", proxy: ProxyRequest(server: "http://proxy.example:8080", username: "me", password: "enc:v1:abc"))
        _ = try await api.setProfileProxy(agent: "claude-code", id: "abc123def0", proxy: nil)
        _ = try await api.checkProfileExit(agent: "claude-code", id: "abc123def0")
        _ = try await api.setBrowserProxy(ProxyRequest(server: "socks5://10.0.0.2:1080"))
        _ = try await api.setBrowserProxy(nil)
        _ = try await api.restartBrowser()
        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" },
                       ["PUT /profiles/claude-code/abc123def0/proxy", "PUT /profiles/claude-code/abc123def0/proxy", "POST /profiles/claude-code/abc123def0/check",
                        "PUT /browser/identity", "PUT /browser/identity", "POST /browser/identity/restart"])
        func body(_ n: Int) throws -> [String: Any] { try XCTUnwrap(transport.requests[n].httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }) }
        XCTAssertEqual(try body(0) as? [String: String], ["server": "http://proxy.example:8080", "username": "me", "password": "enc:v1:abc"])
        XCTAssertTrue(try body(1)["server"] is NSNull)
        XCTAssertEqual((try body(3)["proxy"] as? [String: String]), ["server": "socks5://10.0.0.2:1080"])
        XCTAssertTrue(try body(4)["proxy"] is NSNull)
        // A phone changes no fingerprint: nothing but the proxy is ever in what it sends.
        XCTAssertEqual(Set(try body(3).keys), ["proxy"])
    }
}
