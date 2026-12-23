package com.agentswitch.kit

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.api.PasswordDraft
import com.agentswitch.kit.api.PasswordEntry
import com.agentswitch.kit.api.PasswordExport
import com.agentswitch.kit.api.PasswordImport
import com.agentswitch.kit.api.PasswordPass
import com.agentswitch.kit.api.PasswordPassphrase
import com.agentswitch.kit.api.PasswordSecret
import com.agentswitch.kit.api.URLQueryItem
import com.agentswitch.kit.api.addPassword
import com.agentswitch.kit.api.exportPasswordsCsv
import com.agentswitch.kit.api.exportPasswordsEncrypted
import com.agentswitch.kit.api.importEncryptedPasswords
import com.agentswitch.kit.api.importPasswords
import com.agentswitch.kit.api.passwords
import com.agentswitch.kit.storage.ResponseCache
import com.agentswitch.kit.support.KitJson
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** The phone's password book (user #233–#235): the list, the form's changes, the owner's pass. */
class PasswordTests {
    private val entry = PasswordEntry(
        id = "p1", name = "Example", sites = listOf("example.com", "login.example.com"), account = "demo@example.com",
        tags = listOf("work"), hasTotp = true, hasNote = true, length = 24,
    )

    @Test
    fun theListDecodesWithoutSecrets() {
        val json = """{"entries":[{"id":"p1","name":"Example","sites":["example.com"],"account":"demo@example.com","tags":[],"updatedAt":1.7e12,"hasTotp":false,"hasNote":true,"length":5}]}"""
        val e = KitJson.decodeFromString(JsonObject.serializer(), json)["entries"]!!.let { KitJson.decodeFromJsonElement(kotlinx.serialization.builtins.ListSerializer(PasswordEntry.serializer()), it) }
        assertEquals("demo@example.com", e[0].subtitle)
        assertEquals("••••••••", e[0].dots)
        assertEquals("•".repeat(20), entry.copy(length = 64).dots)
    }

    @Test
    fun searchMatchesNameAccountSitesAndTags() {
        assertTrue(entry.matches(""))
        assertTrue(entry.matches("exam"))
        assertTrue(entry.matches("DEMO@"))
        assertTrue(entry.matches("login.example"))
        assertTrue(entry.matches("Work"))
        assertFalse(entry.matches("github"))
        assertEquals("example.com", entry.copy(account = "").subtitle)
    }

    @Test
    fun aNewEntrySendsWhatWasTyped() {
        val body = PasswordDraft(name = " Example ", sites = listOf("example.com", " login.example.com ", ""), account = "demo@example.com", password = "pw 1", tags = "a，b c").created()
        assertEquals(JsonPrimitive("Example"), body["name"])
        assertEquals(JsonArray(listOf(JsonPrimitive("example.com"), JsonPrimitive("login.example.com"))), body["sites"])
        assertEquals(JsonPrimitive("pw 1"), body["password"])
        assertFalse("totp" in body || "note" in body)
        assertEquals(JsonArray(listOf(JsonPrimitive("a"), JsonPrimitive("b"), JsonPrimitive("c"))), body["tags"])
    }

    @Test
    fun aChangeSendsOnlyWhatChanged() {
        val draft = PasswordDraft.of(entry)
        assertEquals(JsonObject(emptyMap()), draft.changes(entry))
        assertEquals(setOf("account"), draft.copy(account = "other@example.com").changes(entry).keys)
        assertEquals(setOf("password"), draft.copy(password = "new").changes(entry).keys)
        assertEquals(setOf("totp"), draft.copy(totp = " JBSWY3DP ").changes(entry).keys)
        assertEquals(setOf("sites", "tags"), draft.copy(sites = listOf("example.com", ""), tags = "").changes(entry).keys)
        // The old secrets shown and put in the form: sent only when they differ from those.
        val shown = PasswordSecret(password = "old", note = "n")
        assertEquals(JsonObject(emptyMap()), draft.copy(password = "old", note = "n").changes(entry, shown))
        assertEquals(setOf("note"), draft.copy(password = "old", note = "").changes(entry, shown).keys)
        assertEquals(setOf("password"), draft.copy(password = "new", note = "n").changes(entry, shown).keys)
    }

    @Test
    fun secretsAreNotPrinted() {
        assertFalse(PasswordSecret("hunter2", "note").toString().contains("hunter2"))
        assertFalse(PasswordDraft(name = "x", password = "hunter2", totp = "seed", note = "n").toString().contains("hunter2"))
    }

