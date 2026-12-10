import assert from "node:assert/strict";
import { test } from "node:test";
import { strayDocs } from "../scripts/check-api-docs.mjs";

const cases: [string, string, number[]][] = [
	["exported function", "/** Greets. */\nexport function hi() {}\n", []],
	["private function", "/** Greets. */\nfunction hi() {}\n", [1]],
	["exported class member", "export class A {\n  /** Doc. */\n  m() {}\n}\n", []],
	["unexported class member", "class A {\n  /** Doc. */\n  m() {}\n}\n", [2]],
	["doc inside a function body", "export function f() {\n  /** Inner. */\n  const x = 1;\n  return x;\n}\n", [2]],
	["exported type member", "export type T = {\n  /** Outer. */\n  a: { /** Nested. */ b: 1 };\n};\n", []],
	["generic constraint", "export type Box<T extends { /** C. */ x: number }> = { /** Value. */ value: T };\n", []],
	["annotated const", "export const config: Wrapper<{ x: number }> = {\n  /** Doc. */\n  x: 1,\n};\n", []],
	["comparison initializer", "export const config = 1 < 2 ? {\n  /** Doc. */\n  value: 1,\n} : {};\n", []],
	["generic call", "export const config = enabled<{ x: `a${string}` }>() ? {\n  /** Doc. */\n  x: 1,\n} : {};\n", []],
	["interface heritage", "export interface I extends J<{ a: 1 }> {\n  /** Doc. */\n  m: 1;\n}\n", []],
	["arrow body", "export const f = <T,>(x: T) => {\n  /** Inner. */\n  return x;\n};\n", [2]],
	["floating doc", "const a = 1;\n/** Floating. */\n\n", [2]],
	["plain block comment", "/* plain */\nfunction f() {}\n", []],
	["empty block", "/**/ const x = 1;\n", []],
	["expression-bodied arrow", "export const f = () => (/** Internal. */ 1);\n", [1]],
	["call argument", "export const n = Math.max(/** Internal. */ 1, 2);\n", [1]],
	["object in a call argument", "export const n = make({\n  /** Internal. */\n  a: 1,\n});\n", [2]],
	["object as const", "export const o = {\n  /** Doc. */\n  a: 1,\n} as const;\n", []],
	["class expression member", "export const A = class {\n  /** Method. */\n  m() {}\n};\n", []],
	["class expression method body", "export const A = class {\n  m() {\n    /** Inner. */\n    return 1;\n  }\n};\n", [3]],
	["angle-bracket assertion", "export const o = <{ x: number }>{\n  /** Value. */\n  x: 1,\n};\n", []],
	["non-null assertion", "export const o = {\n  /** Value. */\n  x: 1,\n}!;\n", []],
	["private object in an exported namespace", "export namespace N {\n  const internal = {\n    /** Internal. */\n    x: 1,\n  };\n}\n", [3]],
	["exported member of an exported namespace", "export namespace N {\n  /** Public. */\n  export const v = 1;\n}\n", []],
	["private nested namespace", "export namespace N {\n  namespace M {\n    /** Hidden. */\n    export const v = 1;\n  }\n}\n", [3]],
	["exported nested namespace type member", "export namespace N {\n  export namespace M {\n    export type T = {\n      /** Field. */\n      a: 1;\n    };\n  }\n}\n", []],
	["arrow return type member", "export const f = (): { /** Value. */ x: number } => ({ x: 1 });\n", []],
	["arrow parameter type member", "export const f = (o: { /** Field. */ x: number }) => o.x;\n", []],
	["function expression signature", "export const f = function <T extends { /** C. */ x: 1 }>(t: T): T {\n  /** Inner. */\n  return t;\n};\n", [2]],
	["arrow expression body object", "export const f = () => ({\n  /** Internal. */\n  x: 1,\n});\n", [2]],
	["ambient namespace member", "export declare namespace N {\n  /** Doc. */\n  const x: number;\n}\n", []],
	["ambient nested namespace member", "export declare namespace N {\n  namespace M {\n    /** Doc. */\n    const x: number;\n  }\n}\n", []],
	["exported class method body", "export class A {\n  m() {\n    /** Inner. */\n    return 1;\n  }\n}\n", [3]],
	["dangling doc before a closing brace", "export type T = {\n  a: 1;\n  /** Dangling. */\n};\n", [3]],
	["doc on a type, not a member", "export type T = /** Odd. */ string;\n", [1]],
	["constraint note outside the API", "/** Linux: the kernel orders it. */\nconst x = 1;\n", [1]],
	["template before an exported member", "export const t = `a${1}b`;\nexport const o = {\n  /** Doc. */\n  x: 1,\n};\n", []],
	["regex before a stray doc", "const r = /}/;\n/** Stray. */\nconst s = 1;\n", [2]],
	["doc before a closing brace in a body", "export function f() {\n  return 1;\n  /** Trailing. */\n}\n", [3]],
];

for (const [name, source, lines] of cases) {
	test(`API docs: ${name}`, () => assert.deepEqual(strayDocs("case.ts", source), lines));
}
