/** Zero-dependency RFC 6455 WebSocket framing & 9-byte binary L4 TCP multiplexer for Edge v1b (#7846).
 *
 *  Security & protocol invariants (Edge-v1b-Contract-7846.md §2):
 *  - Server-side RFC 6455 upgrade validates Sec-WebSocket-Key (exact 16 raw bytes base64) and consumes `head`
 *    buffer synchronously immediately after writing `101 Switching Protocols`.
 *  - Enforces `MASK=1` on ALL client->server frames (RFC 6455 §5.1); unmasked frames close WS with 1002 + destroy.
 *  - Rejects non-zero RSV bits, invalid control frames (>125 bytes or fragmented), and non-binary data opcodes.
 *  - Reassembles fragmented binary messages strictly capped at `<= 65536` bytes (closes WS with 1009 on overflow).
 *  - Answers RFC 6455 Ping (0x09) with Pong (0x0A) and closes cleanly on Close (0x08).
 *  - Big-endian 9-byte mux header: Ver(1)=0x01 | Type(1) | StreamId(4) | PayloadLen(3) | Payload(N).
 */

import { createHash } from "node:crypto";
import type { Duplex } from "node:stream";

export const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
export const MAX_WS_MESSAGE_BYTES = 65_536;
export const MAX_WS_READ_BUFFER_BYTES = 262_144;

export const MUX_VERSION = 0x01;
export const MUX_HEADER_BYTES = 9;
export const MAX_DATA_FRAME_BYTES = 32_768;
export const INITIAL_STREAM_WINDOW = 65_536;
export const MAX_STREAM_WINDOW = 262_144;
export const WINDOW_BATCH_THRESHOLD = 16_384;

export const MUX_TYPE = {
  OPEN: 0x01,
  OPEN_OK: 0x02,
  OPEN_ERR: 0x03,
  DATA: 0x04,
  WINDOW: 0x05,
  FIN: 0x06,
  PING: 0x07,
  PONG: 0x08,
  RST: 0x09,
} as const;

export type MuxFrameType = (typeof MUX_TYPE)[keyof typeof MUX_TYPE];

const VALID_MUX_TYPES = new Set<number>(Object.values(MUX_TYPE));

export const RST_REASON = {
  EOF: 0x00,
  RESET: 0x01,
  IDLE_TIMEOUT: 0x02,
  ACL_DENIED: 0x03,
  TUNNEL_CLOSING: 0x04,
  PROTOCOL_ERROR: 0x05,
} as const;

export type RstReason = (typeof RST_REASON)[keyof typeof RST_REASON];

export type MuxFrame = {
  readonly type: MuxFrameType;
  readonly streamId: number;
  readonly payload: Buffer;
};

const SEC_WS_KEY_RE = /^[A-Za-z0-9+/]{22}==$/;

export function isValidSecWebSocketKey(key: string | undefined): key is string {
  if (!key || !SEC_WS_KEY_RE.test(key)) return false;
  return Buffer.from(key, "base64").length === 16;
}

export function computeWebSocketAccept(key: string): string {
  return createHash("sha1").update(key + WS_GUID).digest("base64");
}

/** Write a minimal HTTP error rejection on an upgrade socket and destroy it cleanly. */
export function writeUpgradeError(
  socket: Duplex,
  status: number,
  reason: string,
  body?: Record<string, unknown>,
): void {
  try {
    if (!socket.destroyed && socket.writable) {
      const payload = body ? JSON.stringify(body) : "";
      const headers = [
        `HTTP/1.1 ${status} ${reason}`,
        "Connection: close",
        ...(body ? ["Content-Type: application/json", `Content-Length: ${Buffer.byteLength(payload)}`] : ["Content-Length: 0"]),
        "",
        "",
      ].join("\r\n");
      socket.end(payload ? headers + payload : headers);
    }
  } catch { /* ignore */ }
  try {
    if (!socket.destroyed) socket.destroy();
  } catch { /* ignore */ }
}

