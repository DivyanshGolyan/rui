# New Session and empty chats

The **+** mark at the right end of the tab row opens a chat with **What shall we work on?** at its input. You can choose its model and effort before sending. Leaving without sending keeps the saved Session but removes its unpinned empty row from Overview.

## Sub-features

- Home then Enter on Overview opens **New chat** (Home selects the **+** mark). A click on **+** does the same.
- `/new` and `/clear` open an empty chat. The old conversation remains saved.
- The empty chat has its own input, folder, model and effort.
- Changing the model without sending still leaves no unpinned empty row after Esc.

## How to get to it (user POV)

Choose **+** on the list's tab row, or send `/new` or `/clear` in a chat. Type your task and press Enter to start the conversation. Press Esc to leave the empty chat.

## Driving it with verify-rui

Run `$V frames FULLSHA --only appcmds-new,appcmds-clear,chat-empty,empty-chat-left,empty-chat-model-left,empty-chat-two-left,start-draft`.

Frame states: `appcmds-new`, `appcmds-clear`, `chat-empty`, `empty-chat-left`, `empty-chat-model-left`, `empty-chat-two-left`, `start-draft`

Check **What shall we work on?** and the model/effort line before typing. After leaving one or two empty chats, existing conversations must remain visible without extra empty rows or raw IDs. Use [Model choice and Effort](./model-choice.md) for the choices before sending.

## Gotchas

Leaving an empty chat does not delete it. Only a sent message makes an ordinary unpinned chat row persist in Overview. New chat is the **+** mark on the same row as the **Chats** and **Archived** tabs; there is no separate New chat row.

Source: [creation and list visibility](../../../../src/overview_view.zig), [new-chat commands](../../../../src/SessionFrontend.zig).
