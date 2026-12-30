package com.agentswitch.kit.api

import com.agentswitch.kit.support.KitJson
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject

/**
 * One running session on a mutually-paired remote peer (`GET /rooms/peers`; #6064).
 */
@Serializable(with = RoomPeerTerminalSerializer::class)
data class RoomPeerTerminal(
    val id: String,
    val name: String,
    val harness: String = "claude-code",
    val workdir: String = "",
    val status: String = "idle",
    val model: String? = null,
) {
    val terminalStatus: TerminalStatus get() = TerminalStatus(status)
}

internal object RoomPeerTerminalSerializer : ObjectReader<RoomPeerTerminal>("RoomPeerTerminal") {
    override fun read(o: JsonObject): RoomPeerTerminal {
        val id = o.requireString("id")
        return RoomPeerTerminal(
            id = id,
            name = o.lenientString("name")?.takeIf { it.isNotBlank() } ?: id,
            harness = o.lenientString("harness")?.takeIf { it.isNotBlank() } ?: "claude-code",
            workdir = o.lenientString("workdir") ?: "",
            status = o.lenientString("status")?.takeIf { it.isNotBlank() } ?: "idle",
            model = o.lenientString("model")?.takeIf { it.isNotBlank() },
        )
    }
}

/**
 * One mutually-paired remote node reported by `GET /rooms/peers` (#6064).
 * When [online] is false, [terminals] is empty and the UI displays the peer dimmed as `Offline`.
 */
@Serializable(with = RoomPeerSerializer::class)
data class RoomPeer(
    val id: String,
    val name: String,
    val kind: String = "mac",
    val online: Boolean = false,
    val terminals: List<RoomPeerTerminal> = emptyList(),
)

internal object RoomPeerSerializer : ObjectReader<RoomPeer>("RoomPeer") {
    override fun read(o: JsonObject): RoomPeer {
        val id = o.requireString("id")
        val terminals = (o["terminals"] as? JsonArray)?.mapNotNull { el ->
            try {
                KitJson.decodeFromJsonElement(RoomPeerTerminal.serializer(), el)
            } catch (_: Exception) {
                null
            }
        } ?: emptyList()
        return RoomPeer(
            id = id,
            name = o.lenientString("name")?.takeIf { it.isNotBlank() } ?: id,
            kind = o.lenientString("kind")?.takeIf { it.isNotBlank() } ?: "mac",
            online = o.lenientBool("online") ?: false,
            terminals = terminals,
        )
    }
}

@Serializable(with = RoomPeersReplySerializer::class)
internal data class RoomPeersReply(val peers: List<RoomPeer> = emptyList())

internal object RoomPeersReplySerializer : ObjectReader<RoomPeersReply>("RoomPeersReply") {
    override fun read(o: JsonObject): RoomPeersReply {
        val peers = (o["peers"] as? JsonArray)?.mapNotNull { el ->
            try {
                KitJson.decodeFromJsonElement(RoomPeer.serializer(), el)
            } catch (_: Exception) {
                null
            }
        } ?: emptyList()
        return RoomPeersReply(peers)
    }
}

/** Filters remote peer terminals in the Add Sessions sheet by name, harness, model, or workdir. */
object RoomPeerSearch {
    fun filter(terminals: List<RoomPeerTerminal>, query: String): List<RoomPeerTerminal> {
        val words = query.trim().lowercase().split(Regex("\\s+")).filter { it.isNotEmpty() }
        if (words.isEmpty()) return terminals
        return terminals.filter { t ->
            val hay = buildString {
                append(t.name.lowercase())
                append(' ')
                append(t.harness.lowercase())
                append(' ')
                append(t.workdir.lowercase())
                if (!t.model.isNullOrBlank()) {
                    append(' ')
                    append(t.model.lowercase())
                }
            }
            words.all { it in hay }
        }
    }
}

/** Result of loading paired remote nodes for `RoomSessionsSheet` (#6564). */
sealed interface RoomPeersOutcome {
    data class Loaded(val peers: List<RoomPeer>) : RoomPeersOutcome
    data class Failed(val message: String) : RoomPeersOutcome
}

/**
 * Loads mutually-paired remote nodes for `RoomSessionsSheet` (#6564).
 * Older Macs (HTTP 403/404) resolve silently to an empty list; transient/server errors surface as [RoomPeersOutcome.Failed]
 * so the sheet can show an inline error with Retry instead of silently hiding paired nodes.
 */
