const { WebSocketServer } = require("ws");
const { connect } = require("node:net");
const hosts = new Set(["github.com", "registry.npmjs.org", "deb.debian.org"]);
function relay(trace = false) {
  const server = new WebSocketServer({
    host: "127.0.0.1",
    port: 18502,
    path: "/wisp/",
    maxPayload: 1024 * 1024,
    verifyClient: ({ origin }) => origin === "http://127.0.0.1:18501",
  });
  const state = {
    mode: "open",
    up: 0,
    down: 0,
    streams: 0,
    refused: 0,
    hosts: {},
    connections: 0,
  };
  server.on("connection", (w) => {
    if (state.mode === "offline") return w.close();
    state.connections++;
    const streams = new Map();
    function send(t, id, payload) {
      if (w.readyState !== 1) return;
      const buf = Buffer.alloc(5 + payload.length);
      buf[0] = t;
      buf.writeUInt32LE(id, 1);
      buf.set(payload, 5);
      w.send(buf);
    }
    const credit = Buffer.from([64, 0, 0, 0]);
    send(3, 0, credit);
    w.on("error", () => w.terminate());
    w.on("close", () => {
      for (const s of streams.values()) s.destroy();
    });
    w.on("message", (b) => {
      if (b.length < 5) return w.close();
      const id = b.readUInt32LE(1);
      const old = streams.get(id);
      if (b[0] === 1 && b.length >= 9 && !old) {
        const host = b.subarray(8).toString();
        if (trace) console.log("connect", host, b.readUInt16LE(6));
        if (state.mode === "busy" || streams.size >= 8) {
          state.refused++;
          return send(4, id, [73]);
        }
        if (b[5] !== 1 || b.readUInt16LE(6) !== 443 || !hosts.has(host)) {
          state.refused++;
          return send(4, id, [72]);
        }
        state.streams++;
        state.hosts[host] = (state.hosts[host] || 0) + 1;
        const s = connect({ host, port: 443, family: 4 });
        streams.set(id, s);
        s.setTimeout(30000, () => s.destroy());
        s.on("error", () => {});
        s.on("data", (d) => {
          state.down += d.length;
          send(2, id, d);
        });
        s.on("close", (failed) => {
          streams.delete(id);
          send(4, id, [failed ? 66 : 2]);
        });
      } else if (old && b[0] === 2) {
        state.up += b.length - 5;
        old.write(b.subarray(5), () => send(3, id, credit));
      } else if (old && b[0] === 4) old.destroy();
    });
  });
  return {
    state,
    disconnect() {
      for (const w of server.clients) w.terminate();
    },
    close() {
      this.disconnect();
      server.close();
    },
  };
}
module.exports = relay;
