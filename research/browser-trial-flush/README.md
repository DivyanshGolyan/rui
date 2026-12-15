# Saving a browser workspace after a Rui turn

Use the end of a Rui turn to request a save while the VM is running. Keep the terminal usable. Only show a warning if the save fails. Keep the normal homepage free of extra controls.

## Minimum contract

1. Acquire one exclusive Web Lock per workspace before opening storage. If another tab owns it, direct the visitor back to that tab. Do not initialize a replacement workspace. Check `upper=data` in `/run/kw-base` and `vm.disks[0].persistent === true` for this single data disk. An ephemeral disk can also acknowledge sync.
2. Observe the Session's structured result. Start a flush after a new turn settles, including a failed or interrupted turn that may have edited files. Track background work separately. A completed Bash command can leave writes in the guest cache. A transcript entry alone cannot establish that a project file reached storage.
3. Allow one save in flight. If another turn ends meanwhile, request another save after the first finishes. Never let an older completion acknowledge newer work. Also request a save on `visibilitychange` to hidden and await a save before a page-controlled restart. Use `pagehide` only as a last attempt.
4. For a live, persistent VM require `await vm.sync()` to return `true`. Record `onDiskError` from boot onward. A timeout, worker loss, rejection or disk error leaves the save unconfirmed. Keep the current tab open and the workspace available when possible. Tell the visitor to copy important changes before leaving. A later flush alone cannot establish that an earlier failed write recovered.
5. Limit any claim to the last confirmed checkpoint in this browser. Later shell writes, forced termination before the flush, storage eviction and device loss remain possible. No cloud backup exists.

The experiment reads `rui session inspect` for the known Session. It polls for a new completed turn and immediately terminates the worker after the optional sync. The experiment uses one Session and a deterministic reply. A production observer must follow the Sessions that actually do work. The proof does not prescribe continuous CLI polling.

## Results

After `rui session inspect` reported the new turn complete, the runner terminated the worker immediately or first waited for `vm.sync()`. It alternated the two cases five times per backend. Every transcript recovered. No model request replayed on boot.

| Recovered edit | OPFS | IndexedDB |
|---|---:|---:|
| Terminate immediately | 0 of 5 | 0 of 5 |
| Terminate after successful sync | 5 of 5 | 5 of 5 |

[Turn records](turns.jsonl) show five zero bytes for every lost edit. This test isolates a gap between Rui completing the turn and the browser persisting the guest filesystem. It does not locate the unsaved bytes in a particular cache.

The [lifecycle records](lifecycle.jsonl) include these additional observations.

- Starting a flush during `pagehide` returned no recorded acknowledgement before navigation. One backend lost the edit. Waiting for the hidden callback to finish preserved both edits.
- The exclusive lock blocked the second tab before VM creation on both backends. The first tab remained usable.
- Repeated failures produced disk errors and a `false` result on both backends. One failed OPFS flush raised a disk error even though the sync later returned `true`. The SDK retried an aborted IndexedDB transaction without surfacing an error. Check both signals.

## What was checked

The guest started from [the two-visitor fixture](https://github.com/DivyanshGolyan/rui/tree/a6169364a4d9ffdd7958bdb55b7c9b44dfb792f0/research/browser-trial-resume) with Rui 0.163.1, Debian 13.7 and Unkernel 0.3.0-261211-8c60aa6. Tests used disposable Chrome 159 contexts on macOS. The scripted provider asked real Bash to append `blue` and a newline to `README.md`.

For each case a new VM reopened the same browser disk. The runner independently checked the completed turn, the rendered answer, the final five bytes `62 6c 75 65 0a`, no new seed and no replayed inference POST at inspection. A zero-filled tail is a failed save even when the transcript says the edit succeeded. The runner treats losses in negative controls as observations. A `failure` field means a check or the runner itself failed.

The hidden case switches tabs and waits for the real hidden callback. The lock case opens a competing tab and checks that it starts no worker. Faults are injected only in the disposable guest worker after the edit. The OPFS test throws on file flush and the IndexedDB test aborts write transactions. These exercise SDK error handling without filling the disk. They do not simulate every way a device can lose data.

## Reproduce

Follow the linked fixture instructions in a fresh scratch directory through `node build.cjs`. Keep its local server running. Copy `flush.cjs` alongside the fixture's `index.html`. The script writes a separate `flush.html` for instrumentation. It assumes the fixture's exact revision, Chrome at the usual macOS path and a single runner per scratch directory.

```sh
npm install puppeteer-core@26.2.0
node flush.cjs opfs,indexeddb turn-unsynced turn turn-unsynced turn turn-unsynced turn turn-unsynced turn turn-unsynced turn > turns.jsonl
node flush.cjs indexeddb,opfs fault fault-once pagehide hidden lock kill-sync kill raw sync > lifecycle.jsonl
```

Stop the server after testing. The results concern browser worker termination and reload. They do not establish resistance to hardware power loss, browser crashes, quota eviction or writes that occur after the checkpoint.
