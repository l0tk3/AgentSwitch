package com.agentswitch.kit.edge

import com.agentswitch.kit.support.KitJson

/**
 * Pure 9-byte Big-Endian binary multiplexer codec over RFC 6455 binary frames (`Edge-v1b-Contract-7846.md` §2.2).
 *
 * Frame layout:
 * ```
 * +--------+--------+------------------+------------------+------------------+
 * | Ver(1) | Type(1)|   StreamId(4)    |   PayloadLen(3)  |   Payload (N)    |
 * +--------+--------+------------------+------------------+------------------+
 * ```
 */
object EdgeTunnelCodec {
    const val PROTOCOL_VERSION: Int = 0x01
    const val HEADER_BYTES: Int = 9

    const val TYPE_OPEN: Int = 0x01
    const val TYPE_OPEN_OK: Int = 0x02
    const val TYPE_OPEN_ERR: Int = 0x03
    const val TYPE_DATA: Int = 0x04
    const val TYPE_WINDOW: Int = 0x05
    const val TYPE_FIN: Int = 0x06
    const val TYPE_PING: Int = 0x07
    const val TYPE_PONG: Int = 0x08
    const val TYPE_RST: Int = 0x09

    const val MAX_DATA_PAYLOAD: Int = 32_768
    const val INITIAL_STREAM_WINDOW: Int = 65_536
    const val MAX_STREAM_WINDOW: Int = 262_144
    const val WINDOW_REPLENISH_THRESHOLD: Int = 16_384
    const val MAX_FRAME_PAYLOAD: Int = 65_536
    const val MAX_CONCURRENT_STREAMS: Int = 16
    const val MAX_STREAM_ID: Long = 0xFFFF_FFFFL

    const val WS_CLOSE_NORMAL: Int = 1000
    const val WS_CLOSE_PROTOCOL_ERROR: Int = 1002
    const val WS_CLOSE_MESSAGE_TOO_BIG: Int = 1009

    sealed interface Frame {
        val streamId: Long

        data class Open(override val streamId: Long, val payload: EdgeTunnelOpenPayload) : Frame
        data class OpenOk(override val streamId: Long, val payload: EdgeTunnelOpenOkPayload) : Frame
        data class OpenErr(override val streamId: Long, val payload: EdgeTunnelOpenErrPayload) : Frame
        data class Data(override val streamId: Long, val data: ByteArray) : Frame {
            override fun equals(other: Any?): Boolean =
                this === other || (other is Data && streamId == other.streamId && data.contentEquals(other.data))

            override fun hashCode(): Int = 31 * streamId.hashCode() + data.contentHashCode()
        }
        data class Window(override val streamId: Long, val delta: Long) : Frame
        data class Fin(override val streamId: Long) : Frame
        data class Ping(val nonce: Long) : Frame {
            override val streamId: Long get() = 0L
        }
        data class Pong(val nonce: Long) : Frame {
            override val streamId: Long get() = 0L
        }
        data class Rst(override val streamId: Long, val reason: EdgeTunnelRstReason) : Frame
    }

    sealed interface DecodeResult {
        data class Ok(val frame: Frame) : DecodeResult
        /** Tunnel-level protocol error (unknown version, truncated header, invalid type/streamId=0) -> close WS. */
        data class TunnelProtocolError(val closeCode: Int, val detail: String) : DecodeResult
        /** Stream-level protocol error (oversized DATA, bad WINDOW/FIN/RST payload length) -> send `RST(protocol_error)`. */
        data class StreamProtocolError(val streamId: Long, val detail: String) : DecodeResult
    }

    fun encodeOpen(streamId: Long, payload: EdgeTunnelOpenPayload): ByteArray {
        requireStreamId(streamId)
        val bytes = KitJson.encodeToString(EdgeTunnelOpenPayload.serializer(), payload).toByteArray(Charsets.UTF_8)
        return encodeRaw(TYPE_OPEN, streamId, bytes)
    }

    fun encodeOpenOk(streamId: Long, connectedIp: String, connectedPort: Int): ByteArray {
        requireStreamId(streamId)
        val bytes = KitJson.encodeToString(
            EdgeTunnelOpenOkPayload.serializer(),
            EdgeTunnelOpenOkPayload(connectedIp = connectedIp, connectedPort = connectedPort),
        ).toByteArray(Charsets.UTF_8)
        return encodeRaw(TYPE_OPEN_OK, streamId, bytes)
    }

    fun encodeOpenErr(streamId: Long, code: EdgeTunnelOpenErrorCode): ByteArray {
        requireStreamId(streamId)
        val bytes = KitJson.encodeToString(
            EdgeTunnelOpenErrPayload.serializer(),
            EdgeTunnelOpenErrPayload(code = code.wire),
        ).toByteArray(Charsets.UTF_8)
        return encodeRaw(TYPE_OPEN_ERR, streamId, bytes)
    }

