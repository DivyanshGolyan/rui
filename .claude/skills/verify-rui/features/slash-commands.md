# Slash commands and literal text

The **Slash commands** screen opens above the input when you type `/` in **Chat**, showing built-in commands. Typing more searches names and descriptions, exact names first.

## Sub-features

The frame states and the journey below own each sub-feature.

## How to get to it (user POV)

Open a chat and type `/`. Type `/cop` to narrow to `/copy`, or use the arrows. Click a shown suggestion to take it. Press Esc to close the list. For request or saved-answer pages, use PgUp/PgDn, arrows or the wheel to read, then Esc to return.

## Driving it with verify-rui

Run `$V frames FULLSHA --only appcmds-conversation,appcmds-conversation-end,appcmds-skill-escape,appcmds-agent-commands,draft-chat-skill-suggestions,draft-chat-choice-escape,draft-image-skill-menu,draft-image-skill-completed,chat-draft-image-after-command,copy-no-code,reload-tools-none,slash,slash-hover,slash-filter,misused-command,appcmds-skill-without-preview,appcmds-unknown-name-message,appcmds-hidden-discard-collision,appcmds-hidden-recover-collision,draft-chat-misused,misused-navigation-command,slashlist-help,slashlist-description,slashlist-known,slashlist-help-day,slashlist-description-day,slashlist-known-day --sizes 140x40,46x30`.

Frame states: `appcmds-conversation`, `appcmds-conversation-end`, `appcmds-skill-escape`, `appcmds-agent-commands`, `draft-chat-skill-suggestions`, `draft-chat-choice-escape`, `draft-image-skill-menu`, `draft-image-skill-completed`, `chat-draft-image-after-command`, `copy-no-code`, `reload-tools-none`, `slash`, `slash-hover`, `slash-filter`, `misused-command`, `appcmds-skill-without-preview`, `appcmds-unknown-name-message`, `appcmds-hidden-discard-collision`, `appcmds-hidden-recover-collision`, `draft-chat-misused`, `misused-navigation-command`, `slashlist-help`, `slashlist-description`, `slashlist-known`, `slashlist-help-day`, `slashlist-description-day`, `slashlist-known-day`, `panels-command-list`

Existing frame IDs keep `skill` for comparison with earlier captures. `draft-chat-skill-suggestions` checks that `/review-proj` stays literal in a new draft. In `draft-image-skill-menu` and `draft-image-skill-completed`, the tile stays attached while the user types the rest of the message. `chat-draft-image-after-command` checks that `/copy code` also preserves the attachment.

Compare `slashlist-*` in both themes. `/help` keeps ordinary text colour. `/answer` highlights matches in command descriptions. `/new` selects the exact command before description matches. Check that typing `/review this change` and pasting an unknown slash name both submit the original text. Misusing a known command should stay local.

## Gotchas

Hidden `/discard` and `/recover` reserve their exact names. Longer names such as `/discarded` and `/recovering` remain ordinary text. Use **Keys**, Ctrl-C, **Settings › Connections › Add connection** and **Version** for help, exit, sign-in and upgrade.

Source: [command grammar and descriptions](../../../../src/slash_commands.zig), [suggestion input](../../../../src/command_input.zig), [command and request-page handling](../../../../src/SessionFrontend.zig).
