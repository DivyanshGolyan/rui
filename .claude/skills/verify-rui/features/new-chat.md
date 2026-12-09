# New chat and historical empty Sessions

The **+** mark at the right end of the tab row opens a terminal-local composer with **What shall we work on?** at its input. The first accepted Message creates the Session.

## Sub-features

First-send creation, historical empty Sessions and list visibility are covered by the tests in [Overview.zig](../../../../src/Overview.zig), [SessionSubmission.zig](../../../../src/SessionSubmission.zig) and [overview_view.zig](../../../../src/overview_view.zig).

## How to get to it (user POV)

Choose **+** on the list's tab row, or send `/new` or `/clear` in a chat. Type your task and press Enter to start the conversation. Press Esc to leave the prospective composer under the normal draft retention rules.

## Driving it with verify-rui

Run `$V frames FULLSHA --only appcmds-new,appcmds-clear,chat-empty,empty-chat-left,empty-chat-model-left,empty-chat-two-left,start-draft,first-message-admitted`.

Frame states: `appcmds-new`, `appcmds-clear`, `chat-empty`, `empty-chat-left`, `empty-chat-model-left`, `empty-chat-two-left`, `start-draft`, `first-message-admitted`

Check the prompt and the model/effort line before typing. Choices before sending: [Model choice and Effort](./model-choice.md).

## Gotchas

A prospective composer adds no roster row. A historical empty Session still appears as an unpinned **New chat** row while open.

Source: [creation and list visibility](../../../../src/overview_view.zig), [new-chat commands](../../../../src/SessionFrontend.zig).
