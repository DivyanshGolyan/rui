# Preserve worktrees and handoff evidence

Use a directory on a persistent volume for the source clone, linked worktrees, and evidence you need after a restart. Use `/tmp`, `$TMPDIR`, and Rui Host scratch only for files you can regenerate. The Session transcript can help reconstruct work. Keep filesystem recovery copies separately. See [Host scratch ownership](../contracts/resources.md#shared-scratch-ownership).

## Create a worktree under a persistent root

From an existing Rui checkout on a persistent volume, run these commands in a shell. Name each branch after its work, as in `fix-thinking-timer`. The example uses `origin/main` from the checkout's `origin` remote and puts the worktree and evidence in sibling directories under a dedicated root in your home directory.

```sh
branch=fix-thinking-timer && lane="$HOME/rui-work/$branch" &&
mkdir -p "$HOME/rui-work" && mkdir "$lane" &&
git fetch origin main &&
git worktree add -b "$branch" "$lane/tree" origin/main &&
mkdir "$lane/evidence" &&
cd "$lane/tree"
```

Write logs, recordings, and other handoff files to `../evidence` from the worktree root. Record the absolute worktree and evidence paths for the next session.

## Save a checkpoint before handoff

Commit the source changes you need to recover. Check `git status --short --untracked-files=all` for edits and untracked files the commit missed. Preserve any remaining edits, ignored inputs, or other files you need in the evidence directory, along with the commands and inputs needed to reproduce the result. Store only material the recipient is authorized to access.

A named branch in the persistent source clone retains committed work if the linked checkout disappears. For a handoff that must survive loss of the source clone, push the branch to an authorized remote or make a self-contained bundle. From the worktree root, after committing, run the following to create and check a bundle.

```sh
branch=$(git symbolic-ref --short HEAD) &&
git bundle create ../evidence/checkpoint.bundle "$branch" &&
git bundle verify ../evidence/checkpoint.bundle
```

Copy the bundle and the rest of the evidence to a persistent location the recipient can access. Record the branch, commit SHA, and evidence location. To recover the committed files, the recipient can run `git clone --branch BRANCH /absolute/path/to/checkpoint.bundle recovered-rui`, replacing `BRANCH` and the path with the recorded values. Restore any remaining edits and evidence from the saved files.
