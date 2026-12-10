/** A zip archive written and read whole, in memory (a room carried to another node, rooms/carry.ts): deflated or
 *  stored entries, names in UTF-8, no Zip64 — an archive stays under `MAX_ZIP` — and nothing encrypted. Read with
 *  every name checked and every entry's inflated size held to what its directory says, so a small archive can not
 *  open into a large one. */

import { crc32, deflateRawSync, inflateRawSync } from "node:zlib";

/** The most an archive may be, read or written (well under Zip64's 4 GiB). */
export const MAX_ZIP = 1024 * 1024 * 1024;
const MAX_ENTRIES = 20_000;

export type ZipEntry = { readonly name: string; readonly data: Uint8Array; readonly modifiedAt?: number };

const dosTime = (at: number): { time: number; date: number } => {
  const d = new Date(at);
  const year = Math.max(d.getFullYear(), 1980);
  return { time: (d.getHours() << 11) | (d.getMinutes() << 5) | Math.floor(d.getSeconds() / 2), date: ((year - 1980) << 9) | ((d.getMonth() + 1) << 5) | d.getDate() };
};

/** The archive of `entries`, each deflated when that makes it smaller. */
export function zip(entries: readonly ZipEntry[]): Buffer {
  const locals: Buffer[] = [];
  const central: Buffer[] = [];
  let offset = 0;
  for (const e of entries) {
    const name = Buffer.from(e.name, "utf8");
    const data = Buffer.from(e.data.buffer, e.data.byteOffset, e.data.byteLength);
    const packed = deflateRawSync(data);
    const stored = packed.length >= data.length;
    const body = stored ? data : packed;
    const crc = crc32(data);
    const { time, date } = dosTime(e.modifiedAt ?? Date.now());
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(0x0800, 6); // names in UTF-8
    local.writeUInt16LE(stored ? 0 : 8, 8);
    local.writeUInt16LE(time, 10);
    local.writeUInt16LE(date, 12);
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(body.length, 18);
    local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(name.length, 26);
    local.writeUInt16LE(0, 28);
    const head = Buffer.alloc(46);
    head.writeUInt32LE(0x02014b50, 0);
    head.writeUInt16LE(20, 4);
    head.writeUInt16LE(20, 6);
    head.writeUInt16LE(0x0800, 8);
    head.writeUInt16LE(stored ? 0 : 8, 10);
    head.writeUInt16LE(time, 12);
    head.writeUInt16LE(date, 14);
    head.writeUInt32LE(crc, 16);
    head.writeUInt32LE(body.length, 20);
    head.writeUInt32LE(data.length, 24);
    head.writeUInt16LE(name.length, 28);
    head.writeUInt32LE(offset, 42);
    locals.push(local, name, body);
    central.push(head, name);
    offset += local.length + name.length + body.length;
    if (offset > MAX_ZIP) throw new Error("the archive would be too large");
  }
  const dir = Buffer.concat(central);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(entries.length, 8);
  end.writeUInt16LE(entries.length, 10);
  end.writeUInt32LE(dir.length, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...locals, dir, end]);
}

export class ZipError extends Error {}

/** The entries of an archive, by name. A name that climbs out (`..`), starts at the root, or is a folder's is left
 *  out; anything this reader does not take (Zip64, encryption, another method) is refused whole. */
export function unzip(archive: Uint8Array, maxTotal: number = MAX_ZIP): Map<string, Buffer> {
  const buf = Buffer.from(archive.buffer, archive.byteOffset, archive.byteLength);
  let end = -1;
  for (let i = buf.length - 22; i >= Math.max(0, buf.length - 22 - 0xffff); i--) if (buf.readUInt32LE(i) === 0x06054b50) { end = i; break; }
  if (end < 0) throw new ZipError("not a zip archive");
  const count = buf.readUInt16LE(end + 10);
  const dirSize = buf.readUInt32LE(end + 12);
  let at = buf.readUInt32LE(end + 16);
  if (count > MAX_ENTRIES || at + dirSize > end) throw new ZipError("the archive's directory does not read");
  const out = new Map<string, Buffer>();
  let total = 0;
  for (let n = 0; n < count; n++) {
    if (at + 46 > end || buf.readUInt32LE(at) !== 0x02014b50) throw new ZipError("the archive's directory does not read");
    const flags = buf.readUInt16LE(at + 8), method = buf.readUInt16LE(at + 10);
    const crc = buf.readUInt32LE(at + 16), packedSize = buf.readUInt32LE(at + 20), size = buf.readUInt32LE(at + 24);
    const nameLength = buf.readUInt16LE(at + 28), extra = buf.readUInt16LE(at + 30), comment = buf.readUInt16LE(at + 32);
    const localAt = buf.readUInt32LE(at + 42);
    const name = buf.subarray(at + 46, at + 46 + nameLength).toString("utf8");
    at += 46 + nameLength + extra + comment;
    if (flags & 0x1) throw new ZipError("an encrypted archive is not taken");
    if (packedSize === 0xffffffff || size === 0xffffffff || localAt === 0xffffffff) throw new ZipError("a Zip64 archive is not taken");
    if (name.endsWith("/") || !safeName(name)) continue;
    total += size;
    if (total > maxTotal) throw new ZipError("the archive opens too large");
    if (localAt + 30 > buf.length || buf.readUInt32LE(localAt) !== 0x04034b50) throw new ZipError(`${name} does not read`);
    const start = localAt + 30 + buf.readUInt16LE(localAt + 26) + buf.readUInt16LE(localAt + 28);
    const body = buf.subarray(start, start + packedSize);
    if (body.length !== packedSize) throw new ZipError(`${name} is cut short`);
    let data: Buffer;
    if (method === 0) data = Buffer.from(body);
    else if (method === 8) {
      try { data = inflateRawSync(body, { maxOutputLength: Math.max(size, 1) }); } catch { throw new ZipError(`${name} does not inflate`); }
    } else throw new ZipError(`${name} is packed in a way not taken (${method})`);
    if (data.length !== size || crc32(data) !== crc) throw new ZipError(`${name} is damaged`);
    out.set(name, data);
  }
  return out;
}

/** A path under the archive's root: no `..`, no empty part, not absolute, no backslash or control character. */
export function safeName(name: string): boolean {
  if (!name || name.length > 1024 || name.startsWith("/") || /[\\\0-\x1f]/.test(name)) return false;
  return name.split("/").every((part) => part !== "" && part !== "." && part !== "..");
}
