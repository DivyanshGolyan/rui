# Optional VM download relay

Run separately from the website with Node 22 or newer. Leave the gateway relay configuration unset to keep guest networking disabled.

Run `npm ci` and `npm test` here. Tests use a WebSocket listener on 127.0.0.1 port 18782, Node TLS ClientHello messages, fixture DNS and an in-memory upstream. They make no external requests.

For `npm start`, supply `RELAY_SECRET` as a high-entropy string of at least 32 bytes shared only with the gateway. Set `RELAY_ORIGIN` to the exact browser origin without a trailing slash. HTTPS is required except for HTTP on localhost or 127.0.0.1. The listener binds to 127.0.0.1 on `PORT` (default 18782). Forward `/wisp/` through a TLS reverse proxy that supports WebSocket upgrades, preserves Origin and limits handshake rates. Restrict outbound routing to public networks at the host firewall too.

## Grant privacy

Use `wss://<relay>/wisp/?grant=<body>.<signature>`. The body is unpadded base64url of UTF-8 JSON with integer `exp` in epoch seconds and random opaque `sub` (1–256 base64url characters). The signature is unpadded base64url of HMAC-SHA256 over the encoded body with the UTF-8 secret. The gateway should issue grants only to approved visitors. Remaining lifetime must be at most one hour. Expiry disconnects active clients. Refresh the grant before reconnecting after expiry.

Treat the entire URL as a bearer credential. Origin can be forged by non-browser clients. A leaked grant permits reconnects until expiry. Disable query logging on every proxy and redact URLs from browser diagnostics, telemetry and error reports. The unkernel network logger can include the full WebSocket URL on success or failure. The relay does not log requests.

## Network policy

Only Wisp TCP 443 streams to `github.com`, `registry.npmjs.org` and `deb.debian.org` are accepted. Use HTTPS Debian sources. The first TLS record must contain one complete ClientHello with matching SNI. It may span Wisp packets. All DNS A answers must be public and the relay dials the first checked IPv4 address directly. Other hosts, including redirect targets outside this list, require a separate policy decision.

The guest verifies TLS certificates. Encrypted HTTP methods, paths, repository permissions and content remain invisible to the relay. Approved hosts can receive uploads. Use an application-level fetch service if read-only enforcement is required.

Each process admits 32 simultaneous clients, one per subject, with 64 outstanding DNS requests. Allow 32 concurrent streams per connection. Bound bursts to 128 opening attempts and 20,000 incoming frames per ten seconds. There is no fixed transfer allowance. Reconnects reset these local bounds. Streams have ten seconds to connect and a 30-second socket idle timeout. Each stream accepts eight pending writes of up to 64 KiB each. Slow WebSocket readers pause upstream reads above 512 KiB queued and resume below 128 KiB. A queue above 2 MiB triggers disconnection. Wisp close reasons include 72 for policy refusal, 73 for overload and 66 for upstream failure.
