package com.agentswitch.kit.api

import kotlin.time.Duration.Companion.seconds
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

// The password book of the Mac the phone is connected to (packages/daemon/src/api/passwords.ts; user #233–#235: 手机上
// 的密码本), Settings › Passwords, Terminals top bar, and each room's `⋯` › Passwords (`?room=<id>`). The list comes
// without its secrets; one entry's password, note and current 2FA code come from `reveal`, asked only after the phone's
// owner passed the screen lock. Nothing of it is written to the phone (the ResponseCache keeps no `passwords` path) or
// to a log.

/** One entry as the list shows it: no password, no 2FA key, no note — only whether it has them, and its length. */
@Serializable
data class PasswordEntry(
    val id: String,
    val name: String,
    val sites: List<String> = emptyList(),
    val account: String = "",
    val tags: List<String> = emptyList(),
    val updatedAt: Double = 0.0,
    val hasTotp: Boolean = false,
    val hasNote: Boolean = false,
    val length: Int = 0,
) {
    /** What the list's search matches: the name, the account, the sites and the tags, without regard to case. */
    fun matches(query: String): Boolean {
        val q = query.trim()
        if (q.isEmpty()) return true
        return (listOf(name, account) + sites + tags).any { it.contains(q, ignoreCase = true) }
    }

    /** The second line of its row: the account, else its first site. */
    val subtitle: String get() = account.ifEmpty { sites.firstOrNull() ?: "" }

    /** The password as dots, as many as it is long (8 to 20). */
    val dots: String get() = "•".repeat(length.coerceIn(8, 20))
}

/** One entry's secrets, asked for after the screen lock: its password, its note, its current 2FA code. */
@Serializable
data class PasswordSecret(val password: String = "", val note: String? = null, val totp: Code? = null) {
    /** A 2FA code and the seconds it is good for. */
    @Serializable data class Code(val code: String, val left: Int)

    override fun toString(): String = "PasswordSecret(…)"
}

/** What an import did: entries new, entries that replaced one of the same name and account, rows without a password. */
@Serializable
data class PasswordImport(val added: Int = 0, val replaced: Int = 0, val skipped: Int = 0) {
    /** As the iPhone says it (phone-passwords/brief.md §7). */
    val said: String get() = "新增 $added、替换 $replaced、跳过 $skipped"
}

/**
 * The form of a new entry or of one changed. Sites are a field each; tags typed in one, separated by commas or spaces. A changed entry sends only what
 * changed; its password, 2FA key and note only when typed (left empty: kept), or — when the old ones were shown and
 * put in the form — when they differ from those.
 */
data class PasswordDraft(
    val name: String = "",
    /** A site a field (the form's `Add Website` adds one). */
    val sites: List<String> = listOf(""),
    val account: String = "",
    val password: String = "",
    val totp: String = "",
    val note: String = "",
    val tags: String = "",
) {
    override fun toString(): String = "PasswordDraft($name)"

    companion object {
        /** An entry's form to change it: the secrets empty, kept unless typed. */
        fun of(entry: PasswordEntry) = PasswordDraft(entry.name, entry.sites.ifEmpty { listOf("") }, entry.account, tags = entry.tags.joinToString(", "))

        /** The tags field as its tags: separated by commas (`,` `，`) or spaces. */
        fun parts(text: String): List<String> = text.split(',', '，', ' ', '\u3000', '\n', '\t').map { it.trim() }.filter { it.isNotEmpty() }

        /** The site fields that say something. */
        fun sites(fields: List<String>): List<String> = fields.map { it.trim() }.filter { it.isNotEmpty() }
    }

    val canSave: Boolean get() = name.isNotBlank()

    /** A new entry: every field there is. */
    fun created(): JsonObject = JsonObject(buildMap {
        put("name", JsonPrimitive(name.trim()))
        put("sites", JsonArray(sites(sites).map(::JsonPrimitive)))
        put("account", JsonPrimitive(account.trim()))
        if (password.isNotEmpty()) put("password", JsonPrimitive(password))
        if (totp.isNotBlank()) put("totp", JsonPrimitive(totp.trim()))
        if (note.isNotEmpty()) put("note", JsonPrimitive(note))
        put("tags", JsonArray(parts(tags).map(::JsonPrimitive)))
    })

    /**
     * What changed of [entry]. [shown]: the secrets as they were shown and put in the form (null: never shown, so an
     * empty field means kept).
     */
    fun changes(entry: PasswordEntry, shown: PasswordSecret? = null): JsonObject = JsonObject(buildMap {
        if (name.trim() != entry.name) put("name", JsonPrimitive(name.trim()))
        val s = sites(sites)
        if (s != entry.sites) put("sites", JsonArray(s.map(::JsonPrimitive)))
        if (account.trim() != entry.account) put("account", JsonPrimitive(account.trim()))
        if (shown == null) {
            if (password.isNotEmpty()) put("password", JsonPrimitive(password))
            if (note.isNotEmpty()) put("note", JsonPrimitive(note))
        } else {
            if (password.isNotEmpty() && password != shown.password) put("password", JsonPrimitive(password))
            if (note != (shown.note ?: "")) put("note", JsonPrimitive(note))
        }
        // The 2FA key is never shown (only its code): typed, it is new.
        if (totp.isNotBlank()) put("totp", JsonPrimitive(totp.trim()))
        val t = parts(tags)
        if (t != entry.tags) put("tags", JsonArray(t.map(::JsonPrimitive)))
    })
}

/** What an export returned: the suggested filename, base64 file bytes, and entry count. */
@Serializable
data class PasswordExport(val name: String, val data: String, val count: Int = 0) {
    /** Decoded file bytes (CSV UTF-8 or `.agentswitch-passwords` binary). */
    fun bytes(): ByteArray = java.util.Base64.getDecoder().decode(data)

