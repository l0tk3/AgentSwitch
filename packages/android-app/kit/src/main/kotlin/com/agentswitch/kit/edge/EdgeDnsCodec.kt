package com.agentswitch.kit.edge

import java.io.ByteArrayOutputStream
import java.security.SecureRandom

/**
 * Pure-Kotlin RFC 1035 unicast DNS wire encoder & decoder for `mobile.net.dns` (`Edge-v1a-Contract-7846.md` §2.4).
 *
 * Hardened against malformed packets:
 * - Strict bounds checking on every header, label, pointer, and RR `RDLENGTH`.
 * - Compression pointer loop detection (visited offset set + max 16 pointer hops + max 255 decoded name bytes).
 * - Caps parsed answers at 64 per query.
 */
object EdgeDnsCodec {
    private val random = SecureRandom()

    const val MAX_POINTER_HOPS = 16
    const val MAX_ANSWERS_PER_QUERY = 64
    const val MAX_NAME_LENGTH = 253

    enum class RecordType(val wire: String, val qtype: Int) {
        A("A", 1),
        CNAME("CNAME", 5),
        PTR("PTR", 12),
        TXT("TXT", 16),
        AAAA("AAAA", 28),
        SRV("SRV", 33),
        ;

        companion object {
            private val byWire = entries.associateBy { it.wire }
            private val byCode = entries.associateBy { it.qtype }
            fun fromWire(value: String): RecordType? = byWire[value.trim().uppercase()]
            fun fromCode(code: Int): RecordType? = byCode[code]
        }
    }

    data class DnsAnswer(
        val name: String,
        val type: String,
        val ttl: Long,
        val value: String,
    )

    data class DecodedResponse(
        val transactionId: Int,
        val truncated: Boolean,
        val rcode: String,
        val answers: List<DnsAnswer>,
    )

    data class EncodedQuery(
        val transactionId: Int,
        val packet: ByteArray,
    )

