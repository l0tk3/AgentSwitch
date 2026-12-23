package com.agentswitch.kit.api

import kotlin.time.Duration.Companion.seconds
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer

// Managing the Mac's profiles from the phone (docs/profiles-v0.md; user #888: 在移动设备上管理配置), file for file the
// iPhone's ProfileRoutes.swift: what Settings › Profiles and Settings › Add-Ons do on the Mac. Each change answers with
// every agent's profiles as they are now. A key is sealed by the Mac (`vaultSeal`) before it is sent, never read back.
// Installing an MCP server stays on the Mac (it names a program the Mac will run): there is no route for it here.

private val stringMap = MapSerializer(String.serializer(), String.serializer())

@Serializable private class CurrentBody(val agent: String, val id: String)
@Serializable private class NewApi(val key: String, val baseUrl: String? = null, val model: String? = null)
@Serializable private class NewProfileBody(val agent: String, val name: String, val kind: String, val api: NewApi? = null, val copyCodex: List<String>? = null)
@Serializable private class ApiBody(val key: String? = null, val baseUrl: String? = null, val model: String? = null)
@Serializable private class OffBody(val off: Boolean = true)
@Serializable private class ProbeModelsBody(val agent: String, val key: String? = null, val baseUrl: String? = null, val profile: String? = null)
@Serializable private class IsolateBody(val carry: List<String>, val endTerminals: Boolean)
@Serializable private class CopyOptionsReply(val items: List<String>)
@Serializable private class HealthReply(val health: Map<String, ProfileHealth>)
@Serializable private class SwitchBody(val agent: String, val name: String, val on: Boolean, val profiles: List<String>)
@Serializable private class RemoveBody(val agent: String, val name: String, val profiles: List<String>)
@Serializable private class RemoveFileBody(val agent: String, val kind: String, val name: String, val profiles: List<String>)
@Serializable private class AddonReply(val results: List<AddonResult>)

/** The one a new terminal of [agent] is offered first. */
suspend fun AgentSwitchAPI.setCurrentProfile(agent: String, id: String): Map<String, ProfileChoices> =
    send("POST", listOf("profiles", "current"), CurrentBody(agent, id), CurrentBody.serializer(), ProfilesReply.serializer()).agents

/**
 * A new profile: one that signs in with an account (the sign-in happens where a terminal is first opened under it), or
 * one that pays by a key ([key]: the ciphertext `vaultSeal` gave).
 */
suspend fun AgentSwitchAPI.createProfile(agent: String, name: String, key: String? = null, baseUrl: String? = null, model: String? = null, copyCodex: List<String>? = null): Map<String, ProfileChoices> {
    val api = key?.let { NewApi(it, baseUrl, model) }
    return send("POST", listOf("profiles"), NewProfileBody(agent, name, if (api == null) "subscription" else "api", api, copyCodex), NewProfileBody.serializer(),
        ProfilesReply.serializer(), timeout = 60.seconds).agents
}

suspend fun AgentSwitchAPI.renameProfile(agent: String, id: String, name: String): Map<String, ProfileChoices> =
    send("PUT", listOf("profiles", agent, id, "name"), mapOf("name" to name), stringMap, ProfilesReply.serializer()).agents

suspend fun AgentSwitchAPI.setProfileColor(agent: String, id: String, color: ProfileColor): Map<String, ProfileChoices> =
    send("PUT", listOf("profiles", agent, id, "color"), mapOf("color" to color.rawValue), stringMap, ProfilesReply.serializer()).agents

/** Where a key profile sends its key and the model it starts on; [key]: a new key's ciphertext, null keeps the one it has. */
suspend fun AgentSwitchAPI.setProfileApi(agent: String, id: String, key: String?, baseUrl: String?, model: String?): Map<String, ProfileChoices> =
    send("PUT", listOf("profiles", agent, id, "api"), ApiBody(key, baseUrl, model), ApiBody.serializer(), ProfilesReply.serializer(), timeout = 60.seconds).agents

/** Switch `Default` back from an API key to the agent's own sign-in (removing the saved key). */
suspend fun AgentSwitchAPI.clearDefaultProfileApi(agent: String): Map<String, ProfileChoices> =
    send("PUT", listOf("profiles", agent, "default", "api"), OffBody(true), OffBody.serializer(), ProfilesReply.serializer(), timeout = 60.seconds).agents

/** Ask the Mac to probe models for [agent] with a sealed [key] or the stored key of [profile] at [baseUrl]. */
suspend fun AgentSwitchAPI.probeProfileModels(agent: String, key: String? = null, baseUrl: String? = null, profile: String? = null): ModelProbe =
    send("POST", listOf("profiles", "models"), ProbeModelsBody(agent, key, baseUrl, profile), ProbeModelsBody.serializer(), ModelProbe.serializer(), timeout = 30.seconds)

suspend fun AgentSwitchAPI.deleteProfile(agent: String, id: String): Map<String, ProfileChoices> =
    perform("DELETE", listOf("profiles", agent, id), emptyList(), null, ProfilesReply.serializer()).agents

/** What of the Mac's own Codex a Codex profile can be given a copy of. */
suspend fun AgentSwitchAPI.codexCopyOptions(): List<String> =
    get(listOf("profiles", "codex", "copy-options"), CopyOptionsReply.serializer()).items

