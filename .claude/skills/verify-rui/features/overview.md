# Overview and session list

Overview lists saved chats under **Chats**, with **Archived**, the **+** new-chat mark and **Settings** always within reach. At wide launch the list sits beside a focused empty chat; at narrow launch the full overview opens. A wide chat keeps the list beside its messages.

## Sub-features

The frame states and the journey below own each sub-feature. The `disclosure` and `leaf-release` states cover Session clicks.

## How to get to it (user POV)

Run `rui` in a project. Press Esc from a chat at its latest messages to return to Overview. Select a chat and press Enter, or click and release on its name. Click the arrow or count next to a parent Session to collapse or expand it. Alt-Left and Alt-Right collapse and expand the highlighted parent. Drag the right border of the list or the gap beside it to resize it in a wide chat. At narrow widths the list and chat take turns using the screen.

## Driving it with verify-rui

Capture the states listed below with `$V frames FULLSHA --only wide-launch,narrow-launch,quiet-person,quiet-overview,quiet-sidebar,quiet-sidebar-expanded,start-empty,start,list-hover,settings-hover,start-busy,overview-printable-ignored,long-labels,many-sessions,many-sessions-middle,many-sessions-end,many-sessions-pinned-end,chat-no-new-session,chat-sidebar-rows,sidebar-resize-start,sidebar-resize-wide,sidebar-resize,focus-chat,left-to-list,focus-list-A,list-to-chat,sidebar-tab-click-leave,sidebar-new-click-leave`.

Frame states: `wide-launch`, `narrow-launch`, `quiet-person`, `quiet-overview`, `quiet-sidebar`, `quiet-sidebar-expanded`, `start-empty`, `start`, `list-hover`, `settings-hover`, `start-busy`, `overview-printable-ignored`, `search-open`, `search-typed`, `search-names`, `search-lands-tool`, `long-labels`, `many-sessions`, `many-sessions-middle`, `many-sessions-end`, `many-sessions-pinned-end`, `chat-no-new-session`, `chat-sidebar-rows`, `sidebar-resize-start`, `sidebar-resize-wide`, `sidebar-resize`, `focus-chat`, `left-to-list`, `focus-list-A`, `list-to-chat`, `sidebar-tab-click-leave`, `sidebar-new-click-leave`

Open a message match and compare the same reply after typing in the composer. The highlight should disappear without moving the reply.

Frame states: `search-lands-message`, `search-edit-after-landing`

Compare 140×40 with 46×30. Check pinned actions at the middle and end of a long list. Compare the caret and selected row before Left and after Enter; the open chat's messages must stay in place. Hover must leave the selected row unchanged.

Run the ordered browsing fixture with `$V frames FULLSHA --only focus-seed-earlier,focus-browse-wide,focus-browse-narrow`. The seed finishes the alternate chat earlier so newest-first ordering is deterministic. Down only moves the highlight at both widths: wide keeps the open chat's feed beside the highlighted alternate row, and narrow shows the selected list row with neither chat's feed nor an **enter open** hint visible.

Frame states: `focus-seed-earlier`, `focus-browse-wide`, `focus-browse-narrow`

Compare `overview-selection` with `overview-selection-cleared` at both widths. Two rows should have a selection tint. Check that Archive, Pin and Stop fit above Settings, then that Esc removes the tint and actions without moving the rows.

Frame states: `overview-selection`, `overview-selection-cleared`

Capture creator nesting with `$V frames FULLSHA --scenario .claude/skills/verify-rui/scripts/creator-tree.json --only tree-unicode,tree-ascii,hidden-question-unicode,hidden-question-ascii,held-arrival-unicode,release-unicode,held-arrival-ascii,sidebar-unicode,sidebar-ascii --sizes 140x40,46x30 --record`. Capture the `edge-below`, `edge-above` and `edge-open` states in Unicode and ASCII separately. Review the recorded frames as well as stills for the release flash.

Run the mouse journey with `$V frames FULLSHA --scenario .claude/skills/verify-rui/scripts/creator-tree.json --only disclosure-unicode,disclosure-ascii,leaf-release-unicode,leaf-release-ascii --sizes 140x40 --record`. Run it again with `--sizes 46x30` to repeat the clicks at the narrow width. It locates the arrow and count on the committed frame, checks that a release over the name leaves the tree expanded, then collapses with the arrow and expands with the count. The final release on a name opens the Session.

The scenario creates descendants through the real StartAgent provider and checks their public creator and lifecycle parent. Its `creator` label names an earlier cast Session; `attached` selects the lifecycle relationship and `birth` creates a child during the terminal run. The sender fixture stays separate.

## Gotchas

Overview has no input. With no rows selected, typing letters or `/` there does nothing. At the start of a draft, Left focuses the list beside a wide chat or opens the overview in a narrow terminal. Check both after Alt-Up or Alt-Down. Esc from an empty composer returns to the previous chat.

Source: [Overview](../../../../src/Overview.zig), [list rules](../../../../src/overview_view.zig), [pane focus](../../../../src/Root.zig).
