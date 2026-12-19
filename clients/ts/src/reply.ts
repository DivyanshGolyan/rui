import { RuiRequestError } from "./errors.ts";

export function invalid(): never {
	throw new RuiRequestError("invocation_error", "invalid_response");
}

export function record(value: unknown): Record<string, unknown> {
	if (typeof value !== "object" || value === null || Array.isArray(value)) invalid();
	return value as Record<string, unknown>;
}

export function decimal(value: unknown): string {
	if (typeof value !== "string" || !/^(0|[1-9][0-9]{0,19})$/u.test(value) ||
		(value.length === 20 && value > "18446744073709551615")) invalid();
	return value;
}
