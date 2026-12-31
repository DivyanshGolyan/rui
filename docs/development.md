# Developing Rui

## Build from source

You need Zig 0.17.1, Python 3.11 or newer, Git, curl, Perl, `patch`, a C toolchain and Make.
On macOS, install the Xcode command-line tools with `xcode-select --install`.
Make sure `python3` on `PATH` is the newer Python, not Apple's Python 3.9.

To build the same source that releases use, install from `stable` in a clean checkout:

```sh
git fetch origin stable
git switch --detach origin/stable
./install.sh
```

If `~/.local/bin` is not on your `PATH`, the installer prints the line to add to your shell profile.
To update, run the same commands again.
`main` gets changes after Linux CI passes, before Mac and upgrade checks, so it can be ahead of `stable`.

`./install.sh` builds the current checkout, including local changes.
It never fetches or switches branches.
It pins native dependencies, builds into a new directory under `~/.local/lib/rui`, checks the result and then points `~/.local/bin/rui` at it.
A failed build leaves the previous installation unchanged.

Installation keeps Stores, credentials, shell profiles and earlier builds, because a running Host may still use an earlier build.
The release installer, unlike this source install, adds `~/.local/bin` to the shell profile when `PATH` lacks it.
After publication it runs the newly selected `~/.local/bin/rui host restart --all`, restarting eligible running Hosts one at a time and preserving saved work and launch settings.
It prints each Store's outcome and a total; unsupported Hosts stay running with a reason.
The existing lifecycle requires a numeric release identity, so an unversioned source target is reported without interrupting Hosts.
Activation failure does not fail or undo the completed installation; follow the printed instructions and retry `rui host restart --all` after resolving it.

If your shell still runs an older `rui`, check `type -a rui`, then run `rehash` in Zsh or `hash -r` in Bash.

## Build and test

After `./install.sh` has prepared the dependencies, build a development binary and run the portable checks:

```sh
zig build
zig build test-logic
```

The development binary is `zig-out/bin/rui`.
To use it in place of the installed command, call it by that path.

To choose the checks a change needs, use the subsystem test selector.
Build and dependency changes, and release qualification, need more evidence.
An old test result is not a pass for new code.
For a build with empty caches, follow the empty-cache steps.

The build uses stock Zig 0.17.1 and the pinned official `translate-c` package for C bindings.
Compiler objects go in `ZIG_GLOBAL_CACHE_DIR`.
Extracted dependencies go in `zig-pkg`, or in `ZIG_LOCAL_PKG_DIR` if set.
Zig 0.17 removed `--global-cache-dir` from `zig build` and `zig fetch`.

### Editor support

ZLS does not work with this toolchain yet.
As of October 14, 2026, ZLS master targets Zig 0.17 but disables build-configuration loading, tracked in [ZLS #3208](https://github.com/zigtools/zls/issues/3208).
The latest ZLS release targets Zig 0.16.
Use `zig fmt`, `zig build` and the selected test targets for compiler feedback.
Rui does not support the experimental workaround, which needs a forked compiler.

## Work on an interface

Start with the two viewers in [client_core.zig](../src/client_core.zig). They open the same Session and see different retry offers. One leaves while the other stays open. Run their tests and the chat transitions without a terminal.

```sh
zig build test-logic-dev -Dtest-filter=client_core -Dtest-filter=chat_core
```

Keep one `overview_view.State` per viewer and one `chat_core.State` per attached chat. A Session ID alone cannot identify a visit. For example, a search hit in the current chat changes which Activity to reveal while a save from the same panel is still pending.

| When | Shared decision | Interface work |
| --- | --- | --- |
| Someone selects a result or opens a chat | `Dispatch.update` accepts the displayed selection. `Dispatch.take` yields work and retains the destination. `Handoff.opening` chooses a visit. | Run the effects, prepare the chat and report the visit that finished opening. |
| A worker finishes or a timer fires | `Service.next` orders completions, timers and dispatch. `Schedule.plan` reports interest and the next wait. | Provide wall and awake clocks, run the requested work and wake on an event or deadline. |
| The chat needs a page | `chat_core.Turn.next` chooses the next operation. `Chat.started` stamps the read. `Read.complete` checks its origin and `Page.place` chooses the placement. | Read and lay out the requested items. Report installed items and the final snapshot against the same read, or report the interruption. |
| Someone sends, retries or approves | [chat_compose.zig](../src/chat_compose.zig) checks the choice against the displayed offer and current work. [submission_core.zig](../src/submission_core.zig) owns the attempt and recovery. | Retain the draft, execute the issued attempt and return its result with its original identity. |

Use the action the person saw, even if the Host has since offered another one. Deliver mutation outcomes to their originating viewer after a switch. Let the owner decide which results still apply. Keep drawing, input bindings, layout, storage and worker handles in the interface.

## Try Rui without a provider account

```sh
zig build bash-walkthrough
```

The walkthrough prints real CLI commands, approves opening a shell, then approves one command and saves its result.
It then crashes its own Host and recovers the same result.
It uses a deterministic local provider and deletes its temporary project and Store when it succeeds.

The crash happens after Rui has saved the result and cleanup.
So the walkthrough checks saved-result recovery, not an interrupted command or power loss.
`zig build bash-walkthrough` runs it.

## What's next

The [delivery plan](https://github.com/DivyanshGolyan/rui/issues/164) tracks feature work, separately from [full qualification](https://github.com/DivyanshGolyan/rui/issues/231).
