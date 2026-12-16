import { lifetime } from "./budget.mjs";
import { prepare, dispatch } from "./provider.mjs";
export { Budget } from "./budget.mjs";

const uuid =
  /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const ledger = (env) => env.BUDGET.getByName("sponsored");
const local = (url, env) =>
  env.LOCAL_TRIAL === "1" &&
  ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname);
const cookie = (isLocal) => (isLocal ? "rui-local" : "__Host-rui-trial");

async function digest(env, token) {
  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(env.TRIAL_SECRET),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const hash = await crypto.subtle.sign("HMAC", key, encoder.encode(token));
  return btoa(String.fromCharCode(...new Uint8Array(hash)));
}

export async function visitor(request, env) {
  if (!env.TRIAL_SECRET || !env.BUDGET) return null;
  const name = cookie(local(new URL(request.url), env));
  const token = request.headers
    .get("Cookie")
    ?.split(/;\s*/)
    .find((s) => s.startsWith(name + "="))
    ?.slice(name.length + 1);
  if (!uuid.test(token)) return null;
  const id = await digest(env, token);
  return (await ledger(env).known(id)) ? id : null;
}

async function challenge(provider, token, hostname, secret) {
  if (typeof token !== "string" || !token.length || token.length > 2048)
    return false;
  const check = await provider(
    "https://challenges.cloudflare.com/turnstile/v0/siteverify",
    {
      method: "POST",
      redirect: "manual",
      signal: AbortSignal.timeout(10000),
      body: new URLSearchParams({ secret, response: token }),
    },
  );
  if (!check.ok) throw Error("verification unavailable");
  const result = await check.json();
  return (
    result.success === true &&
    result.hostname === hostname &&
    result.action === "trial"
  );
}

async function json(request) {
  if (
    !/^application\/json(?:;|$)/i.test(request.headers.get("Content-Type")) ||
    !request.body
  )
    throw Error("json");
  const decoder = new TextDecoder("utf-8", { fatal: true });
  let body = "",
    size = 0;
  for await (const bytes of request.body) {
    size += bytes.length;
    if (size > 120000) throw Error("size");
    body += decoder.decode(bytes, { stream: true });
  }
  return JSON.parse(body + decoder.decode());
}

export async function route(request, env, ctx, provider) {
  const url = new URL(request.url);
  const path = url.pathname;
  if (!["/api/status", "/api/verify", "/api/responses"].includes(path))
    return null;
  const isLocal = local(url, env);
  const reply = (status, code = 200, headers = {}) =>
    Response.json(
      {
        status,
        siteKey:
          status === "verify" && !isLocal ? env.TURNSTILE_SITE_KEY : undefined,
      },
      { status: code, headers: { "Cache-Control": "no-store", ...headers } },
    );
  const offline = () => reply("offline", 503);
  try {
    const get = path === "/api/status";
    if (request.method !== (get ? "GET" : "POST")) return reply("offline", 405);
    if (
      (!get || request.headers.has("Origin")) &&
      request.headers.get("Origin") !== url.origin
    )
      return reply("offline", 403);
    if (
      !env.TRIAL_SECRET ||
      !env.MUSE_API_KEY ||
      !env.BUDGET ||
      (!isLocal &&
        (url.protocol !== "https:" ||
          !env.TURNSTILE_SITE_KEY ||
          !env.TURNSTILE_SECRET))
    )
      return offline();
    const budget = ledger(env);
    const id = await visitor(request, env);
    if (get) return reply(await budget.read(id ?? ""));
    if (path === "/api/verify") {
      if (id) return reply(await budget.read(id));
      const { token } = await json(request);
      if (
        !isLocal &&
        !(await challenge(provider, token, url.hostname, env.TURNSTILE_SECRET))
      )
        return reply("verify", 403);
      const value = crypto.randomUUID();
      const enrolled = await digest(env, value);
      await budget.enroll(enrolled);
      return reply(await budget.read(enrolled), 200, {
        "Set-Cookie": `${cookie(isLocal)}=${value}; Path=/; Max-Age=${lifetime}; HttpOnly; SameSite=Strict${isLocal ? "" : "; Secure"}`,
      });
    }
    if (!id) return reply("verify", 403);
    const key = request.headers.get("X-Trial-Request");
    if (!uuid.test(key)) return reply("offline", 400);
    const prepared = prepare(await json(request));
    const result = await budget.begin(id, key, prepared.inputLimit);
    if (result.status !== "ready")
      return reply(result.status, result.status === "verify" ? 403 : 429);
    return (
      (await dispatch(
        provider,
        env.MUSE_API_KEY,
        budget,
        id,
        key,
        prepared,
        result.output,
        ctx,
      )) ?? offline()
    );
  } catch {
    return offline();
  }
}

export default {
  fetch(request, env, ctx) {
    return route(request, env, ctx, fetch);
  },
};
