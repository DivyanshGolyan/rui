# Sign-in and first run

**Welcome to Rui** offers **ChatGPT**, **OpenAI API key**, **Anthropic API key** and **Custom connection**. ChatGPT offers browser and device-code methods. OpenAI API key focuses the masked key field. Custom connection focuses **Base URL** on first run.

First run sets the initial connection for new chats. In Settings, **Add connection** offers the same choices, with **Custom connection** opening the named endpoint editor. Both **Add connection** and **Sign in again** preserve existing defaults.

## Sub-features

Dialog controls, masking and transitions are unit-tested in [SignIn.zig](../../../../src/SignIn.zig) and [sign_in.zig](../../../../src/sign_in.zig).

## How to get to it (user POV)

Run `rui` without local credentials, or open **Settings › Connections › Add connection**. Open an existing ChatGPT connection for **Check**, **Sign in again** and **Sign out**.

## Driving it with verify-rui

Run `$V frames FULLSHA --only first-run,first-run-browser,first-run-codex,first-run-key,first-run-anthropic,first-run-custom,settings-signin`.

Frame states: `first-run`, `first-run-browser`, `first-run-codex`, `first-run-key`, `first-run-anthropic`, `first-run-custom`, `signin-paste-refused-night`, `settings-signin`

These recipes run in a separate terminal without local credentials. `RUI_TEST_LOGIN=waiting` keeps browser sign-in on the loopback fixture and device sign-in waiting for cancellation. Steps for each frame live in frames.json.

## Gotchas

These states show the dialog, not a completed sign-in. They do not prove clipboard delivery, real browser login or the active Host's configuration. Drawing the device code must not copy it automatically.

Source: [Sign-in screen](../../../../src/SignIn.zig), [controls and transitions](../../../../src/sign_in.zig), [frame limits](./frames.md).
