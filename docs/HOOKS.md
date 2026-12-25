# Hook recipes

Git hooks and a Claude Code `Stop` hook that put the verdict of testing.nvim in front of a push, a commit or the end of
an agent's turn. `:Testing init --hooks` writes them (below); installing them is a command of yours.

The one rule: **a hook computes no verdict**. Its exit code and its text are those of `testing`; a spec
(`hooks_spec`) checks that the scripts contain no `grep`, no sentinel name, no `green` in their code, and that every
call goes through one function. The other thing hooks get wrong is looking at something other than what is committed or
pushed: a run sees the **working tree**, not the index. Each recipe says what it does about that.

## Install

```sh
:Testing init --hooks          # in the editor; writes scripts/hooks/{_testing.sh,pre-push,pre-commit,claude-stop}
git add scripts/hooks
git update-index --chmod=+x scripts/hooks/pre-push scripts/hooks/pre-commit
git config core.hooksPath scripts/hooks
```

`:Testing init --hooks` never replaces a file that exists (`--force` does not apply to it) and runs again without
harm. Nothing is written to `.git/hooks`, `.claude/settings.json` or any configuration: the `core.hooksPath` setting and
the Claude Code registration are yours. The scripts look for the runner where `scripts/test.sh` does
(`$TESTING_NVIM_DIR`, `.deps/testing.nvim`, `../testing.nvim`, `stdpath('data')/lazy/testing.nvim`) and say so, exit 1,
when they find none. One that came with the repository (`.deps`, a relative `$TESTING_NVIM_DIR`, or `..` when that folder
is part of a repository too) is started only when the repository is trusted: the runner outside of it is asked first and
does the work otherwise. A `../testing.nvim` in a folder that is part of no repository is taken without a question, also
when other users can write to that folder: keep the repository in a folder of your own, or set `TESTING_NVIM_DIR`. With
nothing but `.deps/testing.nvim`, set `TESTING_NVIM_DIR` to its absolute path. Hook files
written earlier stay as they are: delete `scripts/hooks/_testing.sh` and run `init --hooks` again to renew it.
Tested with Git Bash on Windows and with bash on Linux and macOS (the spec runs the hooks where `bash` exists).

**The `update-index` line is not optional if the repository is ever used outside Windows.** `init` makes the hooks
executable, but that does nothing on NTFS: `git add` records them as `100644`. A clone on Linux, macOS or WSL then has
hooks that are not executable, and git does not run those: it prints `hint: The 'pre-push' hook was ignored because
it's not set as executable` and goes on, so every push and commit is unchecked, silently. Only `pre-push` and
`pre-commit` need the bit (`claude-stop` is started as `bash scripts/hooks/claude-stop`, `_testing.sh` is sourced).

**Environment.** git runs a hook with the variables of the operation in progress. `GIT_INDEX_FILE` is the one that
matters: for `git commit -a` and `git commit <path>` it names the temporary index of the commit that is being made, and
a spec that runs `git add` in a temporary repository would write into it and break that commit. `testing_run` removes
`GIT_INDEX_FILE`, `GIT_DIR`, `GIT_WORK_TREE`, `GIT_PREFIX`, `GIT_COMMON_DIR`, `GIT_OBJECT_DIRECTORY`,
`GIT_ALTERNATE_OBJECT_DIRECTORIES`, `GIT_NAMESPACE` and the `GIT_AUTHOR_*` / `GIT_COMMITTER_*` names before it starts
the runner, so specs see a git environment of their own and `git commit -a` and `git commit <path>` work. (The runner
looks at the working tree either way, see below.)

## pre-push

```sh
printf '%s\n' "$refs" | testing ci hook main-red --root=.   # exit 1 only with ci_remote.main_red = "refuse"
testing verify . --stamp "$GIT_DIR/testing/stamp.json" && exit 0
testing stamp . --cached --order priority --reporter agent --out "$GIT_DIR/testing/stamp.json"
```

1. It refuses a push whose pushed commit is not `HEAD` (the run would test `HEAD`, not what is pushed) and a **dirty
   tree** (`git status --porcelain` is not empty: what would be tested is not what is pushed; `.deps/`, the checkouts of
   the dependencies, is left out: its content is part of the keys), with a message that says what to do. An annotated
   tag is peeled to the commit it points to, so a tag on `HEAD` is a push of `HEAD`; a tag on another commit is refused
   like any other ref (`git push --tags` with an older tag among them is refused as a whole: check that commit out, or
   push with `--no-verify` on purpose). A push that has nothing to test
   (only deletions such as `git push origin --delete feature`, or nothing to push at all) ends the hook at once with
   exit 0: no tree check, no run. The same holds for a push of a notes ref to a notes ref
   (`git push origin refs/notes/testing`, the transport of `testing stamp --note`): it carries no code, and a notes
   commit is never `HEAD`. The remote name counts too: a notes commit pushed onto a branch
   (`refs/notes/testing:refs/heads/main`) is still refused like any other ref that is not `HEAD`. This is the answer to "does the hook check what is pushed": it checks `HEAD` of a clean
   tree, or it refuses.
