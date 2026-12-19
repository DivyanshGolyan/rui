import { configured, queued } from "./mutation-reply.ts";
import assert from "node:assert/strict";
import { test } from "node:test";
import { Session, Sessions, type Link } from "../src/sessions.ts";

for (const delayed of [false, true]) {
	test(`Session writes keep their own keys and configuration with a ${delayed ? "delayed" : "ready"} Host`, async () => {
		const requests: unknown[] = [];
		const link: Link = { async exchange(_path, build) {
			if (delayed) await Promise.resolve();
			const { store, version, ...request } = JSON.parse(build("/ready"));
			assert.equal(store, "/ready");
			requests.push(request);
			return Buffer.from(JSON.stringify(request.kind === "message" ? queued(request.session, request.text.value) : configured(request.session, "k7m2qx")));
		} };
		const session = new Session(link, "k7m2qx");
		const options = { idempotencyKey: "first" };
		const schema = { properties: { value: { type: "string" } } };
		const fields = {
			tools: ["b", "a", "b"], label: "original", effort: null, metadata: { tag: "original" },
			outputSchema: schema, appTools: [{ name: "read", description: "Read", inputSchema: schema }],
		};
		const create = { preset: "standard", ...fields };
		const first = session.send("A", options);
		options.idempotencyKey = "create";
		const created = new Sessions(link).create(create, options);
		const updated = session.update(fields, { ...options, key: "update" });
		options.idempotencyKey = "second";
		create.preset = fields.label = fields.metadata.tag = "changed";
		fields.tools.push("c");
		schema.properties.value.type = "number";
		await Promise.all([first, created, updated, session.send("B", options)]);

		const original = { properties: { value: { type: "string" } } };
		const configuration = {
			tools: ["a", "b"], label: "original", effort: null, metadata: { tag: "original" },
			outputSchema: original, appTools: [{ name: "read", description: "Read", input_schema: original }],
		};
		assert.deepEqual(requests, [
			{ kind: "message", session: session.id, key: "first", text: { state: "value", value: "A" } },
			{ kind: "configure", session: "", key: "create", preset: "standard", configuration },
			{ kind: "configure", session: session.id, key: "update", configuration },
			{ kind: "message", session: session.id, key: "second", text: { state: "value", value: "B" } },
		]);
	});
}
