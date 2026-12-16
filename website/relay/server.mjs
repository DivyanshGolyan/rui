import { relay } from "./relay.mjs";

const { RELAY_ORIGIN: origin, RELAY_SECRET: secret, PORT } = process.env;
relay({ origin, secret, port: PORT ? Number(PORT) : undefined });
