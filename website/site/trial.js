const encoder = new TextEncoder();
const statusUrl = "/api/status";
async function request(url, params = {}) {
  const r = await fetch(url, {
    cache: "no-store",
    redirect: "error",
    signal: AbortSignal.timeout(10000),
    ...params,
  });
  return r.json();
}
function challenge(sitekey) {
  const mount = document.getElementById("challenge");
  return new Promise((resolve, reject) => {
    let widget;
    function finish(token) {
      clearTimeout(timeout);
      if (widget != null) window.turnstile.remove(widget);
      mount.hidden = true;
      if (token) resolve(token);
      else reject(Error("Verification failed"));
    }
    const timeout = setTimeout(finish, 90000);
    function render() {
      mount.hidden = false;
      widget = window.turnstile.render(mount, {
        sitekey,
        action: "trial",
        appearance: "interaction-only",
        callback: finish,
        "error-callback": () => finish(),
        "expired-callback": () => finish(),
      });
    }
    if (window.turnstile) return render();
    const script = document.createElement("script");
    script.src =
      "https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit";
    script.onload = () => window.turnstile.ready(render);
    script.onerror = () => finish();
    document.head.append(script);
  });
}

export async function* frames(stream) {
  let payload = new Uint8Array(4),
    pos = 0,
    header = true;
  for await (const bytes of stream) {
    let offset = 0;
    while (offset < bytes.length) {
      const n = Math.min(payload.length - pos, bytes.length - offset);
      payload.set(bytes.subarray(offset, offset + n), pos);
      pos += n;
      offset += n;
      if (pos !== payload.length) continue;
      if (header) {
        const size = new DataView(payload.buffer).getUint32(0, true);
        if (!size || size > 1048576) throw Error("Bad request length");
        payload = new Uint8Array(size);
      } else {
        yield payload;
        payload = new Uint8Array(4);
      }
      pos = 0;
      header = !header;
    }
  }
  throw Error("Guest adapter stopped");
}
async function send(writer, bytes) {
  const packet = new Uint8Array(4 + bytes.length);
  new DataView(packet.buffer).setUint32(0, bytes.length, true);
  packet.set(bytes, 4);
  await writer.write(packet);
}

export function connect(show) {
  let state, checking;
  async function check(enroll) {
    let next = await request(statusUrl);
    if (next.status === "verify" && enroll) {
      let token = "";
      if (next.siteKey) {
        try {
          token = await challenge(next.siteKey);
        } catch {
          show("verify");
          return next;
        }
      }
      next = await request("/api/verify", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token }),
      });
    }
    state = next;
    show(!enroll && next.status === "verify" ? "ready" : next.status);
    return state;
  }
  function refresh() {
    if (!checking)
      checking = check(true)
        .catch(() => {
          show("offline");
          return { status: "offline" };
        })
        .finally(() => (checking = null));
    return checking;
  }
  async function turn(writer, body) {
    let streaming = false;
    try {
      const gate = await refresh();
      let denial = gate.status;
      if (denial === "ready") {
        const result = await fetch("/api/responses", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            "X-Trial-Request": crypto.randomUUID(),
          },
          body,
          signal: AbortSignal.timeout(100000),
          redirect: "error",
        });
        if (
          result.ok &&
          result.headers.get("Content-Type")?.startsWith("text/event-stream")
        ) {
          streaming = true;
          await send(
            writer,
            encoder.encode(
              "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n",
            ),
          );
          for await (const data of result.body) {
            for (let p = 0; p < data.length; p += 32768)
              await send(writer, data.subarray(p, p + 32768));
          }
          return;
        }
        denial = (await result.json()).status;
      }
      show(denial);
      await refuse(writer, denial);
    } catch {
      show("offline");
      if (!streaming) await refuse(writer, "offline");
    } finally {
      await send(writer, new Uint8Array());
      if (streaming) void check(false).catch(() => show("offline"));
    }
  }
  async function attach(vm, bytes) {
    const r = await vm.exec(
      "bash",
      ["-ec", "umask 077; cat >/tmp/rui-http; chmod +x /tmp/rui-http"],
      { input: bytes },
    );
    if (r.exitCode) throw Error("Guest adapter installation failed");
    const proc = await vm.spawn("/tmp/rui-http", [], { pty: false });
    const writer = proc.stdin.getWriter();
    void proc.stderr.pipeTo(new WritableStream());
    async function pump() {
      for await (const body of frames(proc.stdout)) await turn(writer, body);
    }
    pump().catch(() => show("offline"));
  }
  return {
    attach,
    refresh,
    async start() {
      window.addEventListener("online", () =>
        check(false).catch(() => show("offline")),
      );
      await check(false);
    },
    async network() {
      if (!state?.relay) return;
      try {
        if (state.status === "verify") await refresh();
        const { url } = await request("/api/network", { method: "POST" });
        if (url)
          return { kind: "net", backend: { kind: "wisp", servers: url } };
      } catch {
        /* A relay outage must not disable the local terminal. */
      }
    },
  };
}
async function refuse(writer, status) {
  const code = status === "personal" ? "insufficient_quota" : "trial_" + status;
  const payload = JSON.stringify({
    error: { code, message: "Check the browser trial notice." },
  });
  await send(
    writer,
    encoder.encode(
      "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n" +
        payload,
    ),
  );
}