/** A Codex profile made before profiles had folders of their own, given one: each link replaced by a copy of [carry]. */
suspend fun AgentSwitchAPI.isolateCodexProfile(id: String, carry: List<String>, endTerminals: Boolean = false): Map<String, ProfileChoices> =
    send("POST", listOf("profiles", "codex", id, "isolate"), IsolateBody(carry, endTerminals), IsolateBody.serializer(), ProfilesReply.serializer(), timeout = 60.seconds).agents

/** How each profile was last found (`agent.id` → its health); empty from a Mac that does not say. */
suspend fun AgentSwitchAPI.profileHealth(): Map<String, ProfileHealth> =
    try {
        get(listOf("profiles", "health"), HealthReply.serializer()).health
    } catch (e: APIError.Http) {
        if (e.status == 404) emptyMap() else throw e
    }

/** A profile looked at now (its sign-in or its key, and what it has left). */
suspend fun AgentSwitchAPI.checkProfileHealth(agent: String, id: String): ProfileHealth =
    send("POST", listOf("profiles", agent, id, "health"), emptyMap(), stringMap, ProfileHealth.serializer(), timeout = 60.seconds)

// MARK: Add-Ons

/** What each profile of [agent] has installed. */
suspend fun AgentSwitchAPI.profileAddons(agent: String): ProfileAddons =
    get(listOf("profiles", "addons"), ProfileAddons.serializer(), listOf(URLQueryItem("agent", agent)))

suspend fun AgentSwitchAPI.switchAddonServer(agent: String, name: String, on: Boolean, profiles: List<String>): List<AddonResult> =
    send("POST", listOf("profiles", "addons", "mcp", "switch"), SwitchBody(agent, name, on, profiles), SwitchBody.serializer(), AddonReply.serializer(), timeout = 120.seconds).results

suspend fun AgentSwitchAPI.removeAddonServer(agent: String, name: String, profiles: List<String>): List<AddonResult> =
    send("POST", listOf("profiles", "addons", "mcp", "remove"), RemoveBody(agent, name, profiles), RemoveBody.serializer(), AddonReply.serializer(), timeout = 120.seconds).results

/** A skill, agent, command, prompt, rule, extension or workflow removed as the file it is. */
suspend fun AgentSwitchAPI.removeAddonFile(agent: String, kind: String, name: String, profiles: List<String>): List<AddonResult> =
    send("POST", listOf("profiles", "addons", "remove"), RemoveFileBody(agent, kind, name, profiles), RemoveFileBody.serializer(), AddonReply.serializer()).results

/** A profile as last looked at: healthy, a warning (little left), unhealthy (refused, signed out), or not known. */
@Serializable
data class ProfileHealth(val status: String, val checkedAt: Double = 0.0, val message: String = "") {
    /** `Healthy`, `Warning`, `Unhealthy`, `Unknown`. */
    val word: String get() = status.replaceFirstChar { it.uppercase() }
}

/** One thing a profile has installed (the Mac's `ProfileAddon`). `shared`: it is `Default`'s, linked — changed there. */
@Serializable
data class ProfileAddon(
    val kind: String,
    val name: String,
    val about: String? = null,
    val shared: Boolean = false,
    val enabled: Boolean? = null,
    val transport: String? = null,
    val command: String? = null,
) {
    val id: String get() = "$kind/$name"
    val isOn: Boolean get() = enabled != false
    /** Removed as a file (a skill …), not by the agent's own command (an MCP server) nor by its own `/plugin`. */
    val isFile: Boolean get() = kind !in setOf("mcp", "plugins")
}

/** Every profile of one agent, with what it has. */
@Serializable
data class ProfileAddons(val agent: String, val kinds: List<String>, val profiles: List<Entry>) {
    @Serializable data class Entry(val id: String, val items: List<ProfileAddon>)

    fun items(profile: String): List<ProfileAddon> = profiles.firstOrNull { it.id == profile }?.items ?: emptyList()

    companion object {
        /** A kind's title: `MCP Servers`, `Skills` … */
        fun title(kind: String): String = mapOf("mcp" to "MCP Servers", "skills" to "Skills", "plugins" to "Plugins", "agents" to "Agents", "commands" to "Commands",
            "prompts" to "Prompts", "rules" to "Rules", "extensions" to "Extensions", "workflows" to "Workflows")[kind] ?: kind
    }
}

/** How a change went under one profile. */
@Serializable
data class AddonResult(val profile: String, val ok: Boolean, val said: String)

/** What `POST /profiles/models` answered about a key and address (daemon `profiles/apiKeys.ts`). */
@Serializable
data class ModelProbe(
    val models: List<String> = emptyList(),
    val unlisted: Boolean = false,
    val baseUrl: String? = null,
    val refused: Int? = null,
    val status: Int? = null,
    val unreachable: String? = null,
    val page: Boolean = false,
) {
    /** Whether the probe encountered an error rather than returning usable models. */
    val isProblem: Boolean get() = refused != null || page || unreachable != null || status != null

    /** One-line note when the address did not return a normal model list; null when models came back cleanly. */
    val note: String?
        get() = when {
            refused != null -> "Key 被拒绝（HTTP $refused），请检查 API Key"
            page -> "地址返回了网页而不是 API，请检查 Base URL"
            unreachable != null -> "连不上这个地址：$unreachable"
            status != null -> "地址返回 HTTP $status"
            unlisted && models.isEmpty() -> "这个地址不提供模型列表，可以手动填模型 ID"
            unlisted -> "地址未返回列表，以下为可尝试的模型 ID"
            models.isEmpty() -> "没有查到可用模型，可以手动填模型 ID"
            else -> null
        }
}

