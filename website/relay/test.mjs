import test from "node:test";
import assert from "node:assert/strict";
import { once } from "node:events";
import { createHmac, randomBytes } from "node:crypto";
import { Duplex } from "node:stream";
import tls from "node:tls";
import WebSocket from "ws";
import { relay } from "./relay.mjs";
import { publicAddress } from "./policy.mjs";

const origin = "http://127.0.0.1:18501";
const secret = randomBytes(32);
const host = "github.com";
function token(seconds = 300) {
  const body = Buffer.from(
    JSON.stringify({
      sub: "trial",
      exp: Math.floor(Date.now() / 1000) + seconds,
    }),
  ).toString("base64url");
  return (
    body + "." + createHmac("sha256", secret).update(body).digest("base64url")
  );
}
function client(grant = token(), from = origin) {
  return new WebSocket(`ws://127.0.0.1:18782/wisp/?grant=${grant}`, {
    origin: from,
  });
}
function hello(servername) {
  return new Promise((resolve, reject) => {
    const socket = new Duplex({
      read() {},
      write(chunk, _, cb) {
        resolve(chunk);
        cb();
      },
    });
    const client = tls.connect({ socket, servername });
    client.on("error", reject);
    socket.once("finish", () => client.destroy());
    setImmediate(() => client.destroy());
  });
}
function packet(type, id, data) {
  return Buffer.concat([Buffer.from([type, id, 0, 0, 0]), Buffer.from(data)]);
}
function open(id, name = host, type = 1, port = 443) {
  return packet(1, id, [type, port & 255, port >> 8, ...Buffer.from(name)]);
}

test("exclude special addresses", () => {
  for (const ip of [
    "0.0.0.0",
    "10.1.2.3",
    "100.64.1.2",
    "127.1.1.1",
    "169.254.169.254",
    "172.31.1.1",
    "192.168.1.2",
    "192.0.2.1",
    "198.18.1.1",
    "203.0.113.1",
    "224.1.2.3",
    "255.255.255.255",
    "::1",
    "::ffff:127.0.0.1",
  ])
    assert.equal(publicAddress(ip), false, ip);
});

test(
  "loopback Wisp with isolated DNS and upstream fixtures",
  { timeout: 8000 },
  async (t) => {
    const calls = [];
    let addresses = ["140.82.113.4", "127.0.0.1"];
    const server = relay({
      origin,
      secret,
      resolve: async (name) => {
        calls.push(name);
        if (name === "deb.debian.org") return new Promise(() => {});
        return addresses;
      },
      dial: (opts) => {
        calls.push(opts);
        const socket = new Duplex({
          read() {},
          write(chunk, _, cb) {
            calls.push(chunk);
            this.push(Buffer.from("reply"));
            cb();
          },
        });
        socket.setTimeout = () => {};
        return socket;
      },
    });
    t.after(() => {
      for (const ws of server.clients) ws.terminate();
      server.close();
    });
    await once(server, "listening");
    async function denied(...args) {
      const [error] = await once(client(...args), "error");
      assert.match(error.message, /401/);
    }
    await denied("");
    await denied(token(-1));
    await denied(token(3700));
    await denied(token().replace(/\.(.)/, (_, c) => (c === "a" ? ".b" : ".a")));
    await denied(token(), "https://other.example");
    await denied(token(), null);
    const ws = client();
    const message = async () => (await once(ws, "message"))[0];
    assert.deepEqual(await message(), packet(3, 0, [8, 0, 0, 0]));
    await denied();
    for (const request of [
      open(1, "github.com.example"),
      open(1, "127.0.0.1"),
      open(1, host, 2),
      open(1, host, 1, 80),
    ]) {
      ws.send(request);
      assert.deepEqual(await message(), packet(4, 1, [72]));
    }
    for (const data of [Buffer.from("GET /"), await hello("other.example")]) {
      ws.send(open(2));
      ws.send(packet(2, 2, data));
      assert.deepEqual(await message(), packet(4, 2, [72]));
    }
    assert.deepEqual(calls, []);
    const data = await hello(host);
    ws.send(open(3));
    ws.send(packet(2, 3, data));
    assert.deepEqual(await message(), packet(4, 3, [72]));
    assert.deepEqual(calls, [host]);
    addresses = addresses.slice(0, 1);
    ws.send(open(4));
    ws.send(packet(2, 4, data.subarray(0, 20)));
    assert.deepEqual(await message(), packet(3, 4, [8, 0, 0, 0]));
    const replies = [];
    const done = new Promise((resolve) =>
      ws.on("message", (buf) => {
        if (replies.push(buf) === 2) resolve();
      }),
    );
    ws.send(packet(2, 4, data.subarray(20)));
    await done;
    assert.deepEqual(calls, [
      host,
      host,
      { host: addresses[0], port: 443, family: 4 },
      data,
    ]);
    assert.ok(replies.some((buf) => buf.equals(packet(2, 4, "reply"))));
    assert.ok(replies.some((buf) => buf.equals(packet(3, 4, [8, 0, 0, 0]))));
    for (let i = 5; i <= 36; i++) ws.send(open(i, "registry.npmjs.org"));
    assert.deepEqual(await message(), packet(4, 36, [73]));
    ws.send(packet(4, 5, [2]));
    const debian = await hello("deb.debian.org");
    ws.send(open(37, "deb.debian.org"));
    for (let i = 0; i < 9; i++) ws.send(packet(2, 37, debian));
    assert.deepEqual(await message(), packet(4, 37, [73]));
    ws.send("malformed");
    await once(ws, "close");
    const short = client(token(2));
    await once(short, "open");
    await once(short, "close");
  },
);
