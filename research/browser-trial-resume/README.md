# Two visitors can continue one introductory Session

Rui 0.163.1 resumed the same stopped Store in two isolated Chrome 159 contexts on one origin. Each guest ran its own Host. Both kept the original Session ID. Never use that shared ID as a visitor or billing identity.

The [amber visitor](opfs-amber-reload.png) and [blue visitor](opfs-blue-reload.png) sent different messages concurrently. Each guest used Bash to append its own word to `README.md`. Both first requests replayed the introductory tool result and invitation. Each visitor saw only their own follow-up. The local fixture logged zero inference POSTs during startup and the 900 ms observation after each resume. Each follow-up produced two POSTs. No live provider or billing service participated.

## What survived

| Navigation | OPFS | IndexedDB |
|---|---|---|
| Pause Host, await `vm.sync()`, reload | Passed | Passed |
| Leave Host running, await `vm.sync()`, reload | Passed | Passed |
| Navigate immediately after reading back the edit without a sync | Lost the last line | Lost the last line |

In the unsynced test the blue visitor saw the completed answer after reopening. The last five bytes of `README.md` were zero instead of `blue` followed by a newline. The independent guest read before navigation had succeeded. Reproduce this timing-sensitive case with `abrupt`. A successful run cannot establish crash durability. Do not promise that a completed answer means the edit has reached disk.

A changed starter archive applied only to fresh storage. Returning visitors kept the earlier Session and edits. Clearing only the disposable blue context's site data caused the replacement Session to load. This experiment changed the seed. The binary, source and Debian version stayed fixed. Binary migrations, simultaneous tabs sharing one disk, quota failures and other engines remain untested.

## What the seed contains

The guest received a Git archive of the stable revision and the public Linux binary. The fixture provided a scripted invitation after a real Bash call read the README and Host guide. The builder drained the Host, validated the Store and bundled the complete stopped Store and Session ref. No developer home, live key, visitor authorization or external guest network was provided. The connection used a credential-free loopback fixture. A local check of the first archive found no developer home path or common credential markers. That check cannot certify a production archive. Review all captured material before distributing any real conversation.

## Repeat on macOS

Copy these scripts into a fresh scratch directory. Run the server only there. Use Chrome in `/Applications`, Node with npm, Zig 0.17.1, Python 3 and Git. Set `RUI_REPO` to a Rui clone containing the release commit.

```sh
set -e
npm install playwright@1.66.0 unkernel@0.3.0-261211-8c60aa6 @xterm/xterm@6.0.0
git -C "$RUI_REPO" archive --format=tar.gz 285f9b60664f70b03a32e6415110f5b87f0d54cf > source.tgz
curl -fLsS https://github.com/DivyanshGolyan/rui/releases/download/v0.163.1/rui-0.163.1-linux-arm64.tar.gz -o rui.tar.gz
curl -fLsS https://github.com/pithings/unkernel/releases/download/v0.3.0-261211-8c60aa6/debian.erofs -o debian.erofs
shasum -a 256 -c <<'CHECK'
efd1f79608298d2ccd54e095701ea09a3e72b76cd54488acac398af80aae2e74  rui.tar.gz
15c80aff5089bf6cbcd82964bcecafa1bea5086aa526170bcbd4974b947cdf78  debian.erofs
CHECK
zig cc -target aarch64-linux-musl -Os -s test.c -o fixture
python3 logged.py
```

In another shell in that scratch directory, generate two independent archives. Each check opens disposable browser contexts. The sync checks also exercise a replacement seed and storage loss.

```sh
node build.cjs
node build.cjs next.tgz
node check.cjs opfs sync
node check.cjs indexeddb sync
node check.cjs opfs abrupt
node check.cjs indexeddb abrupt
```

The abrupt checks exit with an assertion failure if the last line is lost. Stop the local server after the experiment. Keep all generated Stores and request captures local.
