# Claude Code Worktree Setup Hook

A [`SessionStart` hook](https://docs.claude.com/en/docs/claude-code/hooks) for Claude Code that makes
a freshly created **git worktree** build- and test-ready with no manual steps.

A new worktree has none of the repo's git-ignored files — secrets, certificates — and no build
output, so it usually cannot build or run until someone repeats the one-time setup by hand. This hook
does it for them. No dependencies beyond `bash`, `git` and the standard POSIX tools they ship with
(`awk`, `find`, `cp`).

## What it does

On the first session **in a linked worktree**, `worktree-setup.sh` runs, in order:

1. **`dvc pull`** — populate the test data.
2. **Copy `secrets/files/`** from the **main checkout** into the worktree. These files are git-ignored
   but needed to build and run (e.g. mTLS certificates embedded as build resources), so a fresh
   worktree fails without them. Existing non-empty files are never overwritten, and modes are
   preserved (`cp -p`) because the payload is private keys.
3. **`dotnet restore`** on the solution under `src/` — a fresh worktree has no `obj/`, so the quick
   `--no-restore` build needs this first.

Then it writes a sentinel (`.claude/.worktree-setup-done`) so it runs once per worktree — but only
when nothing failed, so a failed step retries on the next session.

It is deliberately **inert** unless the session is in a *linked* worktree that has not been set up
yet — never in the main checkout, never outside a git repo. Each step also skips itself when it does
not apply: no `.dvc/` directory, no `secrets/files/` in the main checkout, no solution file, or the
tool missing from PATH.

### How it reports

A background hook's stdout is not shown to Claude or the user — it reaches the debug log only. So the
hook keeps the verbose step output in `.claude/worktree-setup.log` and reports only the outcome:

| Outcome | What happens |
| --- | --- |
| Success | One summary line to stdout (debug log) and `exit 0` — silent, as it should be. |
| Failure | One summary line to stderr and `exit 2`, which [`asyncRewake`](https://code.claude.com/docs/en/hooks#run-hooks-in-the-background) surfaces to Claude as a system reminder, pointing at the log. |

Either way the session has already started, so nothing is blocked. This is the difference between a
broken worktree that announces itself and one you discover when your build fails for no obvious
reason.

## Install

1. **Copy the script into your repo** and commit it. A project `.claude/settings.json` propagates into
   new worktrees (a git-ignored `settings.local.json` would not), so every teammate benefits:

   ```bash
   mkdir -p .claude/hooks
   cp worktree-setup.sh .claude/hooks/worktree-setup.sh
   # Already have a .claude/settings.json? Merge the "hooks" block into it by hand.
   # If not, this copies it as-is:
   [ -f .claude/settings.json ] || cp settings.json .claude/settings.json
   ```

   [`settings.json`](settings.json) wires the hook with `async` + `asyncRewake` and a 600 s timeout, so
   it runs in the background, never delays session startup, and can still report a failure. Raise the
   timeout if your restore is slower than that. (`asyncRewake` implies `async`; both are set so that a
   Claude Code build predating `asyncRewake` still runs the hook in the background rather than
   blocking startup.)

2. **Ignore the sentinel and the log** — add to your repo's `.gitignore`:

   ```gitignore
   **/.claude/.worktree-setup-done
   **/.claude/worktree-setup.log
   ```

3. **Restart Claude Code.** The first session in each new worktree runs the setup in the background.
   On success you see nothing beyond the status message while it works; the summary
   (`Worktree setup: dvc pull OK; copied 4 file(s) …; dotnet restore OK`) is in the debug log and the
   step output is in `.claude/worktree-setup.log`.

## Adjust it to your repo

Two variables at the top of the script cover the usual differences:

```bash
SOLUTION_DIR="src"           # holds the solution to restore (*.slnx, else *.sln)
SECRETS_DIR="secrets/files"  # git-ignored files to copy from the main checkout
```

Steps your repo doesn't need require no edit — they skip themselves. To add a step (`npm ci`,
`conan install`, …), follow the same shape as the `dvc pull` block: guard on the tool being present,
append its output to `>>"$LOG" 2>&1`, and set `failed=1` on error so the worktree retries next session.

If you change which steps run, also update the `statusMessage` in
[`settings.json`](settings.json) — it names them (`dvc pull + certs + restore`) and is the only thing
the user sees while the hook works.

## Notes

- Claude Code asks each user to **approve a project hook** the first time — the standard safety
  prompt for repo-defined hooks.
- Because it runs in the background, the very first build or test in a brand-new worktree may
  momentarily race the setup; a single retry resolves it.
- Copying assumes your **main checkout** already has `secrets/files/` populated (the one-time secrets
  setup). If it is empty the hook copies 0 files and still writes the sentinel — for a repo whose build
  embeds those files, that worktree will not build until you populate the main checkout and delete the
  sentinel. A copy that *fails* is treated as a failure and retried; an empty source directory is
  indistinguishable from a repo that needs no secrets, so it isn't.
- Two sessions started in the same brand-new worktree can both run the setup. There is no lock,
  deliberately: `dotnet restore` and `dvc pull` take their own, and a stale lock file would be a worse
  failure (a worktree that is never set up, silently) than a duplicated run.
- The `matcher` is `startup|resume|clear` rather than `startup` alone, so a worktree whose first
  session isn't a cold start still gets set up. The sentinel keeps that idempotent.
- Keep the script **LF-terminated** so it runs under `bash` on Windows. This repo's
  [`.gitattributes`](../../.gitattributes) enforces `*.sh eol=lf`; add the same rule to yours.
- On Windows, keep worktree paths short — deep source trees can exceed `MAX_PATH`, so
  `git worktree add` into a long directory fails with *Filename too long* unless `core.longpaths` is
  enabled.

## Origin

Generalized from the hook written for a large .NET backend, where all three steps were required to
make a new worktree usable.

## Verified

Tested on Windows (Git Bash) in a fresh linked worktree of a large .NET solution: one run pulled the
DVC test data, copied the certificates from the main checkout, and restored every project — after
which `dotnet build --no-restore` of the cert-embedding projects succeeded, while the same build
fails if the certificates are removed. Re-runs are silent.

Also tested against scratch repos: a failing step — including a failing *copy* — leaves no sentinel
and exits 2 with a one-line summary on stderr, so the next session retries; missing tools, a missing
secrets directory and a missing solution are reported as skips, not failures; runs in the main
checkout and outside a git repo are inert and exit 0; detection works from any cwd via
`CLAUDE_PROJECT_DIR`; repo paths containing spaces work.
