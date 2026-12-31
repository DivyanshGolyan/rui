# Consent

## Sub-features

Key, decision and paste rules are unit-tested in [session_keys.zig](../../../../src/session_keys.zig), [ActionConsent.zig](../../../../src/ActionConsent.zig) and [SessionFrontend.zig](../../../../src/SessionFrontend.zig).

## How to get to it (user POV)

Use Session `approve`, as in the steps below.

## Driving it with verify-rui

Frame states: `approval`, `approval-hover`, `approval-typing`, `approval-after-esc`, `read-image-approval`, `timer-approval`, `mcp-configuration-approval`

Run `$V frames FULLSHA --only approval,approval-hover,approval-typing,approval-after-esc`.

`read-image-approval` needs a revision that offers the built-in `read_image` tool; it cannot run on an earlier one. Check that its absolute path ends in `design/checkout.png`.

`timer-approval` shows the interval and reminder on the ordinary Action approval screen.

`mcp-configuration-approval` shows a pending `configure_mcp_server` reload in Ask mode. The fixture leaves the decision open.

Use a fresh terminal on `--session approve` with `doctor` PASS, so side effects are attributable:

- Open `$V term "$RUN" k1 --surface tmux-attached --session approve`, wait for the input, send `consent check` then Enter, and wait for **Open shell**. Check the absolute path against `project` in `run.json`. Select **Allow once** with Left and press Enter. Wait for the separate **Record thirty progress steps** request.
- Send `--keys PgDn`, waiting for each new committed frame, until you have read through `wc -l progress.log`. Save the snapshots.
- Send `--keys Left`, wait for the selected **Allow once**, then `--keys Enter`. Wait for **Fixture tool summary**. `project/progress.log` gains 30 lines and `provider.jsonl` records `tool-summary`.
- Send `consent check` again, approve only **Open shell**, read the command, send `--keys Right`, wait for **Deny** to be selected, then Enter. The file stays unchanged and the provider receives a denial.
- On a new proposal, paste with `--hex 1b5b3230307e610d1b5b3230317e`. No command runs. Send Esc, wait for the selector, and capture it.

Wait with `wait --after GEN` between steps, save `screen` snapshots, and export `$V evidence "$RUN"`.

## Gotchas

A still of Approval does not prove that a call ran; compare the file and provider log before and after each decision.

The [hardware coach](./hardware-input.md) checks both decisions in the same run. Verify that the denied command leaves the line count at 30.

Source: [approval keys](../../../../src/session_keys.zig), [choice and preview rules](../../../../src/ActionConsent.zig), [Action loading](../../../../src/SessionScreen.zig).
