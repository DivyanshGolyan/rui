import { createHash } from "node:crypto";

export function contentDigest(value: string): Buffer {
	const hash = createHash("sha256");
	field(hash, "rui/content/v1");
	hash.update(value, "utf8");
	return hash.digest();
}

export function field(hash: ReturnType<typeof createHash>, value: string | Buffer): void {
	const bytes = typeof value === "string" ? Buffer.from(value, "utf8") : value;
	const length = Buffer.alloc(8);
	length.writeBigUInt64BE(BigInt(bytes.length));
	hash.update(length);
	hash.update(bytes);
}