    /** Validate and normalize a DNS query name (`1..253` ASCII chars; permits `_` for SRV/TXT labels). */
    fun validateQueryName(raw: String): String {
        val trimmed = raw.trim().removeSuffix(".")
        if (trimmed.isEmpty() || trimmed.length > MAX_NAME_LENGTH) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "invalid DNS query name length")
        }
        val labels = trimmed.split('.')
        for (label in labels) {
            if (label.isEmpty() || label.length > 63) {
                throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "invalid DNS label length")
            }
            for (ch in label) {
                val ok = ch in 'a'..'z' || ch in 'A'..'Z' || ch in '0'..'9' || ch == '-' || ch == '_'
                if (!ok) {
                    throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "invalid character in DNS name")
                }
            }
        }
        return trimmed
    }

    /** Encode one standard recursive (`RD=1`) unicast IN-class RFC 1035 query packet. */
    fun encodeQuery(
        name: String,
        recordType: RecordType,
        transactionId: Int = random.nextInt(0x10000),
    ): EncodedQuery {
        val validName = validateQueryName(name)
        val id = transactionId and 0xffff
        val out = ByteArrayOutputStream(64)
        // Header (12 bytes): ID, flags=0x0100 (RD=1), QDCOUNT=1, AN/NS/AR=0
        writeU16(out, id)
        writeU16(out, 0x0100)
        writeU16(out, 1)
        writeU16(out, 0)
        writeU16(out, 0)
        writeU16(out, 0)

        for (label in validName.split('.')) {
            val bytes = label.toByteArray(Charsets.US_ASCII)
            out.write(bytes.size and 0xff)
            out.write(bytes)
        }
        out.write(0)
        writeU16(out, recordType.qtype)
        writeU16(out, 1) // IN class
        return EncodedQuery(id, out.toByteArray())
    }

    /** Decode an RFC 1035 DNS response packet with strict transaction-ID, bounds, and compression-loop checks. */
    fun decodeResponse(packet: ByteArray, expectedTransactionId: Int): DecodedResponse {
        if (packet.size < 12) {
            throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS response truncated (< 12 bytes)")
        }
        val txId = readU16(packet, 0)
        if (txId != (expectedTransactionId and 0xffff)) {
            throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS transaction ID mismatch")
        }
        val flags = readU16(packet, 2)
        val isResponse = (flags and 0x8000) != 0
        if (!isResponse) {
            throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS packet is not a response")
        }
        val truncated = (flags and 0x0200) != 0
        val rcodeInt = flags and 0x000f
        val rcode = rcodeName(rcodeInt)

        val qdCount = readU16(packet, 4)
        val anCount = readU16(packet, 6)

        var offset = 12
        repeat(qdCount) {
            val (_, nextOff) = decodeName(packet, offset)
            if (nextOff + 4 > packet.size) {
                throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS question truncated")
            }
            offset = nextOff + 4 // QTYPE + QCLASS
        }

        val answers = ArrayList<DnsAnswer>(minOf(anCount, MAX_ANSWERS_PER_QUERY))
        for (i in 0 until anCount) {
            if (answers.size >= MAX_ANSWERS_PER_QUERY) break
            val (rrName, afterName) = decodeName(packet, offset)
            if (afterName + 10 > packet.size) {
                throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS answer header truncated")
            }
            val rrType = readU16(packet, afterName)
            // rrClass at afterName + 2
            val ttl = readU32(packet, afterName + 4)
            val rdLength = readU16(packet, afterName + 8)
            val rdataStart = afterName + 10
            val rdataEnd = rdataStart + rdLength
            if (rdataEnd > packet.size) {
                throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS answer RDATA exceeds packet length")
            }
            val parsed = parseRdata(packet, rrType, rdataStart, rdLength)
            if (parsed != null) {
                val typeLabel = RecordType.fromCode(rrType)?.wire ?: "TYPE$rrType"
                answers.add(DnsAnswer(name = rrName, type = typeLabel, ttl = ttl, value = parsed))
            }
            offset = rdataEnd
        }

        return DecodedResponse(
            transactionId = txId,
            truncated = truncated,
            rcode = rcode,
            answers = answers,
        )
    }

    /** Decode a compressed DNS name with strict bounds, visited-offset loop detection, and 16-hop cap. */
    internal fun decodeName(packet: ByteArray, startOffset: Int): Pair<String, Int> {
        if (startOffset < 0 || startOffset >= packet.size) {
            throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS name offset out of bounds")
        }
        val labels = ArrayList<String>()
        val visitedPointers = HashSet<Int>()
        var cursor = startOffset
        var endOffset = -1
        var hops = 0
        var totalChars = 0

        while (true) {
            if (cursor >= packet.size) {
                throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS name extends past packet end")
            }
            val len = packet[cursor].toInt() and 0xff
            if (len == 0) {
                if (endOffset < 0) endOffset = cursor + 1
                break
            }
            val topBits = len and 0xc0
            if (topBits == 0xc0) {
                if (cursor + 1 >= packet.size) {
                    throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS compression pointer truncated")
                }
                val ptr = ((len and 0x3f) shl 8) or (packet[cursor + 1].toInt() and 0xff)
                if (ptr >= packet.size) {
                    throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS compression pointer out of bounds")
                }
                if (!visitedPointers.add(ptr)) {
                    throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS compression pointer loop detected")
                }
                hops++
                if (hops > MAX_POINTER_HOPS) {
                    throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS compression pointer hop limit exceeded")
                }
                if (endOffset < 0) endOffset = cursor + 2
                cursor = ptr
            } else if (topBits == 0) {
                if (cursor + 1 + len > packet.size) {
                    throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS label exceeds packet bounds")
                }
                totalChars += len + if (labels.isEmpty()) 0 else 1
                if (totalChars > 255) {
                    throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS decoded name exceeds 255 bytes")
                }
                labels.add(String(packet, cursor + 1, len, Charsets.UTF_8))
                cursor += 1 + len
            } else {
                throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "invalid DNS label header bits")
            }
        }
        return labels.joinToString(".") to endOffset
    }

    private fun parseRdata(packet: ByteArray, rrType: Int, start: Int, length: Int): String? {
        return when (rrType) {
            RecordType.A.qtype -> {
                if (length != 4) return null
                "${packet[start].toInt() and 0xff}.${packet[start + 1].toInt() and 0xff}.${packet[start + 2].toInt() and 0xff}.${packet[start + 3].toInt() and 0xff}"
            }
            RecordType.AAAA.qtype -> {
                if (length != 16) return null
                val groups = IntArray(8) { i -> readU16(packet, start + i * 2) }
                EdgeSsrfGuard.formatCanonicalIpv6(groups)
            }
            RecordType.CNAME.qtype, RecordType.PTR.qtype -> {
                val (name, _) = decodeName(packet, start)
                name
            }
            RecordType.SRV.qtype -> {
                if (length < 7) return null
                val priority = readU16(packet, start)
                val weight = readU16(packet, start + 2)
                val port = readU16(packet, start + 4)
                val (target, _) = decodeName(packet, start + 6)
                "$priority $weight $port $target"
            }
            RecordType.TXT.qtype -> {
                val sb = StringBuilder()
                var pos = start
                val end = start + length
                while (pos < end) {
                    val strLen = packet[pos].toInt() and 0xff
                    pos++
                    if (pos + strLen > end) return null
                    sb.append(String(packet, pos, strLen, Charsets.UTF_8))
                    pos += strLen
                }
                sb.toString()
            }
            else -> null
        }
    }

    private fun rcodeName(rcode: Int): String = when (rcode) {
        0 -> "NOERROR"
        1 -> "FORMERR"
        2 -> "SERVFAIL"
        3 -> "NXDOMAIN"
        4 -> "NOTIMP"
        5 -> "REFUSED"
        else -> "RCODE_$rcode"
    }

    private fun writeU16(out: ByteArrayOutputStream, value: Int) {
        out.write((value ushr 8) and 0xff)
        out.write(value and 0xff)
    }

    private fun readU16(packet: ByteArray, offset: Int): Int =
        ((packet[offset].toInt() and 0xff) shl 8) or (packet[offset + 1].toInt() and 0xff)

    private fun readU32(packet: ByteArray, offset: Int): Long =
        ((packet[offset].toLong() and 0xff) shl 24) or
            ((packet[offset + 1].toLong() and 0xff) shl 16) or
            ((packet[offset + 2].toLong() and 0xff) shl 8) or
            (packet[offset + 3].toLong() and 0xff)
}
