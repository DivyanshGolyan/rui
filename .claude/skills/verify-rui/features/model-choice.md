# Model choice and Effort

## Sub-features

Filter, effort and default rules are unit-tested in [model_choice.zig](../../../../src/model_choice.zig), [chat_info.zig](../../../../src/chat_info.zig) and [app_settings.zig](../../../../src/app_settings.zig).

## How to get to it (user POV)

Click the model or effort below a chat's input, Tab then Enter, or send `/model`. In Chat info and App settings, use Up/Down then Enter on **Model** or **Effort**.

## Driving it with verify-rui

Run `$V frames FULLSHA --only appcmds-model,settings-model,settings-model-filter,start-model,start-effort,start-picked,chat-effort,model-picker,model-filter`.

Frame states: `appcmds-model`, `settings-model`, `settings-model-filter`, `start-model`, `start-effort`, `start-picked`, `chat-effort`, `model-picker`, `model-filter`, `model-refused-picker`, `model-refused-same-chat`

At 46x30 the footer cuts the model to `gpt-6.1-s…`, so `start-picked` checks only **xhigh**. [Chat info](./status-navigation.md) owns its nested Model layout frames.

The two refusal frames use different request text (`model gone`, `model gone same chat`) because the fixture refuses a matching request once per run. Their steps and expected notes live in frames.json.

## Gotchas

Available models depend on the provider; effort levels depend on the model. Use fixture names from the scenario, not assumptions about a live account.

Source: [shared model choice](../../../../src/model_choice.zig), [chat fields](../../../../src/chat_info.zig), [app defaults](../../../../src/app_settings.zig).
