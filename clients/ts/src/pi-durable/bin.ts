#!/usr/bin/env node

import { main } from "./cli.ts";

process.exitCode = await main(process.argv.slice(2)).catch((error: unknown) => {
	process.stderr.write(`${error instanceof Error ? error.stack ?? error.message : String(error)}\n`);
	return 1;
});
