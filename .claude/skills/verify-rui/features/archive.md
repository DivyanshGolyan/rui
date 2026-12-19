# Archive and Archived

Archiving moves a chat out of the usual list into **Archived**. Restoring it returns the chat without restarting its work.

## Sub-features

Archive state is unit-tested in [session_archive.zig](../../../../src/session_archive.zig). Tab, drag and copy-feedback rules are unit-tested in [overview_view.zig](../../../../src/overview_view.zig).

## How to get to it (user POV)

Archive with `/archive`, **Archive** in Chat info, or by dragging a chat to **Archived**. Dragging a marked row uses the selection. Archive includes collapsed descendants and skips separate pins. Escape cancels the drag and keeps marks. In **Archived**, highlight a row and press **R**, click **R Restore**, or drag it to **Chats**. `/unarchive` restores an open archived chat.

## Driving it with verify-rui

Run `$V frames FULLSHA --only archived-row-none,archive-state,archive-then-left,archived-row,archived-row-chosen,archived-view,archived-view-click,archived-view-esc,transient-chat,drag-to-archive,drag-dropped`.

Frame states: `archived-row-none`, `archive-state`, `archive-then-left`, `archived-row`, `archived-row-chosen`, `archived-view`, `archived-view-click`, `archived-view-esc`, `transient-chat`, `drag-to-archive`, `drag-dropped`

Frame expectations live in frames.json.

## Gotchas

Archive may need to stop work first. A pending archive stays pending until the saved state confirms it. The **Archive: couldn't archive** recovery layout is in [Chat info](./status-navigation.md).

Source: [archive actions and tabs](../../../../src/overview_view.zig), [chat commands](../../../../src/SessionFrontend.zig), [archive state](../../../../src/session_archive.zig).