    @Test
    fun theOwnersPassLastsAMinute() {
        var now = 1_000L
        val pass = PasswordPass(60_000L) { now }
        assertFalse(pass.isOpen)
        pass.passed()
        now += 59_000; assertTrue(pass.isOpen)
        now += 1_000; assertFalse(pass.isOpen)
        pass.passed(); pass.close(); assertFalse(pass.isOpen)
    }

    @Test
    fun theBookIsNeverCached() {
        for (path in listOf(listOf("passwords"), listOf("passwords", "generate"), listOf("passwords", "p1", "reveal"))) {
            assertFalse(ResponseCache.keeps(path, emptyList<URLQueryItem>()), path.joinToString("/"))
        }
    }

    @Test
    fun anImportIsSaidAsTheIPhoneSaysIt() {
        assertEquals("新增 3、替换 1、跳过 0", PasswordImport(3, 1, 0).said)
        assertEquals("新增 0、替换 0、跳过 2", PasswordImport(0, 0, 2).said)
    }

    @Test
    fun passphraseValidationAndRoomExportImportRoutesWork() = runTest {
        assertEquals("请输入口令", PasswordPassphrase.problem(""))
        assertTrue("至少 8 个字符" in (PasswordPassphrase.problem("1234567") ?: ""))
        assertNull(PasswordPassphrase.problem("12345678"))
        assertEquals("请在第二个框里再输一遍同样的口令", PasswordPassphrase.problem("12345678", ""))
        assertEquals("两次输入的口令不一样，请重新输入", PasswordPassphrase.problem("12345678", "87654321"))
        assertNull(PasswordPassphrase.problem("12345678", "12345678"))
        assertFalse(PasswordExport("a.csv", "c2VjcmV0", 1).toString().contains("c2VjcmV0"))
        assertContentEquals("secret".toByteArray(), PasswordExport("a.csv", "c2VjcmV0", 1).bytes())

        val seen = mutableListOf<Pair<String, String>>()
        val transport = object : HTTPTransport {
            override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
                val uri = java.net.URI(request.url)
                val target = request.method + " " + uri.path + (uri.rawQuery?.let { "?$it" } ?: "")
                seen += target to (request.body?.let(::String) ?: "")
                val reply = when {
                    uri.path == "/passwords" && request.method == "GET" -> """{"entries":[]}"""
                    uri.path == "/passwords" && request.method == "POST" -> """{"entry":{"id":"e1","name":"N"}}"""
                    uri.path == "/passwords/export" -> """{"name":"AgentSwitch Passwords 2026-12-24.agentswitch-passwords","data":"QVNYUDE=","count":2}"""
                    uri.path == "/passwords/import" -> """{"added":2,"replaced":1,"skipped":0}"""
                    else -> """{}"""
                }
                return reply.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
            }
            override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("unused")
        }
        val api = AgentSwitchAPI(FixedEndpoint(APIEndpoint("127.0.0.1", 4713, EndpointKind.Lan)), transport, "t")
        assertEquals(emptyList(), api.passwords(room = "room_1"))
        assertEquals("e1", api.addPassword(PasswordDraft(name = "N", password = "pw").created(), room = "room_1").id)
        assertEquals(2, api.exportPasswordsCsv(room = "room_1").count)
        assertEquals(2, api.exportPasswordsEncrypted("passphrase1", room = "room_1").count)
        assertEquals(PasswordImport(2, 1, 0), api.importPasswords("name,password\nN,pw", room = "room_1"))
        assertEquals(PasswordImport(2, 1, 0), api.importEncryptedPasswords("QVNYUDE=", "passphrase1", room = "room_1"))

        assertEquals(
            listOf(
                "GET /passwords?room=room_1",
                "POST /passwords?room=room_1",
                "POST /passwords/export?room=room_1",
                "POST /passwords/export?room=room_1",
                "POST /passwords/import?room=room_1",
                "POST /passwords/import?room=room_1",
            ),
            seen.map { it.first },
        )
        assertTrue("\"format\":\"csv\"" in seen[2].second)
        assertTrue("\"format\":\"sealed\"" in seen[3].second && "\"passphrase\":\"passphrase1\"" in seen[3].second)
        assertTrue("\"sealed\":\"QVNYUDE=\"" in seen[5].second && "\"passphrase\":\"passphrase1\"" in seen[5].second)
    }
}
