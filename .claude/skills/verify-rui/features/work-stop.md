# Working, queued, stopped and Host stopped

## Sub-features

- The first settled stop frame and its list row agree: an old answer preview is never the stop result.

## How to get to it (user POV)

Keys and Host controls are in the sources listed under Gotchas.

## Driving it with verify-rui

Run `$V frames FULLSHA --only chat-working,chat-queued,tools-running,tools-group,tools-steps-running,background-count,background-list,stop,stop-narrow,stopped,chat-failed,chat-retried,host-stopped,host-settings-invalid,host-settings-restore,host-stopped-chat,host-back`.

Frame states: `chat-working`, `chat-queued`, `tools-running`, `tools-group`, `tools-steps-running`, `background-count`, `background-list`, `stop`, `stop-narrow`, `stopped`, `chat-failed`, `chat-retried`, `chat-unreachable`, `host-stopped`, `host-settings-invalid`, `host-settings-restore`, `host-stopped-chat`, `host-back`, `provider-unserved-night`, `send-host-stopped`

Run `$V frames FULLSHA --only provider-unserved-night --sizes 140x40,46x30`. It is a generic witness of the `restart` host step, not proof of any tool.

Run `$V frames FULLSHA --only send-host-stopped --sizes 140x40,46x30`.

Each recipe owns its own slow chat, so it never borrows another state's work.

## Gotchas

A Host restart capture does not prove an interrupted tool ran again.

Source: [stop and queue keys](../../../../src/session_keys.zig), [Host controls](../../../../src/Overview.zig), [chat stop clicks](../../../../src/SessionFrontend.zig), [work presentation](../../../../src/session_view.zig).
