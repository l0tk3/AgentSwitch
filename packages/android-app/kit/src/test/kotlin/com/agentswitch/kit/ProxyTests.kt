package com.agentswitch.kit

import com.agentswitch.kit.api.*
import com.agentswitch.kit.support.KitJson
import java.time.ZoneId
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Proxies from the phone (docs/clash-v0.md §9, docs/profiles-v0.md §4.2, docs/browser-v0.md §7.6): the Clash page's
 * models, the proxy form, the password sealed here, and the calls as the Mac's service takes them.
 */
class ProxyTests {
    private val lan = APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)

    private fun api(transport: FakeTransport) = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "tok")

    /** `GET /clash` as the service answers a phone (the address Clash Verge fetches by is empty). */
    private val clash = """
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
    """

    private fun decodeClash(change: (JsonObject) -> JsonObject = { it }): ClashView =
        KitJson.decodeFromJsonElement(ClashView.serializer(), change(KitJson.parseToJsonElement(clash).jsonObject))

    private fun JsonObject.with(key: String, value: kotlinx.serialization.json.JsonElement) = JsonObject(this + (key to value))

    @Test
    fun testTheClashPageIsReadAsTheServiceGivesIt() {
        val view = decodeClash()
        assertEquals("Set Up", view.word)
        assertEquals(2, view.todo.size) // Clash Verge has to fetch again; TUN is off
        assertTrue(view.todo[1].contains("TUN"))
        assertEquals(3, view.nodes.size)
        assertEquals(true, view.state(ClashService.Claude)?.automatic)
        assertEquals(listOf("gone"), view.state(ClashService.Claude)?.missing)
        assertEquals(false, view.state(ClashService.Openai)?.live)
        // Grok and Agy (2026-11-26, user #508): a service each, beside the first two and named for the agent.
        assertEquals(listOf("Claude", "OpenAI", "Grok", "Antigravity"), ClashService.entries.map { it.title })
        assertEquals(listOf("🇺🇸 美国-01"), view.settings[ClashService.Grok].nodes)
        assertEquals(true, view.state(ClashService.Agy)?.automatic)
        assertEquals("🇯🇵 日本家宽-02", view.state(ClashService.Agy)?.autoNow)
        assertEquals(true, view.state(ClashTemplate.Block)?.custom)
        assertEquals(listOf("DOMAIN-SUFFIX,ads.example"), view.settings.templates.block.rules)
        val source = assertNotNull(view.source)
        assertEquals("sub.example", ClashText.origin(source))
        assertTrue(ClashText.traffic(source.traffic!!, ZoneId.of("UTC")).startsWith("3 / 100 GB · Expires 20"))
        assertEquals("3 / 100 GB · Expires 2030/1/1", ClashText.traffic(source.traffic!!, ZoneId.of("UTC")))
        assertEquals("428 ms", ClashText.delay(428))
        assertEquals("Timeout", ClashText.delay(null))
        assertEquals("", ClashText.delay(mapOf("a" to 1), "b"))
        assertEquals("Timeout", ClashText.delay(mapOf("b" to null), "b"))
        assertEquals("Off", ClashText.interval(hours = 0))

        // Nothing found, not running, all in order.
        assertEquals("Not Found", decodeClash { it.with("found", JsonPrimitive(false)) }.word)
        assertEquals("Not Running", decodeClash { it.with("running", JsonPrimitive(false)) }.word)
        assertEquals("Running", decodeClash { it.with("upToDate", JsonPrimitive(true)).with("tun", JsonPrimitive(true)) }.word)
        assertTrue(decodeClash { it.with("source", JsonNull) }.todo.first().contains("订阅"))
    }

    @Test
    fun testSettingsGoBackWithNullsSaid() {
        var settings = decodeClash().settings
        settings = settings.with(ClashService.Openai, ClashServiceNodes(listOf("🇺🇸 美国-01")))
        settings = settings.copy(templates = settings.templates.with(ClashTemplate.Block, settings.templates[ClashTemplate.Block].copy(rules = null)))
        val sent = KitJson.encodeToJsonElement(ClashSettings.serializer(), settings).jsonObject
        assertEquals(listOf("🇺🇸 美国-01"), sent["openai"]!!.jsonObject["nodes"]!!.jsonArray.map { it.jsonPrimitive.content })
        assertTrue(sent["templates"]!!.jsonObject["block"]!!.jsonObject["rules"] is JsonNull)
        assertTrue(sent["dns"]!!.jsonObject["text"] is JsonNull)
        assertEquals("24", sent["autoUpdateHours"]!!.jsonPrimitive.content)
        // Only My Rules (§7.11) and Apply Changes at Once (§7.12): off when an older Mac says nothing, sent either way.
        assertFalse(settings.ownRules)
        assertEquals(false, sent["ownRules"]!!.jsonPrimitive.booleanOrNull)
        assertFalse(settings.applyNow)
        assertEquals(false, sent["applyNow"]!!.jsonPrimitive.booleanOrNull)
        settings = settings.copy(ownRules = true, applyNow = true)
        val again = KitJson.decodeFromString(ClashSettings.serializer(), KitJson.encodeToString(ClashSettings.serializer(), settings))
        assertTrue(again.ownRules)
        assertTrue(again.applyNow)

        // Grok and Agy go back with the rest; a Mac from before them says nothing of them, which is none.
        assertEquals(listOf("🇺🇸 美国-01"), sent["grok"]!!.jsonObject["nodes"]!!.jsonArray.map { it.jsonPrimitive.content })
        assertTrue(sent["agy"]!!.jsonObject["nodes"]!!.jsonArray.isEmpty())
        val oldSettings = decodeClash().let { KitJson.encodeToJsonElement(ClashSettings.serializer(), it.settings) }.jsonObject
            .let { JsonObject(it - "grok" - "agy") }
        val fromOld = KitJson.decodeFromJsonElement(ClashSettings.serializer(), oldSettings)
        assertTrue(fromOld[ClashService.Grok].nodes.isEmpty() && fromOld[ClashService.Agy].nodes.isEmpty())
        assertEquals(listOf("🇯🇵 日本家宽-01", "gone"), fromOld[ClashService.Claude].nodes)
    }

    @Test
    fun testClashCallsAreWhatTheServiceTakes() = runTest {
        val transport = FakeTransport({ req, _ ->
            when (req.path) {
                "/clash/delays" -> """{"delays":{"a":428,"b":null}}""".toByteArray() to httpResponse(req.url)
                "/clash/check" -> """{"rows":[{"id":"claude","title":"Claude","host":"claude.ai","expect":{"kind":"group","group":"Claude"},"observed":{"outcome":"proxied","rule":"RuleSet as-claude","path":["Claude","日本家宽-02"],"exit":{"ip":"126.36.1.2","loc":"JP"},"ms":362},"ok":true}]}""".toByteArray() to httpResponse(req.url)
                else -> clash.toByteArray() to httpResponse(req.url)
            }
        })
        val api = api(transport)
        api.selectClash(ClashService.Claude, node = null)
        api.selectClash(ClashService.Openai, node = "🇺🇸 美国-01")
        api.selectClash(ClashService.Grok, node = "🇺🇸 美国-01")
        api.selectClash(ClashService.Agy, node = null)
        api.setClashSource(link = "https://sub.example/a?token=s")
        api.setClashSourceVerge("Lbw7BJYzpand")
        api.removeClashSource()
        api.updateClash()
        val delays = api.clashDelays(ClashService.Claude, all = true)
        val rows = api.checkClash()
        assertEquals(428, delays["a"])
        assertTrue("b" in delays && delays["b"] == null)
        assertEquals("RuleSet as-claude → Claude → 日本家宽-02", rows.first().route)
        assertEquals("JP 126.36.1.2 · 362 ms", rows.first().seen)
        assertEquals(listOf("POST /clash/select", "POST /clash/select", "POST /clash/select", "POST /clash/select", "POST /clash/source",
            "POST /clash/source", "DELETE /clash/source", "POST /clash/update", "POST /clash/delays", "POST /clash/check"),
            transport.requests.map { "${it.method} ${it.path}" })
        fun body(n: Int) = assertNotNull(transport.requests[n].jsonBody)
        assertTrue(body(0)["node"] is JsonNull)
        assertEquals("🇺🇸 美国-01", body(1)["node"]!!.jsonPrimitive.content)
        assertEquals("grok", body(2)["service"]!!.jsonPrimitive.content)
        assertEquals("agy", body(3)["service"]!!.jsonPrimitive.content)
        assertTrue(body(3)["node"] is JsonNull)
        assertEquals(JsonObject(mapOf("link" to JsonPrimitive("https://sub.example/a?token=s"))), body(4))
        assertEquals(JsonObject(mapOf("service" to JsonPrimitive("claude"), "scope" to JsonPrimitive("all"))), body(8))
    }

    /** Several subscriptions (docs/clash-v0.md §10): read as the Mac lists them, and each call as the service takes it. */
    @Test
    fun testSeveralSubscriptionsAreReadAndChanged() = runTest {
        val old = decodeClash()
        assertFalse(old.keepsSeveral)
        assertNull(old.table)
        assertFalse(old.ownRules)
        val subscriptions = """[{"id":"0","kind":"link","name":"Main","host":"sub.example","updatedAt":1,"nodes":2,"providers":[],"hours":24},
            {"id":"3f9a12c0","kind":"file","name":"spare.yaml","updatedAt":2,"nodes":1,"providers":[],"hours":0,"error":"没有取到"}]"""
        val nodes = """[{"name":"A","sub":"0","type":"vless","off":false},{"name":"b","sub":"0","type":"ss","off":true},{"name":"A · spare.yaml","sub":"3f9a12c0","type":"trojan","off":false}]"""
        val answer = JsonObject(KitJson.parseToJsonElement(clash).jsonObject + mapOf("together" to JsonPrimitive(true), "subscriptions" to KitJson.parseToJsonElement(subscriptions), "table" to KitJson.parseToJsonElement(nodes)))
        val view = KitJson.decodeFromJsonElement(ClashView.serializer(), answer)
        // Several: the rules are AgentSwitch's alone, whatever the switch kept says.
        assertTrue(view.keepsSeveral && view.ownRules && !view.settings.ownRules)
        assertEquals(listOf("sub.example", "File"), view.subscriptions?.map { it.origin })
        assertEquals(listOf(true, false), view.subscriptions?.map { it.fetched })
        assertEquals(listOf(24, 0), view.subscriptions?.map { it.hours })
        val table = assertNotNull(view.table)
        assertEquals(listOf("A · spare.yaml"), ClashText.filtered(table, "3f9a12c0", "").map { it.name })
        assertEquals(listOf("b"), ClashText.filtered(table, null, " B ").map { it.name })
        assertEquals(listOf("3 Nodes · 1 Off", "1 Node"), listOf(ClashText.nodeCount(3, 1), ClashText.nodeCount(1, 0)))

        val transport = FakeTransport({ req, _ ->
            (if (req.path == "/clash/delays") """{"delays":{"A":96,"b":null}}""" else answer.toString()).toByteArray() to httpResponse(req.url)
        })
        val api = api(transport)
        api.addClashSubscription(link = "https://sub.example/a?token=s")
        api.addClashSubscription(yaml = "proxies: []", name = "spare.yaml")
        api.addClashSubscriptionVerge("Lbw7BJYzpand")
        api.editClashSubscription("3f9a12c0", name = "Spare")
        api.editClashSubscription("0", hours = 6)
        api.updateClashSubscription("0")
        api.removeClashSubscription("3f9a12c0")
        api.setClashNode("A · spare.yaml", off = true)
        assertEquals(mapOf("A" to 96, "b" to null), api.clashDelays())
        assertEquals(
            listOf("POST /clash/subscriptions", "POST /clash/subscriptions", "POST /clash/subscriptions", "PATCH /clash/subscriptions/3f9a12c0", "PATCH /clash/subscriptions/0",
                "POST /clash/subscriptions/0/update", "DELETE /clash/subscriptions/3f9a12c0", "POST /clash/node", "POST /clash/delays"),
            transport.requests.map { "${it.method} ${it.path}" },
        )
        fun body(n: Int) = transport.requests[n].jsonBody.toString()
        assertEquals("""{"link":"https://sub.example/a?token=s"}""", body(0))
        assertEquals("""{"name":"Spare"}""", body(3)) // only what is said goes
        assertEquals("""{"hours":6}""", body(4))
        assertEquals("""{"name":"A · spare.yaml","off":true}""", body(7))
        assertEquals("""{"service":"any","scope":"all"}""", body(8))
    }

    @Test
    fun testManualGroupApplyProblemAndPhoneRoutes() = runTest {
        assertTrue(decodeClash().groups.isEmpty())
        val withManual = decodeClash {
            it.with("applyProblem", JsonPrimitive("YAML invalid"))
                .with("manual", KitJson.parseToJsonElement("""{"live":true,"now":"自动选择","autoNow":"🇯🇵 日本家宽-01","auto":"自动选择","members":["自动选择","🇯🇵 日本家宽-01","🇺🇸 美国-01"]}"""))
                .with("groups", KitJson.parseToJsonElement("""[{"name":"Streaming","now":"🇺🇸 美国-01","members":["🇺🇸 美国-01","🇯🇵 日本家宽-01"]}]"""))
        }
        val manual = assertNotNull(withManual.manual)
        assertTrue(manual.live)
        assertTrue(manual.automatic)
        assertEquals(listOf("🇯🇵 日本家宽-01", "🇺🇸 美国-01"), manual.nodes)
        assertTrue(withManual.todo.first().contains("内核没有接受新的订阅：YAML invalid"))
        assertEquals(1, withManual.groups.size)
        assertEquals("Streaming", withManual.groups.first().name)
        assertEquals("🇺🇸 美国-01", withManual.groups.first().now)
        assertEquals(listOf("🇺🇸 美国-01", "🇯🇵 日本家宽-01"), withManual.groups.first().members)

        val picked = decodeClash {
            it.with("manual", KitJson.parseToJsonElement("""{"live":true,"now":"🇺🇸 美国-01","autoNow":"🇯🇵 日本家宽-01","auto":"自动选择","members":["自动选择","🇯🇵 日本家宽-01","🇺🇸 美国-01"]}"""))
        }
        assertFalse(assertNotNull(picked.manual).automatic)

        val transport = FakeTransport({ req, _ -> clash.toByteArray() to httpResponse(req.url) })
        val api = api(transport)
        api.selectClashManual(node = null)
        api.selectClashManual(node = "🇺🇸 美国-01")
        api.selectClashGroup("Streaming", "🇯🇵 日本家宽-01")
        api.setClashPhone(on = true)
        api.setClashPhone(on = false)
        api.setClashPhone(renew = true)
        assertEquals(
            listOf("POST /clash/manual", "POST /clash/manual", "POST /clash/group", "POST /clash/phone", "POST /clash/phone", "POST /clash/phone"),
            transport.requests.map { "${it.method} ${it.path}" },
        )
        fun body(n: Int) = assertNotNull(transport.requests[n].jsonBody)
        assertTrue(body(0)["node"] is JsonNull)
        assertEquals("🇺🇸 美国-01", body(1)["node"]!!.jsonPrimitive.content)
        assertEquals("""{"group":"Streaming","choice":"🇯🇵 日本家宽-01"}""", body(2).toString())
        assertEquals("""{"on":true}""", body(3).toString())
        assertEquals("""{"on":false}""", body(4).toString())
        assertEquals("""{"renew":true}""", body(5).toString())
    }

    @Test
    fun testAMacThatKeepsProxiesToItselfShowsNothing() = runTest {
        for (status in listOf(403, 404)) {
            val transport = FakeTransport({ req, _ -> """{"error":"Clash is set up on the Mac"}""".toByteArray() to httpResponse(req.url, status = status) })
            val api = api(transport)
            assertNull(api.clash())
            assertNull(api.browserProxy())
        }
    }

    // MARK: the form

    @Test
    fun testAProxyWrittenWholeIsTakenApart() {
        assertEquals(ProxyDraft(server = "http://proxy.example:8080", username = "me", password = "p@ss"), ProxyDraft(server = "http://me:p%40ss@proxy.example:8080/").split())
        assertEquals(ProxyDraft(server = "http://proxy.example:8080", username = "me", password = "word"), ProxyDraft(server = "proxy.example:8080:me:word").split())
        assertEquals(ProxyDraft(server = "socks5://10.0.0.2:1080"), ProxyDraft(server = "SOCKS5://10.0.0.2:1080").split())
        assertEquals("http://proxy.example:8080", ProxyDraft(server = "proxy.example:8080").split().server)
        assertEquals("ftp://proxy.example:21", ProxyDraft(server = "ftp://proxy.example:21").split().server)
    }

    @Test
    fun testWhatStandsInTheWayOfApply() {
        assertNull(ProxyDraft().problem)
        assertFalse(ProxyDraft().canApply)
        assertEquals(true, ProxyDraft(server = "proxy.example").problem?.contains("scheme://host:port"))
        assertEquals("带密码的代理需要用户名", ProxyDraft(server = "http://proxy.example:8080", password = "x").problem)
        for (text in listOf(ProxyText.passwordHint, ProxyText.browserHint, ProxyText.profileHint, ProxyText.restartHint,
            com.agentswitch.kit.pairing.PairingError.Unreachable.message ?: "") +
            com.agentswitch.kit.connection.Troubleshooting.causes) {
            assertFalse("。" in text, "settings copy must not contain Chinese full stop: $text")
        }
        assertTrue(ProxyDraft(server = " http://proxy.example:8080 ", username = "me", password = "x").canApply)
        assertNull(ProxyText.site("http://proxy.example:99999"))
        assertEquals("[fd7a::1]:1080", ProxyText.site("socks5://[fd7a::1]:1080"))
    }

    @Test
    fun testThePasswordStaysWhenNoneIsTyped() {
        val current = ProxySetting(server = "http://proxy.example:8080", username = "me", sealed = true)
        val kept = ProxyDraft(current).request(sealed = null, current = current)
        assertEquals(ProxyRequest(server = "http://proxy.example:8080", username = "me", password = null, keepPassword = true), kept)
        val sent = KitJson.encodeToJsonElement(ProxyRequest.serializer(), kept).jsonObject
        assertEquals(setOf("server", "username", "keepPassword"), sent.keys)
        // A new one typed: it goes as the Mac sealed it and nothing is kept.
        val typed = ProxyDraft(current).copy(password = "hunter2")
        assertEquals(ProxyRequest(server = "http://proxy.example:8080", username = "me", password = "asv:1:abc"), typed.request(sealed = "asv:1:abc", current = current))
        // No user: nobody's password to keep.
        assertNull(ProxyDraft(server = "http://proxy.example:8080").request(sealed = null, current = current).keepPassword)
    }

    @Test
    fun testTheMacSealsATypedPassword() = runTest {
        val transport = FakeTransport({ req, _ -> """{"token":"asv:1:QUJDREVGR0hJSktMTU5PUA"}""".toByteArray() to httpResponse(req.url) })
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)), transport = transport, token = "tok")
        assertEquals("asv:1:QUJDREVGR0hJSktMTU5PUA", api.vaultSeal("hunter2"))
        val sent = transport.requests.single()
        assertEquals("POST /vault/seal", "${sent.method} ${sent.path}")
        assertEquals("""{"value":"hunter2"}""", String(sent.body!!))
    }

    // MARK: whose proxy

    @Test
    fun testAProfilesProxyAndTheSharedBrowsersAreRead() {
        val reply = KitJson.decodeFromString(ProfileProxyReply.serializer(), """
        {"agents":{"claude-code":{"current":"default","creatable":true,"profiles":[
          {"id":"default","name":"Default","kind":"subscription","createdAt":0},
          {"id":"abc123def0","name":"Work","kind":"subscription","createdAt":1,"color":"violet","proxy":{"server":"http://proxy.example:8080","username":"me","sealed":true},"exit":{"ip":"203.0.113.9","place":"Tokyo","checkedAt":5}},
          {"id":"abc123def1","name":"Side","kind":"subscription","createdAt":2,"proxy":{"server":"socks5://10.0.0.2:1080","sealed":false}}]}},
         "problem":"代理是通的，但几个出口查询都没有给出地址，所以不知道从哪里出去。"}
        """)
        val profiles = assertNotNull(reply.agents["claude-code"]?.profiles)
        assertEquals(listOf("This Mac", "Tokyo 203.0.113.9", "10.0.0.2:1080"), profiles.map { it.way })
        assertEquals(ProxySetting(server = "http://proxy.example:8080", username = "me", sealed = true), profiles[1].proxy)
        assertEquals(true, reply.problem?.startsWith("代理是通的"))

        // The shared browser, as a phone is told it: the fingerprint in a line, without its text.
        val found = KitJson.decodeFromString(BrowserProxyState.serializer(), """
        {"fingerprint":{"summary":{"system":"macOS","browser":"Firefox 156","cores":8,"language":"en-US","timezone":null,"timezoneFrom":"exit"},"since":1,"source":"generated"},
         "proxy":{"server":"socks5://proxy.example.net:1080","username":"me","sealed":true},"exit":{"ip":"203.0.113.9","place":"Tokyo","timezone":"Asia/Tokyo","checkedAt":5},"restartNeeded":true}
        """)
        assertEquals("macOS · Firefox 156", found.fingerprint)
        assertEquals("Tokyo 203.0.113.9", found.way)
        assertTrue(found.restartNeeded)
        val down = KitJson.decodeFromString(BrowserProxyState.serializer(),
            """{"fingerprint":{"summary":{"system":"macOS","browser":"Firefox 156"}},"proxy":{"server":"http://proxy.example:8080","sealed":false},"exit":{"problem":"代理没有回应。"},"restartNeeded":false}""")
        assertEquals(BrowserProxyState.Exit.Problem("代理没有回应。"), down.exit)
        assertEquals("proxy.example:8080", down.way)
        val direct = KitJson.decodeFromString(BrowserProxyState.serializer(),
            """{"fingerprint":{"summary":{"system":"macOS","browser":"Firefox 156"}},"proxy":null,"exit":null,"restartNeeded":false}""")
        assertEquals("Direct", direct.way)
        assertNull(direct.proxy)
    }

    @Test
    fun testProxyCallsAreWhatTheServiceTakes() = runTest {
        val transport = FakeTransport({ req, _ ->
            if (req.path.startsWith("/profiles/")) """{"agents":{}}""".toByteArray() to httpResponse(req.url)
            else """{"fingerprint":{"summary":{"system":"macOS","browser":"Firefox 156"}},"proxy":null,"exit":null,"restartNeeded":false}""".toByteArray() to httpResponse(req.url)
        })
        val api = api(transport)
        api.setProfileProxy(agent = "claude-code", id = "abc123def0", proxy = ProxyRequest(server = "http://proxy.example:8080", username = "me", password = "enc:v1:abc"))
        api.setProfileProxy(agent = "claude-code", id = "abc123def0", proxy = null)
        api.checkProfileExit(agent = "claude-code", id = "abc123def0")
        api.setBrowserProxy(ProxyRequest(server = "socks5://10.0.0.2:1080"))
        api.setBrowserProxy(null)
        api.restartBrowser()
        assertEquals(listOf("PUT /profiles/claude-code/abc123def0/proxy", "PUT /profiles/claude-code/abc123def0/proxy", "POST /profiles/claude-code/abc123def0/check",
            "PUT /browser/identity", "PUT /browser/identity", "POST /browser/identity/restart"), transport.requests.map { "${it.method} ${it.path}" })
        fun body(n: Int) = assertNotNull(transport.requests[n].jsonBody)
        assertEquals(mapOf("server" to "http://proxy.example:8080", "username" to "me", "password" to "enc:v1:abc"), body(0).mapValues { it.value.jsonPrimitive.content })
        assertTrue(body(1)["server"] is JsonNull)
        assertEquals(mapOf("server" to "socks5://10.0.0.2:1080"), body(3)["proxy"]!!.jsonObject.mapValues { it.value.jsonPrimitive.content })
        assertTrue(body(4)["proxy"] is JsonNull)
        // A phone changes no fingerprint: nothing but the proxy is ever in what it sends.
        assertEquals(setOf("proxy"), body(3).keys)
    }

    // MARK: the app's sample data (demo/DemoData.kt keeps the Clash values as JSON)

    @Test
    fun testTheSampleDataOfTheAppDecodes() {
        // The shapes of DemoData.swift's `clashObject`: times and sizes as doubles, `install` and `mode` unknown to us.
        val demo = """
        {"found":true,"running":true,"version":"v1.19.31","mode":"rule","tun":true,
         "source":{"kind":"link","name":"Mine","host":"sub.example.net","updatedAt":1.7628288E12,"nodes":42,"providers":[],
                   "traffic":{"used":13207024435.0,"total":107374182400.0,"expire":1793456000000.0}},
         "nodes":["🇯🇵 日本家宽-01","🇺🇸 美国-02"],
         "profiles":[{"uid":"Lbw7BJYzpand","name":"mine.yaml","type":"local"},{"uid":"Ro3yUVdr9kT1","name":"Other","type":"remote"}],
         "settings":{"claude":{"nodes":["🇯🇵 日本家宽-01"]},"openai":{"nodes":["🇺🇸 美国家宽-01","🇸🇬 新加坡-01"]},"direct":["5.102.107.254"],"autoUpdateHours":24,
                     "templates":{"domestic":{"on":true,"rules":null},"block":{"on":false,"rules":null}},"renameDefault":false,"dns":{"on":false,"text":null}},
         "services":{"claude":{"group":"Claude","auto":"Claude自动选择","live":true,"now":"Claude自动选择","autoNow":"🇯🇵 日本家宽-01","missing":[]},
                     "openai":{"group":"OpenAI","auto":"OpenAI自动选择","live":true,"now":"🇸🇬 新加坡-01","autoNow":"🇺🇸 美国家宽-01","missing":[]}},
         "templates":{"domestic":{"on":true,"custom":false,"count":169},"block":{"on":false,"custom":false,"count":27}},
         "defaultGroup":"节点选择","dns":{"on":false,"custom":false,"overridden":false},"active":true,"upToDate":true,"install":"","fetchedAt":1.7628E12}
        """
        val view = KitJson.decodeFromString(ClashView.serializer(), demo)
        assertEquals("Running", view.word)
        assertEquals(1762828800000L, view.source?.updatedAt)
        assertEquals(1762800000000L, view.fetchedAt)
        assertEquals("12.3 / 100 GB · Expires 2026/10/31", ClashText.traffic(view.source!!.traffic!!, ZoneId.of("UTC")).replace("2026/10/31", "2026/10/31"))
        assertEquals(false, view.state(ClashService.Openai)?.automatic)
        assertEquals("节点选择", view.defaultGroup)
        assertEquals(listOf("🇺🇸 美国家宽-01", "🇸🇬 新加坡-01"), view.settings[ClashService.Openai].nodes)
        // The page after a setting changed here: the settings go back in as JSON and read again.
        val changed = KitJson.encodeToJsonElement(ClashSettings.serializer(), view.settings.copy(ownRules = true))
        assertEquals(true, KitJson.decodeFromJsonElement(ClashSettings.serializer(), changed).ownRules)
        val rows = KitJson.decodeFromString(kotlinx.serialization.builtins.ListSerializer(ClashCheckRow.serializer()),
            """[{"id":"domestic","title":"Domestic","host":"www.baidu.com","expect":{"kind":"direct"},"observed":{"outcome":"direct","rule":"RuleSet as-domestic","path":["DIRECT"],"ms":41},"ok":true}]""")
        assertEquals("RuleSet as-domestic → DIRECT", rows[0].route)
        assertNull(rows[0].seen)
        assertEquals(listOf("DOMAIN-SUFFIX,cn", "", "GEOIP,CN"), ClashText.lines("DOMAIN-SUFFIX,cn\r\nGEOIP,CN"))
    }

    @Test
    fun testClientControllerFieldsAndLiveTunRoute() = runTest {
        // Older daemon without client/controller decodes cleanly with `Clash Core` fallback.
        val legacy = decodeClash()
        assertNull(legacy.client)
        assertNull(legacy.controller)
        assertEquals("Clash Core", legacy.clientName)

        // Modern v1.5.36 daemon with client and controller summary.
        val modern = decodeClash {
            it.with("client", JsonPrimitive("Mihomo Party"))
                .with("controller", JsonObject(mapOf("custom" to JsonPrimitive(true), "address" to JsonPrimitive("http://127.0.0.1:9090"), "hasSecret" to JsonPrimitive(true))))
        }
        assertEquals("Mihomo Party", modern.client)
        assertEquals("Mihomo Party", modern.clientName)
        assertEquals(ClashController(custom = true, address = "http://127.0.0.1:9090", hasSecret = true), modern.controller)

        // Blank client falls back to `Clash Core`.
        val blankClient = decodeClash { it.with("client", JsonPrimitive("  ")) }
        assertEquals("Clash Core", blankClient.clientName)

        // POST /clash/tun sends `{"on": true|false}` and returns updated ClashView.
        val transport = FakeTransport({ req, _ ->
            val on = req.jsonBody?.get("on")?.jsonPrimitive?.booleanOrNull ?: false
            KitJson.encodeToString(ClashView.serializer(), modern.copy(tun = on)).toByteArray() to httpResponse(req.url)
        })
        val client = api(transport)
        assertEquals(true, client.setClashTun(true).tun)
        assertEquals(false, client.setClashTun(false).tun)
        assertEquals(listOf("POST /clash/tun", "POST /clash/tun"), transport.requests.map { "${it.method} ${it.path}" })
        assertEquals(true, transport.requests[0].jsonBody?.get("on")?.jsonPrimitive?.booleanOrNull)
        assertEquals(false, transport.requests[1].jsonBody?.get("on")?.jsonPrimitive?.booleanOrNull)
    }
}