    fun encodeData(streamId: Long, data: ByteArray, offset: Int = 0, length: Int = data.size): ByteArray {
        requireStreamId(streamId)
        require(offset >= 0 && length >= 0 && offset + length <= data.size) { "invalid data slice" }
        require(length <= MAX_DATA_PAYLOAD) { "DATA payload exceeds $MAX_DATA_PAYLOAD bytes" }
        return encodeRaw(TYPE_DATA, streamId, data, offset, length)
    }

    fun encodeWindow(streamId: Long, delta: Long): ByteArray {
        requireStreamId(streamId)
        require(delta in 1L..0xFFFF_FFFFL) { "WINDOW delta must be uint32 > 0" }
        val payload = ByteArray(4)
        payload[0] = ((delta ushr 24) and 0xFFL).toByte()
        payload[1] = ((delta ushr 16) and 0xFFL).toByte()
        payload[2] = ((delta ushr 8) and 0xFFL).toByte()
        payload[3] = (delta and 0xFFL).toByte()
        return encodeRaw(TYPE_WINDOW, streamId, payload)
    }

    fun encodeFin(streamId: Long): ByteArray {
        requireStreamId(streamId)
        return encodeRaw(TYPE_FIN, streamId, EMPTY_BYTES)
    }

    fun encodePing(nonce: Long): ByteArray = encodeRaw(TYPE_PING, 0L, encodeU64(nonce))

    fun encodePong(nonce: Long): ByteArray = encodeRaw(TYPE_PONG, 0L, encodeU64(nonce))

    fun encodeRst(streamId: Long, reason: EdgeTunnelRstReason): ByteArray {
        requireStreamId(streamId)
        return encodeRaw(TYPE_RST, streamId, byteArrayOf(reason.byteValue))
    }

    fun decode(bytes: ByteArray): DecodeResult {
        if (bytes.size < HEADER_BYTES) {
            return DecodeResult.TunnelProtocolError(WS_CLOSE_PROTOCOL_ERROR, "frame shorter than 9-byte header")
        }
        val ver = bytes[0].toInt() and 0xFF
        if (ver != PROTOCOL_VERSION) {
            return DecodeResult.TunnelProtocolError(WS_CLOSE_PROTOCOL_ERROR, "unsupported protocol version $ver")
        }
        val type = bytes[1].toInt() and 0xFF
        val streamId = ((bytes[2].toLong() and 0xFFL) shl 24) or
            ((bytes[3].toLong() and 0xFFL) shl 16) or
            ((bytes[4].toLong() and 0xFFL) shl 8) or
            (bytes[5].toLong() and 0xFFL)
        val payloadLen = ((bytes[6].toInt() and 0xFF) shl 16) or
            ((bytes[7].toInt() and 0xFF) shl 8) or
            (bytes[8].toInt() and 0xFF)

        if (payloadLen > MAX_FRAME_PAYLOAD) {
            return DecodeResult.TunnelProtocolError(WS_CLOSE_MESSAGE_TOO_BIG, "frame payload exceeds $MAX_FRAME_PAYLOAD bytes")
        }
        if (bytes.size != HEADER_BYTES + payloadLen) {
            return DecodeResult.TunnelProtocolError(WS_CLOSE_PROTOCOL_ERROR, "frame payload length mismatch")
        }

        return when (type) {
            TYPE_PING, TYPE_PONG -> {
                if (streamId != 0L) {
                    return DecodeResult.TunnelProtocolError(WS_CLOSE_PROTOCOL_ERROR, "PING/PONG requires streamId=0")
                }
                if (payloadLen != 8) {
                    return DecodeResult.TunnelProtocolError(WS_CLOSE_PROTOCOL_ERROR, "PING/PONG requires 8-byte nonce")
                }
                val nonce = decodeU64(bytes, HEADER_BYTES)
                DecodeResult.Ok(if (type == TYPE_PING) Frame.Ping(nonce) else Frame.Pong(nonce))
            }
            TYPE_OPEN -> {
                if (streamId == 0L) {
                    return DecodeResult.TunnelProtocolError(WS_CLOSE_PROTOCOL_ERROR, "OPEN requires streamId > 0")
                }
                val parsed = runCatching {
                    val text = String(bytes, HEADER_BYTES, payloadLen, Charsets.UTF_8)
                    KitJson.decodeFromString(EdgeTunnelOpenPayload.serializer(), text)
                }.getOrNull()
                    ?: return DecodeResult.StreamProtocolError(streamId, "malformed OPEN JSON payload")
                DecodeResult.Ok(Frame.Open(streamId, parsed))
            }
            TYPE_OPEN_OK -> {
                if (streamId == 0L) {
                    return DecodeResult.TunnelProtocolError(WS_CLOSE_PROTOCOL_ERROR, "OPEN_OK requires streamId > 0")
                }
                val parsed = runCatching {
                    val text = String(bytes, HEADER_BYTES, payloadLen, Charsets.UTF_8)
                    KitJson.decodeFromString(EdgeTunnelOpenOkPayload.serializer(), text)
                }.getOrNull()
                    ?: return DecodeResult.StreamProtocolError(streamId, "malformed OPEN_OK JSON payload")
                DecodeResult.Ok(Frame.OpenOk(streamId, parsed))
            }
            TYPE_OPEN_ERR -> {
                if (streamId == 0L) {
                    return DecodeResult.TunnelProtocolError(WS_CLOSE_PROTOCOL_ERROR, "OPEN_ERR requires streamId > 0")
                }
                val parsed = runCatching {
                    val text = String(bytes, HEADER_BYTES, payloadLen, Charsets.UTF_8)
                    KitJson.decodeFromString(EdgeTunnelOpenErrPayload.serializer(), text)
                }.getOrNull()
                    ?: return DecodeResult.StreamProtocolError(streamId, "malformed OPEN_ERR JSON payload")
                DecodeResult.Ok(Frame.OpenErr(streamId, parsed))
            }
            TYPE_DATA -> {
                if (streamId == 0L) {
                    return DecodeResult.TunnelProtocolError(WS_CLOSE_PROTOCOL_ERROR, "DATA requires streamId > 0")
                }
                if (payloadLen > MAX_DATA_PAYLOAD) {
                    return DecodeResult.StreamProtocolError(streamId, "DATA payload exceeds $MAX_DATA_PAYLOAD bytes")
                }
                val payload = if (payloadLen == 0) EMPTY_BYTES else bytes.copyOfRange(HEADER_BYTES, HEADER_BYTES + payloadLen)
                DecodeResult.Ok(Frame.Data(streamId, payload))
            }
            TYPE_WINDOW -> {
                if (streamId == 0L) {
                    return DecodeResult.TunnelProtocolError(WS_CLOSE_PROTOCOL_ERROR, "WINDOW requires streamId > 0")
                }
                if (payloadLen != 4) {
                    return DecodeResult.StreamProtocolError(streamId, "WINDOW requires 4-byte uint32 delta")
                }
                val delta = ((bytes[HEADER_BYTES].toLong() and 0xFFL) shl 24) or
                    ((bytes[HEADER_BYTES + 1].toLong() and 0xFFL) shl 16) or
                    ((bytes[HEADER_BYTES + 2].toLong() and 0xFFL) shl 8) or
                    (bytes[HEADER_BYTES + 3].toLong() and 0xFFL)
                DecodeResult.Ok(Frame.Window(streamId, delta))
            }
            TYPE_FIN -> {
                if (streamId == 0L) {
                    return DecodeResult.TunnelProtocolError(WS_CLOSE_PROTOCOL_ERROR, "FIN requires streamId > 0")
                }
                if (payloadLen != 0) {
                    return DecodeResult.StreamProtocolError(streamId, "FIN payload must be empty")
                }
                DecodeResult.Ok(Frame.Fin(streamId))
            }
            TYPE_RST -> {
                if (streamId == 0L) {
                    return DecodeResult.TunnelProtocolError(WS_CLOSE_PROTOCOL_ERROR, "RST requires streamId > 0")
                }
                if (payloadLen != 1) {
                    return DecodeResult.StreamProtocolError(streamId, "RST requires 1-byte reason")
                }
                val reason = EdgeTunnelRstReason.fromByte(bytes[HEADER_BYTES])
                    ?: return DecodeResult.StreamProtocolError(streamId, "unknown RST reason byte")
                DecodeResult.Ok(Frame.Rst(streamId, reason))
            }
            else -> DecodeResult.TunnelProtocolError(WS_CLOSE_PROTOCOL_ERROR, "unknown frame type 0x${type.toString(16)}")
        }
    }

