import { createHmac, timingSafeEqual } from "node:crypto";
import { BlockList, isIPv4 } from "node:net";

const hosts = new Set(["github.com", "registry.npmjs.org", "deb.debian.org"]);

export function destination(packet) {
  if (packet.length < 9 || packet[5] !== 1 || packet.readUInt16LE(6) !== 443)
    return;
  const name = packet.toString("utf8", 8);
  if (hosts.has(name)) return name;
}

const special = new BlockList();
for (const range of [
  "0.0.0.0/8",
  "10.0.0.0/8",
  "100.64.0.0/10",
  "127.0.0.0/8",
  "169.254.0.0/16",
  "172.16.0.0/12",
  "192.0.0.0/24",
  "192.0.2.0/24",
  "192.31.196.0/24",
  "192.52.193.0/24",
  "192.88.99.0/24",
  "192.168.0.0/16",
  "192.175.48.0/24",
  "198.18.0.0/15",
  "198.51.100.0/24",
  "203.0.113.0/24",
  "224.0.0.0/3",
  "168.63.129.16/32",
]) {
  const [address, bits] = range.split("/");
  special.addSubnet(address, Number(bits));
}

export function publicAddress(address) {
  return isIPv4(address) && !special.check(address);
}

export function authorize(url, secret) {
  const match = /^\/wisp\/\?grant=([\w-]{1,1024})\.([\w-]{43})$/.exec(url);
  if (!match) return;
  const [, body, signature] = match;
  const expected = createHmac("sha256", secret)
    .update(body)
    .digest("base64url");
  if (!timingSafeEqual(Buffer.from(signature), Buffer.from(expected))) return;
  try {
    const { sub, exp } = JSON.parse(Buffer.from(body, "base64url"));
    const ttl = exp * 1000 - Date.now();
    if (
      typeof sub === "string" &&
      /^[\w-]{1,256}$/.test(sub) &&
      Number.isSafeInteger(exp) &&
      ttl > 0 &&
      ttl <= 3600000
    )
      return { sub, ttl };
  } catch {
    return;
  }
}

// Accept a single TLS ClientHello record, possibly split across Wisp frames.
export function matchesHello(data, host) {
  if (data.length < 5) return null;
  const size = data.readUInt16BE(3);
  if (data[0] !== 22 || data[1] !== 3 || size > 16384) return false;
  if (data.length < 5 + size) return null;
  let pos = 5;
  function take(n) {
    pos += n;
    if (pos > size + 5) throw new RangeError();
    return data.subarray(pos - n, pos);
  }
  function length(bytes = 2) {
    return take(bytes).readUIntBE(0, bytes);
  }
  try {
    if (length(1) !== 1 || length(3) !== size - 4) return false;
    take(34);
    take(length(1));
    take(length());
    take(length(1));
    if (length() !== size + 5 - pos) return false;
    let found = false;
    while (pos < size + 5) {
      const type = length();
      const ext = take(length());
      if (type !== 0) continue;
      if (
        found ||
        ext.readUInt16BE() !== host.length + 3 ||
        ext[2] !== 0 ||
        ext.readUInt16BE(3) !== host.length ||
        !ext.subarray(5).equals(Buffer.from(host))
      )
        return false;
      found = true;
    }
    return found;
  } catch {
    return false;
  }
}
