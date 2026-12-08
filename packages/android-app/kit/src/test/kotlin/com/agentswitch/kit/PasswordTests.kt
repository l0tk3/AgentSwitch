package com.agentswitch.kit

import com.agentswitch.kit.api.PasswordDraft
import com.agentswitch.kit.api.PasswordEntry
import com.agentswitch.kit.api.PasswordImport
import com.agentswitch.kit.api.PasswordPass
import com.agentswitch.kit.api.PasswordSecret
import com.agentswitch.kit.api.URLQueryItem
import com.agentswitch.kit.storage.ResponseCache
import com.agentswitch.kit.support.KitJson
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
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
        assertEquals("新增 3、替换 1、跳过 0。", PasswordImport(3, 1, 0).said)
        assertEquals("新增 0、替换 0、跳过 2。", PasswordImport(0, 0, 2).said)
    }
}
