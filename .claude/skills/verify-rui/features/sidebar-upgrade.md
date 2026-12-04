# Sidebar memory and updates

The list's bottom row pins Settings beside either quiet Rui memory or the update target; an available, running or failed update replaces memory completely. A narrow chat hides the list. Before narrowing, the focused empty composer moves to the list with native Left, and the input cursor must be hidden before resize.

## Sub-features

The frame states and the journey below own each sub-feature.

## How to get to it (user POV)

Open Overview. Settings shares the row below the divider with memory or update state. Click an available update or the failure text to start or retry an upgrade; Settings Version also starts Upgrade. Continue the open conversation after installation.

## Driving it with verify-rui

Frame states: `sidebar-current`, `sidebar-available`, `settings-available`, `sidebar-updating`, `sidebar-failure`, `chat-after-upgrade`, `day-sidebar-current`, `day-sidebar-available`, `day-sidebar-updating`, `day-sidebar-failure`, `day-chat-after-upgrade`

Build each pinned revision with `build FULLSHA --upgrade` before capture. Frames never builds the same-source synthetic release actor implicitly, and a normal unreleased pinned binary cannot replace it. Run the working frames.json as one shared `--scenario` for before and after, at `--sizes 140x40,46x30`.

Capture only under a dedicated non-root fixture account such as `rui-s7-sidebar`, with `VERIFY_RUI_UPGRADE_FIXTURE_USER=rui-s7-sidebar`. Upgrade discovery is UID-global, so a synthetic HOME does not isolate other Hosts on that account; never use an account with unrelated Rui Hosts. The runner refuses root and requires the login name to match its UID. Isolation boundaries are recorded in `upgrade-host-lifecycle.jsonl`; a failed Upgrade teardown stops the run rather than admitting another UID-global Upgrade.

Only release HTTP responses and the existing provider fixture are synthetic. The publication gate stays held until state cleanup; the harness never releases it just to navigate. Runtime captures are L1 PTY input, not hardware proof.

Supply an explicit shared scenario when the baseline lacks these state names; default revision-specific pairing otherwise reports New screen. Extra cells, HTML, ANSI, text and generations live under `journeys/STATE/`.

## Gotchas

Upgrade specimens start wide so the Version row and post-read chat progress are observable, even when only a narrow capture is selected; the narrow viewport is reached by native list focus and a real resize, not by setters. Observing the failed run alone is too early: wait for the real post-attempt list read.
