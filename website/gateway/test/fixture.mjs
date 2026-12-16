import worker from "../../worker.mjs";
import { Budget, route, visitor } from "../index.mjs";

export class Fixture extends Budget {
  now() {
    return this.time ?? super.now();
  }
  apply({ time, op, args }) {
    this.time = time;
    try {
      if (op === "snapshot")
        return this.sql.exec("SELECT * FROM bill ORDER BY day").toArray();
      if (op === "credit")
        return this.sql
          .exec("SELECT credit FROM visitor WHERE id=?", args[0])
          .one().credit;
      if (op === "seed") {
        this.sql.exec(
          "UPDATE visitor SET credit=? WHERE id=?",
          args[1],
          args[0],
        );
        this.sql.exec(
          "INSERT INTO bill VALUES(?,?)",
          Math.floor(time / 86400),
          args[2],
        );
        return true;
      }
      if (!["begin", "settle", "read", "enroll"].includes(op))
        throw Error("operation");
      return this[op](...args) ?? true;
    } finally {
      this.time = undefined;
    }
  }
}

async function fake(url, options) {
  if (url === "https://challenges.cloudflare.com/turnstile/v0/siteverify") {
    const token = options.body.get("response");
    return Response.json({
      success: token !== "fail",
      action: token === "action" ? "wrong" : "trial",
      hostname: token === "host" ? "wrong" : "example.org",
    });
  }
  const req = JSON.parse(options.body);
  if (
    url !== "https://api.meta.ai/v1/responses" ||
    options.redirect !== "manual" ||
    options.headers.Authorization !== "Bearer fake" ||
    req.model !== "muse-ember-1.1" ||
    req.max_output_tokens !== 2048 ||
    req.tools.length !== 1 ||
    req.tools[0].name !== "bash" ||
    req.background ||
    req.store
  )
    throw Error("unexpected request");
  const mode = req.input[0].content[0].text;
  if (mode === "reject") return new Response("hidden", { status: 429 });
  const usage = {
    input_tokens: 200,
    input_tokens_details: { cached_tokens: 100 },
    output_tokens: 20,
  };
  const data =
    "data: " +
    JSON.stringify({ type: "response.completed", response: { usage } }) +
    "\n\n";
  const encode = (s) => new TextEncoder().encode(s);
  return new Response(
    new ReadableStream({
      async start(controller) {
        controller.enqueue(encode("data: {}\n\n"));
        await new Promise((resolve) => setTimeout(resolve, 100));
        if (mode !== "lost") {
          controller.enqueue(encode(data.slice(0, 12)));
          controller.enqueue(encode(data.slice(12)));
        }
        controller.close();
      },
    }),
    { headers: { "Content-Type": "text/event-stream" } },
  );
}

export default {
  async fetch(request, { BUDGET }, ctx) {
    const url = new URL(request.url);
    if (url.hostname !== "127.0.0.1")
      return new Response(null, { status: 403 });
    if (url.pathname === "/") return new Response("fixture");
    if (url.pathname === "/ledger")
      return Response.json(
        await BUDGET.getByName("race").apply(await request.json()),
      );
    const env = {
      BUDGET,
      LOCAL_TRIAL: "1",
      TRIAL_SECRET: "test",
      MUSE_API_KEY: "fake",
      TURNSTILE_SECRET: "test",
      TURNSTILE_SITE_KEY: "public",
    };
    const policy = url.searchParams.get("policy");
    if (policy) {
      if (policy !== "missing")
        env.ELIGIBILITY = {
          async fetch(check) {
            if (policy === "outage") throw Error("offline");
            if (new URL(check.url).pathname !== "/eligible" || check.body)
              throw Error("unexpected eligibility request");
            return new Response(null, { status: Number(policy) });
          },
        };
      return worker.fetch(
        new Request("https://example.org" + url.pathname, request),
        env,
        ctx,
      );
    }
    if (url.search === "?remote")
      request = new Request("https://example.org" + url.pathname, request);
    if (url.pathname === "/credit")
      return Response.json(
        await BUDGET.getByName("sponsored").apply({
          op: "credit",
          args: [await visitor(request, env)],
        }),
      );
    return (
      (await route(request, env, ctx, fake)) ??
      new Response(null, { status: 404 })
    );
  },
};
