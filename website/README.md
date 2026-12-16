# Rui browser trial

The page starts the released Linux ARM64 Rui and its Host in an Unkernel worker. The terminal uses a PTY. A separate guest loopback adapter carries Responses requests over binary pipes. Only the Worker knows the provider key. The terminal and guest disk stay in the browser, but prompts, history and tool results go to the provider on sponsored requests.

## Build a local candidate

Use a checkout with release tags, Node 24.20+, the repository Zig, Git, Docker with Linux ARM64 support, `curl`, `shasum` and Chrome. From `website/`:

```sh
npm ci
npm --prefix relay ci
release/prepare.sh 0.163.1 "$PWD/inputs"
npm run build -- 0.163.1 "$PWD/inputs"
npm run preview
```

The example is the tested release, not a moving alias. `RUI_SEED_IMAGE` can select a local Linux ARM64 Python 3.12 image with tar and glibc. `RUI_DEBIAN_IMAGE` can select an already downloaded image. Its pinned hash is still checked. The preview uses local Wrangler storage and loopback only. It does not require a Cloudflare account. Do not expose the preview port or use `LOCAL_TRIAL` on a public service.

Open `http://127.0.0.1:18779/`. The model is offline unless you supply `MUSE_API_KEY` in the preview process environment. Set a stable random `TRIAL_SECRET` for local accounting across preview process restarts. Otherwise the preview generates a new signing key at startup. Never put either value in a public asset or VM config. With live inference enabled, submissions spend money. The initial exchange uses a reviewed scripted answer and real Bash reads, not a call on page load.

## Verify

With the preview running, use `npm run browser` and `npm run browser -- --mobile`. These use a separate Chrome context, fixture responses, and an actual guest file edit. They check the root, install and OAuth routes, disk lock, hash-verified boot, persistence after reload, and draft resizing. The test adds a guest readback function only to the reloaded test page. For a paid turn against the configured provider instead, use `npm run browser -- --live` with approval. To include a registry download with a simulated exhausted-page status add `--network` to the live check and start the [optional relay](relay/README.md). Set `RELAY_ORIGIN=http://127.0.0.1:18779` on the relay, `RELAY_URL=ws://127.0.0.1:18782/wisp/` on the preview and the same independent `RELAY_SECRET` on both. Never log WebSocket query strings.

Offline checks: `npm test`, `sh gateway/test/run.sh` and `npm --prefix relay test`. Gateway tests use temporary persistent storage, a separate Worker entry point and simulated provider, time and verification responses. Test endpoints are not part of `worker.mjs`.

## Candidate and rollback

The release workflow prepares a candidate, not a deployment. It checks the binary digest, exact release commit and version, archives only tracked release source, seeds a private Store without network access and verifies a second clean restore. The `dist/` tree goes to Workers Assets. `disk/<version>/debian.erofs` belongs in `IMAGES` under `<version>/debian.erofs`. Preserve previous `/assets/<version>/` files and disk objects for returning profiles. Never replace the bytes at an immutable URL. Check SDK compatibility before changing the kernel. Keep the same HTTPS origin. Do not clear visitor storage or re-seed initialized disks. A successful turn flush is stronger evidence than page unload, which can interrupt a write. Wait for “Saved locally”.

Keep `HOMEPAGE` off until review. Turning it off restores the root redirect without touching browser disks. It does not interrupt existing sessions. Remove the model binding to stop new sponsored calls; remove the relay configuration to stop issuing new grants. Existing relay grants last up to an hour. The relay is independent of the visitor's remaining credit. A reload gets a new grant. The installer and release redirects and the OAuth JSON must work in both modes. Preserve unrelated routes on the existing domain.

## Before enabling a public trial

- Configure `MUSE_API_KEY`, a stable high-entropy `TRIAL_SECRET`, `TURNSTILE_SITE_KEY` and `TURNSTILE_SECRET` outside assets. The challenge action is `trial`. Production `/api/` requests fail closed without an `ELIGIBILITY` service binding. That service must enforce the reviewed downstream policy and return 2xx only for eligible requests. No access policy or production credentials are included. Validate the hosted challenge under cross-origin isolation and verify the cookie, country and privacy policy.
- Use server-side abuse controls in addition to verification. Recognition uses a first-party cookie and keyed digest, not a durable human identity. Clearing site data or cookie expiry can create another visitor. The ledger holds a remaining allowance while active and five minutes after settlement. It records attempt IDs, accounting and expiry, not chat bodies. Unknown bills keep the estimated maximum. A retry must reuse the same request ID to be deduplicated. Confirm the tariff, bound and actual invoice before public spending. Use a provider-side hard spending limit as a backstop. Prepayment is not a verified guarantee of the provider's invoice.
- Confirm relay permission and operator coverage, configure its origin and secret, and review the host policy before provisioning. Only three package/source hosts are enabled. Personal providers are not routed through the sponsored API. Install locally for unrestricted use. Use HTTPS sources in the guest.
- Check redistribution obligations, corresponding sources, `notices.txt`, release artifacts, the opening conversation, mobile hardware, storage failures and restore on an isolated staging origin. Do not publish an automatic candidate without reviewing its contents.
