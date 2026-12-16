import { resolve4 } from "node:dns/promises";
import { connect } from "node:net";
import { WebSocketServer } from "ws";
import {
  authorize,
  destination,
  matchesHello,
  publicAddress,
} from "./policy.mjs";

export function relay({
  origin,
  secret,
  port = 18782,
  resolve = resolve4,
  dial = connect,
}) {
  if (!secret || Buffer.byteLength(secret) < 32)
    throw Error("Set RELAY_SECRET (32+ bytes)");
  const url = new URL(origin);
  if (
    url.origin !== origin ||
    !(
      url.protocol === "https:" ||
      (url.protocol === "http:" &&
        ["localhost", "127.0.0.1"].includes(url.hostname))
    )
  ) {
    throw Error("Set RELAY_ORIGIN to an exact HTTPS or local origin");
  }
  const active = new Set();
  let resolving = 0;
  const server = new WebSocketServer({
    host: "127.0.0.1",
    port,
    maxPayload: 65541,
    verifyClient({ req }) {
      if (
        req.headersDistinct.origin?.length !== 1 ||
        req.headers.origin !== origin
      )
        return false;
      const grant = authorize(req.url, secret);
      if (!grant || active.has(grant.sub) || active.size >= 32) return false;
      req.grant = grant;
      return true;
    },
  });
  server.on("connection", (ws, { grant }) => {
    active.add(grant.sub);
    const expires = setTimeout(() => ws.terminate(), grant.ttl);
    const streams = new Map();
    let attempts = 0;
    let frames = 0;
    let windowStart = Date.now();
    ws.on("error", () => ws.terminate());
    ws.on("close", () => {
      active.delete(grant.sub);
      clearTimeout(expires);
      for (const stream of streams.values()) stream.close();
    });

    function send(type, id, payload) {
      if (ws.readyState !== 1) return;
      if (ws.bufferedAmount > 2 * 1024 ** 2) return ws.terminate();
      const packet = Buffer.alloc(5 + payload.length);
      packet[0] = type;
      packet.writeUInt32LE(id, 1);
      packet.set(payload, 5);
      ws.send(packet, (error) => {
        if (error) return ws.terminate();
        if (ws.bufferedAmount < 131072) {
          for (const stream of streams.values()) stream.socket?.resume();
        }
      });
    }

    function open(id, host) {
      let hello = Buffer.alloc(16389);
      let used = 0;
      const queued = [];
      let pending = 0;
      const timeout = setTimeout(() => close(66), 10000);
      const stream = { close, write };
      streams.set(id, stream);
      function close(reason) {
        if (streams.get(id) !== stream) return;
        streams.delete(id);
        clearTimeout(timeout);
        stream.socket?.destroy();
        if (reason) send(4, id, [reason]);
      }
      function write(data) {
        if (++pending > 8) return close(73);
        if (stream.socket) return forward(data);
        if (pending > 1) return queued.push(data);
        const copied = data.copy(hello, used);
        used += copied;
        const valid = matchesHello(hello.subarray(0, used), host);
        if (valid === false) return close(72);
        if (valid === null) {
          pending--;
          return send(3, id, [8, 0, 0, 0]);
        }
        queued.push(hello.subarray(0, used), data.subarray(copied));
        start().catch(() => close(66));
      }
      async function start() {
        if (resolving >= 64) return close(73);
        resolving++;
        let addresses;
        try {
          addresses = await resolve(host);
        } finally {
          resolving--;
        }
        if (streams.get(id) !== stream || ws.readyState !== 1) return;
        if (!addresses.length || !addresses.every(publicAddress))
          return close(72);
        const socket = (stream.socket = dial({
          host: addresses[0],
          port: 443,
          family: 4,
        }));
        socket.once("connect", () => clearTimeout(timeout));
        socket.setTimeout(30000, () => close(66));
        socket.on("error", () => close(66));
        socket.on("close", () => close(2));
        socket.on("data", (chunk) => {
          send(2, id, chunk);
          if (ws.bufferedAmount > 524288) socket.pause();
        });
        forward(Buffer.concat(queued), pending);
        queued.length = 0;
        hello = null;
      }
      function forward(data, count = 1) {
        stream.socket.write(data, (error) => {
          if (error) return close(66);
          pending -= count;
          if (!pending && streams.get(id) === stream) send(3, id, [8, 0, 0, 0]);
        });
      }
    }

    send(3, 0, [8, 0, 0, 0]);
    ws.on("message", (packet, binary) => {
      if (Date.now() - windowStart >= 10000) {
        windowStart = Date.now();
        attempts = frames = 0;
      }
      if (!binary || packet.length < 6 || ++frames > 20000)
        return ws.terminate();
      const id = packet.readUInt32LE(1);
      const stream = streams.get(id);
      if (!id) return ws.terminate();
      switch (packet[0]) {
        case 1: {
          if (stream) return ws.terminate();
          const host = destination(packet);
          if (!host) return send(4, id, [72]);
          if (streams.size >= 32 || ++attempts > 128) return send(4, id, [73]);
          return open(id, host);
        }
        case 2:
          return stream?.write(packet.subarray(5));
        case 4:
          return stream?.close();
        default:
          return ws.terminate();
      }
    });
  });
  return server;
}
