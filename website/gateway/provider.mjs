import { charge } from "./budget.mjs";

const model = "muse-ember-1.1";
const string = (x) => typeof x === "string";

function text(parts, type) {
  if (!Array.isArray(parts) || parts.length > 32) throw Error("content");
  return parts.map((p) => {
    if (p.type !== type || !string(p.text)) throw Error("text");
    return { type, text: p.text };
  });
}

function replay(item) {
  const { type, role, call_id, output, name, content } = item;
  if (!type && ["user", "developer"].includes(role))
    return { role, content: text(content, "input_text") };
  const prior = { type };
  if (string(item.id)) prior.id = item.id;
  if (item.status === "completed") prior.status = "completed";
  if (type === "message" && role === "assistant")
    return { ...prior, role, content: text(content, "output_text") };
  if (type === "reasoning") {
    if (content) prior.content = text(content, "reasoning_text");
    if (item.summary) prior.summary = text(item.summary, "summary_text");
    if (string(item.encrypted_content))
      prior.encrypted_content = item.encrypted_content;
    return prior;
  }
  if (
    type === "function_call" &&
    string(name) &&
    string(call_id) &&
    string(item.arguments)
  ) {
    return { ...prior, name, call_id, arguments: item.arguments };
  }
  if (type === "function_call_output" && string(call_id) && string(output))
    return { type, call_id, output };
  throw Error("input");
}

export function prepare(body) {
  const { input, instructions, tools } = body;
  if (
    ![model, "preview"].includes(body.model) ||
    body.stream !== true ||
    body.reasoning?.effort !== "low" ||
    body.prompt_cache_key !== "rui" ||
    !Array.isArray(input) ||
    !input.length ||
    input.length > 256 ||
    (instructions !== undefined && !string(instructions))
  )
    throw Error("request");
  const bash = tools.find((t) => t.name === "bash" && t.type === "function");
  if (!bash || !string(bash.description)) throw Error("tool");
  const request = {
    model,
    instructions,
    input: input.map(replay),
    reasoning: { effort: "low" },
    stream: true,
    store: false,
    parallel_tool_calls: true,
    prompt_cache_key: "rui",
    include: ["reasoning.encrypted_content"],
    tools: [
      {
        type: "function",
        name: "bash",
        description: bash.description,
        strict: false,
        parameters: {
          type: "object",
          properties: {
            cmd: { type: "string" },
            description: { type: "string" },
            stdin: { type: "string" },
            timeout_ms: { type: "integer" },
          },
          required: ["cmd"],
          additionalProperties: false,
        },
      },
    ],
  };
  // Budget every serialized byte as uncached, plus template and item framing.
  const bytes = new TextEncoder().encode(JSON.stringify(request)).length;
  return { request, inputLimit: bytes + 4096 + 64 * input.length };
}

async function readCost(stream, inputLimit, outputLimit) {
  const decoder = new TextDecoder();
  let line = "",
    size = 0,
    cost = null;
  for await (const chunk of stream) {
    size += chunk.length;
    if (size > 4_000_000) throw Error("stream");
    const lines = (line + decoder.decode(chunk, { stream: true })).split("\n");
    line = lines.pop();
    for (const part of lines) {
      if (!part.startsWith("data:")) continue;
      const data = part.slice(5).trim();
      if (data === "[DONE]") continue;
      const event = JSON.parse(data);
      if (!["response.completed", "response.incomplete"].includes(event.type))
        continue;
      const usage = event.response.usage;
      if (
        cost !== null ||
        usage.input_tokens > inputLimit ||
        usage.output_tokens > outputLimit
      )
        throw Error("usage");
      cost = charge(usage);
    }
  }
  return cost;
}

export async function dispatch(
  provider,
  key,
  budget,
  id,
  uuid,
  prepared,
  output,
  ctx,
) {
  const { request, inputLimit } = prepared;
  const settle = (cost) => budget.settle(id, uuid, cost);
  let response;
  try {
    response = await provider("https://api.meta.ai/v1/responses", {
      method: "POST",
      redirect: "manual",
      signal: AbortSignal.timeout(90000),
      headers: {
        Authorization: `Bearer ${key}`,
        "Content-Type": "application/json",
        Accept: "text/event-stream",
      },
      body: JSON.stringify({ ...request, max_output_tokens: output }),
    });
    if (
      !response.ok ||
      !response.body ||
      !response.headers.get("Content-Type")?.startsWith("text/event-stream")
    ) {
      await response.body?.cancel();
      await settle([400, 401, 403, 429].includes(response.status) ? 0 : null);
      return null;
    }
  } catch {
    await settle(null);
    return null;
  }
  const [client, accounting] = response.body.tee();
  const done = readCost(accounting, inputLimit, output)
    .catch(() => null)
    .then(settle);
  ctx.waitUntil(done);
  const reader = client.getReader();
  return new Response(
    new ReadableStream({
      async pull(controller) {
        const next = await reader.read();
        if (!next.done) return controller.enqueue(next.value);
        await done;
        controller.close();
      },
      cancel(reason) {
        return reader.cancel(reason);
      },
    }),
    {
      headers: {
        "Content-Type": "text/event-stream",
        "Cache-Control": "no-store",
      },
    },
  );
}
