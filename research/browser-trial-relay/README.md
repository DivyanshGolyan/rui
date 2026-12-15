# Internet access after the sponsored trial

The guest can keep using the internet after the sponsored model refuses a request. A separate relay outage can interrupt network commands without blocking the local terminal. This experiment used the unmodified Rui 0.163.1 binary in Chrome on macOS, a local quota fixture and a loopback Wisp test server. No real provider, production relay or paid account participated.

## Observations

- [After quota](after-quota.txt), the TUI showed `Out of quota` with Settings and retry instructions. The Debian guest fetched and unpacked an npm tarball with curl, reached the Rui repository, installed Git 2.47.3 through APT and cloned the public octocat/Hello-World repository over HTTPS. The stock guest lacked Git. The Git install including APT metadata moved about 29 MB of TCP payload in this sample. This was not a full `npm install` test.
- Simulated Wisp throttling produced a connection reset in curl. The next command succeeded when capacity returned. A disconnected relay caused a connection failure. The terminal still accepted text, Bash wrote a file, and the guest sync succeeded. A later download worked in the same VM.
- [Offline boot](offline.txt) reached the preloaded conversation. The loopback model fixture could still refuse a request. The saved file and Session survived reopening with the relay restored. A real external provider would need its own working transport.
- [An idle check](idle.txt) observed connection attempts to `models.dev` and `ruicode.com` before typing. The test relay refused them. The separate local model fixture saw no inference POST during four seconds of observation after the terminal opened. This is not a guarantee about future releases or a full traffic inventory.

## Proposed launch policy for discussion

Include Git and CA certificates in the guest image. Give the page a relay status independent of terminal output so it can distinguish congestion from a broken destination.

Use a dedicated Wisp service isolated from the model gateway and deployment infrastructure. Keep the sponsored connection independent of public relay capacity. Serve the page and disk assets independently of both services. Use a short-lived, renewable browser grant for the relay. A depleted trial does not invalidate that grant. Never use copied Rui Session IDs as browser identities.

Start with outbound TCP to public destinations on ports 80 and 443. Allow arbitrary public hostnames within that boundary. Prefer HTTPS for Git and package sources. Exclude private networks, infrastructure endpoints, inbound connections and UDP. Apply restrictions at the service. A visitor controls the guest and the browser. Run the relay without access to internal services, provider credentials or deployment credentials.

Proposed initial guardrails are eight live streams per browser, 250 MiB combined transfer per browser per rolling 24 hours and a 10 GiB daily shared ceiling. These are adjustable product choices. They have not been capacity-tested. Enforce a global cap independently of anonymous identification. Test both ordinary package installs and large clones before launch. Treat shared IPs as a risk signal only. Keep short-lived aggregate byte and connection counts. Avoid retaining destination histories, payloads, prompts or full IPs in routine logs. Disclose that the relay sees destinations and that plain HTTP exposes content. The model gateway necessarily handles the content sent for inference.

On congestion, reject new streams first and show a brief internet status beside the terminal. Keep the shell and files usable. Allow retry after capacity returns. A bandwidth ceiling must also stop transfers at the limit. Do not replay guest writes automatically. Model allowance, relay capacity and global sponsor capacity need distinct statuses.

## Reproduce locally

Use a fresh scratch copy of the [two-visitor fixture](https://github.com/DivyanshGolyan/rui/tree/a6169364a4d9ffdd7958bdb55b7c9b44dfb792f0/research/browser-trial-resume). Follow its instructions through `node build.cjs`, then stop that server. Copy the five source files from this directory into the scratch directory. The commands below assume Chrome at the default macOS path. Only serve the scratch directory.

```sh
npm install puppeteer-core@26.2.0 ws@8.23.2
zig cc -target aarch64-linux-musl -Os -s exhausted.c -o exhausted
sed 's/18496/18501/' logged.py > serve.py
sed 's|worker: true,|worker: true, net:{kind:"net",backend:{kind:"wisp",servers:"ws://127.0.0.1:18502/wisp/"}},log:s=>console.log(s),|;s|data("/fixture")|data("/exhausted")|' index.html > network.html
python3 serve.py
```

Run `node experiment.cjs`, `node offline.cjs` and `node idle.cjs` in another shell in the same scratch directory. Stop the local server afterwards. Only the idle probe logs destination attempts. It sends no keyboard input. `fixed.cjs` is a disposable fixture restricted to three HTTPS hosts. It has no production authentication, billing, policy engine or traffic isolation. Do not expose it as a service.
