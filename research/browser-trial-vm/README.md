# Rui in a browser worker

The [released ARM64 binary](https://github.com/DivyanshGolyan/rui/releases/tag/v0.163.1) completed a two-request tool turn unchanged in both desktop engines. Proceed to the independent seeded Session experiment. Revisit warm download volume before setting a homepage performance budget.

![Chrome terminal after the verified edit](proof.png)

## Observations

One cold navigation and one repeat navigation per engine on one M1 Pro Mac running macOS 26.7.3. All four visits booted a new VM. The server ran on loopback with uncompressed HTTP range responses, one-hour asset caching and uncached HTML. The numbers describe this setup only. The homepage will also need source and Session data.

| Desktop engine | Visit | First rendered input | Body bytes served by input check | Body bytes through verification | Three key renders, ms |
|---|---|---:|---:|---:|---|
| Headless Chrome 158 | [Cold](cold.txt) | 2.210 s | 52,195,659 | 52,719,947 | 32, 27, 24 |
| Headless Chrome 158 | [Repeat](warm.txt) | 2.018 s | 27,265,798 | 27,790,086 | 36, 21, 23 |
| Playwright WebKit 27.2 | [Cold](webkit.txt) | 2.296 s | 51,933,515 | 52,719,947 | 22, 19, 16 |
| Playwright WebKit 27.2 | [Repeat](webkit.txt) | 1.943 s | 47,332,761 | 50,740,633 | 8, 9, 8 |

The page sent E directly to the PTY when xterm first rendered the empty composer. Navigation to the render containing E measures readiness. Three subsequent browser key events typed d, i and t. Latencies measure xterm onKey to a changed onRender callback containing the key. These are small samples, excluding physical keyboard and display delay. The server counted completed response body bytes at the automation check and after verification, including background reads. About 27.3 MB of the repeat Chrome startup came from the Debian image. These timings exclude real network latency and inference.

Guest `free -m` reported 54–55 MiB used at input and about 59 MiB after the turn. The two Rui processes reported roughly 14 and 17 MiB resident at input. Guest counters exclude browser and emulator overhead and shared pages can overlap. No whole-browser peak measurement.

## Reproduction conditions

1. Verify the Linux ARM64 release archive against its installer and Debian 13.7 against [Unkernel’s release manifest](https://github.com/pithings/unkernel/releases/tag/v0.3.0-261211-8c60aa6). SHA-256 values were `efd1f79608298d2ccd54e095701ea09a3e72b76cd54488acac398af80aae2e74` and `15c80aff5089bf6cbcd82964bcecafa1bea5086aa526170bcbd4974b947cdf78` respectively.
2. Serve a cross-origin isolated page. Boot `unkernel@0.3.0-261211-8c60aa6` with `worker: true`, 1024 MiB, one CPU, the Debian URL, no data disk and no external guest network. Stream the compressed release into guest tar. Confirm `uname -m` and `rui --version` report aarch64 and 0.163.1 at 285f9b6.
3. Use a private Store (0700, initial attempt with default mkdir permissions was rejected). Configure gateway for Open Responses with a credential-free loopback fixture on port 42069 and model-a. Start `./bin/rui --connection gateway --model model-a` on a 100 by 28 PTY connected to xterm.js 6.0.0 with `TERM=xterm-256color`. The fixture served the model list and Responses events over HTTP/1.1 after a client HTTP/2 probe. Rui warned about estimated limits for the fixture model.
4. Start with `sample.txt` containing `before`. Submit `Edit sample.txt`. The deterministic fixture returned a Bash tool call for `echo after > sample.txt && grep -qx after sample.txt && echo verified-$((700+39))`. It emitted the final message only upon receiving `function_call_output` and `verified-739` on the follow-up request. Independently read `after` from the guest file, inspected the two POSTs and checked the final message on screen.

Firefox 162.0.1 failed to launch locally before loading the page. No Firefox compatibility inference. No retail Safari, mobile, other hardware, real provider, relay, Ghostty, persistence or release upgrade test. The fixture only establishes the browser runtime path. The screenshot shows diagnostic output outside the terminal.
