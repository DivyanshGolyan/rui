# Slash commands and skills

The **Slash commands** screen opens above the input when you type `/` in **Chat**, showing commands and loaded skills. Typing more searches names and descriptions, exact names first.

## Sub-features

The frame states and the journey below own each sub-feature.

## How to get to it (user POV)

Open a chat and type `/`. Type `/cop` to narrow to `/copy`, or use the arrows. Click a shown suggestion to take it. Press Esc to close the list. For request or saved-answer pages, use PgUp/PgDn, arrows or the wheel to read, then Esc to return.

## Driving it with verify-rui

Run `$V frames FULLSHA --only appcmds-conversation,appcmds-conversation-end,appcmds-skill-escape,appcmds-agent-commands,draft-chat-skill-suggestions,draft-chat-choice-escape,draft-image-skill-menu,draft-image-skill-completed,chat-draft-image-after-command,copy-no-code,reload-tools-none,slash,slash-hover,slash-filter,misused-command,appcmds-skill-without-preview,appcmds-unknown-name-message,appcmds-hidden-discard-collision,appcmds-hidden-recover-collision,draft-chat-misused,misused-navigation-command,slashlist-help,slashlist-description,slashlist-known,slashlist-help-day,slashlist-description-day,slashlist-known-day --sizes 140x40,46x30`.

Frame states: `appcmds-conversation`, `appcmds-conversation-end`, `appcmds-skill-escape`, `appcmds-agent-commands`, `draft-chat-skill-suggestions`, `draft-chat-choice-escape`, `draft-image-skill-menu`, `draft-image-skill-completed`, `chat-draft-image-after-command`, `copy-no-code`, `reload-tools-none`, `slash`, `slash-hover`, `slash-filter`, `misused-command`, `appcmds-skill-without-preview`, `appcmds-unknown-name-message`, `appcmds-hidden-discard-collision`, `appcmds-hidden-recover-collision`, `draft-chat-misused`, `misused-navigation-command`, `slashlist-help`, `slashlist-description`, `slashlist-known`, `slashlist-help-day`, `slashlist-description-day`, `slashlist-known-day`, `panels-command-list`

The `draft-chat-skill-suggestions` frame shows workspace skill completion before the first message. Compare the start and end of the suggestion list, filtered copy choices and skill descriptions at both sizes. The `slashlist-*` states cover exact skill `/help`, description-only `/verify` and known command `/new` in night and day themes; check the matched spans, exact-name input colour and selection wash. Check that a skill paste becomes a message and that misuse stays local. Requests, saved answers and `/setup` output have no dedicated named frame yet; drive them with `send`, `wait --after GEN` and `screen`.

The `draft-image-skill-menu` and `draft-image-skill-completed` frames show the pasted image before and after taking a suggestion. The `chat-draft-image-after-command` frame shows the attachment after `/copy code` runs.

In `misused-command`, `/reload-skills` shows the catalog result. Extra arguments show usage without sending another request. `appcmds-agent-commands` loads a skill with the same name. The leading command wins, while the inline skill remains available.

## Gotchas

Overview ignores printable input. `/help`, `/exit`, `/login` and `/upgrade` are unknown commands; use **Keys**, Ctrl-C, **Settings › Connections › Add connection** and **Version** instead. Hidden `/discard` and `/recover` reserve their names even when skills have similar names. A pasted unknown leading name can be message text, so it does not prove that a typed unknown command runs.

Source: [command grammar and descriptions](../../../../src/slash_commands.zig), [suggestion input](../../../../src/command_input.zig), [command and request-page handling](../../../../src/SessionFrontend.zig).