2. It hands the pushed refs to `testing ci hook main-red`: is the hosted CI of `origin/main` red already? Like the
   guard step of the hook of `testing ci hook install` ([CI.md](CI.md), `testing.ci.main_red`) it asks GitHub for the
   last completed push run of the CI workflow on `ci_remote.branch` and, when that run is red, prints one line with the
   run, its commit, the red jobs and the link; the push goes on. Only `ci_remote.main_red = "refuse"` in `.testing.lua`
   turns a red run into a refused push (exit 1); `"off"` asks nothing. No token, no network, an origin off GitHub, a
   push without a branch (a tag) or a push of `testing ci land` never stop the push. A testing.nvim older than this
   step answers with exit 2 (an unknown subcommand); the hook takes that as "nothing to say" and goes on.
3. `testing verify` answers from the cache keys without running a spec ([CACHE.md](CACHE.md#stamp)). `verified` ends the
   hook with exit 0.
4. Anything else (`partial`, `changed`, `expired`, ...) runs the suite as `testing stamp`: a run on the cache with
   the failed and changed specs first and the compact `agent` reporter, which writes the stamp for the next push after a
   complete green run. A red run blocks the push with testing's exit code.

The stamp lives in the git directory (`.git/testing/stamp.json`): not in the tree (the tree stays clean) and not in a
throwaway state directory. A suite with files that have no key (clock, process, ...) can never be `verified`: every push
runs those files; the cache still makes the rest cheap.

`testing fast` (the planned two-phase fast loop) does not exist yet; the recipe uses what it will be made of
(`--cached --order priority --reporter agent`). When `testing fast` lands, replace the second command.

## pre-commit

```sh
testing run . --changed --cached --order priority --reporter agent
```

Only the fast path, and it says so: the specs the working tree can reach, from the cache where keys allow. That is a
**partial run**: exit 0 means "nothing failed among those", there is no sentinel, and when nothing is affected testing
says so ("nothing ran. This is not a green run").

Known limit: the run checks the **working tree**. With changes that are only partly staged it checks something other
than what is committed; the hook says so on stderr (`some changes are not staged`). Checking the index itself
(`git checkout-index --prefix=<tmp>/` into a temporary directory, then a run there) is not part of the recipe: the keys do
not depend on the path (`ci_cache_spec`), but the dependencies of the project (`lib.nvim`, ...) are found next to the
checkout or in `.deps`, which a temporary directory does not have, so a generic script cannot do it. A project that
can resolve its dependencies from environment variables alone can build it on top of `_testing.sh`; `git stash
--keep-index` is not recommended (an interrupted hook leaves the stash behind).

## Claude Code `Stop` hook

Register it in `.claude/settings.json` (or the user settings) yourself:

```json
{
  "hooks": {
    "Stop": [
      { "hooks": [ { "type": "command", "command": "bash scripts/hooks/claude-stop" } ] }
    ]
  }
}
```

`scripts/hooks/claude-stop` runs `testing run . --cached --order priority --reporter agent`. When that exits non-zero it
prints testing's own text to stderr and exits 2; otherwise it exits 0 and says nothing.

### Checkpoints: what is documented and what is not

Checked against the Claude Code hooks documentation (`code.claude.com/docs/en/hooks`, fetched **2026-10-07**; re-check
before relying on any of it, the behaviour belongs to Claude Code, not to testing.nvim):

| Statement | Status |
| --- | --- |
| The `Stop` event fires when Claude finishes responding, before the turn ends | documented |
| Exit code 2 of a `Stop` hook blocks the stop; stderr is shown to Claude as the reason | documented |
| The input on stdin is JSON with `hook_event_name`, `session_id`, `transcript_path`, `cwd`, `last_assistant_message`, `stop_hook_active` and more | documented (field list); the set of fields can change |
| Registration is `hooks` -> `Stop` -> a list of `{ "hooks": [ { "type": "command", "command": ... } ] }`; `Stop` has no matcher | documented |
| Default timeout of a command hook is 600 seconds | documented |
| **What `stop_hook_active` means** (that a Stop hook already blocked in this turn) and that it stops a loop | **not documented in what was fetched: an assumption** |
| Whether exit 2 on every turn can loop for ever without the guard | **not established** |
| Whether a hook that exits 2 interacts with a `PostToolUse` or other hook | **not examined** |
| Alternative `{"decision":"block","reason":...}` on exit 0 | documented, not used |

The script's loop guard (`stop_hook_active` true: let the stop through) rests on the first undocumented row. If the
meaning is different the guard is wrong in one of two directions: a red suite can stop the agent anyway, or a red suite
can keep it from ever stopping. Check it in your Claude Code version with a deliberately red suite before you depend on
it. A `PostToolUse` hook on file edits would be far too noisy and is not provided.

## What the hooks do not do

- They never print or compute "green". `verified` and the sentinel come from `testing verify` / `testing run` only.
- They are not a gate that cannot be skipped: `git push --no-verify` and a disabled hook bypass them. Server-side CI is
  the gate ([CI-CACHE.md](CI-CACHE.md)).
- They do not install themselves, configure Claude Code, or touch `.git/hooks`.