    override fun toString(): String = "PasswordExport($name, $count)"
}

/** Passphrase rules for `.agentswitch-passwords` encrypted export/import (matching Mac `Passwords.swift`). */
object PasswordPassphrase {
    const val minLength = 8
    const val ext = "agentswitch-passwords"

    /** Returns an error string when invalid; null when ready. Pass [again] non-null to require confirmation. */
    fun problem(value: String, again: String? = null): String? = when {
        value.isEmpty() -> "请输入口令"
        value.length < minLength -> "口令至少 $minLength 个字符，刚才输入的只有 ${value.length} 个"
        again != null && again.isEmpty() -> "请在第二个框里再输一遍同样的口令"
        again != null && value != again -> "两次输入的口令不一样，请重新输入"
        else -> null
    }
}

@Serializable private class EntriesReply(val entries: List<PasswordEntry>)
@Serializable private class EntryReply(val entry: PasswordEntry)
@Serializable private class DeletedReply(val ok: Boolean = false)
@Serializable private class GeneratedReply(val password: String) { override fun toString() = "GeneratedReply(…)" }
@Serializable private class ImportBody(val csv: String) { override fun toString() = "ImportBody(…)" }
@Serializable private class SealedImportBody(val sealed: String, val passphrase: String) { override fun toString() = "SealedImportBody(…)" }
@Serializable private class ExportCsvBody(val format: String = "csv")
@Serializable private class ExportSealedBody(val format: String = "sealed", val passphrase: String) { override fun toString() = "ExportSealedBody(…)" }

private fun roomQuery(room: String?): List<URLQueryItem> =
    room?.takeIf { it.isNotEmpty() }?.let { listOf(URLQueryItem("room", it)) } ?: emptyList()

private fun <B> jsonBytes(serializer: kotlinx.serialization.KSerializer<B>, body: B): ByteArray =
    com.agentswitch.kit.support.KitJson.encodeToString(serializer, body).toByteArray(Charsets.UTF_8)

suspend fun AgentSwitchAPI.passwords(room: String? = null): List<PasswordEntry> =
    get(listOf("passwords"), EntriesReply.serializer(), roomQuery(room)).entries

suspend fun AgentSwitchAPI.addPassword(body: JsonObject, room: String? = null): PasswordEntry =
    perform("POST", listOf("passwords"), roomQuery(room), jsonBytes(JsonObject.serializer(), body), EntryReply.serializer()).entry

suspend fun AgentSwitchAPI.changePassword(id: String, body: JsonObject): PasswordEntry =
    send("PATCH", listOf("passwords", id), body, JsonObject.serializer(), EntryReply.serializer()).entry

suspend fun AgentSwitchAPI.deletePassword(id: String) {
    perform("DELETE", listOf("passwords", id), emptyList(), null, DeletedReply.serializer())
}

/** One entry's secrets. Asked only after the owner passed the screen lock. */
suspend fun AgentSwitchAPI.revealPassword(id: String): PasswordSecret =
    send("POST", listOf("passwords", id, "reveal"), JsonObject(emptyMap()), JsonObject.serializer(), PasswordSecret.serializer())

suspend fun AgentSwitchAPI.generatePassword(length: Int = 20, symbols: Boolean = true): String =
    get(listOf("passwords", "generate"), GeneratedReply.serializer(),
        listOf(URLQueryItem("length", length.toString()), URLQueryItem("symbols", if (symbols) "1" else "0"))).password

/** A CSV file's text (a browser's or a password manager's export) added to the book. */
suspend fun AgentSwitchAPI.importPasswords(csv: String, room: String? = null): PasswordImport =
    perform("POST", listOf("passwords", "import"), roomQuery(room), jsonBytes(ImportBody.serializer(), ImportBody(csv)),
        PasswordImport.serializer(), timeout = 60.seconds)

/** An encrypted `.agentswitch-passwords` file (base64 bytes) unlocked with [passphrase] and added to the book. */
suspend fun AgentSwitchAPI.importEncryptedPasswords(sealedBase64: String, passphrase: String, room: String? = null): PasswordImport =
    perform("POST", listOf("passwords", "import"), roomQuery(room), jsonBytes(SealedImportBody.serializer(), SealedImportBody(sealedBase64, passphrase)),
        PasswordImport.serializer(), timeout = 60.seconds)

/** Export the book as plaintext CSV. Caller MUST enforce fresh biometric/lock auth before calling. */
suspend fun AgentSwitchAPI.exportPasswordsCsv(room: String? = null): PasswordExport =
    perform("POST", listOf("passwords", "export"), roomQuery(room), jsonBytes(ExportCsvBody.serializer(), ExportCsvBody()),
        PasswordExport.serializer(), timeout = 60.seconds)

/** Export the book encrypted with [passphrase] (≥8 chars, `.agentswitch-passwords`). Caller MUST enforce fresh biometric/lock auth. */
suspend fun AgentSwitchAPI.exportPasswordsEncrypted(passphrase: String, room: String? = null): PasswordExport =
    perform("POST", listOf("passwords", "export"), roomQuery(room), jsonBytes(ExportSealedBody.serializer(), ExportSealedBody(passphrase = passphrase)),
        PasswordExport.serializer(), timeout = 60.seconds)

/**
 * The owner's pass on one entry's page: once passed, showing and copying need no new one for [windowMs]; leaving the
 * page or the app going behind ends it (`close`).
 */
class PasswordPass(private val windowMs: Long = 60_000L, private val clock: () -> Long = System::currentTimeMillis) {
    private var at: Long? = null

    fun passed() { at = clock() }

    val isOpen: Boolean get() = at?.let { clock() - it < windowMs } ?: false

    fun close() { at = null }
}
