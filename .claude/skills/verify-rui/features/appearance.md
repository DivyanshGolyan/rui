# Terminal themes and input focus

Rui follows the terminal's colors. Night, day and mist captures show the same chat and list on different backgrounds; a terminal without color still shows content and marks.

## Sub-features

The frame states and the journey below own each sub-feature.

## How to get to it (user POV)

Use Rui in a terminal with a dark or light background. Open a chat, type a multiline draft, then use Tab to visit the drawn controls and its model. Open New Session and press Esc to return to the list. Use PgUp to see scrolled messages.

## Driving it with verify-rui

Run `$V frames FULLSHA --only inputtint-night-empty,inputtint-night-draft,inputtint-night-model-focus,inputtint-night-new-selected,inputtint-night-chat-selected,inputtint-day-empty,inputtint-day-draft,inputtint-day-model-focus,inputtint-day-new-selected,inputtint-day-chat-selected,day-start,day-chat,mist-chat-scrolled,no-color`.

Frame states: `inputtint-night-empty`, `inputtint-night-draft`, `inputtint-night-model-focus`, `inputtint-night-new-selected`, `inputtint-night-chat-selected`, `inputtint-day-empty`, `inputtint-day-draft`, `inputtint-day-model-focus`, `inputtint-day-new-selected`, `inputtint-day-chat-selected`, `day-start`, `day-chat`, `mist-chat-scrolled`, `no-color`

The scenario configures real terminal color-query replies for each theme. Inspect PNG or HTML as well as text, because text alone cannot prove color or focus styling. The model-focus recipes hold the changed frame because the footer text stays the same.

Run `$V frames FULLSHA --only focus-tab-list,focus-tab-settings,focus-tab-input,focus-tab-model,focus-tab-narrow-input,focus-tab-narrow-back,focus-tab-narrow-model` for the wide and narrow focus traversal. Narrow captures omit the hidden list and visit the back button instead. These states keep the same feed text, so text matches alone do not prove the focus target.

Frame states: `focus-tab-list`, `focus-tab-settings`, `focus-tab-input`, `focus-tab-model`, `focus-tab-narrow-input`, `focus-tab-narrow-back`, `focus-tab-narrow-model`

### Chatfeed appearance

Frame states: `chatfeed-night-empty`, `chatfeed-night-draft`, `chatfeed-day-empty`, `chatfeed-day-draft`, `chatfeed-night-blank-line`, `chatfeed-day-blank-line`

Run these states at 140x40 and 46x30. Their shared Session crosses a minute boundary through a recorded 61-second hold, without changing the transcript or clock; the timestamp domain tests own exact same-minute cases. Use an explicit shared scenario with `--before` to keep before/after captures and `pairs.json` comparable.

The blank-line states send one Message containing `first line\n\nsecond line`. The user tint must cover all three rows, including the interior blank row. Inspect committed cells and PNG/HTML for the two-column inset, the tinted blank row around each User message, and an untinted input. PTY captures show layout and cursor mode, not physical blinking.

## Gotchas

These are terminal themes, not an App settings theme picker. The named states show selected examples; color-role unit tests cover the color rules. [Chat info and navigation](./status-navigation.md) owns the other formatted-answer captures.

Source: [theme setup and expectations](../scripts/frames.json), [style roles](../../../../src/widget_style.zig), [frame color assertions](./frames.md).
