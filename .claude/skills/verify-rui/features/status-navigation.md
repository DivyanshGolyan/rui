# Chat info and navigation

Clicking the chat footer opens Chat info above the input. Recent messages stay visible above the panel, and the draft stays in place. With the panel closed, the feed scrolls through messages and tool results; a click anywhere on a tool group's or tool's heading row, or on a "more lines" row, or Enter after Shift+Tab, opens or closes it in place. A click anywhere else on a row selects it and puts the keys on the feed.

## Sub-features

The frame states and the journey below own each sub-feature.

## How to get to it (user POV)

Open a chat and click the chat footer outside its controls. Use Up/Down and Enter on fields, or click them. Esc closes an open choice first, then info. Clicking the chat's model or effort word opens that choice directly; see [Model choice](./model-choice.md).

For an unresolved or rejected submission, the footer offers a clickable **details** control that opens the separate repair page. Scroll it with the keys or wheel; esc returns to the chat.

## Driving it with verify-rui

Frame states: `chat-footer-below-half`, `chat`, `message-revealed`, `answer-revealed`, `fold-hover`, `fold-mixed-activity`, `deleted-message-content`, `deleted-first-message-content`, `deleted-answer-content`, `deleted-tool-result`, `fold-peer-exchange`, `fold-peer-exchange-open`, `fold-tool-parts`, `empty-answer-after-tools`, `tool-open`, `click-opens-tool`, `tool-open-two`, `tool-open-long`, `tool-output-open`, `tool-output-pieces`, `message-open-in-place`, `message-fold-hover`, `feed-keys-open`, `feed-keys-selected`, `feed-keys-tool`, `feed-keys-part`, `tool-open-nocolor`, `chat-scrolled`, `chat-top`, `chat-new-below`, `markdown`, `markdown-wrapped`, `chat-info`, `chat-info-rename`, `chat-info-rename-refused`, `chat-info-model`, `chat-info-tools`, `chat-info-archive`, `chat-info-copied`, `chat-info-stacked-actions`, `panels-chat-info`

Run `$V frames FULLSHA --only chat-footer-below-half,chat,fold-hover,fold-mixed-activity,fold-peer-exchange,fold-peer-exchange-open,fold-tool-parts,empty-answer-after-tools,tool-open,click-opens-tool,tool-open-two,tool-open-long,tool-output-open,tool-output-pieces,message-open-in-place,message-fold-hover,feed-keys-open,feed-keys-selected,feed-keys-tool,feed-keys-part,tool-open-nocolor,chat-scrolled,chat-top,chat-new-below,markdown,markdown-wrapped,chat-info,chat-info-rename,chat-info-rename-refused,chat-info-model,chat-info-tools,chat-info-archive,chat-info-copied,chat-info-stacked-actions,panels-chat-info`.

Use both 140×40 and 46×30 captures. In the info states, two completed answer lines must stay above the panel and the retry draft must stay in the input. Check one info footer on the last terminal row, and the numeric **Context** row in `chat-info`, `chat-info-model` and `panels-chat-info` (the fixture reply carries usage, so the estimate is known).

Live recipe: open a terminal on `demo` with `doctor` PASS. Click the chat footer outside its controls, wait for **Copy last answer** with `--after GEN`, then capture. From Effort, Down then Enter opens Permissions; choose **ask first** and compare the saved Session inspection. From Effort, Down three times then Enter opens Model. Type a filter, close the choice with Esc, then close info. The draft must stay unchanged and no message may be sent.

Expand the group before opening a command. The first step opens a shell in the fixture project. Inspect the returned ID and check that the following run uses it. Parallel jobs open separate shells. Compare headings, wrapped code, tables and links in **markdown** and **markdown-wrapped**. **chat-new-below** checks the scrolled position while an answer arrives.

Frame states: `markdown-links`

Run `$V frames FULLSHA --only markdown-links --sizes 140x40,46x30`. Check that the local link shows `retry notes`, the image and linked image show ``Preview `badge status.`` and ``Build `badge details``, and the last link shows ``a]`b guide``. The titles and addresses stay out of the layout.

Frame states: `markdown-blocks`

Run `$V frames FULLSHA --only markdown-blocks --sizes 140x40,46x30`. Check that the heading includes the pipe line, the thematic break draws a rule, and the list keeps its literal `---` continuation. The confirmed table shows its cells without the separator markup.

Frame states: `markdown-code`, `markdown-code-copied`

Run `$V frames FULLSHA --only markdown-code,markdown-code-copied --sizes 140x40,46x30`. Check the sent snippet inside its bubble, the two quote rails and the `zig` and `sh` headers. After the click, the sent header shows `✓` and the reply still shows `⧉`.

Frame states: `mermaid-labels`

Run `$V frames FULLSHA --only mermaid-labels --sizes 140x40,46x30`. Check that the chart shows a middle dot after `Build`, a larger bullet after `Test` and a hollow box for the missing cloud symbol after `Deploy`.

Frame states: `markdown-fence`

Run `$V frames FULLSHA --only markdown-fence --sizes 140x40,46x30`. The code band must hold `echo fence-body`, and the four-tilde opener and five-tilde closer must not appear.

Action frames: after a failed save the field keeps focus, so the user can correct it and press Enter again. Refreshing facts while info is open keeps an open choice; a late refresh must not reopen a closed panel. At narrow width the longer labels stack, and Down follows their drawn order.

In a seeded 80×24 chat, `--keys SGRWheelUp` and `--keys SGRWheelDown` send synthetic mouse reports at cell 10,10. On a wider screen that cell may be in the sidebar. Aim at the chat. Save `screen` snapshots and `wait --after GEN` generations for each step. Check the feed rows and the centered `↓` on the composer rule as described in [Hardware input](./hardware-input.md#check-scrolling).

## Gotchas

No dedicated frame exists for message pages or submission details; capture their entry paths with `send`, `wait --after GEN` and `screen`. Info shows chat facts, not request recovery records; use `/requests` for those. Wait for a lone Esc to finish before sending another key. Synthetic wheel reports are L1–L3 evidence; physical wheel proof belongs to [Hardware input](./hardware-input.md).

Source: [chat panel](../../../../src/chat_info.zig), [footer controls](../../../../src/SessionChrome.zig), [message and browsing views](../../../../src/SessionScreen.zig), [feed presentation](../../../../src/session_view.zig), [details entry](../../../../src/SessionFrontend.zig).
