# Model choice and Effort

**Model** opens an editable value with matching models below it. Typing filters the matches, arrows select and Enter saves. **Effort** offers the levels supported by that model. These choices appear in App settings, Chat info or above a chat's input.

## Sub-features

- The current model has a **✓**. Matching names are indented beneath the value; **↓ N more** appears when more matches remain below.
- Filtering shortens the list without a separate **Filter:** row.
- A chat's model and effort words are clickable. Tab focuses Model; another Tab focuses Effort; Enter opens the focused choice.
- `/model` opens the same chat choice. Empty chats can choose model and effort before sending.
- App settings changes defaults; chat choices change that Session. Esc closes the topmost choice.

## How to get to it (user POV)

Click the model or effort below a chat's input, use Tab and Enter, or send `/model`. In Chat info use Up/Down then Enter on **Model** or **Effort**. In App settings choose those fields the same way. Click a matching model or effort to save it.

## Driving it with verify-rui

Run `$V frames FULLSHA --only appcmds-model,settings-model,settings-model-filter,start-model,start-effort,start-picked,chat-effort,model-picker,model-filter`.

Frame states: `appcmds-model`, `settings-model`, `settings-model-filter`, `start-model`, `start-effort`, `start-picked`, `chat-effort`, `model-picker`, `model-filter`, `model-refused-picker`, `model-refused-same-chat`

Check **✓**, indented matches and the typed **sol** or **ter** query in the Model value row. **start-picked** checks **xhigh** in the empty chat (at 46x30 the footer cuts the model to `gpt-6.1-s…`, so only **xhigh** is checked there); **chat-effort** saves **low** in an existing chat. [Chat info](./status-navigation.md) owns its nested Model layout frames.

**model-refused-picker** sends `model gone` in its own chat and waits for **Model not served**. It then Escs to the overview, Enters the chat again from the list, and opens Model from chat info (M-i, Down three times, Enter). Opening the picker asks the Host's list again, so the refused pair for that connection and model shows its note: at 140x40 the full **refused earlier**, and at 46x30 only **refused**, because the note is cut to that word at 46 columns (the frame's `expect_viewport` narrows that size; the full note is not checked there). The row stays selectable.

**model-refused-same-chat** sends `model gone same chat` in the chat that receives the refusal, waits for **Model not served**, then sends `/model` in that same chat and opens the picker. The refused pair shows its note there too: at 140x40 **refused earlier**, and at 46x30 only **refused** (the frame's `expect_viewport`). The text differs from the picker's `model gone` because the fixture refuses a matching request once per run.

## Gotchas

Available models depend on the provider; effort levels depend on the model. Use fixture names from the scenario, not assumptions about a live account. `model-picker` and `model-filter` open App settings from Overview.

Source: [shared model choice](../../../../src/model_choice.zig), [chat fields](../../../../src/chat_info.zig), [app defaults](../../../../src/app_settings.zig).
