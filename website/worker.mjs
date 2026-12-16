import gateway, { visitor } from "./gateway/index.mjs";
export { Budget } from "./gateway/index.mjs";
const repo = "https://github.com/DivyanshGolyan/rui";
const redirects = new Map([
  ["/install", repo + "/releases/latest/download/install.sh"],
  ["/releases/latest", repo + "/releases/latest"],
]);
const noStore = { "Cache-Control": "no-store" };
const unavailable = () =>
  Response.json({ status: "restricted" }, { status: 403, headers: noStore });
function b64(bytes) {
  return btoa(String.fromCharCode(...new Uint8Array(bytes)))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/, "");
}
async function relay(req, env, url, local) {
  if (
    req.method !== "POST" ||
    req.headers.get("Origin") !== url.origin ||
    !env.RELAY_URL ||
    env.RELAY_SECRET?.length < 32 ||
    !env.RELAY_SECRET
  )
    return unavailable();
  const id = await visitor(req, env);
  if (!id) return unavailable();
  const target = new URL(env.RELAY_URL);
  if (
    target.protocol !== "wss:" &&
    !(local && target.protocol === "ws:" && target.hostname === "127.0.0.1")
  )
    return unavailable();
  const encode = (s) => new TextEncoder().encode(s);
  const key = await crypto.subtle.importKey(
    "raw",
    encode(env.RELAY_SECRET),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sign = async (s) =>
    b64(await crypto.subtle.sign("HMAC", key, encode(s)));
  const body = b64(
    encode(
      JSON.stringify({
        exp: Math.floor(Date.now() / 1000) + 3590,
        sub: await sign("visitor:" + id),
      }),
    ),
  );
  target.searchParams.set("grant", body + "." + (await sign(body)));
  return Response.json({ url: target.href }, { headers: noStore });
}
async function disk(req, env, key) {
  const range = req.headers.get("Range");
  if (range && !/^bytes=\d+-\d*$/.test(range))
    return new Response(null, { status: 416 });
  const obj = await env.IMAGES.get(key, { range: req.headers });
  if (!obj) return new Response(null, { status: 404 });
  const headers = new Headers({
    "Content-Type": "application/octet-stream",
    "Accept-Ranges": "bytes",
    ETag: obj.httpEtag,
    "Cache-Control": "public,max-age=31536000,immutable",
  });
  const { offset = 0, length = obj.size } = obj.range ?? {};
  headers.set("Content-Length", String(length));
  if (range)
    headers.set(
      "Content-Range",
      `bytes ${offset}-${offset + length - 1}/${obj.size}`,
    );
  return new Response(req.method === "HEAD" ? null : obj.body, {
    headers,
    status: range ? 206 : 200,
  });
}
export default {
  async fetch(req, env, ctx) {
    const url = new URL(req.url),
      path = url.pathname;
    const local =
      env.LOCAL_TRIAL === "1" &&
      ["127.0.0.1", "localhost"].includes(url.hostname);
    if (path.startsWith("/api/")) {
      if (!local) {
        if (!env.ELIGIBILITY) return unavailable();
        let decision;
        try {
          decision = await env.ELIGIBILITY.fetch(
            new Request(new URL("/eligible", url), {
              redirect: "manual",
              signal: AbortSignal.timeout(3000),
              headers: {
                Cookie: req.headers.get("Cookie") ?? "",
                "X-Country": req.cf?.country ?? "unknown",
              },
            }),
          );
        } catch {
          decision = null;
        }
        if (!decision || decision.status >= 500)
          return Response.json(
            { status: "offline" },
            { status: 503, headers: noStore },
          );
        if (!decision.ok) return unavailable();
      }
      if (path === "/api/network") return relay(req, env, url, local);
      const res = await gateway.fetch(req, env, ctx);
      if (!res) return new Response(null, { status: 404 });
      if (path === "/api/status" && res.ok && env.RELAY_URL && env.RELAY_SECRET)
        return Response.json(
          { ...(await res.json()), relay: true },
          { headers: noStore },
        );
      return res;
    }
    if (!["GET", "HEAD"].includes(req.method))
      return new Response(null, { status: 405 });
    if (redirects.has(path) || (path === "/" && env.HOMEPAGE !== "on"))
      return new Response(null, {
        status: 302,
        headers: { ...noStore, Location: redirects.get(path) ?? repo },
      });
    if (/^\/assets\/\d+\.\d+\.\d+\/debian\.erofs$/.test(path))
      return disk(req, env, path.slice("/assets/".length));
    const oauth = path === "/oauth/client.json";
    if (oauth) url.pathname = "/client.json";
    const res = await env.ASSETS.fetch(new Request(url, req));
    const headers = new Headers(res.headers);
    if (oauth) headers.set("Content-Type", "application/json");
    else {
      headers.set("Cross-Origin-Opener-Policy", "same-origin");
      headers.set("Cross-Origin-Embedder-Policy", "require-corp");
      headers.set("Referrer-Policy", "no-referrer");
      headers.set("X-Content-Type-Options", "nosniff");
      headers.set(
        "Content-Security-Policy",
        "default-src 'self'; script-src 'self' 'wasm-unsafe-eval' https://challenges.cloudflare.com; frame-src https://challenges.cloudflare.com; style-src 'self' 'unsafe-inline'; worker-src 'self' blob:; connect-src 'self' https://challenges.cloudflare.com" +
          (env.RELAY_URL ? " " + new URL(env.RELAY_URL).origin : "") +
          "; object-src 'none'; base-uri 'none'; frame-ancestors 'none'",
      );
    }
    headers.set(
      "Cache-Control",
      res.ok && path.startsWith("/assets/")
        ? "public,max-age=31536000,immutable"
        : "no-cache",
    );
    return new Response(res.body, { status: res.status, headers });
  },
};