    internal fun encodeRaw(
        type: Int,
        streamId: Long,
        payload: ByteArray,
        offset: Int = 0,
        length: Int = payload.size,
    ): ByteArray {
        require(length in 0..MAX_FRAME_PAYLOAD) { "frame payload length $length out of bounds" }
        val out = ByteArray(HEADER_BYTES + length)
        out[0] = PROTOCOL_VERSION.toByte()
        out[1] = (type and 0xFF).toByte()
        out[2] = ((streamId ushr 24) and 0xFFL).toByte()
        out[3] = ((streamId ushr 16) and 0xFFL).toByte()
        out[4] = ((streamId ushr 8) and 0xFFL).toByte()
        out[5] = (streamId and 0xFFL).toByte()
        out[6] = ((length ushr 16) and 0xFF).toByte()
        out[7] = ((length ushr 8) and 0xFF).toByte()
        out[8] = (length and 0xFF).toByte()
        if (length > 0) {
            System.arraycopy(payload, offset, out, HEADER_BYTES, length)
        }
        return out
    }

    private fun requireStreamId(streamId: Long) {
        require(streamId in 1L..MAX_STREAM_ID) { "streamId must be in 1..0xFFFFFFFF" }
    }

    private fun encodeU64(value: Long): ByteArray = ByteArray(8).also { out ->
        for (i in 0 until 8) {
            out[i] = ((value ushr ((7 - i) * 8)) and 0xFFL).toByte()
        }
    }

    private fun decodeU64(bytes: ByteArray, offset: Int): Long {
        var v = 0L
        for (i in 0 until 8) {
            v = (v shl 8) or (bytes[offset + i].toLong() and 0xFFL)
        }
        return v
    }

    private val EMPTY_BYTES = ByteArray(0)
}