object RoomPeersLoader {
    suspend fun load(fetch: suspend () -> List<RoomPeer>): RoomPeersOutcome =
        try {
            RoomPeersOutcome.Loaded(fetch())
        } catch (e: CancellationException) {
            throw e
        } catch (e: APIError.Http) {
            if (e.status == 404 || e.status == 403) RoomPeersOutcome.Loaded(emptyList())
            else RoomPeersOutcome.Failed(errorMessage(e))
        } catch (e: Exception) {
            RoomPeersOutcome.Failed(errorMessage(e))
        }

    internal fun errorMessage(error: Exception): String {
        val raw = error.message?.trim()
        if (!raw.isNullOrEmpty()) return raw
        return when (error) {
            is APIError.Http -> "请求失败（HTTP ${error.status}）"
            else -> error.javaClass.simpleName
        }
    }

    /** Clears [selectedNodeId] if that peer disappeared or went offline after a reload. */
    fun pruneSelectedNode(selectedNodeId: String?, peers: List<RoomPeer>): String? {
        if (selectedNodeId == null) return null
        return if (peers.any { it.id == selectedNodeId && it.online }) selectedNodeId else null
    }

    /** Drops any picked `(nodeId, terminalId)` pairs whose peer is missing/offline or whose terminal is no longer running. */
    fun prunePickedRemote(pickedRemote: Set<Pair<String, String>>, peers: List<RoomPeer>): Set<Pair<String, String>> {
        if (pickedRemote.isEmpty()) return emptySet()
        val liveByPeer = peers.filter { it.online }.associate { peer -> peer.id to peer.terminals.mapTo(HashSet()) { it.id } }
        return pickedRemote.filterTo(LinkedHashSet()) { (nodeId, termId) -> liveByPeer[nodeId]?.contains(termId) == true }
    }
}

/**
 * Model and effort offers fetched via Host A for a cross-node remote seat (`GET /rooms/:id/seats/:handle/models`, #6229).
 * Exposes [asTerminalList] so [com.agentswitch.kit.feed.EffortDisplay] and `profileModelList` work identically to local seats.
 */
@Serializable(with = RemoteSeatModelsSerializer::class)
data class RemoteSeatModels(
    val terminal: TerminalInfo? = null,
    val models: Map<String, List<TerminalModelOption>> = emptyMap(),
    val defaults: Map<String, String> = emptyMap(),
    val efforts: Map<String, List<String>> = emptyMap(),
    val effortDefaults: Map<String, String> = emptyMap(),
    val daybreak: Map<String, Boolean> = emptyMap(),
    val profileModels: Map<String, Map<String, ProfileModelList>> = emptyMap(),
) {
    fun asTerminalList(): TerminalList = TerminalList(
        terminals = listOfNotNull(terminal),
        agents = emptyList(),
        models = models,
        defaults = defaults,
        efforts = efforts,
        effortDefaults = effortDefaults,
        daybreak = daybreak,
        profileModels = profileModels,
    )
}

internal object RemoteSeatModelsSerializer : ObjectReader<RemoteSeatModels>("RemoteSeatModels") {
    override fun read(o: JsonObject): RemoteSeatModels = RemoteSeatModels(
        terminal = o.lenient("terminal", TerminalInfo.serializer()),
        models = o.lenient("models", MapSerializer(String.serializer(), ListSerializer(TerminalModelOption.serializer()))) ?: emptyMap(),
        defaults = o.lenient("defaults", MapSerializer(String.serializer(), String.serializer())) ?: emptyMap(),
        efforts = o.lenient("efforts", MapSerializer(String.serializer(), ListSerializer(String.serializer()))) ?: emptyMap(),
        effortDefaults = o.lenient("effortDefaults", MapSerializer(String.serializer(), String.serializer())) ?: emptyMap(),
        daybreak = o.lenient("daybreak", MapSerializer(String.serializer(), Boolean.serializer())) ?: emptyMap(),
        profileModels = o.lenient(
            "profileModels",
            MapSerializer(String.serializer(), MapSerializer(String.serializer(), ProfileModelList.serializer())),
        ) ?: emptyMap(),
    )
}