/** Encode a single RFC 6455 frame (server->client unmasked by default; optional mask for test clients). */
export function encodeWsFrame(opcode: number, payload: Buffer, maskKey?: Buffer): Buffer {
  const len = payload.length;
  const masked = maskKey !== undefined && maskKey.length === 4;
  const maskBit = masked ? 0x80 : 0x00;

  let headerLen = 2;
  if (len >= 126 && len <= 0xffff) headerLen += 2;
  else if (len > 0xffff) headerLen += 8;
  if (masked) headerLen += 4;

  const out = Buffer.allocUnsafe(headerLen + len);
  out[0] = 0x80 | (opcode & 0x0f);
  let off = 2;
  if (len < 126) {
    out[1] = maskBit | len;
  } else if (len <= 0xffff) {
    out[1] = maskBit | 126;
    out.writeUInt16BE(len, 2);
    off = 4;
  } else {
    out[1] = maskBit | 127;
    out.writeBigUInt64BE(BigInt(len), 2);
    off = 10;
  }

  if (masked) {
    maskKey.copy(out, off, 0, 4);
    off += 4;
    for (let i = 0; i < len; i++) {
      out[off + i] = payload[i]! ^ maskKey[i & 3]!;
    }
  } else if (len > 0) {
    payload.copy(out, off);
  }
  return out;
}

export function encodeWsClosePayload(code: number, reason = ""): Buffer {
  const reasonBuf = reason ? Buffer.from(reason, "utf8").subarray(0, 120) : Buffer.alloc(0);
  const out = Buffer.allocUnsafe(2 + reasonBuf.length);
  out.writeUInt16BE(code & 0xffff, 0);
  if (reasonBuf.length > 0) reasonBuf.copy(out, 2);
  return out;
}

export function encodeMuxFrame(type: MuxFrameType, streamId: number, payload: Buffer = Buffer.alloc(0)): Buffer {
  if (!Number.isInteger(streamId) || streamId < 0 || streamId > 0xffffffff) {
    throw new Error("invalid mux streamId");
  }
  if (payload.length > MAX_WS_MESSAGE_BYTES - MUX_HEADER_BYTES) {
    throw new Error("mux payload exceeds maximum frame size");
  }
  const out = Buffer.allocUnsafe(MUX_HEADER_BYTES + payload.length);
  out[0] = MUX_VERSION;
  out[1] = type;
  out.writeUInt32BE(streamId >>> 0, 2);
  out[6] = (payload.length >>> 16) & 0xff;
  out[7] = (payload.length >>> 8) & 0xff;
  out[8] = payload.length & 0xff;
  if (payload.length > 0) payload.copy(out, MUX_HEADER_BYTES);
  return out;
}

export function decodeMuxFrame(buf: Buffer): MuxFrame | null {
  if (buf.length < MUX_HEADER_BYTES) return null;
  if (buf[0] !== MUX_VERSION) return null;
  const type = buf[1]!;
  if (!VALID_MUX_TYPES.has(type)) return null;
  const streamId = buf.readUInt32BE(2);
  const payloadLen = ((buf[6]! << 16) | (buf[7]! << 8) | buf[8]!) >>> 0;
  if (payloadLen !== buf.length - MUX_HEADER_BYTES) return null;
  const payload = buf.subarray(MUX_HEADER_BYTES);

  switch (type) {
    case MUX_TYPE.PING:
    case MUX_TYPE.PONG:
      if (streamId !== 0 || payload.length !== 8) return null;
      break;
    case MUX_TYPE.DATA:
      if (streamId === 0 || payload.length > MAX_DATA_FRAME_BYTES) return null;
      break;
    case MUX_TYPE.WINDOW:
      if (streamId === 0 || payload.length !== 4) return null;
      break;
    case MUX_TYPE.FIN:
      if (streamId === 0 || payload.length !== 0) return null;
      break;
    case MUX_TYPE.RST:
      if (streamId === 0 || payload.length !== 1) return null;
      break;
    case MUX_TYPE.OPEN:
    case MUX_TYPE.OPEN_OK:
    case MUX_TYPE.OPEN_ERR:
      if (streamId === 0) return null;
      break;
  }

  return { type: type as MuxFrameType, streamId, payload };
}

export type WsMuxCallbacks = {
  readonly onFrame: (frame: MuxFrame) => void;
  readonly onClose: (code: number, reason: string) => void;
  readonly onWsPong?: () => void;
};

/** Server-side RFC 6455 binary WebSocket session carrying 9-byte mux frames. */
export class WsMuxSession {
  private buf: Buffer = Buffer.alloc(0);
  private fragParts: Buffer[] | null = null;
  private fragBytes = 0;
  private closed = false;
  private readonly onDataBound: (chunk: Buffer) => void;
  private readonly onCloseBound: () => void;
  private readonly onErrorBound: () => void;

