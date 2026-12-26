# Turbo setup

Switch an existing firstmate home (cloned from upstream `kunchenguid/firstmate`) to the turbo fork: https://github.com/erfankashani/firstmate-turbo, default branch `turbo` (upstream main plus turbo-only commits).
Turbo features are opt-in through local, gitignored files in `config/`; a pulled `turbo` branch alone behaves almost like regular firstmate.

## 1. Preconditions

Run in the home's primary checkout:

```sh
git status --short          # must print nothing
git branch --show-current   # must be the default branch (main)
git branch pre-turbo        # restore point
```

Running workers keep running through the switch; they pick up new code only when relaunched.

## 2. Follow the turbo branch

```sh
git remote add fork https://github.com/erfankashani/firstmate-turbo
git fetch fork turbo
printf 'fork turbo\n' > config/self-update-source
```

Then run `/updatefirstmate` in the firstmate session.

The update fast-forwards only. If your main has upstream commits newer than turbo's, the update is skipped as diverged and nothing moves. Check first:

```sh
git merge-base --is-ancestor HEAD fork/turbo && echo ok || echo diverged
```

If `diverged`: wait for turbo to sync upstream, or, after `pre-turbo` exists, move main yourself:

```sh
git merge --ff-only fork/turbo   # when ok
git reset --hard fork/turbo      # when diverged; discards local-only commits, pre-turbo keeps them
```

See [Self-update source](configuration.md#self-update-source-configself-update-source).

## 3. Turn features on

Each file lives in `config/`. `empty` means create an empty file (`touch`).

| File | Content | What it does |
| --- | --- | --- |
| `self-update-source` | `fork turbo` | [Updates follow the fork](configuration.md#self-update-source-configself-update-source) |
| `claude-lean` | empty, or `window=<tokens>` | [Leaner Claude sessions](configuration.md#lean-claude-launches-configclaude-lean); start the main session with `bin/fm-claude-lean.sh` |
| `compact-rules` | empty | [What the main session's compaction summary keeps](configuration.md#compaction-rules-configcompact-rules-configworker-compact-rules) |
| `worker-compact-rules` | empty | Same, for worker sessions (same section) |
| `short-memory` | empty | [Keeps the main session's history short](configuration.md#short-memory-configshort-memory) |
| `warm-window` | empty | [Closes large worker sessions before context is re-paid, including when a new round arrives](configuration.md#warm-window-configwarm-window) |
| `wait-no-turns` | empty | [Waiting workers spend no turns](configuration.md#waiting-worker-spends-no-turns-configwait-no-turns) |
| `scripted-checks` | empty | [Scripts replace some no-mistakes worker turns](configuration.md#scripted-checks-configscripted-checks) |
| `startup-memory-budget` | `7500` | [Startup memory allowance](configuration.md#startup-memory-budget-configstartup-memory-budget) |
| `claude-permission-mode` | `auto` | [Permission flag for Claude workers](configuration.md#claude-permission-mode-configclaude-permission-mode) |

Optional and captain-specific: `config/crew-dispatch.json` routes tasks to harness and model profiles; write your own per [Crew dispatch profiles](configuration.md#crew-dispatch-profiles-configcrew-dispatchjson).

One-shot for the empty flags:

```sh
cd config && touch claude-lean compact-rules worker-compact-rules short-memory warm-window wait-no-turns scripted-checks
printf '7500\n' > startup-memory-budget; printf 'auto\n' > claude-permission-mode
```

## 4. Restart and confirm

Exit the firstmate session and start a fresh one (`bin/fm-claude-lean.sh` if `claude-lean` is on) so session start reads the switches. Confirm:

```sh
git log -1 --format=%H; git rev-parse fork/turbo   # same hash
ls config                                          # switch files present
```

## 5. Rollback

```sh
rm config/self-update-source
git reset --hard pre-turbo      # or: git reset --hard origin/main
cd config && rm -f claude-lean compact-rules worker-compact-rules short-memory warm-window wait-no-turns scripted-checks startup-memory-budget claude-permission-mode
```

Restart the session. Optionally `git remote remove fork`.

## 6. Staying current

With `config/self-update-source` set, every later `/updatefirstmate` fast-forwards from `fork/turbo`. Worker branches and merge checks still use `origin`.
