# New Session and empty chats

The **+** mark at the right end of the tab row opens a chat with **What shall we work on?** at its input. Leaving without sending keeps the saved Session and removes its unpinned empty row from Overview.

## Sub-features

Empty-chat rows and list visibility are covered by [overview_clicks_cases.py](../../../../tests/integration/overview_clicks_cases.py) and the tests in [overview_view.zig](../../../../src/overview_view.zig).

## How to get to it (user POV)

Choose **+** on the list's tab row, or send `/new` or `/clear` in a chat. Type your task and press Enter to start the conversation. Press Esc to leave the empty chat.

## Driving it with verify-rui

Run `$V frames FULLSHA --only appcmds-new,appcmds-clear,chat-empty,empty-chat-left,empty-chat-model-left,empty-chat-two-left,start-draft`.

Frame states: `appcmds-new`, `appcmds-clear`, `chat-empty`, `empty-chat-left`, `empty-chat-model-left`, `empty-chat-two-left`, `start-draft`

Check the prompt and the model/effort line before typing. Choices before sending: [Model choice and Effort](./model-choice.md).

## Gotchas

An open empty chat is listed as an unpinned row named New chat. The **+** mark is on the tab row, not a row of its own.

Source: [creation and list visibility](../../../../src/overview_view.zig), [new-chat commands](../../../../src/SessionFrontend.zig).