  constructor(
    private readonly socket: Duplex,
    private readonly cb: WsMuxCallbacks,
  ) {
    this.onDataBound = (chunk: Buffer) => { this.ingest(chunk); };
    this.onCloseBound = () => { this.finishClose(1006, "socket_closed"); };
    this.onErrorBound = () => { this.finishClose(1006, "socket_error"); };
  }

  /** Complete the HTTP 101 handshake, consume `head` synchronously, and start reading frames. */
  acceptAndStart(secWebSocketKey: string, head: Buffer): void {
    if (this.closed || this.socket.destroyed) {
      this.finishClose(1006, "socket_destroyed");
      return;
    }
    const accept = computeWebSocketAccept(secWebSocketKey);
    const resp = [
      "HTTP/1.1 101 Switching Protocols",
      "Upgrade: websocket",
      "Connection: Upgrade",
      `Sec-WebSocket-Accept: ${accept}`,
      "",
      "",
    ].join("\r\n");
    try {
      this.socket.write(resp);
    } catch {
      this.finishClose(1006, "handshake_write_failed");
      return;
    }

    this.socket.on("close", this.onCloseBound);
    this.socket.on("error", this.onErrorBound);

    // Consume any early client frame bytes delivered in `head` BEFORE attaching `data` listener (#7896 ④)
    if (head.length > 0) {
      this.ingest(head);
    }
    if (!this.closed) {
      this.socket.on("data", this.onDataBound);
      this.socket.resume();
    }
  }

  get isClosed(): boolean {
    return this.closed;
  }

  sendFrame(type: MuxFrameType, streamId: number, payload: Buffer = Buffer.alloc(0)): boolean {
    if (this.closed || this.socket.destroyed || !this.socket.writable) return false;
    try {
      const mux = encodeMuxFrame(type, streamId, payload);
      const ws = encodeWsFrame(0x02, mux);
      this.socket.write(ws);
      return true;
    } catch {
      this.close(1006, "write_failed");
      return false;
    }
  }

  sendJsonFrame(type: MuxFrameType, streamId: number, body: Record<string, unknown>): boolean {
    return this.sendFrame(type, streamId, Buffer.from(JSON.stringify(body), "utf8"));
  }

  sendWindow(streamId: number, delta: number): boolean {
    const b = Buffer.allocUnsafe(4);
    b.writeUInt32BE(delta >>> 0, 0);
    return this.sendFrame(MUX_TYPE.WINDOW, streamId, b);
  }

  sendRst(streamId: number, reason: RstReason): boolean {
    return this.sendFrame(MUX_TYPE.RST, streamId, Buffer.from([reason]));
  }

  sendPing(nonce: bigint): boolean {
    const b = Buffer.allocUnsafe(8);
    b.writeBigUInt64BE(nonce & 0xffffffffffffffffn, 0);
    return this.sendFrame(MUX_TYPE.PING, 0, b);
  }

  sendPong(payload8: Buffer): boolean {
    return this.sendFrame(MUX_TYPE.PONG, 0, payload8);
  }

  /** Send RFC 6455 Close frame (if socket writable), detach listeners, and destroy socket idempotently. */
  close(code = 1000, reason = ""): void {
    if (this.closed) return;
    try {
      if (!this.socket.destroyed && this.socket.writable) {
        this.socket.write(encodeWsFrame(0x08, encodeWsClosePayload(code, reason)));
      }
    } catch { /* ignore */ }
    this.finishClose(code, reason);
  }

  private finishClose(code: number, reason: string): void {
    if (this.closed) return;
    this.closed = true;
    this.buf = Buffer.alloc(0);
    this.fragParts = null;
    this.fragBytes = 0;
    this.socket.off("data", this.onDataBound);
    this.socket.off("close", this.onCloseBound);
    this.socket.off("error", this.onErrorBound);
    try {
      if (!this.socket.destroyed) this.socket.destroy();
    } catch { /* ignore */ }
    this.cb.onClose(code, reason);
  }

