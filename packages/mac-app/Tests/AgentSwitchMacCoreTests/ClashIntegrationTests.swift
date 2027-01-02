import XCTest
@testable import AgentSwitchMacCore

/// Clash Integration (docs/clash-v0.md §7): what the service says is read as it is, what is still to do in Clash Verge
/// is said in order, the settings go back whole, and the page's short words are written as units.
final class ClashIntegrationTests: XCTestCase {
    private func view(_ fields: String, source: Bool = true) throws -> ClashView {
        let kept = #"{"kind":"file","name":"tgyun_config.yaml","updatedAt":1791462000000,"nodes":42,"providers":[{"name":"tgyun","host":"sub.example:9888","updatedAt":1791462000000,"nodes":42}],"traffic":{"used":13207024435,"total":107374182400,"expire":1798675200000}}"#
        let json = """
        {\(fields),"source":\(source ? kept : "null"),"nodes":["A","B","C"],"profiles":[{"uid":"Lbw7BJYzpand","name":"mine.yaml","type":"local","file":"Lbw7BJYzpand.yaml"}],
         "dns":{"on":true,"custom":false,"overridden":true},
         "settings":{"claude":{"nodes":["B","A"]},"openai":{"nodes":[]},"direct":["5.102.107.254"],"autoUpdateHours":6,"renameDefault":true,"dns":{"on":true,"text":null},
                     "templates":{"domestic":{"on":true,"rules":null},"block":{"on":false,"rules":["DOMAIN,ads.example"]}}},
         "templates":{"domestic":{"on":true,"custom":false,"count":169},"block":{"on":false,"custom":true,"count":1}},"defaultGroup":"Candy",
         "services":{"claude":{"group":"Claude","auto":"Claude自动选择","live":true,"now":"Claude自动选择","autoNow":"B","missing":[]},
                     "openai":{"group":"OpenAI","auto":"OpenAI自动选择","live":false,"now":null,"autoNow":null,"missing":["gone"]}},
         "install":"clash://install-config?url=x","fetchedAt":null}
        """
        return try JSONDecoder().decode(ClashView.self, from: Data(json.utf8))
    }

