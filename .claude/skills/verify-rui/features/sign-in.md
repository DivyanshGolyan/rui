# Sign-in and first run

**Welcome to Rui** asks you to choose **ChatGPT** or **API key**. ChatGPT offers browser and device-code methods. API key opens editable **Base URL**, masked **API key** and **Model ID** fields.

## Sub-features

Dialog controls, masking and transitions are unit-tested in [SignIn.zig](../../../../src/SignIn.zig) and [sign_in.zig](../../../../src/sign_in.zig).

## How to get to it (user POV)

Run `rui` without local credentials, or open **Settings**, select **Sign-in** and press Enter. Choose the account and method, then follow the words shown in the dialog.

## Driving it with verify-rui

Run `$V frames FULLSHA --only first-run,first-run-browser,first-run-codex,first-run-key`.

Frame states: `first-run`, `first-run-browser`, `first-run-codex`, `first-run-key`, `signin-paste-refused-night`, `settings-signin`

These recipes run in a separate terminal without local credentials. `RUI_TEST_LOGIN=waiting` keeps browser sign-in on the loopback fixture and device sign-in waiting for cancellation. Steps for each frame live in frames.json.

## Gotchas

These states show the dialog, not a completed sign-in. They do not prove clipboard delivery, real browser login or the active Host's configuration. Drawing the device code must not copy it automatically.

Source: [Sign-in screen](../../../../src/SignIn.zig), [controls and transitions](../../../../src/sign_in.zig), [frame limits](./frames.md).