  private ingest(chunk: Buffer): void {
    if (this.closed || chunk.length === 0) return;
    if (this.buf.length + chunk.length > MAX_WS_READ_BUFFER_BYTES) {
      this.close(1009, "buffer_overflow");
      return;
    }
    this.buf = this.buf.length === 0 ? Buffer.from(chunk) : Buffer.concat([this.buf, chunk]);

    while (!this.closed && this.buf.length >= 2) {
      const b0 = this.buf[0]!;
      const b1 = this.buf[1]!;
      const fin = (b0 & 0x80) !== 0;
      const rsv = b0 & 0x70;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;

      if (rsv !== 0) {
        this.close(1002, "rsv_non_zero");
        return;
      }
      // RFC 6455 §5.1: server MUST reject unmasked frames from client (#7896 ④)
      if (!masked) {
        this.close(1002, "unmasked_client_frame");
        return;
      }

      let payloadLen = b1 & 0x7f;
      let off = 2;
      if (payloadLen === 126) {
        if (this.buf.length < 4) return;
        payloadLen = this.buf.readUInt16BE(2);
        off = 4;
      } else if (payloadLen === 127) {
        if (this.buf.length < 10) return;
        const bigLen = this.buf.readBigUInt64BE(2);
        if (bigLen > BigInt(MAX_WS_MESSAGE_BYTES)) {
          this.close(1009, "frame_too_large");
          return;
        }
        payloadLen = Number(bigLen);
        off = 10;
      }

      if (payloadLen > MAX_WS_MESSAGE_BYTES) {
        this.close(1009, "frame_too_large");
        return;
      }

      const isControl = opcode >= 0x08;
      if (isControl && (!fin || payloadLen > 125)) {
        this.close(1002, "invalid_control_frame");
        return;
      }

      const totalFrameLen = off + 4 + payloadLen;
      if (this.buf.length < totalFrameLen) return;

      const maskKey = this.buf.subarray(off, off + 4);
      const maskedPayload = this.buf.subarray(off + 4, totalFrameLen);
      const payload = Buffer.allocUnsafe(payloadLen);
      for (let i = 0; i < payloadLen; i++) {
        payload[i] = maskedPayload[i]! ^ maskKey[i & 3]!;
      }

      this.buf = totalFrameLen === this.buf.length ? Buffer.alloc(0) : this.buf.subarray(totalFrameLen);

      if (opcode === 0x08) {
        const closeCode = payload.length >= 2 ? payload.readUInt16BE(0) : 1000;
        const closeReason = payload.length > 2 ? payload.subarray(2).toString("utf8") : "peer_close";
        this.close(closeCode, closeReason);
        return;
      }
      if (opcode === 0x09) {
        // Answer RFC 6455 Ping with unmasked Pong
        try {
          if (!this.socket.destroyed && this.socket.writable) {
            this.socket.write(encodeWsFrame(0x0a, payload));
          }
        } catch {
          this.close(1006, "pong_write_failed");
          return;
        }
        continue;
      }
      if (opcode === 0x0a) {
        this.cb.onWsPong?.();
        continue;
      }
      if (isControl) {
        this.close(1002, "unknown_control_opcode");
        return;
      }

      if (opcode === 0x02) {
        if (this.fragParts !== null) {
          this.close(1002, "interleaved_data_frame");
          return;
        }
        if (fin) {
          this.dispatchBinaryMessage(payload);
        } else {
          this.fragParts = [payload];
          this.fragBytes = payload.length;
        }
      } else if (opcode === 0x00) {
        if (this.fragParts === null) {
          this.close(1002, "unexpected_continuation");
          return;
        }
        this.fragBytes += payload.length;
        if (this.fragBytes > MAX_WS_MESSAGE_BYTES) {
          this.close(1009, "fragmented_message_too_large");
          return;
        }
        this.fragParts.push(payload);
        if (fin) {
          const full = Buffer.concat(this.fragParts, this.fragBytes);
          this.fragParts = null;
          this.fragBytes = 0;
          this.dispatchBinaryMessage(full);
        }
      } else {
        // Text (0x01) or reserved data opcode rejected on binary mux channel
        this.close(1003, "unsupported_data_opcode");
        return;
      }
    }
  }

  private dispatchBinaryMessage(msg: Buffer): void {
    const frame = decodeMuxFrame(msg);
    if (!frame) {
      this.close(1002, "invalid_mux_frame");
      return;
    }
    this.cb.onFrame(frame);
  }
}