    func testWhatTheServiceSaysIsReadAsItIs() throws {
        let seen = try view(#""found":true,"running":true,"version":"v1.19.31","tun":true,"active":true,"upToDate":true"#)
        XCTAssertEqual(seen.settings, ClashSettings(claude: .init(nodes: ["B", "A"]), openai: .init(), direct: ["5.102.107.254"], autoUpdateHours: 6,
                                                    templates: .init(domestic: .init(on: true), block: .init(on: false, rules: ["DOMAIN,ads.example"])), renameDefault: true,
                                                    dns: .init(on: true)))
        XCTAssertEqual(seen.dns, ClashDNSState(on: true, custom: false, overridden: true))
        XCTAssertEqual(seen.state(.domestic), ClashTemplateState(on: true, custom: false, count: 169))
        XCTAssertEqual(seen.state(.block).map { ClashText.rules($0.count) }, "1 Rule")
        XCTAssertEqual(seen.defaultGroup, "Candy")
        XCTAssertEqual(seen.settings[.claude].nodes, ["B", "A"])
        XCTAssertEqual(seen.source?.providers, [ClashSourceProvider(name: "tgyun", host: "sub.example:9888", nodes: 42, error: nil)])
        XCTAssertEqual(seen.source.map(ClashText.origin), "tgyun_config.yaml")
        let claude = try XCTUnwrap(seen.state(.claude)), openai = try XCTUnwrap(seen.state(.openai))
        XCTAssertTrue(claude.live && claude.automatic)
        XCTAssertEqual(claude.autoNow, "B")
        XCTAssertFalse(openai.live || openai.automatic)
        XCTAssertEqual(openai.missing, ["gone"])
        XCTAssertNil(seen.fetchedAt)
        XCTAssertEqual(seen.todo, [])
    }

    func testWhatIsStillToDoIsSaidInOrder() throws {
        XCTAssertEqual(try view(#""found":false,"running":false,"active":false,"upToDate":false"#).todo.count, 1)
        XCTAssertTrue(try view(#""found":true,"running":false,"active":false,"upToDate":false"#).todo[0].contains("没有在运行"))
        let none = try view(#""found":true,"running":true,"tun":false,"active":false,"upToDate":false"#, source: false).todo
        XCTAssertEqual(none.count, 2)
        XCTAssertTrue(none[0].contains("订阅") && none[1].contains("TUN"))
        XCTAssertEqual(try view(#""found":true,"running":true,"tun":true,"active":false,"upToDate":false"#).todo, ["在 Clash 客户端 里添加并切换到 AgentSwitch 订阅。"])
        XCTAssertEqual(try view(#""found":true,"running":true,"tun":true,"client":"Mihomo Party","active":false,"upToDate":false"#).todo, ["在 Mihomo Party 里添加并切换到 AgentSwitch 订阅。"])
        XCTAssertTrue(try view(#""found":true,"running":true,"tun":true,"active":true,"upToDate":false"#).todo[0].contains("更新一次"))
        // With `applyNow` on and the core refusing what it was given: what the core said, not "wait for Clash Verge".
        XCTAssertEqual(try view(#""found":true,"running":true,"tun":true,"active":true,"upToDate":false,"applyProblem":"proxy [Nope] not found""#).todo, ["内核没有接受新的订阅：proxy [Nope] not found"])
        // A service from before §7.12 says nothing of either.
        let old = try view(#""found":true,"running":true,"tun":true,"active":true,"upToDate":true"#)
        XCTAssertEqual([old.settings.applyNow, old.applyProblem == nil], [false, true])
        XCTAssertEqual([ClashText.nodes(42), ClashText.nodes(1)], ["42 Nodes", "1 Node"])
    }

    /// Only My Rules (§7.11): read when the service says it, off when it says nothing (a node from before), and always sent.
    func testOnlyMyRulesIsReadAndSent() throws {
        XCTAssertFalse(try view(#""found":true,"running":true,"active":true,"upToDate":true"#).settings.ownRules)
        let json = #"{"claude":{"nodes":[]},"openai":{"nodes":[]},"direct":[],"autoUpdateHours":24,"renameDefault":false,"dns":{"on":false,"text":null},"templates":{"domestic":{"on":false,"rules":null},"block":{"on":false,"rules":null}},"ownRules":true}"#
        let read = try JSONDecoder().decode(ClashSettings.self, from: Data(json.utf8))
        XCTAssertEqual(read, ClashSettings(ownRules: true))
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ClashSettings())) as? [String: Any]
        XCTAssertEqual(sent?["ownRules"] as? Bool, false)
    }

    func testSettingsGoBackWhole() throws {
        var settings = ClashSettings()
        settings[.openai].nodes = ["US 01"]
        settings.autoUpdateHours = 0
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any]
        XCTAssertEqual((sent?["claude"] as? [String: Any])?["nodes"] as? [String], [])
        XCTAssertEqual((sent?["openai"] as? [String: Any])?["nodes"] as? [String], ["US 01"])
        XCTAssertEqual(sent?["direct"] as? [String], [])
        XCTAssertEqual(sent?["autoUpdateHours"] as? Int, 0)
        // A template that was not edited says so (`null`), one that was sends its lines; the rename is a plain yes or no.
        settings.templates[.block] = ClashTemplateSetting(on: true, rules: ClashText.lines("DOMAIN,ads.example\n\n# mine\n"))
        let again = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any]
        let templates = again?["templates"] as? [String: [String: Any]]
        XCTAssertTrue(templates?["domestic"]?["rules"] is NSNull)
        XCTAssertEqual(templates?["domestic"]?["on"] as? Bool, false)
        XCTAssertEqual(templates?["block"]?["rules"] as? [String], ["DOMAIN,ads.example", "", "# mine", ""])
        XCTAssertEqual(again?["renameDefault"] as? Bool, false)
        // The DNS template likewise: `null` for the built-in text, the user's own as written.
        XCTAssertTrue((again?["dns"] as? [String: Any])?["text"] is NSNull)
        settings.dns = ClashDNSSetting(on: true, text: "enable: true\n")
        let dns = (try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])?["dns"] as? [String: Any]
        XCTAssertEqual(dns?["on"] as? Bool, true)
        XCTAssertEqual(dns?["text"] as? String, "enable: true\n")
        XCTAssertEqual(ClashTemplate.allCases.map(\.title), ["Domestic & Local Direct", "Block Ads & Trackers"])
        XCTAssertEqual([ClashText.rules(169), ClashText.rules(1)], ["169 Rules", "1 Rule"])
        XCTAssertTrue(ClashSettings.updateHours.contains(ClashSettings().autoUpdateHours))
    }

    func testARoutingChecksLinesSayWhatHappenedAndWhatShouldHave() throws {
        let rows = try JSONDecoder().decode([ClashCheckRow].self, from: Data(#"""
        [{"id":"claude","title":"Claude","host":"claude.ai","expect":{"kind":"group","group":"Claude"},"ok":true,
          "observed":{"outcome":"proxied","rule":"RuleSet as-claude","path":["Claude","Claude自动选择","日本家宽-02"],"exit":{"ip":"126.36.1.2","loc":"JP"},"ms":362}},
         {"id":"openai","title":"OpenAI","host":"chatgpt.com","expect":{"kind":"group","group":"OpenAI"},"ok":false,"observed":{"outcome":"proxied","rule":"Match","path":["Manual","新加坡-01"]}},
         {"id":"domestic","title":"Domestic","host":"www.baidu.com","expect":{"kind":"direct"},"ok":false,"observed":{"outcome":"unknown","rule":null,"path":[]}},
         {"id":"block","title":"Ads","host":"ad.doubleclick.net","expect":{"kind":"reject"},"ok":true,"observed":{"outcome":"rejected","rule":null,"path":[]}},
         {"id":"other","title":"Everything Else","host":"www.google.com","expect":null,"ok":null,"observed":{"outcome":"direct","rule":"Match","path":["DIRECT"]}}]
        """#.utf8))
        XCTAssertEqual(rows.map(\.route), ["RuleSet as-claude → Claude → Claude自动选择 → 日本家宽-02", "Match → Manual → 新加坡-01", "No Answer", "Rejected", "Match → DIRECT"])
        XCTAssertEqual(rows.map(\.seen), ["JP 126.36.1.2 · 362 ms", nil, nil, nil, nil])
        XCTAssertEqual(rows.map(\.problem), [nil, "应该走 OpenAI 这一组，实际不是。", "应该直连，但内核没有列出这条连接（节点没有回应，或没有连上）。", nil, nil])
    }

    func testShortWords() {
        XCTAssertEqual([ClashText.delay(.some(428)), ClashText.delay(.some(nil)), ClashText.delay(nil)], ["428 ms", "Timeout", ""])
        XCTAssertEqual(ClashSettings.updateHours.map(ClashText.interval), ["Off", "1 h", "6 h", "12 h", "24 h"])
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(ClashText.traffic(ClashTraffic(used: 13_207_024_435, total: 107_374_182_400, expire: 1_798_675_200_000), calendar: utc), "12.3 / 100 GB · Expires 2026/12/31")
        XCTAssertEqual(ClashText.traffic(ClashTraffic(used: 0, total: 53_687_091_200, expire: nil)), "0 / 50 GB")
    }

    /// Several subscriptions (docs/clash-v0.md §10): each as the service lists it, every node with the one it is of;
    /// a service that knows of one alone has that one shown, with the interval its settings say.
    func testSeveralSubscriptionsAreReadAndOneAloneIsShownAsOne() throws {
        let base = #""found":true,"running":true,"version":"v1.19.31","tun":true,"active":true,"upToDate":true"#
        let old = try view(base)
        XCTAssertFalse(old.keepsSeveral)
        XCTAssertFalse(old.ownRules)
        XCTAssertEqual(old.listed.map { [$0.id, $0.name, $0.origin, String($0.hours), String($0.nodes)] }, [["", "tgyun_config.yaml", "File", "6", "42"]])
        XCTAssertNil(old.table)

        let several = try view(base + #","together":true,"subscriptions":[{"id":"0","kind":"link","name":"Main","host":"sub.example","updatedAt":1,"nodes":2,"providers":[],"hours":24,"traffic":{"used":1073741824,"total":10737418240,"expire":null}},{"id":"3f9a12c0","kind":"file","name":"spare.yaml","updatedAt":2,"nodes":1,"providers":[],"hours":0,"error":"没有取到"}],"table":[{"name":"A","sub":"0","type":"vless","off":false},{"name":"b","sub":"0","type":"ss","off":true},{"name":"A · spare.yaml","sub":"3f9a12c0","type":"trojan","off":false}]"#)
        XCTAssertTrue(several.keepsSeveral)
        XCTAssertTrue(several.ownRules)   // whatever the kept switch says
        XCTAssertFalse(several.settings.ownRules)
        XCTAssertEqual(several.listed.map(\.origin), ["sub.example", "File"])
        XCTAssertEqual(several.listed.map(\.hours), [24, 0])
        XCTAssertEqual(several.listed[1].error, "没有取到")
        XCTAssertEqual(several.listed[0].traffic.map { ClashText.traffic($0) }, "1 / 10 GB")
        let table = try XCTUnwrap(several.table)
        XCTAssertEqual(table.filter(\.off).map(\.name), ["b"])
        XCTAssertEqual(ClashText.filtered(table, subscription: nil, search: " ").map(\.name), ["A", "b", "A · spare.yaml"])
        XCTAssertEqual(ClashText.filtered(table, subscription: "3f9a12c0", search: "").map(\.name), ["A · spare.yaml"])
        XCTAssertEqual(ClashText.filtered(table, subscription: nil, search: "B").map(\.name), ["b"])
        XCTAssertEqual(ClashText.filtered(table, subscription: "0", search: "spare").map(\.name), [])
        XCTAssertEqual([ClashText.nodeCount(shown: 3, off: 1), ClashText.nodeCount(shown: 1, off: 0)], ["3 Nodes · 1 Off", "1 Node"])
    }

    /// Live Selector groups (#5045): omitted by older services (`selectorGroups == []`), decoded when present,
    /// and switched via `POST /clash/group` on both local and remote nodes.
    func testSelectorGroupsDecodeAndSelect() async throws {
        let base = #""found":true,"running":true,"version":"v1.19.31","tun":true,"active":true,"upToDate":true"#
        let old = try view(base)
        XCTAssertNil(old.groups)
        XCTAssertEqual(old.selectorGroups, [])

        let withGroups = try view(base + #","groups":[{"name":"Manual","now":"A","members":["A","B"]},{"name":"Streaming","now":null,"members":["B","DIRECT"]}]"#)
        XCTAssertEqual(withGroups.selectorGroups, [
            ClashSelectorGroup(name: "Manual", now: "A", members: ["A", "B"]),
            ClashSelectorGroup(name: "Streaming", now: nil, members: ["B", "DIRECT"]),
        ])

        let replyJSON = """
        {\(base),"source":null,"nodes":["A","B"],"profiles":[],
         "dns":{"on":false,"custom":false,"overridden":false},
         "settings":{"claude":{"nodes":[]},"openai":{"nodes":[]},"direct":[],"autoUpdateHours":24,"renameDefault":false,"dns":{"on":false,"text":null},
                     "templates":{"domestic":{"on":false,"rules":null},"block":{"on":false,"rules":null}}},
         "templates":{"domestic":{"on":false,"custom":false,"count":0},"block":{"on":false,"custom":false,"count":0}},"defaultGroup":null,
         "services":{"claude":{"group":"Claude","auto":"Claude自动选择","live":false,"now":null,"autoNow":null,"missing":[]},
                     "openai":{"group":"OpenAI","auto":"OpenAI自动选择","live":false,"now":null,"autoNow":null,"missing":[]}},
         "groups":[{"name":"Streaming","now":"B","members":["B","DIRECT"]}],
         "install":"clash://install-config?url=x","fetchedAt":null}
        """
        let transport = StubTransport { _ in (200, replyJSON) }
        let local = DaemonClient(port: 4711, transport: transport)
        let updated = try await local.selectClashGroup("Streaming", choice: "B")
        XCTAssertEqual(updated.selectorGroups, [ClashSelectorGroup(name: "Streaming", now: "B", members: ["B", "DIRECT"])])

        let remote = DaemonClient(port: 4711, transport: transport).onNode("mini")
        _ = try await remote.selectClashGroup("Manual", choice: "A")

        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }, [
            "POST /clash/group",
            "POST /nodes/mini/clash/group",
        ])
        let firstBody = try JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[0].httpBody)) as? NSDictionary
        let secondBody = try JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[1].httpBody)) as? NSDictionary
        XCTAssertEqual(firstBody, ["group": "Streaming", "choice": "B"])
        XCTAssertEqual(secondBody, ["group": "Manual", "choice": "A"])
    }

    /// Unified `Proxy Groups` default expansion (#5186): all expand when at most 3 groups exist; otherwise only
    /// `Manual` (or the subscription's `Manual`/default group, else the first card) expands by default.
    func testProxyGroupsCountAndDefaultExpansion() throws {
        let base = #""found":true,"running":true,"version":"v1.19.31","tun":true,"active":true,"upToDate":true"#

        // <= 3 groups (no source, 2 selector groups): all expanded.
        let small = try view(base + #","groups":[{"name":"Manual","now":"A","members":["A"]},{"name":"Streaming","now":"B","members":["B"]}]"#, source: false)
        XCTAssertEqual(small.proxyGroupCount, 2)
        XCTAssertFalse(small.expandsManualByDefault())
        XCTAssertTrue(small.selectorGroups.allSatisfy { small.expandsSelectorByDefault($0) })

        // > 3 groups with AgentSwitch Manual + 4 services + 1 selector group: only Manual expanded.
        let withManual = try view(base + #","manual":{"live":true,"now":"A","autoNow":"A","auto":"Auto","members":["Auto","A"]},"groups":[{"name":"Streaming","now":"B","members":["B"]}]"#)
        XCTAssertEqual(withManual.proxyGroupCount, 6)
        XCTAssertTrue(withManual.expandsManualByDefault())
        XCTAssertTrue(ClashService.allCases.allSatisfy { !withManual.expandsServiceByDefault($0) })
        XCTAssertFalse(withManual.expandsSelectorByDefault(withManual.selectorGroups[0]))

        // > 3 groups without AgentSwitch Manual, subscription default group (`Candy`) present in selectorGroups: only `Candy` expanded.
        let withSubDefault = try view(base + #","groups":[{"name":"Candy","now":"A","members":["A"]},{"name":"Streaming","now":"B","members":["B"]}]"#)
        XCTAssertEqual(withSubDefault.proxyGroupCount, 6)
        XCTAssertFalse(withSubDefault.expandsManualByDefault())
        XCTAssertTrue(ClashService.allCases.allSatisfy { !withSubDefault.expandsServiceByDefault($0) })
        XCTAssertTrue(withSubDefault.expandsSelectorByDefault(withSubDefault.selectorGroups[0]))
        XCTAssertFalse(withSubDefault.expandsSelectorByDefault(withSubDefault.selectorGroups[1]))

        // > 3 groups without Manual or defaultGroup in selectorGroups: only first service (`claude`) expanded.
        let servicesOnly = try view(base + #","groups":[{"name":"Streaming","now":"B","members":["B"]}]"#)
        XCTAssertEqual(servicesOnly.proxyGroupCount, 5)
        XCTAssertEqual(ClashService.allCases.map { servicesOnly.expandsServiceByDefault($0) }, [true, false, false, false])
        XCTAssertFalse(servicesOnly.expandsSelectorByDefault(servicesOnly.selectorGroups[0]))
    }

    /// v1.5.36: decode optional `client`/`controller` with legacy daemon fallback, `POST /clash/tun`, and
    /// `PUT /clash/controller` (preserving, setting, or clearing secret; resetting to auto-discovery).
    func testClientControllerDecodeAndTunAndControllerEndpoints() async throws {
        let base = #""found":true,"running":true,"version":"v1.19.31","tun":true,"active":true,"upToDate":true"#
        let legacy = try view(base)
        XCTAssertNil(legacy.client)
        XCTAssertNil(legacy.controller)
        XCTAssertNil(legacy.mode)
        XCTAssertNil(legacy.modeDisplayName)
        XCTAssertEqual(legacy.clientDisplayName, "Clash Core")

        let modern = try view(base + #","mode":"global","client":"Mihomo Party","controller":{"custom":true,"address":"http://127.0.0.1:9090","hasSecret":true}"#)
        XCTAssertEqual(modern.mode, "global")
        XCTAssertEqual(modern.modeDisplayName, "Global")
        XCTAssertEqual(modern.client, "Mihomo Party")
        XCTAssertEqual(modern.clientDisplayName, "Mihomo Party")
        XCTAssertEqual(modern.controller, ClashControllerInfo(custom: true, address: "http://127.0.0.1:9090", hasSecret: true))

        let directMode = try view(base + #","mode":"DIRECT""#)
        XCTAssertEqual(directMode.modeDisplayName, "Direct")

        // Proxy group tabs order: Manual -> AI services -> live Selector groups
        let withTabs = try view(base + #","manual":{"live":true,"now":"A","autoNow":"A","auto":"Auto","members":["Auto","A"]},"groups":[{"name":"Streaming","now":"B","members":["B"]}]"#)
        XCTAssertEqual(withTabs.proxyGroupTabs, [.manual, .service(.claude), .service(.openai), .service(.grok), .service(.agy), .selector("Streaming")])

        // Delay tone thresholds & loopback controller validation
        XCTAssertEqual(ClashText.delayTone(nil), .none)
        XCTAssertEqual(ClashText.delayTone(.some(180)), .good)
        XCTAssertEqual(ClashText.delayTone(.some(320)), .warn)
        XCTAssertEqual(ClashText.delayTone(.some(520)), .bad)
        XCTAssertEqual(ClashText.delayTone(.some(nil)), .bad)

        XCTAssertNil(ClashText.validateLoopbackAddress(""))
        XCTAssertNil(ClashText.validateLoopbackAddress("http://127.0.0.1:9090"))
        XCTAssertNil(ClashText.validateLoopbackAddress("http://localhost:9097"))
        XCTAssertNil(ClashText.validateLoopbackAddress("http://[::1]:9090"))
        XCTAssertNotNil(ClashText.validateLoopbackAddress("https://127.0.0.1:9090"))
        XCTAssertNotNil(ClashText.validateLoopbackAddress("http://192.168.1.2:9090"))
        XCTAssertNotNil(ClashText.validateLoopbackAddress("/tmp/verge-mihomo.sock"))
        XCTAssertNotNil(ClashText.validateLoopbackAddress("http://127.0.0.1:9090/extra"))

        // Endpoint payloads for POST /clash/tun and PUT /clash/controller (local + remote node)
        let replyJSON = """
        {\(base),"client":"Custom","controller":{"custom":true,"address":"http://127.0.0.1:9090","hasSecret":true},
         "source":null,"nodes":["A"],"profiles":[],
         "dns":{"on":false,"custom":false,"overridden":false},
         "settings":{"claude":{"nodes":[]},"openai":{"nodes":[]},"direct":[],"autoUpdateHours":24,"renameDefault":false,"dns":{"on":false,"text":null},
                     "templates":{"domestic":{"on":false,"rules":null},"block":{"on":false,"rules":null}}},
         "templates":{"domestic":{"on":false,"custom":false,"count":0},"block":{"on":false,"custom":false,"count":0}},"defaultGroup":null,
         "services":{"claude":{"group":"Claude","auto":"Claude自动选择","live":false,"now":null,"autoNow":null,"missing":[]},
                     "openai":{"group":"OpenAI","auto":"OpenAI自动选择","live":false,"now":null,"autoNow":null,"missing":[]}},
         "install":"clash://install-config?url=x","fetchedAt":null}
        """
        let transport = StubTransport { _ in (200, replyJSON) }
        let local = DaemonClient(port: 4711, transport: transport)
        let remote = local.onNode("mini")

        _ = try await local.setClashTun(false)
        _ = try await remote.setClashTun(true)
        _ = try await local.setClashController(address: "http://127.0.0.1:9090") // preserve secret
        _ = try await local.setClashController(address: "http://127.0.0.1:9090", secret: .some("my-secret"))
        _ = try await local.setClashController(address: "http://127.0.0.1:9090", secret: .some(nil)) // clear secret
        _ = try await remote.setClashController(address: nil) // reset to auto

        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }, [
            "POST /clash/tun",
            "POST /nodes/mini/clash/tun",
            "PUT /clash/controller",
            "PUT /clash/controller",
            "PUT /clash/controller",
            "PUT /nodes/mini/clash/controller",
        ])

        let bodies = try transport.requests.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap($0.httpBody)) as? [String: Any])
        }
        XCTAssertEqual(bodies[0]["on"] as? Bool, false)
        XCTAssertEqual(bodies[1]["on"] as? Bool, true)
        XCTAssertEqual(bodies[2]["address"] as? String, "http://127.0.0.1:9090")
        XCTAssertNil(bodies[2]["secret"], "omitting secret must not include key in JSON")
        XCTAssertEqual(bodies[3]["secret"] as? String, "my-secret")
        XCTAssertTrue(bodies[4]["secret"] is NSNull, "explicit .some(nil) must serialize secret as JSON null")
        XCTAssertTrue(bodies[5]["address"] is NSNull, "resetting to auto must serialize address as JSON null")
    }

    /// Drag-and-drop failover priority ordering helpers (#8595): preview moves, race-safe concurrent commit,
    /// step fallback, and duplicate-safe `ForEach` slots.
    func testClashNodeOrderDragPreviewConcurrentCommitAndStep() {
        let base = ["JP-1", "SG-2", "US-3", "HK-4"]

        // Live preview move: forward, backward, to head, to tail, no-ops
        XCTAssertEqual(ClashNodeOrder.previewMove(base, dragging: "JP-1", onto: "US-3"), ["SG-2", "US-3", "JP-1", "HK-4"])
        XCTAssertEqual(ClashNodeOrder.previewMove(base, dragging: "HK-4", onto: "JP-1"), ["HK-4", "JP-1", "SG-2", "US-3"])
        XCTAssertEqual(ClashNodeOrder.previewMove(base, dragging: "SG-2", onto: "HK-4"), ["JP-1", "US-3", "HK-4", "SG-2"])
        XCTAssertEqual(ClashNodeOrder.previewMove(base, dragging: "SG-2", onto: "SG-2"), base)
        XCTAssertEqual(ClashNodeOrder.previewMove(base, dragging: "NOPE", onto: "SG-2"), base)
        XCTAssertEqual(ClashNodeOrder.previewMove(["ONLY"], dragging: "ONLY", onto: "ONLY"), ["ONLY"])

        // Atomic commit: standard drop
        let draftHead = ClashNodeOrder.previewMove(base, dragging: "US-3", onto: "JP-1")
        XCTAssertEqual(ClashNodeOrder.applyReorder(live: base, draft: draftHead, movedNode: "US-3"), ["US-3", "JP-1", "SG-2", "HK-4"])

        // Atomic commit: concurrent deletion of another node never resurrects deleted node
        XCTAssertEqual(
            ClashNodeOrder.applyReorder(live: ["JP-1", "US-3", "HK-4"], draft: ["SG-2", "US-3", "JP-1", "HK-4"], movedNode: "US-3"),
            ["US-3", "JP-1", "HK-4"]
        )

        // Atomic commit: concurrent addition of a new node preserves it while placing moved node before its successor
        XCTAssertEqual(
            ClashNodeOrder.applyReorder(live: ["JP-1", "SG-2", "US-3", "HK-4", "TW-5"], draft: ["US-3", "JP-1", "SG-2", "HK-4"], movedNode: "US-3"),
            ["US-3", "JP-1", "SG-2", "HK-4", "TW-5"]
        )

        // Atomic commit: moving to tail when all successors removed appends cleanly
        XCTAssertEqual(
            ClashNodeOrder.applyReorder(live: ["JP-1", "SG-2"], draft: ["SG-2", "JP-1", "US-3"], movedNode: "JP-1"),
            ["SG-2", "JP-1"]
        )

        // Atomic commit: if the dragged node itself was concurrently removed, returns live untouched
        XCTAssertEqual(
            ClashNodeOrder.applyReorder(live: ["JP-1", "SG-2"], draft: ["US-3", "JP-1", "SG-2"], movedNode: "US-3"),
            ["JP-1", "SG-2"]
        )

        // Step fallback bounds
        XCTAssertEqual(ClashNodeOrder.moveStep(base, node: "JP-1", by: -1), base)
        XCTAssertEqual(ClashNodeOrder.moveStep(base, node: "HK-4", by: 1), base)
        XCTAssertEqual(ClashNodeOrder.moveStep(base, node: "SG-2", by: -1), ["SG-2", "JP-1", "US-3", "HK-4"])
        XCTAssertEqual(ClashNodeOrder.moveStep(base, node: "SG-2", by: 1), ["JP-1", "US-3", "SG-2", "HK-4"])

        // Slot disambiguation
        let slots = ClashNodeOrder.indexedSlots(["A", "B", "A"])
        XCTAssertEqual(slots, [
            ClashNodeSlot(name: "A", occurrence: 0),
            ClashNodeSlot(name: "B", occurrence: 0),
            ClashNodeSlot(name: "A", occurrence: 1),
        ])
        XCTAssertEqual(Set(slots.map(\.id)).count, 3)
    }

    /// Regression for #8610 / #8611: delayed first PUT (Claude drag) followed by cross-service drag (OpenAI),
    /// settings toggle (ownRules + direct), and sheet text save merges onto latest server-confirmed settings;
    /// failure rolls back immediately without clobbering subsequent queued edits.
    @MainActor
    func testMutationRunnerMergesCrossServiceAndSettingsUnderDelayedResponseAndRollsBackOnError() async throws {
        let base = #""found":true,"running":true,"version":"v1.19.31","tun":true,"active":true,"upToDate":true"#
        let initial = try view(base)
        let seedSettings = ClashSettings(
            claude: .init(nodes: ["C1", "C2", "C3"]),
            openai: .init(nodes: ["O1", "O2", "O3"]),
            direct: ["existing.local"],
            ownRules: false
        )

        @MainActor
        final class MockHost {
            var gen = 0
            var loaded: ClashView?
            var queue = ClashSettingsEditQueue()
            var tail: Task<Void, Never>?
            var seq: UInt64 = 0
            var lastError: String?

            init(loaded: ClashView) { self.loaded = loaded }

            var effectiveSettings: ClashSettings {
                let s = loaded!.settings
                return queue.isEmpty ? s : queue.optimisticSettings(base: s)
            }

            func hooks(for expectedGen: Int) -> ClashSettingsMutationRunner.Hooks {
                ClashSettingsMutationRunner.Hooks(
                    isCurrent: { [self] in self.gen == expectedGen },
                    readLoaded: { [self] in self.loaded },
                    writeLoaded: { [self] in self.loaded = $0 },
                    enqueueEdit: { [self] in self.queue.enqueue($0) },
                    completeEdit: { [self] in self.queue.complete(id: $0) },
                    readTail: { [self] in self.tail },
                    writeTail: { [self] in self.tail = $0 },
                    bumpMutationSeq: { [self] in self.seq &+= 1 },
                    clearError: { [self] in self.lastError = nil },
                    recordError: { [self] in self.lastError = $0.localizedDescription }
                )
            }
        }

        @MainActor
        final class GateProbe {
            var sent: [ClashSettings] = []
            var gate: CheckedContinuation<ClashView, Error>?
            var started: CheckedContinuation<Void, Never>?
            var callCount = 0

            func waitForFirstCall() async {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    if gate != nil { cont.resume() } else { started = cont }
                }
            }

            func save(_ next: ClashSettings, template: ClashView) async throws -> ClashView {
                callCount += 1
                sent.append(next)
                if callCount == 1 {
                    return try await withCheckedThrowingContinuation { cont in
                        gate = cont
                        started?.resume()
                        started = nil
                    }
                }
                return template.withSettings(next)
            }
        }

        // 1. Cross-service drag + rule toggle + sheet save while first PUT is suspended
        let host = MockHost(loaded: initial.withSettings(seedSettings))
        let probe1 = GateProbe()
        let saveDelayed: @Sendable (ClashSettings) async throws -> ClashView = { next in
            try await probe1.save(next, template: initial)
        }

        // Enqueue Claude reorder (C3 -> head)
        let t1 = ClashSettingsMutationRunner.enqueue({ s in
            s.claude.nodes = ClashNodeOrder.applyReorder(live: s.claude.nodes, draft: ["C3", "C1", "C2"], movedNode: "C3")
        }, hooks: host.hooks(for: 0), save: saveDelayed)

        await probe1.waitForFirstCall()

        // While Claude PUT is still in flight, drag OpenAI (O3 -> head) and toggle ownRules + add direct
        let t2 = ClashSettingsMutationRunner.enqueue({ s in
            s.openai.nodes = ClashNodeOrder.applyReorder(live: s.openai.nodes, draft: ["O3", "O1", "O2"], movedNode: "O3")
        }, hooks: host.hooks(for: 0), save: saveDelayed)
        let t3 = ClashSettingsMutationRunner.enqueue({ s in
            s.ownRules = true
            s.direct.append("corp.internal")
        }, hooks: host.hooks(for: 0), save: saveDelayed)

        // Optimistic view reflects ALL three edits immediately (even across tabs, before first PUT finishes)
        XCTAssertEqual(host.effectiveSettings.claude.nodes, ["C3", "C1", "C2"])
        XCTAssertEqual(host.effectiveSettings.openai.nodes, ["O3", "O1", "O2"])
        XCTAssertTrue(host.effectiveSettings.ownRules)
        XCTAssertEqual(host.effectiveSettings.direct, ["existing.local", "corp.internal"])
        XCTAssertEqual(probe1.sent.count, 1, "FIFO queue must hold 2nd and 3rd PUTs until 1st completes")

        // Also queue a sheet DNS edit behind the pending saves
        let sheetTask = Task { @MainActor in
            try await ClashSettingsMutationRunner.saveAfterPending({ s in
                s.dns.text = "nameserver: [1.1.1.1]"
            }, hooks: host.hooks(for: 0), save: saveDelayed)
        }

        // Release first PUT
        let firstSent = try XCTUnwrap(probe1.sent.first)
        probe1.gate?.resume(returning: initial.withSettings(firstSent))
        probe1.gate = nil

        await t1.value
        await t2.value
        await t3.value
        try await sheetTask.value

        XCTAssertEqual(probe1.sent.count, 4)
        // Crucial assertion (#8610): 2nd PUT (OpenAI) MUST preserve 1st PUT's Claude order!
        XCTAssertEqual(probe1.sent[1].claude.nodes, ["C3", "C1", "C2"])
        XCTAssertEqual(probe1.sent[1].openai.nodes, ["O3", "O1", "O2"])
        // 3rd PUT preserves both Claude & OpenAI
        XCTAssertEqual(probe1.sent[2].claude.nodes, ["C3", "C1", "C2"])
        XCTAssertEqual(probe1.sent[2].openai.nodes, ["O3", "O1", "O2"])
        XCTAssertTrue(probe1.sent[2].ownRules)
        // 4th PUT (sheet save) preserves all prior edits
        XCTAssertEqual(host.loaded?.settings.claude.nodes, ["C3", "C1", "C2"])
        XCTAssertEqual(host.loaded?.settings.openai.nodes, ["O3", "O1", "O2"])
        XCTAssertTrue(host.loaded?.settings.ownRules == true)
        XCTAssertEqual(host.loaded?.settings.direct, ["existing.local", "corp.internal"])
        XCTAssertEqual(host.loaded?.settings.dns.text, "nameserver: [1.1.1.1]")
        XCTAssertTrue(host.queue.isEmpty)

        // 2. Failure rollback (#8611 ②): failing 1st PUT rolls back immediately and 2nd PUT uses true server state
        let errHost = MockHost(loaded: initial.withSettings(seedSettings))
        let probe2 = GateProbe()
        struct Boom: Error {}

        let saveFailFirst: @Sendable (ClashSettings) async throws -> ClashView = { next in
            try await probe2.save(next, template: initial)
        }

        let f1 = ClashSettingsMutationRunner.enqueue({ s in
            s.claude.nodes = ["C3", "C1", "C2"]
        }, hooks: errHost.hooks(for: 0), save: saveFailFirst)
        await probe2.waitForFirstCall()

        let f2 = ClashSettingsMutationRunner.enqueue({ s in
            s.openai.nodes = ["O2", "O1", "O3"]
        }, hooks: errHost.hooks(for: 0), save: saveFailFirst)

        // Fail 1st PUT -> Claude MUST immediately revert, OpenAI MUST save on top of true server Claude ["C1","C2","C3"]
        probe2.gate?.resume(throwing: Boom())
        probe2.gate = nil
        await f1.value
        await f2.value

        XCTAssertEqual(probe2.sent.count, 2)
        XCTAssertEqual(probe2.sent[1].claude.nodes, ["C1", "C2", "C3"], "2nd PUT must not inherit failed 1st optimistic state")
        XCTAssertEqual(probe2.sent[1].openai.nodes, ["O2", "O1", "O3"])
        XCTAssertEqual(errHost.effectiveSettings.claude.nodes, ["C1", "C2", "C3"])
        XCTAssertEqual(errHost.effectiveSettings.openai.nodes, ["O2", "O1", "O3"])
        XCTAssertTrue(errHost.queue.isEmpty)

        // 3. Unified FIFO for non-settings view actions (#8626, #8628, #8629):
        // Suspended Select Exit / fetch / setTun / setController CANNOT overtake or clobber a concurrent reorder.
        @MainActor
        final class UnifiedProbe {
            var inFlight = 0
            var orderLog: [String] = []
            var selectGate: CheckedContinuation<ClashView, Error>?
            var selectStarted: CheckedContinuation<Void, Never>?

            func waitSelectStart() async {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    if selectGate != nil { cont.resume() } else { selectStarted = cont }
                }
            }

            func runSelect() async throws -> ClashView {
                orderLog.append("select:start")
                return try await withCheckedThrowingContinuation { cont in
                    selectGate = cont
                    selectStarted?.resume()
                    selectStarted = nil
                }
            }
        }

        let unifiedHost = MockHost(loaded: initial.withSettings(seedSettings))
        let uProbe = UnifiedProbe()
        let unifiedHooks: (Int) -> ClashSettingsMutationRunner.Hooks = { gen in
            ClashSettingsMutationRunner.Hooks(
                isCurrent: { unifiedHost.gen == gen },
                readLoaded: { unifiedHost.loaded },
                writeLoaded: { unifiedHost.loaded = $0 },
                enqueueEdit: { unifiedHost.queue.enqueue($0) },
                completeEdit: { unifiedHost.queue.complete(id: $0) },
                readTail: { unifiedHost.tail },
                writeTail: { unifiedHost.tail = $0 },
                bumpMutationSeq: { unifiedHost.seq &+= 1 },
                adjustInFlight: { uProbe.inFlight = max(0, uProbe.inFlight + $0) },
                clearError: { unifiedHost.lastError = nil },
                recordError: { unifiedHost.lastError = $0.localizedDescription }
            )
        }

        let probe3 = GateProbe()

        // Start a suspended `Select Exit` view action carrying old `seedSettings`
        let selectTask = ClashSettingsMutationRunner.enqueueViewAction({
            try await uProbe.runSelect()
        }, hooks: unifiedHooks(0))

        await uProbe.waitSelectStart()
        XCTAssertEqual(uProbe.inFlight, 1, "in-flight view action must block concurrent load() polls")

        // While Select Exit is held, drag Claude and then OpenAI, plus setController after pending
        let seqBeforeDrag = unifiedHost.seq
        let d1 = ClashSettingsMutationRunner.enqueue({ s in
            s.claude.nodes = ["C2", "C1", "C3"]
        }, hooks: unifiedHooks(0), save: { next in
            await MainActor.run { uProbe.orderLog.append("save:claude") }
            return try await probe3.save(next, template: initial)
        })
        let d2 = ClashSettingsMutationRunner.enqueue({ s in
            s.openai.nodes = ["O2", "O1", "O3"]
        }, hooks: unifiedHooks(0), save: { next in
            await MainActor.run { uProbe.orderLog.append("save:openai") }
            return try await probe3.save(next, template: initial)
        })
        let ctrlTask = Task { @MainActor in
            try await ClashSettingsMutationRunner.runViewActionAfterPending({
                await MainActor.run { uProbe.orderLog.append("controller") }
                let latest = await MainActor.run { unifiedHost.loaded!.settings }
                return initial.withSettings(latest)
            }, hooks: unifiedHooks(0))
        }
        await Task.yield()
        XCTAssertGreaterThan(unifiedHost.seq, seqBeforeDrag)
        XCTAssertEqual(uProbe.inFlight, 4)
        // Crucial: neither drag PUT has started yet while Select Exit is still in flight
        XCTAssertEqual(probe3.sent.count, 0)

        // Release Select Exit returning stale seedSettings (simulating pre-drag server response)
        uProbe.selectGate?.resume(returning: initial.withSettings(seedSettings))
        uProbe.selectGate = nil

        // Wait for Claude PUT to start (probe3 suspends its 1st call), then release it
        await probe3.waitForFirstCall()
        XCTAssertEqual(probe3.sent.count, 1)
        XCTAssertEqual(probe3.sent[0].claude.nodes, ["C2", "C1", "C3"])
        probe3.gate?.resume(returning: initial.withSettings(probe3.sent[0]))
        probe3.gate = nil

        await selectTask.value
        await d1.value
        await d2.value
        _ = try await ctrlTask.value

        XCTAssertEqual(uProbe.orderLog, ["select:start", "save:claude", "save:openai", "controller"])
        XCTAssertEqual(probe3.sent.count, 2)
        // 2nd PUT (OpenAI) MUST preserve 1st PUT's Claude order [C2, C1, C3] — never clobbered by Select Exit!
        XCTAssertEqual(probe3.sent[1].claude.nodes, ["C2", "C1", "C3"])
        XCTAssertEqual(probe3.sent[1].openai.nodes, ["O2", "O1", "O3"])
        XCTAssertEqual(unifiedHost.loaded?.settings.claude.nodes, ["C2", "C1", "C3"])
        XCTAssertEqual(unifiedHost.loaded?.settings.openai.nodes, ["O2", "O1", "O3"])
        XCTAssertEqual(uProbe.inFlight, 0)
        XCTAssertTrue(unifiedHost.queue.isEmpty)
    }
}
