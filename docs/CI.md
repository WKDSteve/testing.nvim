# `testing ci`: the pipeline of a repository

`testing ci` runs the whole check pipeline of a repository on this machine: formatting, lint, the suite,
conformance, whatever else the repository checks. One definition in the `ci` section of `.testing.lua`, the same
exit codes as a run, no cloud, no container, no shell scripts that copy each other.

For how the pieces fit together (shim, editor, hook, several repositories, hosted runner) see [WORKFLOW-CI.md](WORKFLOW-CI.md).

```
nvim -n -i NONE --headless -u NONE -l scripts/testing.lua ci [--profile=<name>] [--step=<a,b>] [--keep-going] [--reuse]
                                                              [--agent|--no-agent] [--json=<file>] [--junit=<file>]
                                                              [--state-dir=<dir>] [--events=<file>] [--suite-events=<file>] [--root=<dir>] [-- <suite options>]
```

Everything runs on this machine. `testing ci` is meant to do locally what a hosted CI runner does (a pipeline of
steps, deadlines, a proof of the tested state, reports), without GitHub or any other service.

## The `ci` section

```lua
-- .testing.lua
return {
  -- ... the rest of the configuration
  ci = {
    profiles = {
      fast = { "stylua", "luacheck" },          -- names: presets, steps below, or other profiles
      full = { "fast", "suite", "conformance" }, -- a profile may include a profile
    },
    default = "full",                           -- optional: `full`, or the only profile
    steps = {
      -- a preset, adjusted: `args` replaces the preset's default arguments
      luacheck = { preset = "luacheck", args = { "lua", "TESTS", "scripts", "plugin" } },
      -- a step of the repository: argv, never a shell line
      docs = {
        run = { "scripts/gen_docs.sh", "--check" },
        needs = { "pandoc" },
        env = { DOCS_ROOT = "${root}" },
        timeout = "2m",
        when = { os = { "windows", "linux" } },
      },
    },
  },
}
```

`ci.commit_timeouts = { <profile> = "90m" }` (optional) sets the deadline of one `testing ci commit` run per profile. Without
it every run of a commit (the pipeline of a whole repository, in its snapshot) is ended after 60 minutes with an `infra`
verdict; a long profile (bauten, e2e) that needs more under load names its own. It is read from the `.testing.lua` of the
commit being checked, applies only to the profile it names (an unknown profile or a bad duration is a problem of the
pipeline) and is not part of the pipeline hash, since it changes no verdict. The default is never raised by the tool:
a repository sets it on purpose.

A run at its deadline, or one that ended with a process still holding its output open, gives its verdict and frees
the slot of heavy runs 30 seconds after the run itself is gone (`ci commit` closes its end of the output).

`ci.reads = { "ui.nvim", "tasks.nvim" }` (optional) names the repositories a step reads below `$REPOS_DIR` beyond the
dependencies (`deps`), by folder name: a site that takes its pages from the checkouts of the plugins, a build that
bundles an engine. Only a check in WSL2 needs it, which mirrors these and no others
([below](#check-a-commit-testing-ci-commit)); the mirrors follow the HEAD of the checkouts. The checkouts of
`ci.workflow.checkouts` need no entry.

| Key of a step | Type | Meaning |
| --- | --- | --- |
| `preset` | name | A built-in step (below). Excludes `run`. |
| `run` | argv (list of strings) | The command. A first element ending in `.sh` runs under Git Bash on Windows (never the WSL launcher) and `bash` elsewhere; `.ps1` runs under `pwsh -NoProfile -File` (or `powershell`). A first element with a path separator is a file below the root; a bare name is looked up on PATH (`bash` and `pwsh` through the same lookup as scripts), and the path the check found is the one that is started. |
| `args` | list of strings | Presets only: replaces the preset's default arguments. For the suite and the other in-process presets: options of that command. |
| `needs` | list of tool names | Looked up before the first step. The first element of `run` is always needed. |
| `env` | `{ NAME = "value" }` | Merged over the inherited environment, for this step only. |
| `timeout` | ms, `"30s"`, `"2m"`, `"1h"` | Deadline of a process step (default 10 minutes). At the deadline the whole process tree is killed and the step is red. An in-process preset takes none (an error): it cannot be killed, the suite has its own `timeouts`. |
| `when` | `{ os = { "windows", "linux", "macos" } }` | Only on these systems; elsewhere the step is `skipped` and the run stays complete. |
| `stamp` | boolean | `suite` only: write the green stamp (`testing stamp`, default `true`) or not. |
| `before_land` | boolean | `testing ci land` and `ci commit --before-land` run the step on the commit before anything goes to GitHub. For a step of your own that takes seconds (a generated file, a format check); the presets stylua, luacheck, conformance and workflow-in-sync and every step of the profile `fast` need no line. Not allowed on the suite. A testing.nvim from before 2026-12-26 calls the key unknown. Default `false`. |
| `volatile` | boolean | The step reads state outside the tree (a claims folder, the network, a lock). A red run with such a step is never kept for its tree (`kept: tree … was red`): the next push runs again. Default `false`. |
| `skip_exit` | integer 1..255 | Process steps only: the exit code with which the step says it **skipped itself** (it could not check here, e.g. a tool it needs is missing). The step is then `skipped` with its last output line as the reason, the run is **partial** (`<step> skipped itself`: no proof, no sentinel) and the exit stays `0`. Any other non-zero exit is red. |

Placeholders, in `run`, `args` and `env` values: `${root}` (the project root) and `${deps.<name>}` (a dependency
found like `deps` of `.testing.lua`: `$<NAME>_DIR`, `.deps/<name>`, a sibling checkout, ...). Nothing else.

**Every problem in the section is an error** (exit `2`): an unknown key, a typo in a step, an unknown preset, a
profile cycle, a name that is neither a profile, a step nor a preset, `env` names that differ only in case (one
variable on Windows), a `timeout` on an in-process preset, an option in a suite step's `args` that runs no suite
(`--help`, `--cache-clear`, `--cache-stats`, `--list`, `--dry-run`, `--watch`; for `sheets`, `--list <file>` is a run). Elsewhere in `.testing.lua` a bad key is a warning and
the default stays; a pipeline with a typo must not run green.

Also refused before anything runs (exit `2`): a relative `run` path that leaves the root (`../x.sh`; use an absolute
path or `${deps.<name>}`), and an argument with a character cmd.exe interprets (`& | < > ^ % ! "`) for a step whose
command is a batch file (`.bat`/`.cmd` run through cmd.exe, whose quoting libuv does not do).

**Trust.** The `ci` section is part of `.testing.lua`, which runs as code anyway (the same trust as the project's
specs). Its steps add no shell (argv only; `${root}` and `${deps.<name>}` are the only placeholders, expanded once).
Process steps inherit the environment of `testing ci` with the step's `env` on top, as `scripts/ci.sh` did: the
tools a step runs (luacheck needs `LUA_PATH`) are not child editors, so the allowlist of `testing.child` does not
apply to them.

## Without writing a pipeline: the derived one

A Lua project (a `lua/` folder) that has **no `ci` section, or one without `profiles`**, gets its pipeline from what
the repository has:

| Step | When | Why |
| --- | --- | --- |
| `stylua` | `stylua.toml` or `.stylua.toml` | the project formats with stylua |
| `luacheck` | `.luacheckrc` | the project lints with luacheck (its own `include_files`/`exclude_files` decide what is read) |
| `suite` | discovery finds a spec file (`roots` and `spec_pattern` of `.testing.lua`, default `TESTS`; the same as `testing run` sees) | the project has specs |
| `conformance` | `conformance.gate = true` | the project made the conformance suite a gate |
| `surface` | `surface.track = true`, a `surface.baseline.json` and specs | the regression gate of [SURFACE.md](SURFACE.md): `testing surface --from <ir> --baseline surface.baseline.json --require-signed-baseline`, on Linux only (the baseline is written from a Linux run) |

The surface step reads the hits of the suite of the **same run**: `testing ci` hands it the suite's Result-IR (the
caller's `--json` after `--`, or a file of its own that is removed when the run ends). Without a suite in the run
(`--step=surface`) the step is an error, not a gate that passes without hits; with a surface step planned, `--reuse`
runs the suite anyway.

Profiles: `fast` (stylua and luacheck, the check before a push) and `full` (all of them), `full` is the default.
`testing ci list` says where each step came from (`derived: stylua (stylua.toml)`), the document `testing-ci/1` has
`derived` (step and reason), and a derived step whose tool is missing says how to leave it out. The same files give
the same steps on every machine: only the repository is read, never the machine.

A section without `profiles` adjusts what is derived instead of replacing it:

```lua
ci = {
  skip = { "luacheck" },                                       -- leave a derived step out (opt-out)
  steps = {
    stylua = { preset = "stylua", args = { "lua", "TESTS" } }, -- a derived step defined anew
    docs = { run = { "scripts/gen_docs.sh", "--check" } },     -- a step of its own: it joins `full`
  },
},
```

`skip` names only derived steps (anything else is an error), and leaving everything out is an error. A section
**with** `profiles` is used as written, nothing is derived and `skip` is an error there. A project that is not a Lua
project, or has none of the files above, needs a section (`testing ci` says so, exit `2`). `testing ci --repos`
still picks the repositories whose `.testing.lua` has a `ci` section: running every Lua project below a root is a
decision of its own.

## Presets

| Preset | Runs | Needs |
| --- | --- | --- |
| `stylua` | `stylua --check .` (`--check` is fixed, `args` replaces `.`: a step never turns into a formatter) | `stylua` |
| `luacheck` | `luacheck --formatter plain --codes . --exclude-files .deps/** .luarocks/** .claude/**` (`args` replaces everything after `--codes`; `.deps/` holds the checkouts of the dependencies, `.luarocks/` the rocks a workflow of its own may install and `.claude/` the worktrees of other sessions inside the checkout, and stylua skips those hidden folders by itself) | `luacheck` |
| `luals` | `lua-language-server --checklevel=Warning --check_format=pretty --check=. --configpath=<merged>` (`args` replaces `--check=.`, e.g. `{ "--check=lua" }`; a single file is not checked by LuaLS, name a directory; the configuration is built for the run, [below](#the-luals-preset-the-library-the-editor-gives-luals)). Never derived: a repo names it in a profile or runs `testing lint luals` | `lua-language-server` |
| `suite` | the suite, in this process (`testing stamp <root>`, or `testing run` with `stamp = false`) | |
| `conformance` | `testing conformance <root> --gate` in this process (a gate: without `--gate` it only reports) | |
| `surface` | `testing surface <root>` in this process | |
| `budget` | `testing budget <root>` in this process | |
| `check-start` | `testing check-start <root>` in this process: the apps of `sheets.apps` with `check_start` are asked without a window (`--check-start`, one line `appkit-check-start/1`), each check a case; no render is proven ([SHEETS.md](SHEETS.md#would-it-start-check_start-testing-check-start)). An app that is not built or gives no such line makes the step skipped, never green. Opt-in: named in a profile, the fast one | |
| `sheets` | `testing sheets run --root <root> --all` in this process: the test sheets of the repository ([SHEETS.md](SHEETS.md)); `args` replaces `--all` and selects or sets the engine (`--sheet <id>`, `--list <file>`, `--engine browser`, `--strict`). `--root` in `args` replaces the pipeline's root. A red sheet makes the step red, under `--strict` a skipped one too (not one a gate skips on purpose on CI: real clipboard, live, window steps, phone). Opt-in: named in a profile, e.g. the `browser` profile of a native app | |
| `workflow-in-sync` | `testing init <root> --workflow=public --check` in this process: `.github/workflows/ci.yml` is the one `ci.workflow` gives, byte for byte ([WORKFLOW-CI.md](WORKFLOW-CI.md#generated-from-testinglua---workflowpublic)). Opt-in: named in a profile | |

`stylua`, `luacheck` and `luals` are also the checks of [`testing lint`](#testing-lint-the-linters-on-the-changed-files):
each carries a `lint` descriptor (`files`: the tool takes the files to check, else it checks the whole workspace and
the findings are filtered; `fix`: the command `--fix` runs, only `stylua`; `ext`: the files it reads, `lua`;
`on_save = false`: never on save, `luals`). One description of a linter for the pipeline, the command line and the
editor.

### The `luals` preset: the library the editor gives LuaLS

`lua-language-server --check` reads only the `.luarc.json` of the workspace. The editor reads it too, but on top of
what its LSP setup injects: the Neovim runtime, LuaLS' own meta libraries and the `lua/` folder of every plugin the
code requires. Without that, `vim` is an undefined global and every type of a dependency is unknown: thousands of
findings the editor never shows (testing.nvim: about 6250, against 180 with the library). So every run of the preset
(a `testing ci` step, `testing lint luals`) writes a merged configuration into the project's state directory
(`stdpath("state")/testing/<project>-<hash>/luals.luarc.json`, below `--state-dir` when one is given) and passes it with
`--configpath=<file>`:

- **the keys of the repository's own file** (`.luarc.json`, else `.luarc.jsonc`), kept as they are. Comments and
  trailing commas are accepted; a key may be written flat (`"workspace.library"`), nested
  (`"workspace": { "library": ... }`), with or without the `Lua.` prefix, the forms LuaLS reads itself;
- **`workspace.library`**, when the repository does not set it: `$VIMRUNTIME/lua`, `${3rd}/luv/library`,
  `${3rd}/busted/library`, `${3rd}/luassert/library`, and `<dir>/lua` of every dependency the runner resolves for the
  project: the `deps` of `.testing.lua` (found the way `deps` are, docs/CONFIG.md) and lib.nvim, which the runner
  always needs. Never the project itself (LLS-02: a library is foreign code), never the root of a dependency (its
  `TESTS/` would answer a `require("harness")` of this project);
- **`workspace.ignoreDir`**: the repository's entries and `.claude`, `.deps`, `.git` (places that hold copies of
  the workspace).

A repository that sets `workspace.library` itself keeps it unchanged, and the step output says so: the key
**replaces** what an editor injects, so what the check sees is then the repository's responsibility (rule LLS-01:
a `.luarc.json` does not set `workspace.library`). A step whose own `args` name a `--configpath` keeps it. A missing
`$VIMRUNTIME` (the check runs from Neovim: `testing ci`, `testing lint`) or a dependency that cannot be found is a
problem of the run, exit `3`, never a smaller library; a `.luarc.json` that is no JSON is exit `2`. The step output
names the library (`library: $VIMRUNTIME/lua, ${3rd} luv busted luassert, lib.nvim; ignoreDir: ...`), and
`testing lint --json` carries it as the check's `notes`.

A `luals` step takes about a minute on a repository of this size (the runtime is indexed every time), so it does not
belong in a profile that runs before every push. testing.nvim keeps it in a profile of its own,
`strict = { "full", "luals" }`, next to `full` (the pre-push hook and the proofs) and `fast`:
`testing ci --profile=strict` is the whole pipeline with the LuaLS diagnostics held at zero. The hosted CI holds them
there too: `full` carries the step `luals-ci` (`scripts/luals-ci.sh`, `testing lint luals --all`), which runs on the
hosted ubuntu leg with the lua-language-server that `ci.workflow.luals` pins by its sha256 and skips everywhere else
(exit 77), so the pre-push hook and the local proofs do not pay the minute.

**Another repository to zero** (the fleet): no `workspace.library` in its `.luarc.json` (only `runtime.version`,
`workspace.checkThirdParty`, `workspace.ignoreDir` and its own diagnostics settings), every plugin it requires as a
dependency in `deps` of `.testing.lua`, then `testing lint luals --all` until it reports nothing (the measurement
is noisy: two runs in a row at zero, LLS-06/07), and a profile `strict = { "full", "luals" }` that keeps it there.
`testing init` writes that profile into the new `.testing.lua` as a comment (uncomment it: a `ci` section replaces the
derived pipeline, so the block names `fast`, `full` and `strict`). A repository that already has a `.luarc.json` with its
own `workspace.library` loses that key first: it replaces the library the editor gives LuaLS (LLS-01), and the measurement
would differ from the editor's.
The findings themselves are worked off with the rules of the LuaLS diagnostics (LLS-01 .. LLS-46 of the rules vault).

The in-process presets do not start `nvim -l` inside `nvim -l`: they run through `testing.cli` in the same process
and with the same services. The suite step is green only when its Result-IR says so: exit `0` without a result is
`infra` ("the suite wrote no result"), and a `--json` file left from an earlier run is not read. One exception: a
suite whose selection (`--affected`, `--changed`, `--since`, a `--shard` that got no file) reached no spec file ran
nothing on purpose; the step is `skipped` with the reason `nothing affected: ...`, the run is partial (`suite: nothing affected`), and a surface gate
after it is skipped too (there are no hits to compare). A selection that does reach spec files skips the surface gate
as well (`the suite ran a selection: its hits are not the whole surface`): its baseline is that of a whole run. Options after `--` go to the `suite` step: `testing ci -- --jobs 4`. Without a suite step
in the run, an option that selects part of the suite is an error, one that only says how it runs (`--cached`,
`--jobs`) is not used and said so (the base of `ci commit --quick -- --cached` runs only its red steps). An option that selects part of the suite (`--file`, `--filter`, `--tags`, `--shard`,
`--changed`, ... the ones `testing stamp` refuses) makes the whole run **partial**: no sentinel, and the document
says `partial_why = "suite options"`. A stamping suite step then runs as a plain run (a selection cannot earn a
stamp), so `testing ci --step=suite -- --file TESTS/x_spec.lua` checks one file.

A green suite whose own verdict is `green-partial` (a skipped case, an accepted flaky case, a stop) also makes the
run partial (`partial_why = "suite green-partial"`); a stamping step then writes no stamp and says so ("no stamp:
the suite is green-partial"), it is not red. Options after `--` that run no suite (`--cache-clear`, `--cache-stats`, `--help`,
`--list`, ...) are refused with exit `2`.

**The suite never touches your real state.** Whoever starts `testing ci` (a terminal, the hook, the editor, a
runner), the `suite` step runs with `XDG_STATE_HOME` and `XDG_CACHE_HOME` pointing at a scratch directory that is
removed afterwards (the step's own `env` wins), so a spec never writes into the real `stdpath("state")` or
`stdpath("cache")`. The document and the stamp are placed below the real state directory before that
(`--state-dir`, default `stdpath("state")`). The trace folders of a child that timed out or crashed (`testing-traces/<run>`,
[CHILD.md](CHILD.md)) are moved from the scratch directory to the real `stdpath("state")/testing-traces` before it
is removed (a folder of the same name there is filled file by file). A suite step whose own `env` sets
`XDG_STATE_HOME` keeps its traces where it put them.

A repository whose specs need more than that (a throwaway `NVIM_APPNAME`, a long `TEMP`) runs `testing ci` through its
`scripts/test.sh` (testing.nvim itself: `scripts/test.sh ci`; the `scripts/test.sh` that `testing init` writes has
the verb too, with `ci verify`, `ci list` and `ci hook` passed through), so the in-process suite gets the same
environment as a plain run. Such a wrapper asks for the real `stdpath("state")` before it isolates and passes it
as `--state-dir=<dir>`: the document and the suite's stamp go there (they would be lost with the scratch
directory), while the suite's own history stays isolated. A shared cache (`TESTING_CACHE_HOME`) reaches the suite
with `scripts/test.sh ci -- --cached`.

Two full suites at once in the same checkout (two chats, a terminal next to an editor run) make the process specs
(`ci_runner_guard_spec`, `ci_editor_spec`) run into their timeouts, although each is green alone. testing.nvim's own
`scripts/test.sh` therefore keeps `suite-lock-<checksum>` in the real state directory (`scripts/suite-lock.sh`) for a
plain run and for `ci`, and a second full suite prints a warning naming the pid of the first. It only warns: a lock of
a dead pid, or older than 6 hours (`SUITE_LOCK_MAX_AGE` seconds), is taken over silently, and a partial run
(`--file`, `--filter`, `--list`, `--changed`), `ci verify` and the other subcommands take no lock. Work in a worktree of your own.
The `scripts/test.sh` that `testing init` writes does the same: it loads `scripts/suite-lock.sh` from the testing.nvim checkout it
resolved, asks its `suite_lock_full` what is a partial run (an older checkout without the function: the same list of
flags), skips the check when that checkout has no such file (it never releases the lock: a dead pid is taken over), and
names its throwaway state directory in `$TESTING_THROWAWAY_STATE`; `testing init --update` brings the template into a
repository.

A worktree is a checkout of its own: the lock is keyed by the checkout's path, so a run in a worktree (yours, or the
one `ci commit` and `ci --snapshot` make) neither waits for nor warns about a run in the main checkout. What still
orders heavy runs is the machine-wide queue ([below](#one-heavy-run-at-a-time-the-queue)), on purpose: the timeouts
come from the load of the machine, not from the checkout (`TESTING_QUEUE_SLOTS=<n>` lets n go at once where the
machine takes it).

## An old dependency checkout

A local run (`testing run`, the suite of `testing ci`, `ci commit` without WSL) says in one line when a checkout it
takes a dependency from lies behind what the hosted CI takes: `origin/ci-verified`, else `origin/main`.

```
testing: note: old dependency checkout: lib.nvim 3 commit(s) behind origin/ci-verified (git -C <dir> pull)
```

It reads the local refs only, as last fetched (no network), and starts git only for a checkout that is not on that
commit. It changes neither the verdict nor the exit code nor a cache key. It is silent on CI (`CI` set), for a checkout
with commits of its own, and in the runs `ci commit` starts (`TESTING_BEHIND=off`; `ci commit` has said it). `--wsl`
and `--on` have lines of their own.

## A run

- The profile is `--profile`, else `ci.default`. `--step=a,b` runs only those steps: a **partial** run, which never
  prints the sentinel and is marked `partial` in the document.
- Before the first step every tool of the selected steps is looked up. A missing tool or dependency is exit `3`
  and nothing runs; the message names the step, the tool and where it was searched.
- Steps run one after the other, **fail-fast**: after a red step the rest is `skipped`. `--keep-going` runs every
  step and reports all red ones (one run, all findings).
- Process steps stream their output line by line. A deadline ends the whole process tree
  (`lib.nvim.system.job`, `kill_tree`): POSIX process group, Windows `taskkill /T`.
- A run is also partial when every step was skipped for this system (`no step ran on <os>`) and when the working
  tree changed during the run (a step wrote files: `tree_changed`).
- The processes `testing ci` starts itself (git facts, tool versions) are started together, not one after the other.
- A tool found on PATH as a scoop shim (`<name>.exe` next to `<name>.shim`) is started as the program the shim names,
  for the step and for its `--version`: a shim starts its program suspended, and one that ends before resuming it
  leaves the program suspended for good, holding the pipes of whoever started the run (a `git push` and its pre-push
  hook). A shim with arguments of its own (`args = ...`) stays the shim.

## Verify: is this state already proven?

```
testing ci verify [--profile=<name>] [--json] [--allow-dirty] [--max-age=<7d>] [--state-dir=<dir>] [--root=<dir>]
```

Nothing is run. `verify` reads `ci-<profile>.json` (the last complete run of the profile) and compares it with now:
the tree (`HEAD^{tree}`: a rebase or a reworded commit keeps the proof), the system, Neovim, the hash of the
resolved pipeline and the version of every tool of the profile. The suite is asked last, through `testing verify`
on its stamp ([CLI.md](CLI.md#stamp-and-verify)), which brings the trust levels of a stamp along (a local stamp is
no proof in CI, `--require-hmac`).

A tool that started but does not answer its `--version` within 10 s (a busy machine; a scoop shim that is slow to
resume its program) is asked once more and waits up to 60 s: no answer is not another version. Only another answer,
or none twice (`now no answer`), rejects the proof; a probe that does not answer is ended with its whole tree.

| Answer | Meaning | Exit |
| --- | --- | --- |
| `verified` | same tree, system, Neovim, pipeline and tools, the suite's stamp verifies; the last line is `TESTING_CI_OK` | `0` |
| `changed` | another tree (or the suite's stamp says `changed`); `run again:` names the steps that must run | `1` |
| `rejected` | Neovim, the pipeline, a tool version or the system differs, or a tool is missing | `1` |
| `dirty` | `git status` is not empty (`--allow-dirty` overrules, explicitly) | `1` |
| `expired` | the proof is older than `--max-age` (default `7d`) | `1` |
| `untrusted`, `partial`, `invalid`, `no-stamp` | as for `testing verify`; `no-stamp` is also: no complete run of this profile yet | `1` |

`invalid` also covers a document that is no proof: red, partial, on a dirty tree, or a tree that changed during the
run. `--json` prints the document `testing-ci-verify/1` (`status`, `verified`, `profile`, `tree`, `proof_tree`,
`suite`, `reasons`, `rerun`). A usage error is `2`, an internal failure `3`.

**A change no spec can see** (a README, a docs file) changes the tree but not the suite's stamp: `verify` says
`changed` with `suite: verified` and `rerun` without the suite, and `testing ci --reuse` then skips the suite
(`reused: its stamp verifies`) and runs the other steps, so the new tree is proven within seconds. `--reuse` never
skips a suite whose stamp does not verify, and a suite with options after `--` always runs.

## Check a commit: `testing ci commit`

```
testing ci commit <rev>... | --range=<a>..<b> | --since=<time>  [--base=<rev>] [--profile=<name>] [--force] [--keep]
testing ci commit --repos-root=<dir> --since=<time> [--repos-include=<a,b>] [--repos-exclude=<a,b>]
                           [--include-docs] [--quick] [--json=<file>] [--agent|--no-agent] [--state-dir=<dir>]
                           [--root=<dir>] [-- <suite options>]
```

The question of a review: does this commit break something? `testing ci commit` answers it for the commit, not for
the working tree. Each commit is checked out into a detached `git worktree` of its own below the state directory
(`testing/snap/`; on Windows below the temp directory, `%TEMP%\testing\snap\`), and the pipeline runs there in a
child process (`testing ci --keep-going`, a throwaway state directory). Why not the state directory on Windows: it
lies below `AppData`, and a packaged app (MSIX, such as the Claude desktop app) writes there into a private copy that
WSL and a container engine cannot see, so a container spec of the snapshot failed with "no such file or directory"
while it was green in the working tree; the temp directory is not redirected. The working tree, the index and the branches are never touched, so another session may keep editing,
committing and rebasing in the same checkout: its uncommitted work cannot turn the result red. A snapshot that cannot
be checked out says why: `git worktree add <sha>: timed out after <n> s (exit 124)`, or `exit <code>` with git's
stderr (its stdout when stderr is empty); `git worktree add` has its own limit (`snapshot.WORKTREE_ADD_LIMIT_MS`, 300 s:
a large checkout writes every file, and tasks-vault's took longer than 120 s under load), the other git calls keep
theirs (`snapshot.GIT_LIMIT_MS`, 120 s).

**Where the snapshots lie: `TESTING_SNAPSHOT_DIR`.** The environment variable puts the base of all snapshots (fresh
ones, the warm snapshot of each repository, and what `sweep` clears) into the directory it names, in place of the
default above; a blank value counts as unset. The default stays as it is (`%TEMP%\testing\snap` on Windows, the
state directory elsewhere): nothing falls back to another drive on its own, the variable is the one way to move the
snapshots (decided 2026-12-13). Set it per machine where the default lies on a small or full disk (the system drive
C:, where `%TEMP%` is, had 200 MB free on 2026-12-12 while the drives of the checkouts had hundreds of GB), for
example `setx TESTING_SNAPSHOT_DIR D:\testing-snap`; `setup-claude-code.ps1` of the nvim config sets it like the other
`TESTING_*` variables. The directory must be one that WSL and a container engine see: not below `AppData` (see
above). The child editors of the specs get the variable too (`testing.child.env`). Before
`testing ci commit` and `testing ci --snapshot` (and so the pre-push hook) make a snapshot, they check the free space
below the base: under `snapshot.MIN_FREE_BYTES` (2 GiB) the check ends INFRA (exit 3) with
`only <n> MB free below <base> (needs 2048 MB): set TESTING_SNAPSHOT_DIR to a directory on a disk with room (for example TESTING_SNAPSHOT_DIR=D:/testing-snap; ...`,
not halfway inside a build.

**LuaLS first.** When the hosted CI has a luals stage (`ci.workflow.luals`), the pipeline has a step with the `luals`
preset and `lua-language-server` is on PATH, `ci commit` (whole and `--quick`) runs that step on the snapshot before
anything else (`testing lint <it> --all`: `ci commit <sha>: LuaLS first (step luals), before the suite`). The rule is
that of `ci land` (below): a finding counts when the base does not have it, compared without its position; the check
of the base is kept per base commit and shared with `ci land` (`testing/land-luals/`). A new finding ends the check at
once as a `regression` with the findings as its new items (`LuaLS finds <n> new finding(s) against <base>; the suite
does not run`): the suite never starts, so a full run that waited an hour in the queue is not spent on a duplicate
field. Nothing new is kept for the tree of the commit and its base (`LuaLS: nothing new against <base>`), and `ci land`
of the same tree on the same base does not run LuaLS again. A LuaLS without a verdict, a missing tool or a repository
without the stage lets the suite run with a line saying so (the hosted CI checks LuaLS). A LuaLS that was ended at its
time limit has no result either, but it never counts as green: the suite runs, and a commit that would be green is
`infra` (exit 3), not kept.

A red run is not the end: the red steps (only those) run again on the snapshot of the base (`--base`, default the
first parent), and every finding is sorted:

- **new**: red at the commit, not at the base: the commit broke it;
- **known**: red at both: it was red before, the commit did not cause it;
- **fixed**: red at the base, not at the commit (only within the steps red at the commit).

A new finding of the suite is confirmed before it counts: its spec files run again at the commit
(`--step=<suite> -- --file <file>`), up to `testing.ci.commit.CONFIRM_ATTEMPTS` times (3), stopping at the first
rerun that is not red. A finding still red after every attempt stays as it is; a step that takes no file
selection keeps its new findings as they are too. The rerun drops `-x`, `--maxfail`, `--time-budget`, `--shard` and
`--skip-uncacheable` from the options after `--`: a named file that did not run would read as flaky. More than one rerun exists because a single rerun is not always
enough: a busy machine (several self-hosted runners, several sessions) can keep a load-sensitive spec red across
one rerun too, which is what turned a whole-sheet case of `gitsuite.nvim`'s `TESTS/sheets_spec.lua` into a false
`regression` (task `ALL/app-ci-wird-rot-wenn-mehrere-runner-gleichzeitig-laufen` and
`gitsuite.nvim/sheets-spec-ein-ganzes-blatt-laeuft-als-ein-fall-und-reisst` of the tasks-vault).

The suite at the base is not run whole either: it gets a `--file` for every spec file that is red at the commit (a
finding of the commit is in one of them). The whole suite runs at the base when that cannot be said for sure: the
suite options already select (`--file`, `--changed`, `--only`), the suite step is red without a finding that has a
file, or a red file does not exist at the base (a renamed spec file). A red `surface` gate takes the suite along to
the base, whole: the gate reads its hits from the suite of the same run, so alone it would be an error there and the
verdict `unclassified`. Under `--quick` the gate does not run at the commit either: a suite that ran a selection
(`--affected`, `--file`, ...) exercised part of the plugin, and the gate skips itself (`the suite ran a selection`)
instead of reading every entry the other specs reach as a regression. With `--cached` among the suite options
(`testing ci commit <rev> -- --cached`) the commit, its base and the runs in the working tree share one cache: a
snapshot is a `git worktree` of the repository, and the cache folder of a worktree is that of its main checkout (see
[CACHE.md](CACHE.md)). A spec file whose inputs did not change between them does not run again.

Nor is a red browser step (Playwright). When its red tests are known (the findings of the summary name file and line),
its command at the base gets `<file>:<line>` for each of them and `--shard=1/1` (a shard set by the configuration would
split the selection again). The line is used only when the spec file is the same at the base and at the commit; a
changed spec file runs as a whole file. This works for a step that runs `pnpm`, `yarn` or `npm` with a script ending in
`playwright test`, or that names `playwright test` itself. The step runs whole at the base, and one line says why, when
the command is another one, a red finding names no test, the list of findings was cut, a red file is not at the base or
its name is more than letters, digits, `.`, `_`, `-` and `/`, or when the narrowed run is red without a finding (no test
matched, or the testing.nvim of the base knows no `--step-args`). Only the findings of the commit are compared, so a
test that did not run at the base can never count as fixed. `testing ci --step=<name> --step-args='{"<name>":[...]}'`
runs a step this way by hand.

**`--wsl`: the same check in WSL2, about ten times faster.** On Windows, starting processes, the file system and the
virus scanner make a suite whose spec files start editors slow: testing.nvim's whole suite took 64 s in WSL2 against
about 650 s on Windows on the same PC (2026-11-09). `testing ci commit <rev>... --wsl` keeps a mirror below
`~/.cache/testing-wsl/` inside WSL (the Linux file system; a checkout below `/mnt/c` is as slow as Windows), fetches the
repository and its dependencies from the Windows checkouts (the dependencies at their committed HEAD: their uncommitted
changes are not seen), runs the ordinary `ci commit` there and prints its report and exit code here. A dependency
checkout whose HEAD lies behind `origin/ci-verified` (else `origin/main`, as last fetched) is named before the run
(`testing: wsl: lib.nvim is 3 commit(s) behind origin/ci-verified ...: git -C <dir> pull brings it up`): the mirror
follows that HEAD, and an old dependency makes findings fixed there look like regressions. A checkout that is a linked worktree
(`git worktree add`, one per parallel session) is mirrored from the shared repository at the worktree's HEAD: its
`.git` file names a Windows path git in WSL cannot follow; when WSL cannot reach that repository, one line says so. A dependency folder without any `.git` (an unpacked archive) ends the run before the wait for the mirror, naming the folder and its `$<NAME>_DIR`. The
workspace trust is checked on the Windows side first, as without `--wsl` (the root, and the `.testing.lua` each checked
commit carries; `--trust`/`--trust-once` work the same): an untrusted repository ends with the refusal, exit 2, before
anything goes to WSL2, whose mirror runs as trusted (WSL2 sees `/mnt/c`, it is no boundary). The revisions
(`HEAD`, a branch, `@{upstream}`, both ends of `--range`, `--base`) are turned into commit ids here first: in the mirror
those names would be its own refs. The mirror fetches each of those commits by its id, so a `--base=origin/main` that is
on no local branch (fetched, not pulled) is found; a commit the Windows checkout lacks ends the check with
`testing: wsl: commit <id> is not in the checkout of <repo> ...: git fetch there, or check with --no-wsl`. The
third-party checkouts the hosted CI pins (`ci.workflow.checkouts` with a full commit id: neo-tree.nvim, gitsigns.nvim)
are laid out at their pins too: one clone per repository from GitHub below `~/.cache/testing-wsl/.pins/<owner>/<name>`,
one worktree per pin beside it (`<name>@<sha>`, kept for the next check), handed to the run as `$<NAME>_DIR`
(`NEO_TREE_NVIM_DIR`); a pin that cannot be fetched is named, and the check runs without it. A checkout at
`ci-verified` is mirrored like a dependency. The run gets `REPOS_DIR` set to a folder (`~/.cache/testing-wsl/.repos`)
that holds what this repository needs and nothing else: its dependencies, those checkouts, and what `ci.reads` of its
`.testing.lua` names, each at the HEAD of its Windows checkout. Copies another check left there are set aside
(`.idle`) and come back by a rename when they are needed again. Every other repository below the Windows `REPOS_DIR` is
a link to nowhere in that folder: a build that reads one finds nothing, never an old copy, and the run names it after
the verdict (`ci commit WARNING undeclared read: this run read ui.nvim below REPOS_DIR and found nothing there ...`).
The verdict itself does not change: what a build leaves out without failing shows only in that line. A name in
`ci.reads` without a checkout is said before the run, and so is a checkout that lies behind its remote, as for a
dependency. Options of this side never go into WSL (`--root`, `--json`, `--state-dir`, a
`--cache-dir` of the suite: Windows paths). It takes no turn in the queue (a minute must not wait behind a Windows run
of ten) and writes its metrics line with `os = "wsl"`; two `--wsl` checks at once wait for each other on a lock of
the mirror (`flock`), since the second would check the dependencies out under the first one's suite. The lock is held
by the shell of the check alone: nothing it starts inherits the lock's file descriptor, so a process left behind (a
stopped, orphaned sheet child, say) cannot keep it. Every process of a check carries `TESTING_WSL_RUN` (the mirror's
path) in its environment; what still carries it when the check ends is ended (`SIGCONT`, `SIGKILL`), and so is the
leftover of an earlier check whose shell was killed, before the next check checks anything out. A check that finds
the lock taken says so at once, again after a minute and then every ten minutes, with the holder and the other waiting
checks (`testing: wsl: waiting for the mirror lock ... (0 s), held by: 4711 lib.nvim@0123abcd full for 3 min (2 other
check(s) waiting: ui.nvim@89ab0123 quick for 40 s; ...)`; a holder without a note of its own is named by pid, state and
command). `testing queue` lists them too. Which of the waiting ones gets the lock next is up to `flock`: no place in a
line is told. It waits without a limit: the time limit of a check in
WSL (two hours) counts from the moment it holds the lock, not while it waits its turn. A check past the limit is ended
and says so (`ci commit INFRA --wsl: the run in WSL left no document (exit 124, in the phase <phase>): ... held the mirror lock longer than
120 min and was stopped`, exit 3); any run in WSL that leaves no document ends that way, never with exit 0. The `<phase>` is `waiting for the lock`, `mirror sync` or `check`;
a check that came to its end says how long each took (`ci commit: in WSL2 40 s waiting for the lock, 6 s mirror sync
(5 mirrors), 90 s check`). A holder in state `T` whose check is over is
such a leftover: ending that pid (`kill -CONT <pid>; kill -9 <pid>`) frees the lock. The export folder
(`TESTING_EXPORT_DIR`) is not written from inside WSL either (the variables are unset there, also when `WSLENV` hands them
down): it would see only the WSL state and replace the full export of Windows; the Windows process writes it afterwards.
What such a check brought back is in the export: the row's `ci_commit` (the youngest kept result, `origin: "wsl"`)
and `ci_proof` (the youngest proof of a tree) ([OUTPUT-FORMATS.md](OUTPUT-FORMATS.md)), with the system and the time.

**A clean result in WSL2 is the proof here too** (decided 2026-11-21), for a profile without a Windows-specific step
(a step whose `os` names `windows` and not `linux`): a clean, whole run (not `--quick`) is kept on this side as the
proof of its tree, marked `from_wsl` (`ci commit: N proof(s) from WSL2 kept here`), and for the commit that is `HEAD`
also as `ci-<profile>.json`. `ci verify` then answers `verified (profile <p>, ..., proven in WSL2)`, and the
`--snapshot` pre-push hook takes it as a kept proof. The system, the Neovim and the tool versions of such a proof are
WSL2's and are not compared; what is Windows-specific is checked by the windows leg of the hosted CI (rule `CI-06`).
On Linux and macOS a proof from WSL2 is never taken. A profile with a Windows-specific step still needs a run on
Windows: for it nothing is kept, and the line says why instead (`ci commit: no proof from WSL2 kept for <sha> (profile
full): step browser runs on Windows only, so ci verify and the pre-push hook need a run on Windows`).

**What is kept about a commit, without a run: `--recall`.** `testing ci commit <rev>... --recall [--json=<file>]`
runs nothing and takes no turn in the queue: it reads every kept result of the commits (quick and full, any base, also
those a check in WSL2 brought back, marked `from_wsl` and `system = "linux"`) and the proofs of their trees
(`ci-proofs/`, from `ci --snapshot`, a clean `ci commit` or WSL2). One line each (`ci commit abc1234 CLEAN (kept,
quick, wsl, linux)`, `... proof: tree ... green in profile full on linux (from WSL2)`), and `none (nothing kept; not
checked)` for a commit nothing is known about; exit 0 in every case, 2 without a commit or with `--range`, `--since`,
`--repos-root`, 3 for a revision git does not know. `--json` writes `testing-ci-commit/1` with `recall = true`, the
kept results in `commits`, `unknown` (the ids nothing is kept about) and `proofs` (`sha`, `tree`, `profile`,
`system`, `from_wsl`, `time`). A reader such as the review of ai-desktop asks this per commit instead of a run.

**`--quick` goes to WSL2 by itself.** On Windows, a `--quick` check of one repository runs in WSL2 without `--wsl`
when `wsl.exe` is there and no CI service runs it (`CI` unset); `--no-wsl` keeps it on Windows, and without WSL2 one line
says that it stays there. Before it goes, one short shell in WSL2 asks for what the steps of the profile start (nvim,
git, each step's `needs` and the program of its `run`, `pnpm.cmd` as `pnpm`; a Windows-only step not): when one is
missing there (or is only the Windows one below `/mnt/`), or WSL2 does not start at all, the check stays on Windows
with a line that names it (`ci commit --quick: WSL2 lacks cargo, cmake (what the steps start), the check runs on
Windows; ...`, `ci commit --quick: WSL2 does not start (exit ...: <its message>), ...`) instead of ending INFRA in
there without a verdict. `--wsl` as given asks the same question and never moves to Windows by itself: a missing tool ends it
at once with exit 3 and its name (`ci commit INFRA --wsl: WSL2 lacks cargo (what the steps start), nothing ran; ...`), before a
mirror is touched; a WSL2 that does not answer in time goes on, the run itself says what is wrong. The pipelines of the checked
commits are asked, not that of the checkout, and only for commits that start something there: documentation only, an empty
commit or a kept verdict needs no tool. Measured 2026-11-12 to 11-20 before this: 725 quick checks on Windows (median 170 s) against
one in WSL2. A full check goes to WSL2 only with `--wsl`, as before. Linux and macOS are not touched.
WSL needs `nvim`, `git` and the tools of the pipeline (`stylua`, `luacheck`, at the versions of
`testing.ci.workflow.TOOLS`) on its PATH; `~/.local/bin` is added (a shell started by `wsl.exe` reads no profile), so
the release binaries can live there without `sudo`: `wsl.exe -e bash scripts/wsl-tools.sh` installs stylua and
luacheck at those versions, Node 22 (for testing.nvim's contract step) and pnpm (`PNPM_VERSION`, as `packageManager`
of the Node repositories such as wkd; by that Node's npm, into `~/.local/bin`), checksums checked. Without a Linux pnpm,
WSL2 finds only the Windows shim below `/mnt/c`, which counts as missing (a quick check then stays on Windows). A missing one ends the check as `infra`, as on Windows. What is
Windows-specific is checked by the windows leg of the hosted CI. Not with `--repos-root`.
Green in the mirror says nothing about timing on a slow file system: the mirror is on ext4, and a spec that holds
a few hundred milliseconds can pass there and fail when the same checkout runs from `/mnt/<drive>` (the 9p mount, much
slower per file call). filetree.nvim's `native_watch_spec` was red for a day from `/mnt/e` while every `--wsl` run and
the hosted ubuntu leg stayed green (a stale time base, filetree.nvim `e760652`). A spec with a time window that touches
files is worth one run by hand from the mount (`wsl.exe -e bash -lc 'cd /mnt/e/repos/<repo> && scripts/test.sh --file
<spec>'`) before it is called done.

**`--quick`: each commit cheaply, the whole state once.** With `--quick` the suite at the commit runs only the spec
files the diff to the base reaches (`--affected=<base>`, the selection of [CACHE.md](CACHE.md)); the other steps run as
usual (lint takes seconds). At the base, where the diff to itself is empty, `--affected` is left out: the base takes the
red files of the commit as above, or the whole suite when those cannot be named. The verdict carries the word
(`ci commit abc1234 CLEAN quick full 4 steps exit 0`, `"quick": true` in the document), is kept apart from a full
result, and a clean quick run is **no proof** of the tree: the pre-push hook does not take it. The intended cadence:
`--quick` for every commit as it is made, one full `testing ci commit HEAD --base=@{upstream} -- --cached` before the
push (its clean result is the proof the hook takes); a red tip is narrowed down with `--range`. `--quick` refuses a
selection of its own after `--` (`--affected`, `--changed`, `--since`, `--file`, `--only`). A commit whose diff reaches
no spec file (a change of the workflow only) gets its own verdict, `nothing-affected` (exit `0`): the other steps ran
and are green, the suite ran nothing (`ci commit abc1234 NOTHING-AFFECTED quick full 4 steps, the suite reached no spec
file exit 0`). It is no proof of the tree either. In the editor `:Testing ci commit [--quick] [--wsl|--no-wsl] <rev>...`
passes the options on to the child, and the notified verdict carries the word (`ci commit: abc1234 clean quick ...`). A profile without a suite step (process steps only, see "Native
apps") has no spec files to select: `--quick` passes no `--affected` there and every step of the profile runs.

Braces that got lost on the way in are put back: Git Bash (`bash.exe`) started by a program that is not itself an MSYS
one (node's `execFileSync`, Python, PowerShell) expands `{...}` in its own arguments before `scripts/test.sh` runs, so
`--base=@{upstream}` arrives as `--base=@upstream`. A revision `@upstream`, `@u` or `@push` (also after a branch,
`main@upstream`, and as an end of `--range`) that names no commit is read as `@{upstream}`, `@{u}`, `@{push}`, with a
note on stderr; a branch that really has such a name stays what it is. `MSYS=noglob` in the caller's environment keeps
the braces (and the `*` of other arguments) as given.

A finding is its step, its file and its text, without line and column (they move between two commits; a `:<digits>`
in the text counts as any position, and so do the folders that are new for every run: the snapshot directory
`testing/snap/<sha8>-<random>` (also when the message is cut right after it, or names it as a Windows or WSL UNC
path such as `\\wsl.localhost\...`) and Neovim's temp folder `nvim.<user>/<random>/<n>`); equal findings count as
often as they occur. A spec file of the suite step that is red at the commit and at the base with another failing
check (a flaky suite: the timing hits another case each run) is one known finding "with another failure", not one new
and one fixed: what is left unmatched in a spec file at the commit is paired with what is left of the same file at the
base, one with one. That is weaker evidence than the same text twice and stronger than a regression: the verdict stays
`known-red`, the headline says `1 known (1 with another failure)` and the line shows both texts (`  known suite
TESTS/a.lua:5 FAIL filter-tab: ...  (red at the base with another failure: FAIL two-live: ...)`). A second failure in a
file that was red already, or a red file the base does not have, is still new; only the suite pairs (a new lint warning
in a file with others is new). A red process step without an error format of its own (a repository's `ui-test` or
`rust-test`) names its red tests from the failure lines of common runners: Vitest (` FAIL  <file> > <test>`), cargo
test (`test <path> ... FAILED`), pytest (`FAILED <file>::<test>`), unittest (`FAIL: <test> (<module.Class.test>)`)
and Playwright (the `failed` block of the summary of its list, line and dot reporters: `<file>:<line>:<col> › <title>`,
not the `flaky` block), so a test that turns red behind a step that was red already is new. A red step whose output
names no test (an exit code, a crash, a runner not in that list such as TAP) is compared as a whole; the headline then
says `1 known (1 compared as a whole)` and its line adds `(compared as a whole: a new failure inside it is not seen)`:
`known-red` is weaker there, give the step an `efm` of its own. The report shows the last output lines of such a step below its line (`| ...`, `tail` in the
document). A red step without a finding whose last lines say that it broke off before it checked anything (a lock
file, no network, an advisory database that cannot be read: `testing.ci.unchecked`) is `infra` with the reason
`could not check: <line>`, never `known-red`, also when the base breaks off the same way. The suite's list holds every red case (the reports print
the first 200). Of a tool's output the first 200 findings are kept: when such a list was cut the result says `inexact`,
and it is a false alarm rather than a false green: cut at the base, what found no partner counts as new; cut at the
commit with nothing new among the kept ones, the verdict is `unclassified` and a note says how many were not compared.

| Verdict | Meaning | Exit |
| --- | --- | --- |
| `clean` | the pipeline is green at the commit | `0` |
| `known-red` | red, and nothing of it is new | `0` |
| `flaky` | what was new is green on one of up to 3 reruns of its spec files at the commit (red under load only) | `0` |
| `superseded` | not run: while it waited in the queue, a run for a later commit of the same line (same repository and profile, a base that is this one's base or older) was there; that verdict covers this commit. Nothing is kept; while the later run has no verdict of its own the headline says `(unverified)` (`superseded_verified: false` in the JSON): if that run ends without a verdict (killed, a reboot, `infra`, a queue timeout) nobody checks this commit, so run it again with `--no-supersede`. Never for `--quick`, `--force`, `--keep` or a call of several commits. A later run that checks only part of the suite (`--file`, `--filter`, `--tags`, `--shard`, `-x`, a path after `--`, ...) covers nothing: it overtakes no one | `0` |
| `nothing-affected` | the pipeline is green and the suite's selection (`--quick`) reached no spec file: lint and the other steps ran, no spec did | `0` |
| `docs-only` / `empty` | the commit changes only documentation (`*.md`, `doc/`, `docs/`, `LICENSE*`, `CHANGELOG*`) or nothing; not run (`--include-docs` runs it). A file that matches a glob of `ci_commit.docs_as_code` in the `.testing.lua` the commit carries counts as code (a spec checks it, e.g. `{ "docs/NOTES/CDX/**" }`): a commit of such files runs, and `ci land` does not take it for documentation either | `0` |
| `regression` | at least one finding is new | `1` |
| `unclassified` | red, and there is no base (a root commit), the base did not run, a cut list of findings hides whether something is new, a red suite ran with `-x` / `--maxfail` after `--` (the spec files behind the stop did not run), or the suite left spec files unrun, green or red (`--time-budget` ran out; `unrun` of the suite step) with nothing new among the ones that ran, or the suite left spec files without a cache key out (`--skip-uncacheable`; `left_out` of the suite step) with nothing new among the others; a finding whose spec file did not run to the end at the base (`-x`, `--maxfail`, `--time-budget`, `--skip-uncacheable`, `--shard` hold there too; the base splits its own files into shards, so a file may sit in another shard there) is not counted as new and leaves the commit unclassified (the report names it: `not compared: <file> ...`), while a new finding in a file the base did run stays a `regression`; a spec file with a `timeout` or `crash` finding was not run to the end either: red that way at both ends it is not compared and leaves the commit unclassified (the report names file and reason, at most 20 and how many more), so a repository with flaky hangs sees `unclassified` more often; a red step that was ended at its time limit at the base is not compared either and leaves the commit unclassified, and one ended at its time limit at the commit makes a run without a new finding `infra` (exit 3); none of these is kept | `1` |
| `error` / `infra` | a usage or pipeline error / git, the snapshot or a tool failed; a run of `testing ci` that gave no verdict of its own names why first: ended at the deadline of one run (60 min, or the profile's `ci.commit_timeouts`), killed by a signal, or no readable document, with the step that was running (`testing ci was ended after 60 min, the deadline of ci commit for one run, during the step web-e2e: ...`), then its last output | `2` / `3` |

A step ended from outside (a signal, or exit code 137) is no result, like one at its time limit. Under Windows a killed
step reports no signal (`taskkill` ends it with code 1), so there it still looks like a red run.

Several commits (`<a> <b>`, `--range=<a>..<b>`, oldest first, at most 50): one report each, a tally line first, the
exit code is the worst. A result is kept per commit, profile, base, suite options and runner (the trees of testing.nvim and
lib.nvim, with their uncommitted changes) (`<state>/testing/<project>/ci-commit/`) and comes back at once
(`(kept result)`); a new runner checks again, `--force` runs it again anyway (after a change of a tool or another
dependency). `--keep` leaves the worktrees in place and names them; every call removes snapshots older than 12 h that
a crashed run left. A `clean` commit also leaves the proof of its tree for `testing ci --snapshot` and the pre-push hook
with `--snapshot` ([Prove HEAD without the working tree](#prove-head-without-the-working-tree-testing-ci---snapshot)): pushing it runs nothing again.

**The report is written for an agent first.** Its first line is the verdict
(`ci commit abc1234 REGRESSION 2 new, 1 known, 0 fixed (luacheck 2) exit 1`), then only the new findings
(`  new   luacheck lua/a.lua:3:5 unused variable x`), the first five known and the first five fixed findings named the
same way (which suite, which line; `  known suite: red` for a step red as a whole), the rest counted per step
(`  known luacheck: 12 more (red at the base too)`), and `rerun` with the command
that reproduces it. The terminal report (`--no-agent`) lists every finding. `--json=<file>` writes the document
`testing-ci-commit/1` (`schemas/testing-ci-commit/1/`, with a `.d.ts`): per commit `sha`, `base`, `verdict`, `exit`,
`changed_files`, `new`/`known`/`fixed`, `problems`, `rerun` and both `testing-ci/1` documents.

**A verdict speaks for one system.** The commit is checked where the command runs, so `CLEAN` on Windows says nothing
about a test that breaks on Linux. The report ends with `checked on windows only; the other systems: ...`, the document
carries `system`. After the push, `testing ci remote` shows the CI per system; that run decides. There is deliberately
no second run under WSL or in a container here: the worktree, the dependencies and the trust would each need a
translated path, and macOS would stay uncovered anyway. By hand it works: the specs run under WSL from `/mnt/<drive>`.

From a repository with the template's `scripts/test.sh`: `scripts/test.sh ci commit HEAD`. The script hands every
subcommand of `testing ci` on as its first argument (`verify`, `commit`, `remote`, `overview` and `land` with its
`--state-dir` after it; `list`, `hook`, `runner-guard`, `trust`, `land-branch`, `train` and `release` without), so
`scripts/test.sh ci land` works as well; `testing init --update` brings an older copy of the script up to date.

Since a time, and across repositories: `testing ci commit --since=<time>` checks every non-merge commit of `HEAD` newer
than the time (git's date: `2.days.ago`, `2026-11-01`), oldest first; `testing ci commit --repos-root=<dir>
--since=<time>` does it for every repository below the directory that has a `ci` section (the same detection as
`testing ci --repos-root`; `--repos-include=a,b` and `--repos-exclude=a,b` narrow it by name). That is the review of a
fleet run in one call: at most 50 commits in all, the output has a `== <repo>` section per repository and one summary
line (`ci commits 3 in 2 repositories: 1 regression, 2 clean exit 1`), the exit is the worst of all. A repository that
cannot be checked (no git repository, not trusted) is reported and exits 2 without stopping the others. With `--json`
the document is the same `testing-ci-commit/1`: every commit names its `repo`, and `repos` lists each repository
(`name`, `root`, `commits`, `exit`, `problem`).

From the editor: `:Testing ci commit [<rev>...] [--range=<a>..<b>] [--since=<time>] [--base=<rev>] [--profile=<name>]
[--force] [--root=<dir>]` (no revision: `HEAD`; the revisions complete from the latest commits). With `--since` and
`--repos-root=<dir>` (or `--repos`: the roots, include and exclude of the setting `ci.repos`) it checks several
repositories; a single project is asked about too, and the untrusted ones are asked about once before the child starts. The child runs `testing ci commit
--no-agent`, its output streams into a live buffer of its own (separate from the buffer of `:Testing ci`), and at the end
the notification names the verdict per commit. The quickfix list holds only the findings that are **new** at the commit
(`known` ones are red at the parent too and are not the commit's; with several repositories each item names its
repository); it opens only when there are some. One commit check per project at a time. The child may run 15 minutes per
commit, at least an hour and at most 12 hours (a range, `--since` or several repositories count as the most commits one
call takes); then it is stopped as infrastructure (exit 3).

Limits: the dependencies are not frozen (both sides see the same ones: `$<NAME>_DIR`, the repository's `.deps/` or its
siblings, handed to the child as `$<NAME>_DIR`), so red that comes from a half-done dependency is known at both. A
load-sensitive spec may be red on one side only. Submodules are not checked out. The snapshot of a trusted repository
is trusted (`TESTING_TRUST=1` for the child, after the repository itself passed the trust gate). A root trusted through
the trust store is trusted for the `.testing.lua` it was trusted with: a commit that carries a different one is refused
(exit 2), because that file is what runs in the snapshot; `TESTING_TRUST_ROOTS`, `CI` and `TESTING_TRUST=1` trust the
root whatever the file says. Refused on the workstation like every run.

### Before the land: `ci commit <sha> --before-land`

The steps that take seconds and turn a hosted run red for nothing: a wrong format, a lint warning, a generated file nobody
made anew. `testing ci land` runs them before it pushes its check branch; `testing ci commit <sha> --before-land` runs
the same ones by hand. They are

- every step of the profile `fast`,
- the presets `stylua`, `luacheck`, `conformance` and `workflow-in-sync`, in whatever profile they stand,
- every step with `before_land = true`, after the others,
- and last LuaLS (the step with the `luals` preset), which takes minutes and is only started when the others hold nothing.

Never the suite. They run on a snapshot of the commit, and what is red is compared with the base as in every `ci commit`:
`REGRESSION before-land` names what is new, `KNOWN-RED before-land` what the base has already. A step the base does not
have counts as new as a whole. A commit of documentation only is checked too, since it can leave a generated file behind.
A step whose tool is missing here is named (`<n> not checked here`) and holds nothing. A step or a LuaLS that was ended at
its time limit has no result: `INFRA`, exit 3, never green.

What a step found is kept per tree and base (`<state dir>/testing/before-land/`), also from a whole or a `--quick`
`ci commit` that ended without a new finding, so the same tree is not checked twice; `--force` runs the steps again. It
is no proof of the tree: `ci verify`, `--recall` and the pre-push hook know nothing of it. The steps keep the normal CPU
priority, since somebody waits for them. Not together with `--quick`, `--profile`, `--wsl`, `--on` or options after `--`.

## On Linux and in the devcontainer: `testing ci --on`

```
testing ci --on=host,linux [the options of testing ci]
testing ci --on=darwin-like
testing ci --on=devcontainer
testing ci verify --on=linux
```

The pipeline runs on each target in turn: `host` is this machine (the run without `--on`), `linux` a container of the
image of [`containers/ci/Containerfile`](../containers/ci/Containerfile) (`localhost/testing-ci:3`: Debian trixie,
nvim 0.12.2, stylua 2.5.2, luacheck 1.2.0 as the hosted CI, git of the Debian release; every download checked
against a sha256 fixed in the file, the base image pinned by digest), `darwin-like` the image of
[`containers/darwin-like/Containerfile`](../containers/darwin-like/Containerfile) (`localhost/testing-darwin-like:2`,
see [below](#the-darwin-like-target-macos-error-classes-without-macos)), `devcontainer` the image of
the repository's `.devcontainer/devcontainer.json` (`image`, or `build.dockerfile`, built once and tagged by the
digest of the Dockerfile and the `build` section, not of the files of the build context; it needs nvim and the tools
of the steps). The engine is Podman (`testing.container`,
`$TESTING_CONTAINER_ENGINE`); the image is built once, with the network:

```
podman build --tag localhost/testing-ci:3 containers/ci
```

In the container `testing ci` runs again on the repository. It is mounted **read-only** (below `/src`; the runner's
checkout and every dependency checkout too) and **copied** into the container's own file system before the run
(`/tmp/ci/repo`, `/tmp/ci/deps/<name>`, `$<NAME>_DIR` pointing at the copies): through the mount of a Windows drive
(Podman on WSL, 9p) every file lookup of a `require` or a git call costs milliseconds, and a suite ran twice as long
with its deadlines broken. Of a git checkout only what git sees is copied (the tracked files, the untracked ones that
are not ignored, and `.git`): lib.nvim took 75 s and 53 MB instead of 181 to 266 s and 117 MB (2026-11-15, Podman on
WSL, under load). Without git or tar in the image (darwin-like has no tar), for a plain folder, and for a linked
worktree (its `.git` names a path of the host) the whole folder is copied. Podman before 4.0 has no `--passwd-entry`;
the run then ends before it starts, and the message says so. The copy goes with the container. One output folder is writable (the document and the
state of the inner run). The run is **not root**, as on a hosted runner: with Podman the user of this machine is the
user in there (`--userns=keep-id`), named `runner` with its HOME in `/tmp/home` (`--passwd-entry`; keep-id would take
the name of the engine's machine, `user` on WSL); docker keeps the image's user. The container has **no network**
unless the pipeline says so, its name is `testing-ci-<repo>-<target>` and it is removed when it ends:

```lua
ci = {
  profiles = { ... },
  container = {
    image = "localhost/my-ci:3",  -- the image of the `linux` target (default localhost/testing-ci:3)
    network = true,               -- the container may use the network (default: none)
  },
}
```

The report of each target is shown (the container's lines marked `[linux]`, when the container has ended), then one
table: a row per step, a column per target, the verdicts last. The exit code is the worst of the targets; the sentinel
only when every target ran its whole profile green (a partial run, a moved tree: none). A container run takes the
machine's queue like a suite; the engine ends the container after the deadline of two hours (Podman's `--timeout`),
also when the client that started it is gone. A container of the same name that is still running (another run of
this repository) is never stopped: the target is exit 3 and says so. Without the engine, its machine or the image a target is exit 3 with what to do (the targets before
it have run; a plain `testing ci` without `--on` never asks for the engine). `--on` does not go with `--snapshot`.

**The proof is per target.** The container sees the living working tree, not a snapshot: the commit, tree and state
of the checkout are read right before the container starts and again when it ended, and a change in between (an edit
of another session, a commit) makes the document `tree_changed` (`green-partial`), which is no proof. The document of
a container run comes back with `target`, `image` (the id of the image: what was proven is the run in that image),
`image_name`, this machine's time and the commit and tree of this checkout, and is kept beside
the host's: `ci.<target>.json`, and `ci-<profile>.<target>.json` for a complete run. `testing ci verify --on=linux`
reads that proof, never the host's: the tree, the pipeline, the age and the image id of now (the engine is asked;
without it the answer is `rejected`; a devcontainer image that is not built is not built by `verify`). The system,
Neovim and the tool versions are the image's and are not compared with this machine. `ci.container` (the network, the
image) is part of the pipeline's hash where it is set. The host's `ci.json` carries the container documents of the run under `targets`.

### The `darwin-like` target: macOS error classes without macOS

The image is **not macOS**, and a green run in it proves nothing about macOS. It fails where macOS would fail for one
of these reasons, before the hosted macOS run does:

| Class | In the image | Example it catches |
| --- | --- | --- |
| bash 3.2 | `/bin/bash` and `/bin/sh` are bash 3.2.57 (static, from the GNU sources) | `declare -A`, `${x,,}`, `mapfile`, `"${a[@]}"` of an empty array under `set -u` |
| BSD userland | Chimera Linux (FreeBSD's `sed`, `stat`, `grep`, `du`, `date`); the build checks `sed -i ''`, `stat -f` and that `grep -P` is refused | `sed -i 's/..'` without a suffix, `stat -c`, `grep -P` |
| `TMPDIR` behind a link | `TMPDIR=/var/folders/zz/.../T/`, `/var/folders` a link into `/private/var` | a realpath that no longer starts with the `TMPDIR` it is compared to |
| no extras | no Docker, git without extras | a script that assumes either |

As on macOS, the image has `ps` (procps: what `testing.child` reads the process table with to kill a tree) and the
run is not root.

A case-insensitive working tree is not reproduced: the run works on a copy in the container's own (case-sensitive) file
system. That class is covered by `--on=host` on a Windows machine and by the hosted Windows run. Not
reproduced at all: the ARM64 memory model, FSEvents, the GUI, the timing of the hosted runners.

The image is built once, with the network: `podman build --tag localhost/testing-darwin-like:2 containers/darwin-like`.
What it takes from the network is fixed in the Containerfile: the base images by digest and the bash sources by their
sha256 (checked against the GPG signature of ftp.gnu.org); another sum fails the build. Run it from the main checkout,
not from a linked worktree: the `.git` file of a worktree names a host path the container does not have, and every git
call of the suite fails there. The hosted macOS run has `suite` and `conformance` only, and so does this image (no
stylua, luacheck or node): `testing ci --on=darwin-like --step=suite,conformance`.
`ci.container.image` does not apply to this target (it is the `linux` target's).

## Land through the hosted CI: `testing ci land`

```
testing ci land [<rev>] [--root=<dir>] [--branch=main] [--remote=origin] [--timeout=<minutes>] [--keep] [--also=<name>] [--ignore-local] [--no-rebase] [--no-check] [--no-luals] [--no-queue] [--queue-wait=<minutes>] [--mac-later] [--mac-wait=<minutes>]
```

For a public repository the hosted runners are free and check all three systems; the machine then need not run the
long suite before a push at all. `testing ci land` pushes the commit to a check branch `ci/<repo>-<sha12>` (`<repo>` the repository's name, from a linked worktree too; made a valid ref name: leading dots and runs of dots are dropped, so a clone in `.tmp-x` lands as `ci/tmp-x-<sha12>`), waits for
the run of the CI workflow for exactly that commit (`testing ci remote`), and only when it is green moves `<branch>` to
it, as a plain fast-forward push. `<branch>` is never red; a red run leaves it where it was and names the red systems.
The first red system ends the wait, even while other systems still run (they show as `running`); the last line
is then `land: red (<system> <state>, ...); <remote>/<branch> does not move, nothing landed`.
A job that got no runner (`no_runner`: GitHub cancelled it before a step ran) is **no verdict**, not red (decided
2026-12-07), as long as nothing else failed: `land: no verdict for <sha>: no runner for <system>, nothing failed;
<remote>/<branch> does not move, the check branch ci/... stays`, then the rerun to start (`gh run rerun <id> --failed`)
and exit `3`, the code `land` already has for "no verdict" (git, GitHub, a timeout); no new exit code. The check branch
stays: a second `land` of the same commit waits for the rerun while it goes (`land: ci/<repo>-<sha> is there already
from an earlier land and its run still goes: waiting for it, no new run`) and takes its verdict, and lands at once when
the rerun is green already; without a rerun it pushes anew, for a new run. A `no_runner` next to a real failure stays red, also across workflows (`ci.workflow.land.also`):
a job without a runner in one workflow does not end the wait while another workflow still runs, and a red one wins
(exit `1`, the red workflow named), whatever the order. Only when no workflow is red and none still runs is it no
verdict. Inside one run the same holds: a job without a runner while other jobs of the run still go is waited for.
A timeout with a job without a runner keeps the check branch as well, and so does a timeout while the run still goes:
land the same commit again and it waits for that run instead of starting a second one, also when the check branch is
gone and only the run is left. When `<branch>` moved, the tip a land rebased is kept per commit and base
(`<state dir>/testing/land-rebased/`), so a second land of the commit onto the same base finds that run too.

**Landing without macOS** (`ci.workflow.land = { mac_later = true }` in `.testing.lua`, or `--mac-later` for one land;
decided 2026-12-23: GitHub's macOS runners were out for days and every land stood still). Off by default; without it
everything above holds. With it the narrow case below lands, nothing else:

- only the **macOS** job, and only one that never got a runner (`no_runner`: not one step ran); Linux (`ubuntu`) **and**
  Windows must both be there and `success`, any other cell green, every other workflow (`also`) green (the publish
  job alone does not count: it never runs on a check branch, and cancelling the run cancels it). A macOS job
  that ran and is red is red as always (exit `1`); a missing or red Linux or Windows cell never lands.
- when the macOS job **waited 30 minutes** for a runner in vain while everything else is green (decided 2026-12-24;
  `--mac-wait=<minutes>`, or `mac_wait = <minutes>` beside `mac_later`, 1 to 600; without `mac_later` it means
  nothing). The wait counts from the moment the job was created, over all attempts of the run; an attempt in which
  another job failed does not count. `land` reads the jobs anew right before it goes on: a macOS job that has its
  runner by then is waited for, and its verdict counts. The run itself is left alone (the push to `<branch>` makes
  macOS up); a queued job of the check branch ends or runs on its own.
- or, before that time is over, when the macOS job got no runner in **two attempts** of the run (GitHub cancelled it).
  In both cases no attempt may have run macOS red. `land`
  reads each attempt (`gh api repos/<o>/<r>/actions/runs/<id>/attempts/<n>/jobs`): an attempt counts as vain when the
  macOS job had no step and nothing else of that attempt failed (a red Linux job cancels the macOS job through
  fail-fast, which was no missing runner); a macOS job that ran and was red in any attempt holds the land (`no
  verdict`, even when the last attempt had no runner), and an attempt GitHub does not show holds it too. With one
  vain attempt `land` starts the job again itself, once per land (`gh run rerun <id> --failed`, `land: macOS got no
  runner for <sha> (run <id>): its job is started once more`), and waits on (the `--timeout` runs on). A rerun that
  fails, or a macOS job that gets its runner, changes nothing else: no verdict as before, or an ordinary landing.
- it ends with `land: <sha> landed on <branch>, macOS OPEN: Linux and Windows are green, the macOS job got no runner in
  <n> min (run <id>, <url>)` and exit `0`. A rebased round goes the same way, with its own run.
- two runs would now wait for a macOS runner for the same commit (the check branch's and `<branch>`'s), so `land`
  cancels the check run (`gh run cancel <id>`) once the run of `<branch>` shows a macOS job of its own (it looks for
  up to 5 minutes, holding its place in the land queue): only the run it waited for, and only while nothing but that
  waiting job is open in it (a job that has its runner stays). The open entry then names the run of `<branch>`, which
  is also what `ci remote` and `--open-mac` read, so the cancelled run is no red. Without such a run, or when the
  cancel is refused, the check run stays.
- nothing is forgotten: the entry is written to `<state dir>/testing/land-open-mac/<sha12>-<owner>_<repo>.json` (one
  file each, so lands of two repositories at once lose none) **before** `<branch>` moves; when it cannot be written,
  `land` does not land (`not landed, the check branch stays`, exit `3`), and when the push then fails the entry is taken
  away again. `testing ci land --open-mac` asks the hosted CI again for each: green on every system, or a descendant on
  the branch that is (the push of a newer commit overtakes the older run through `concurrency`, whose macOS job then
  never runs): `closed` (naming the descendant); macOS ran and is red: `macOS is RED` (a failure to fix, never started
  again); cancelled with steps (overtaken, stopped): `macOS was cancelled` (no finding, still open, `--rerun` starts it); the macOS job green while the run as a whole is not (still going, another system): `macOS is OPEN: the macOS job is green, the run is not (<state>)`; otherwise `macOS is OPEN: now <state>`. Each line names the commit as `<owner>/<repo>`. `--open-mac --rerun` starts the runs whose macOS job still has no
  runner again (`restarted`), nothing else. Exit `0` when nothing is open or red, `1` otherwise. `testing ci remote`
  shows the same commit as `no_runner` (`not-started`) on macOS, never as green.
- the macOS check is made up where it matters: the generated `already-verified` job counts only a check-branch run that
  concluded `success`, so the push of such a commit to `<branch>` runs the legs again (all three systems), and
  `publish-ci-verified` moves `ci-verified` only when that run is green on macOS too (`ci_workflow_spec` holds the
  `status=success` query). A consumer that checks out `ci-verified` never gets a commit macOS did not pass.
- **Tags and releases keep macOS mandatory**: land does not tag or release; a release reads a green `ci remote` of the
  tagged commit, and the macOS cell of a commit landed this way is not green until the run on `<branch>` made it up.
Green means the run is completed: while it is still in progress, jobs that are all green so far are no verdict (a job
created later or the run's own conclusion could still be red).
A push (of the check branch or of `<branch>`) runs the pre-push hook and may take minutes on a loaded machine; one that
fails or does not finish within 10 minutes (`git push did not finish within 10 min`) is not taken as failed blindly:
`land` asks the remote (`git ls-remote`), and when the branch is on the commit, or on a later commit that contains it
(a parallel push moved it on; fetched and checked with `git merge-base --is-ancestor`), it says `the push ... reported
..., but <sha> is there` and goes on (waits for the run, or lands). A push that fails without a message names its exit
code (`exit 128 without a message`).
A check branch whose commit text carries the CI's skip marker gets no run at all (`testing ci remote` says `skipped`
with no run): nothing was checked. Such a commit lands only when it changes documentation and nothing else (the files
`ci commit` reads as `DOCS-ONLY`), and the last line says `landed on <branch> WITHOUT a hosted run (docs only, skipped by
marker)`, never "green on the hosted CI". A commit that changes code stops with `skipped by marker in the commit text,
but code changed: <remote>/<branch> stays; reword the commit and land again` (exit 1); a quoted marker in a commit
body is enough to cause it. A commit that changes no file against the branch stops the same way, saying `and the commit
changes no file: nothing to land`. A real run whose jobs were all skipped is a run and lands as green.

Before the check branch is pushed, `land` looks at the runs of the commit once. Is the newest push run of every awaited
workflow green and completed already (an earlier `land` of the same commit gave up, or its push of `<branch>` failed),
`<branch>` moves at once: `land: <sha> is green already on the hosted CI on <its branch>: no new run, ...`, no check
branch, no second hosted run. Any other run seen then is told apart from the run of this push by its id, not by the
clocks of the machine and of GitHub: an older red one is no answer until the check branch has a run of its own; an
older one of the check branch still going is waited for (it checks the same commit) and its green completion is the
verdict. After the push only the runs of the check branch count: the same commit pushed to another branch at the same
time (a run cancelled there as a duplicate) is not the land's verdict. `no_run` ends
the wait (exit 3) only when after 300 s there is no run of the commit at all (`does the pushed workflow run on
ci/**?`) or only the older red one (`GitHub started no run ... the only run of the commit is an older one ...: rerun it
(gh run rerun <id>) or land again`); a queued or running run is waited for until `--timeout`.

`land` reads the run through the same adapter as `testing ci remote`: the token is `$TESTING_GITHUB_TOKEN`
(read-only), else `gh auth token` (on the workstation only the variable, the rule of `lua/testing/ci/main_red.lua`
too: no access to the account's login there). Without any token nothing could ever be read, so `land` does not wait:
right after the push it says `land: no verdict: no GitHub token: ...`, names `TESTING_GITHUB_TOKEN` and
`gh run list -R <repo> --branch ci/<repo>-<sha12>`, keeps the check branch and ends with exit `3` (no verdict, not
red). The hosted run goes on; land again with a token and its verdict counts. A `gh auth token` that only timed out is
not "no token": `land` waits and asks again.

- `<remote>/<branch>` (fetched) must be an ancestor of the commit. When another session landed meanwhile, `land`
  rebases the commits of `<merge-base>..<sha>` onto it itself, in a detached worktree of their own (the checkout, its
  branch and its working tree stay as they are; another session's edits never come into it), and lands the new tip (a
  new run: the rebased state was not checked): `land: origin/main moved meanwhile (<new main>): rebased <n> commit(s)
  onto it, <old> -> <new>; landing <new> (the branch here still points at <old>: git rebase origin/main)`. git signs the
  new commits as it signs any commit here (`commit.gpgsign`, the device key); when the commits as given are signed,
  every rebased one must be `G` (`%G?`). The local verdicts (below) are those of the commits as given. A conflict stops
  it with the files (`... conflicts in <files>; nothing changed here. Rebase onto origin/main by hand and land
  again`, exit 1), and so does a merge in the range or a rebased commit without a good signature; the worktree of the
  rebase is gone either way. `--no-rebase` stops at a moved `<branch>` as before (`it moved meanwhile (--no-rebase)`),
  for a caller that must keep the SHA. `land` never merges.
- A `<branch>` that moves while the hosted CI runs (another session lands in those 10 to 15 minutes) no longer ends
  the land after green: the green tip is rebased onto it the same way and checked anew, on a check branch of its own
  with a hosted run of its own (`land: <sha> is green, but origin/main moved meanwhile (<new main>): round 2 of 3, it
  is rebased onto it and checked anew`); the rebased state never lands on the verdict of the state before it. At most
  three rounds (`M.ROUNDS`) in all, then exit 1 (`... moved meanwhile (<new main>) again, after 3 rounds: origin/main
  does not hold still, nothing landed; land again when it does`). A conflict stops it as above. `--no-rebase` stops at once after green as
  well (`... moved meanwhile (<new main>) (--no-rebase): rebase and land again`). The local verdicts held the first
  round; the later rounds do not ask them again (the rebased commits were never checked here).
  The same holds when `<branch>` moves in the moment between the last look and the push of main: GitHub refuses the
  push (`cannot lock ref 'refs/heads/main': is at <x> but expected <y>`, or git's `fetch first` / non-fast-forward),
  land fetches again, sees the moved `<branch>` and takes the next round (`land: <sha> is green, but the push to main
  was refused, origin/main moved meanwhile (<new main>): <git's reason>`), within the same `M.ROUNDS`.
- **The line of lands** (`testing.ci.land_queue`, `--no-queue` skips it, `--queue-wait=<minutes>`, default 240, at most 270, bounds
  it). Two lands of one repository and branch on this machine used to overtake each other: the first green run ended at
  a main the second had moved, and its rebased state needed new hosted runs, up to the three rounds and no landing
  (2026-12-16). Now every land takes a lane of the queue before anything is pushed (the waiting land says on whom; `testing queue` shows the lane too, as `queue lane land (<repo> <branch>)`, with who holds it and who waits):
  - The lane is the identity of the repository, not a folder name: the normalized URL of the remote plus the target
    branch (`land-<hash>`), so every worktree and clone of it meets, and another repository or branch goes beside it.
    Only lands wait for each other; `ci commit` (lanes `ci` and `quick`) never waits behind one. One slot.
  - The slot is kept through all rounds and given back on landing, red, a conflict, exit 3 (a job without a runner
    too: whoever waits for the restart of a runner does not hold the others up) and an error. A killed land (Ctrl-C,
    kill) leaves a lock of a process that is gone, which the next look frees (a reused pid is told apart).
  - The waiting land says on whom (`waiting for land <sha> on origin/main (<repo>) (pid <n>, for <s> s)`, again every
    10 min), and the wait does not count against `--timeout` (that starts with the run). After `--queue-wait` it ends
    with exit 3, nothing pushed. A commit that is on `<remote>/<branch>` meanwhile ends the wait with exit 0.
  - No idle takeover for this lane: a land only waits for GitHub (no child, no CPU), which the queue's 10-minute idle
    rule would read as a hang. A holder that lives but hangs is taken over after 6 hours.
  - A commit that is green and completed on the hosted CI already needs no run, but its push moves the branch, which
    costs the holder a round: it cannot pass unseen. It waits 2 minutes at most, then lands beside the holder and says
    so (the holder's three rounds absorb it).
  - The commit that took the turn is the one that lands: `HEAD` of the worktree may move during a wait of hours, the
    SHA resolved when the land queued is used in every round. The metrics line of a land (`testing stats`) leaves the
    wait out of `duration_ms` and names it in `wait_ms`.
  - Not covered: a push from another machine, the cloud or by hand moves the branch as before; the three rounds stay
    the net for that. `TESTING_QUEUE=off` and a library call land without the line as well.
  The live sheet `TESTS/sheets/ci-land-worktree-live.sheet.lua` (`testing sheets run --live --sheet
  testing.ci-land-worktree-live`) lands in the public sandbox repository from a linked worktree with the pre-push hook
  installed: once plain, once onto a main that moved before, once onto a main that moved while the hosted CI ran.
- The local verdicts come first. The commits of `<remote>/<branch>..<sha>` are read oldest first, each with the newest
  kept `ci commit` result it has (the quick run after each commit, a full run; below every project of the state
  directory, so a check from a worktree or in WSL2 counts too): `regression` or `unclassified` makes the state red,
  `clean` makes it green again (the usual fix in the next commit), anything else or no result leaves it. Red at the tip:
  nothing is pushed, `land: 1 commit(s) of abc1234..def5678 are red in their local ci commit verdict; origin/main does
  not move`, one line per red commit with the verdict and its file (exit 1). This holds whatever the shell made of the
  exit code of that check (a `| tail` once hid a red quick run, and it landed). Fix it in a commit that checks `clean`,
  or check again (`testing ci commit <sha> --force`: the newest result counts); `--ignore-local` lands anyway.
- The quick steps before the check branch goes out, the same as `testing ci commit <sha> --before-land` (see "Before the
  land"): a finding the base does not have holds the land (`land: <n> new finding(s) in <sha> that origin/main does not
  have; nothing pushed:`, each with step, file and line, exit 1); what the base has already holds nothing. A step that was
  ended at its time limit has no result: nothing is pushed, exit 3. A check that could not be made at all says so in one
  line and the hosted CI decides. Not run for a commit that is green on the hosted CI already, nor with `--no-check`
  (which leaves out LuaLS as well).
- LuaLS before the check branch goes out: when the hosted CI has a luals stage (`ci.workflow.luals`), the pipeline has
  a step with the `luals` preset and `lua-language-server` is on PATH, `land` runs that step on the commit itself
  (`testing lint <it> --all` in a detached worktree of the commit in the temp directory: the whole workspace; a minute or more locally, several under load; a dependency of the library that worktree does not
  find is a run without a verdict). A finding holds the land when the base (`<remote>/<branch>`) does not have it
  already, in whatever file: a change can make LuaLS report in a file it does not touch (2026-12-07,
  `runlog.lua`), and each such round once cost ~15 min of hosted CI. Findings are compared without their position
  (file, message, code), so a finding whose line moved is not new; nothing is pushed (`land: LuaLS finds <n> new
  finding(s) in <sha> that origin/main does not have; nothing pushed:`, the findings, exit 1). A LuaLS that was ended at
  its time limit holds the land too (`no result, nothing pushed`, exit 3): land again when the machine is quieter. Findings the base has
  already are one line (`<n> on origin/main already`) and the land goes on: a red `origin/main` holds no land. The
  check of the base is kept per base commit below the state directory (`testing/land-luals/`), so lands on the same
  base run LuaLS once; it is only asked when the commit has findings. A base that cannot be checked makes every finding
  count. A red run without a finding it can read holds the land with the end of the run. A `ci commit` of the same tree
  against the same base that found nothing new (its LuaLS step before the suite) is taken as it is: `land: LuaLS: ci
  commit found nothing new in this tree against <base> (kept), not run again`. Clean says `land: LuaLS clean on <sha>`; a run without a verdict, a missing tool or a
  pipeline without such a step says so in one line and the hosted CI decides. Not run for a commit that is green on
  the hosted CI already, nor with `--no-luals` or `--no-check`.
  The check here is not the hosted one, and each run says where (`land: LuaLS 3.19.1 here, 3.18.2 on the hosted
  luals stage, a worktree instead of its checkout: ...`; `ci commit` says the same): the version on PATH against the
  one `ci.workflow.luals` pins, and always the place. Which type LuaLS infers for a field that several files assign
  (a spec fake of `usrcmds.ask` or of `release.system`) can hang on the order it reads the files in: on 2026-12-13 one
  commit was clean in the land worktree and had a `missing-parameter` in the session's worktree, with the same LuaLS
  3.19.1, and on the hosted stage (3.18.2). Clean here is therefore no proof for the hosted stage; a field a spec
  replaces gets a type annotation of its own (`---@type fun(...)`), so no order changes what it is.
- The workflow of the commit must run on `ci/**`: `ci.workflow.land = true` in `.testing.lua`, regenerated with
  `testing init --workflow=public --force` (docs/WORKFLOW-CI.md). On main its job `already-verified` sees the green run
  of the same commit and skips the legs; only `publish-ci-verified` runs, when the workflow has one.
- The checkout needs the pre-push hook (`testing ci hook install`; `testing ci hook status --all --repos-root=<dir>`
  shows which checkouts lack it): its guard refuses a direct push of `main`. Without it `land = true` is only a rule, and
  a `git push HEAD:main` puts unchecked commits on `main` (2026-12-12: five commits of testing.nvim with a LuaLS
  finding, pushed past land; the hosted CI went red after the fact, it holds nothing back).
- More workflows of the repository (a hand-written `native.yml` beside the generated `ci.yml`): with
  `ci.workflow.land = { also = { "native" } }` in `.testing.lua` (the workflows' `name:`, compared without case) or
  `--also=<name>` (repeatable, comma-separated), `<branch>` moves only when the run of each of them for the commit is
  green too; a red one ends the wait (`is red in the workflow native`, last line `land: red (native: macos failure)
  ...`). Each must run on `ci/**` as well (`on: push: branches: [main, "ci/**"]`), else land gives up after 5 minutes
  naming it. `.testing.lua` is read from the checkout before anything is pushed; when it cannot be read, nothing is
  pushed (exit 2). The generated `ci.yml` is the same as with `land = true`.
- The check branch is deleted afterwards, green or red (`--keep` leaves it). At the start (after fetching `<branch>`),
  land also deletes every `ci/<repo>-<sha>` branch an earlier land left behind (killed before its cleanup) whose commit
  is on `<branch>` already, one line each (`land: ci/<repo>-<sha> is on origin/main already, its check branch goes`);
  one whose commit is not there (a land still waiting, a red one) stays. `--keep` skips this too. When the check branch
  of this very commit is still there (an earlier land of the same commit), its run decides: while the run of every
  awaited workflow still goes or is green, land waits for them, pushes no check branch and runs no LuaLS. When one is
  completed and not green, or there is none, land deletes the branch first and pushes it anew, so that a new run starts (`land: ci/<repo>-<sha> is there already from an
  earlier land: it goes and is pushed anew, for a new run`); a push of it as it was would change nothing, start no run,
  and the pre-push hook would refuse it for handing no refs.
- It waits up to 90 minutes, a look every 30 s; a run that does not appear within 5 minutes means the pushed workflow
  does not run on `ci/**` (exit 3). Run it in the background: the machine stays free.
- Exit codes: 0 landed (or already there), 1 red or `<branch>` moved, 2 usage (no land in the workflow), 3 git, GitHub
  or the wait failed.

The local proof is not needed for this: the pre-push hook runs only the `fast` profile (lint, seconds) for a commit
without one. A private repository (hosted minutes are paid) lands with one local full run instead:
`testing ci commit HEAD --base=@{upstream} -- --cached`, then a push.

## Land the branch of a cloud session: `testing ci land-branch`

```
testing ci land-branch <branch> [--root=<dir>] [--remote=origin] [--branch=main] [--signers=<file>] [--yes]
```

A cloud session pushes to a branch of its own (`claude/...`), signed with no key of your devices or with none at all.
This command lands such a branch from a machine of yours, in one step:

1. It fetches the branch and the target, and works in a detached worktree of its own below `<root>/.claude/worktrees`,
   which goes away afterwards. The checkout, its branch and uncommitted changes in it stay as they are.
2. Each commit the target lacks is replayed with `git cherry-pick -S` and amended once with the same message
   (`git commit --amend -S`): git runs no `commit-msg` hook for a cherry-pick, the amend does. A commit whose change is
   on the target already is left out. A merge in the branch or a conflict stops it (exit 1).
3. It prints `git log --show-signature` and checks every new commit: a good signature (`%G?` is `G`) of an SSH key in the
   device registry, `--signers=<file>`, else `$TESTING_ALLOWED_SIGNERS`, else `allowed_signers` in the folder of the
   runners. An unsigned commit, a key the registry lacks or an OpenPGP signature stops it (exit 1). Without a registry it
   does nothing (exit 2). The registry is only read.
4. It lists the commits and asks once before the push; anything but `y` is no. `--yes` skips the question, for example in
   a script or an agent session, where no answer would come.
5. The push is never forced: when the target moved meanwhile, git refuses it, and you run the command again. It says
   `pushed` only after a fetch shows the commit on the target (`git merge-base --is-ancestor`); a push that reports no
   error but is not seen there ends with exit 3.

The tests are not run here: check the branch before (`testing ci commit <sha>`), the pre-push hook of the repository runs
as with every push. A repository with `ci.workflow.land = true` is refused (exit 2), it lands with `testing ci land`.
Exit codes: 0 landed (or nothing to land), 1 not landed, 2 usage, 3 git failed or the push is not seen on the target.

## A list of commits that wait to land: `testing ci train`

```
testing ci train add --slip=<file>|- [--root=<dir>] [--branch=main] [--remote=origin] [--author=<session>] [--by=<name>]
testing ci train approve <entry> [--by=<name>] [--root=<dir>]
testing ci train revoke <entry> [--reason=<text>] [--by=<name>]
testing ci train status [--repo=<name>] [--json]
```

When several sessions work on one machine, one of them makes a commit and others decide whether it lands. This is their
list. It pushes nothing: `testing ci land` still does the landing, and does not read the list.

`add` puts a commit on the list from a slip, lines of `key: value` (`--slip=-` reads them from stdin). An indented line
goes on the one before it:

```
repo:       x.nvim
commit:     <full SHA>
base:       <full SHA it sits on; left out: the common commit with the target>
task:       <area>/<slug>
needs:      lib.nvim@<sha>
tested:     Linux, Windows
not_tested: macOS
reviewed:   yes
risk:       low | normal | high (or niedrig | hoch)
note:       what a person has to know
machine:    a name to show, never an address or a host name (voluntary)
agent:      the name of the session (voluntary)
model:      the model that wrote the commit (voluntary)
```

Only `repo` and `commit` have to be there. A slip without a risk is high, and `lib.nvim`, `appkit` and `testing.nvim`
always are. A slip with an IP or MAC address, an e-mail address, a Tailnet name, a link or a path with an account name is refused, because the list is
printed and read by other programs.

An entry is called `<repo>-<12 digits of the commit>-<6 digits for the remote and the target>`, so one commit can wait for
two branches; `approve` and `revoke` take that id, or the first digits of the commit when only one entry has them.

`approve` counts for the one full SHA of the entry; a new commit is a new entry without an approval. How many it needs
depends on the risk:

| Risk | Approvals |
| --- | --- |
| low | one, the author's own too |
| normal | one of a session that is not the author's |
| high | two of such sessions, one of them the orchestrator |

The author is the session that runs `add`; `--author=<session id>` names another one. An entry of high risk whose author is
the orchestrator (it ran `add` without `--author`) is corrected by the same `add` with `--author=`, run by the orchestrator;
it changes the author and nothing else, the approvals stay. The orchestrator is named on the
machine, in `~/.config/testing/land-train.json` (or below `$XDG_CONFIG_HOME`), as `{ "orchestrator": "<session id>" }`.
Without that file nothing of high risk gets approved, and `status` says so. The first line of `status` shows the id of
the session that asks. `approve` also needs a device key: it signs a commit object no branch knows, and the signature has
to be one of the device registry (as for `ci land-branch`). It is refused on the workstation.

A session says itself who it is (`$CLAUDE_CODE_SESSION_ID`; without it, it is `terminal`). **All this guards against a
mistake, not against intent.**

An approval counts as the orchestrator's when its session was the named orchestrator at the time it approved and is it
now; one given before counts as any session's. The same holds for an approval written before the mark noted this: it no longer counts as the orchestrator's.

`revoke` takes all approvals of an entry back, and needs no key. When a push of the entry runs already, or it has landed,
it says `too late` (exit 1). When the progress of a landing cannot be read, it says that nobody knows (exit 3); the
revocation stands. An approval after a revocation lifts it, and says whose it was; at risk low that can be the author's
own, whoever revoked. A revocation of the orchestrator is lifted by an approval of the orchestrator alone; another
session's approval is noted, and `approve` says that the entry stays revoked (exit 1). An approval
that did not see the revocation, because it came in between, is refused (exit 1).

`status` shows what waits and for what; `--json` prints `testing-land-train/1`
([schema](../schemas/testing-land-train/1/testing-land-train.schema.json)). Names of sessions are in it, their ids are
not. The list lies in the state directory of the machine (`testing/land-train`), one folder per repository and target,
so every worktree sees the same one. A file of it that cannot be read never counts as an approval.
Exit codes: 0 done, 1 refused or too late, 2 usage, 3 the list could not be read or written.

## One heavy run at a time: the queue

Two heavy runs at once on one machine (two sessions, a review next to a fleet roll) make load-sensitive specs time
out and cost reruns. A heavy run therefore waits for the one before it, across every session and repository of the
user on that machine:

- heavy: a whole suite (`testing <root>`, `scripts/test.sh` without a selection), `testing ci` whose steps include the
  whole suite, `testing ci commit` (each commit that runs; a kept result waits for nobody);
- light, never waiting: a selected suite (`--file`, `--affected`, `--changed`, `--only`, ...), a run without the suite
  step (the `fast` profile of the pre-push hook), `--shard`, `--watch`;
- a lane of its own: `testing ci commit --quick` waits for another quick run (`heavy-run-<user>-quick.lock`, the same
  slots and the same fair order), never behind a full run. At most one full and one quick run go at the same time;
  a job of a CI service (`CI=true`, e.g. a self-hosted runner on a machine that also runs local work) has a lane of
  its own too (`heavy-run-<user>-ci.lock`): it waits for another CI job, never behind a local run until the job limit. Measured
  2026-11-12 to 11-20 before the lane: 75.6 of 98 hours of waiting were quick runs behind full ones, the p90 wait 17
  minutes, which made "check each commit at once in the background" a wait.

The waiting run says once what it waits for (`testing: queue: waiting for ci commit of 2 commit(s) in testing.nvim (pid
4711, for 312 s)`) and again when its turn comes. The lock is `<state>/testing/heavy-run-<user>.lock`, made
exclusively, with the pid, a token, the start and what runs. `<state>` is `$XDG_STATE_HOME` (set per machine by
`setup-claude-code.ps1`), else `~/.local/state`: never the temp directory (until 2026-12 it was, and runs with
different `TEMP` values were different queues that ran heavy at the same time), never a `$XDG_STATE_HOME` below a temp
directory (the throwaway that `scripts/test.sh` sets, `$TESTING_THROWAWAY_STATE`), never `%LOCALAPPDATA%` (the Claude
app moves new files of its sessions there into a folder of its own, so they and the terminal would see two queues). A
live lock at the old place (`<temp>/testing/heavy-run-<user>.lock`, a run of an older version) still holds its slot,
and a live ticket there waits ahead of later ones; both are only read, never removed, and an older version does not see
the new place. The old place is looked for under this run's own temp directory only: a run of an older version
with another `TEMP` (`D:\testing-tmp` beside the default) stays unseen until it is updated, as it was before. A lock whose process is gone is taken over. A lock that cannot be read
as one (a run creates the file before it writes into it) holds its slot for ten seconds after its last write
(`testing.queue.UNREADABLE_LOCK_S`) and is taken over only then. A create of the lock that fails for another reason than "it exists" (Windows: `EPERM` while
the last delete is still pending) is asked again for two seconds; only then does the run go on without the queue, and
says so (`no lock file (...)`). Giving the slot back is tried again the same way for up to five seconds (Windows refuses
the delete while a waiting run reads the file): it is free once the verdict stands, before the export. Waiting ends after four hours (exit 3).

A pid in a lock or ticket counts only while it names the run that wrote it: the process with that pid must have started
before the lock's `started` or the ticket's `since` (`testing.proc_start`: Windows `GetProcessTimes`, Linux
`/proc/<pid>/stat`, elsewhere `ps -o etime=`; two seconds of slack). A process that started later got the number after
the run had ended, and its lock is taken over (`the lock of pid 18536 is left over (the pid now belongs to a process
started later): taken over`), its ticket dropped (`the ticket of pid 18536 is left over (...): dropped`). Where the start
cannot be read, the pid alone counts. On 2026-12-13 a dead run's ticket held the queue for 95 minutes because its pid
had become `RuntimeBroker.exe`.

The line names the holder; when the holder runs below normal priority (`testing.priority`: a suite, a full `ci
commit`) it says `at low CPU priority`, since on a full machine such a run may hardly move.

A waiting run says again every ten minutes how long the holder has held the slot (`still waiting for ...`), and what it
is at when the holder says so (`testing.queue.note(handle, text)`, e.g. the repository a fleet run checks now: `...,
now: markdown.nvim`). A holder that keeps its slot for more than two hours loses it to the runs that wait: they take it
over and say so (`... has held the slot for 152 min, longer than the 120 min a run may: taken over, it runs on beside
this one`); the holder is not ended. `TESTING_QUEUE_MAX_HOLD=<seconds>` sets another limit, `0` or `off` none. A fleet
run held the one slot from 21:31 to after midnight on 2026-11-28 while every `ci commit` of every session waited.

A holder that does nothing loses its slot sooner: when for ten minutes (`testing.queue.IDLE_S`) of looks it has no
live child process (`testing.proc_start.children`) and its CPU time (`testing.proc_start.cpu`, kernel and user) grew
by less than a second, a waiting run takes the slot over and says why (`testing: queue: ci commit ... (pid 21424) has
done nothing for 10 min (no child process, 1.0 s of CPU in all): taken over, it runs on beside this one`). The holder
is not ended either. The window starts again at any child, any CPU growth, or a new holder; where the CPU time cannot
be read (macOS, a pid the waiter may not open) the rule never fires. On 2026-12-13 a quick run (pid 21424) held the
quick lane for more than 75 minutes with no child and one second of CPU in all, while a quick run takes 18 minutes at
the median.

The waiting line names the run that really holds the slot: a live holder at the old place before a left-over lock at
the new one, and never a lock that a waiting run would take over (its pid gone or reused, held too long, idle). It
named the left-over lock of an ended run (pid 22584) while another session's run held the slot.

The line is fair: a run that has to wait leaves a ticket in `<state>/testing/heavy-run-<user>.waiting/` (when it began to
wait, its pid), and a free slot goes to the oldest waiting run whose process is alive. A run that finds a slot free but
older runs waiting does not take it (`..., 1 run(s) waiting before this one`). Every waiter looks every two seconds;
without the tickets whoever looked first took the slot, and a run once waited an hour behind later ones. Tickets of
processes that are gone are removed by the next run that sees them, and so is a ticket older than any wait can be
(four hours and one of slack: its pid may belong to another process by then).

A stopped run gives its turn back. `scripts/test.sh` passes a TERM, INT or HUP on to its nvim, and it ends nvim
when its caller is gone without a signal (an agent's background task that is stopped: on Windows only the outer shell
ends). The script checks its caller every two seconds; `TESTING_KEEP_RUNNING=1` turns that off for a run that is meant
to outlive its shell. On Windows nvim's own children end with it.

It is re-entrant: the holder hands its token to its children (`$TESTING_HEAVY_RUN`), so the runs `testing ci commit`
starts at the commit and at its base are part of its turn; a nested call in the same process shares the hold. Only the
command-line entry arms the queue: a spec or an editor that calls `cli.main` as a library never waits, and a suite sets
`TESTING_QUEUE=off` for the processes it starts (a spec that starts `scripts/testing.lua` must not wait for another
session). `TESTING_QUEUE=off` turns it off by hand; `TESTING_QUEUE_FILE` names another lock file.

`TESTING_QUEUE_SLOTS=<n>` (1 to 16, default 1) lets n heavy runs go at the same time (slot n is `heavy-run-<user>-<n>.lock`).
One slot is the default because of a measurement on a 12-core Windows machine (2026-11-09, testing.nvim, no cache): one
run with `--jobs 4` 725 s, one with `--jobs 8` 911 s and a flake, two runs with `--jobs 4` at once 1516 s each and five
flakes. The bottleneck is shared (starting processes, the file system, the virus scanner), not the cores: two runs at
once take as long as two after each other and are flakier. On Linux, where a process starts in a fraction of that time
(the hosted ubuntu leg runs the same specs in 126 s against 331 s on windows), more slots may pay: measure first.

### Low priority for heavy runs

A heavy run of the command line (a suite, `testing ci` with `ci commit`) lowers
its own CPU priority before it starts anything: `BelowNormal` on Windows, nice 10 on Linux and WSL
(`testing.priority`, libuv's `os_setpriority`). Every process it starts inherits that (cargo, node, Chrome, the child
editors), so self-hosted CI runners on the same machine, which run at normal priority, get the CPU first and their
load-sensitive tests do not time out next to a session's local run. Under `CI` nothing changes (a runner job keeps the
priority its runner gave it); `TESTING_PRIORITY=normal` keeps the normal priority by hand; a process that already runs
lower (`Idle`, a higher nice) is never raised. Like the queue, only the command-line entry does it, never a library
call of `cli.main`.

The commands of `ci` that run nothing heavy keep it too: `land`, `land-branch`, `train`, `remote`, `hook`, `release`,
`trust` and `runner-guard` ask git and GitHub while somebody waits. On Windows they also start their children with
`GODEBUG=asyncpreemptoff=1` (`testing.go_start`): with every core busy, `gh`, a Go program, took 10 to 37 s for
`gh --version` and 1 to 7 s with it, while git answered in 0.2 s. A `GODEBUG` of your own is kept, and one that names
`asyncpreemptoff` decides; a suite never gets it.

A run of chosen files (`--file`) keeps its priority: it is the small run somebody waits for, and under Windows a
`BelowNormal` process gets no CPU at all while processes of normal priority fill every core (24 busy editors on 12
cores: 167 s without a line for a spec of 1.8 s, 64 s at normal priority). So do the runs of the pre-push hook
(`testing ci hook install`): a push waits for them, and lowered the gate of a vault got no CPU for as long as the load
lasted (150.9 s for a gate of 9.6 s under 24 busy editors) and ran into the time limit of its step. So does
`ci commit --quick`: the quick lane holds one run at a time, and lowered its holder had 30 s of CPU after 56 minutes
while every other quick check waited. A full `ci commit` is still lowered. So do `ci land`
and `ci remote`: they wait on GitHub, and lowered, the `gh auth token` they start got no CPU on a full machine, missed
its 5 s limit round after round, and a land waited for hours on a check run that had long been green. So does `ci hook`
(`install`, `remove`, `status`): a few git calls with a 10 s limit each, and lowered on a full machine they ran into it.

Sheets keep the normal priority: a sheet checks a child editor against real time (`wait`, `settle`, the RPC limit),
and lowered next to normal load everything in it ran 15 to 30 times slower and failed fixed limits on the scheduler,
not on the plugin. `testing sheets run` is not lowered, and on Windows the child editor of a sheet inside a lowered
suite is put back to `Normal` right after it starts (what it starts inherits that). Linux and WSL cannot lower a nice
again without `CAP_SYS_NICE`, so there a sheet inside a lowered suite stays at nice 10; run it with `sheets run`.

## Machines: `testing machines`

The machines a check can run on: this one, WSL2 and, from the list below, Linux machines reached over SSH (an old
workstation in the home network, a laptop; they are workers, nobody works on them). `testing machines [--json]
[--no-probe] [--timeout=<s>]` shows which are there, what they do and what they did lately; `--json` prints
`testing-machines/1` ([schema](../schemas/testing-machines/1/testing-machines.schema.json)): per machine `id`, `label`,
`kind` (`local`, `wsl`, `ssh`), `state` (`online`, `asleep`, `offline`, `unknown`), `capabilities`, `slots`, `wake`, and
where known `busy`, `free` and `waiting`, `load`, `current`, `last` and `stats` (seven days). Never an address, an account
or a MAC address. When entries of the list could not be read, the document also has `unread`: `list` (true: the list as a
whole) and `entries` (how many were skipped); an empty `machines` with it does not mean that none is set up.

`busy` and `free` are the taken and the free places of `slots`. On an SSH machine the locks of the places say it (it needs
`flock` there). On this machine it is the queue of heavy runs, the same as `testing queue`, with the
slots of that queue, and `waiting` says how many runs wait for a place; `current` is the heavy run, or without one what
runs in the lanes beside it (`ci commit --quick`), which takes no place. WSL2 has one place of its own: its checks do not
stand in the queue of Windows. What is not known (no answer, `--no-probe`, `TESTING_QUEUE=off`) is missing, never 0. An
open Claude chat takes no place.

The list is your own file outside the app folders: `$TESTING_MACHINES_FILE`, else `$XDG_CONFIG_HOME/testing/machines.lua`,
else `~/.config/testing/machines.lua` (`%USERPROFILE%` on Windows). It returns a list and runs without any global:

```lua
return {
  { id = "box1", label = "Old workstation", kind = "ssh", host = "192.0.2.10", user = "tester",
    capabilities = { "linux", "rust" }, slots = 1, repos = "repos",
    wake = { mac = "02:00:00:00:00:01", broadcast = { "192.0.2.255" }, wait_s = 45 },
    allow = { "testing.nvim", "lib.nvim", "x.nvim" }, path = { "/opt/nvim/bin" }, lock = ".cache/testing-remote/lock" },
}
```

`host`, `user`, `port` and `repos` go into the argument list of `ssh` only, after a check that rules out anything an
option could be made of (`-oProxyCommand=...` as a host is refused); a bad entry is skipped and named on stderr. The
names of the `--on` targets (`host`, `linux`, `pool`, `auto`, ...) and `this`, `this-wsl`, `unknown` cannot be used as ids. The machines are asked side by
side (3 s to connect, 8 s in all, `--timeout`), so a slow one does not hold up the others. The `wsl.exe` calls for WSL2 have
2 s together on top of that: when WSL hangs, its places are missing and the command still ends within `--timeout` plus 2 s
(`--history --refresh` asks more and takes longer). A machine that does not answer is `asleep`
when it has `wake` and `offline` otherwise; reading never wakes one. A machine that answers but does not let the PC in
(`Permission denied`, a changed host key, a Tailscale check that is due) is `unknown`, with the reason on stderr: waking it
would not help. The lock of the machine is asked too, read-only: a run of someone else holds it, and `current.what` says
`busy`; what a run left behind without the lock (a hard end) is not told. `slots` above 1 are refused for now (the places would share one mirror). The history comes from the metrics file: every
`ci commit` on a machine writes `machine = "<id>"` into its line. Not allowed on the workstation.

### What ran where: `--history` and `machines runs`

`testing machines --history[=<days>]` (default 30, today included) says per machine what ran **on** it: whole runs and
checked commits, runs of a selection, busy time, verdicts, the repositories and the days. With `--json` each machine of
`testing-machines/1` carries `history` (capability `machine_history` of `testing call hello`); a reader that does not know
the field sees no difference. The single runs come page by page:

```
testing machines runs --machine=box1 --limit=50                 # newest first; `next` is the --cursor of the next page
testing machines runs --repo=x.nvim --day=2026-01-10 --json     # every machine, one day: testing-machine-runs/1
```

**An example with two computers.** You sit at a desktop PC, an old laptop is `box1` in the list. You start the suite on the
PC, send a commit over with `ci commit --on=box1`, and once you log in on the laptop and start a suite there.

- The suite of the PC is counted under `this` (the PC, when the list has no `local` entry). Runs in its WSL2 are `this-wsl`.
- The commit is counted under `box1`, where it ran, with `started_from: "this"`.
- The suite you started on the laptop is only recorded there. `testing machines --history --refresh` fetches it: it reads the
  metrics files of the account in the list over the same ssh way, writes nothing over there, wakes nobody and
  keeps the answer for the next time. `sources` says how old it is (`read`, `kept`, `never`, `failed`).

Without `--refresh` only the state is asked as always (`--no-probe` asks nothing at all). You need no list for the history
of your own computer.

- **Not assignable:** a run recorded under a computer name that is not the one of its machine is in `unknown` and counts
  nowhere else. A machine you took off the list keeps its runs in `former`. The computer names themselves are never printed
  or kept.
- **Days** are those of the computer that answers (`tz`), points in time are UTC. `since` is the oldest known day: before it
  nothing is known, which does not mean that nothing ran.
- **Landings** (`testing ci land`) are counted on their own: the hosted CI does the work. **Test sheets** have a number of
  their own too (`sheets`) and are listed one by one in `machines runs`.
- **Not visible** (`gaps`): runs of another account of the machine, runs started inside WSL2, and scripts that do not say what
  they ran. A script says it at its end:

```
testing record --verdict=green --duration=812 --repo=x.nvim     # one line for stats and history, nothing runs
```

### A chat on the machine

`current.what` says `chat` when a Claude chat is open in a terminal of the machine, with its start in `since` (the oldest
one, when there are several). The source is the process list: a process named `claude` that sits at a terminal. Only
name, parent, terminal and start are read, never the arguments, the folder or a file of Claude, so no title, path or
account can appear.

- **Open, not answering.** Whether a chat works or waits for its next message cannot be told from its process, so `chat`
  does not claim it.
- **Not shown:** a chat without a terminal, which is how the Claude desktop app and `claude -p` in a script run. The app
  keeps a process per session for hours after the last answer; saying nothing is better than a chat nobody holds. A
  machine that hides the processes of other accounts (`hidepid`) shows only those of its own account.
- **A run comes first.** While the lock is held, `current` is the run (or `busy`), and the chat is not told.
- **The pool ignores it.** A chat holds no lock, so `--on=pool` still takes the machine.

### A check on a machine: `ci commit --on=<id>`

`testing ci commit <rev> --on=box1` is `--wsl` for a Linux machine of the list: it keeps a mirror below
`~/.cache/testing-remote/` in the home of the account, sends the commits by `git push` over SSH (the checked commits,
their base, the HEAD of every dependency; only what is committed, never a working tree), runs the ordinary `ci commit`
there and gets `testing-ci-commit/1` back, printed as without `--on`. The metrics line carries `machine`. A clean, whole
run counts as the proof for `ci verify` and the pre-push hook like one from WSL2 (a profile with a Windows-only step
never does). Not with `--wsl` or `--repos-root`; not on the workstation.

- **Allow list.** Only repositories named in the entry's `allow` (or `allow = "all"`) are sent. Without it nothing goes: a
  private repository must never get to a worker by a forgotten line.
- **Signatures.** Before the run takes a place, the machine checks the signature of every commit it will run (the
  checked commits, the base and the HEAD of every dependency, each in its own repository) against the device registry
  (`$TESTING_ALLOWED_SIGNERS`, an `allowed_signers` file that goes along with the script). A commit that `origin/main` of
  the repository on the PC already holds is not checked (it is published; the unsigned commits of the account `lavalue`
  are there). An unsigned or foreign commit is refused (INFRA, with the repository and the reason); no signing key and no
  token is ever on the machine. It needs
  `git`, `nvim`, `flock`, `timeout` and `ssh-keygen` there; a missing one is named.
- **Places.** `slots` lock files (`lock`, `lock.2`, ... below the home); a run waits for a free one and says so. `lock`
  can name a file other jobs of the machine use too.
- **Sleeping and unreachable.** A machine with a `wake` entry that does not answer gets magic packets and is asked again
  for `wait_s`; one that stays silent ends the run with the message `unreachable` (INFRA, exit 3), never with a verdict.
- **A lost connection.** The run on the machine writes a sign of life to its SSH connection every ten seconds, and every
  two while it waits for a place. When that fails (the PC gave up, the run was ended here, the network is gone), the
  machine ends the run and gives the place back. The messages of a failure name the kind (`login refused`, `no
  connection, or it was lost`), never the account or the address.
- **The pool: `--on=pool` and `--on=auto`.** `pool` takes the first machine of the list, in its order, that is an SSH
  machine with the capability `linux`, may get every repository of the run (`allow`), answers and has no run of its own
  (`current` in `testing machines`); failing that the first one that sleeps and has a `wake` entry. A busy machine is not
  free: the pool does not queue behind it, and with none to take it the run ends INFRA (exit 3, "no machine to take
  it"). `auto` is `pool` and, where none is found or the one found does not answer, WSL2 on Windows (or the plain run elsewhere);
  it decides that before anything is sent, never after a run has begun. The names `pick` asks the allow list for are the
  ones the run sends (the dependencies and what the repository only reads). A profile with a step
  that runs on Windows only (`os = { windows = true }`) never goes to a machine: `--on=<id>` refuses it, `pool` skips
  the machines, `auto` runs it where it would run without `--on`.
- **Not sent:** the pinned third-party checkouts (`ci.workflow.checkouts` with a commit): a run on a machine goes
  without them.
- **How it connects.** The plain `ssh` of the PC (`$TESTING_SSH`, on Windows the OpenSSH of the system), always with
  `BatchMode` and the host after `--`. That can be Tailscale SSH or an OpenSSH key; the same list entry works for both. Three remote
  commands are used: `sh -s` (the probe), `bash -s` (the run, its script on stdin) and `git-receive-pack` (the push), so
  the account needs a shell. An OpenSSH key can carry `restrict` in `authorized_keys` (no tty, no forwarding). A plain
  `command="bash -s"` does not work: it would take the place of `git-receive-pack` too, and the push would fail. Whoever
  holds the key can run what they like as that account, so give the worker an account of its own without sudo, and
  nothing on it that is worth taking.

## Metrics: what the runs cost

Whether a cadence saves anything is a question of numbers, not of impressions. Every heavy run of the command line
appends one JSON line to `metrics.jsonl` (`testing.metrics`): its kind (`suite`, `suite-partial`, `ci`, `ci-commit`,
`ci-commit-quick`, `land`, `sheet`: one line per sheet that ran in `testing sheets run`, with its id as `profile` and no
text of it), repository, commit, machine, system, duration, the wait in the queue (whole milliseconds), the verdict, the
duration of each step (`ci`, `ci-commit`) and, for a suite and for the suite step of a check, the spec files selected,
from the cache and run. The hit rate counts whole runs (`suite`, `ci`, `ci-commit`, `ci-commit-quick`); a
`suite-partial` run is listed per kind and left out of it. No secret, no environment value, no path. `testing stats` sums them up (docs/CLI.md); `--json` gives `testing-stats/1`. A push needs no line of its own: with
`--repos-root=<dir>` the stats read each checkout's reflog of `origin/main` (one "update by push" entry per push,
`testing ci land` too) and show the runs per push, the number the CI cadence (one full run per push) is about.
`--pushes` (with `--repos-root`) checks the rule itself: for each push of the period, was the state it pushed run fully
before it? A full run is a `ci commit` that is no quick one with a verdict that lets a push out (`clean`, `known-red`,
`flaky`, `docs-only`), a green `testing ci --profile=full`, or a landed `ci land` (its line follows its own push, so one
within an hour after the push counts). The state is the tree (`git cat-file`), so a run of the commit before a rebase
counts for the rebased one. It lists the pushes without such a run (repository, commit, time), newest first, and the
document gets `push_check = { checked, without_full, list }`. A repository with a `ci` section is checked even without
a run in the period: it is the one that skipped it.
The reflogs are read from their files, so a repository costs one git when it has a push in the period and none when it
has not, however many pushes and runs there are; a few of them run side by side (`stats.GIT_AT_ONCE`). Only a repository
whose reflog is not in a file (reftable), or where git gave no answer, costs a second one.

- Where: `$TESTING_METRICS_FILE`, else `%LOCALAPPDATA%\testing\metrics.jsonl` on Windows, `$XDG_DATA_HOME/testing/` or
  `~/.local/share/testing/` elsewhere: read from the environment, not from `stdpath()`, which `scripts/test.sh` points
  at a throwaway folder. Above 8 MB the file moves aside to `metrics.1.jsonl` (both are read).
- What stays: before `metrics.1.jsonl` is replaced, its lines are folded into `metrics.days.jsonl` next to it, which is
  never cut: one line per day (UTC), machine (where it was started, and where it ran), repository and kind with the
  number of runs, their time and their verdicts. Whole suites, pipelines, checked commits and landings are also kept one
  by one (time, duration, verdict, sha, profile), as are test sheets; selections (`suite-partial`) only as sums per hour.
  `testing stats` does not read it; test sheets it sums up apart (`sheets`), never among the runs, and the export leaves
  them out. Lines a later version wrote go along as they are. A broken line of
  `metrics.days.jsonl` stops nothing: it stays, does not count, is named once on stderr, and the file as it was is kept
  as `metrics.days.broken-<id>.jsonl`. A checkout of testing.nvim from before this file existed still drops the old part
  without folding it: keep those that write to the same metrics file up to date.
- Which repository: the directory name of the checkout; a run in a linked worktree (`git worktree add ../repo-topic`)
  counts for its main checkout (`metrics.repo_name` reads the worktree's `.git` file), not under the folder's name.
  Lines written before 2026-11-11 carry the worktree's folder name.
- The wait: `wait_ms` is the wait for a turn in the machine's queue. A check in WSL (`ci commit --wsl`, `--quick`)
  takes no turn; it waits for the lock of its mirror (`flock` on `~/.cache/testing-wsl/.lock`) instead, and that wait
  is `lock_wait_ms` (part of `duration_ms`; lines before 2026-12-07 do not carry it, so a wait of 0 there is not
  measured). `testing stats` names it per kind ("min waited for the WSL mirror lock").
- Who writes: only the command-line entry (`scripts/testing.lua`); a spec or an editor that calls `cli.main` writes
  nothing. A run counts once: `ci commit` records each commit that ran (not a kept result), and its runs at the commit
  and the base (children carrying the queue's token) write no line of their own; `testing ci` records one `ci` line,
  not a second one for its suite; the processes a suite starts write nothing (`TESTING_METRICS=off` for them). A CI
  service (`CI` set) records nothing. `TESTING_METRICS=off` turns it off by hand.
- Not the same as `testing history`: that is the log of results of one project (green or red, flaky cases);
  `testing stats` is the cost of the machine across repositories.
- In the export: `testing export` puts the sums of each repository into its document of `testing-export/1` (`metrics`,
  capability `metrics`, docs/OUTPUT-FORMATS.md), which the history page of testing-desktop shows.

## Prove HEAD without the working tree: `testing ci --snapshot`

```
testing ci --snapshot [--rev=<rev>] [--with=<paths>] [--force] [--profile=<name>] [--keep-going] [--json=<file>] [--state-dir=<dir>] [--root=<dir>] [-- <suite options>]
```

The pipeline runs on a snapshot of `HEAD` (a detached worktree outside the repository, as for `testing ci commit`), so
another session's uncommitted edits cannot make the run red or green and the checkout is not touched. The snapshot and
its throwaway state are removed afterwards; the document `testing-ci/1` of the run is written into the state of the
real repository (`ci.json`, and `ci-<profile>.json` for a complete run) with `"snapshot": true`.

`testing ci verify` takes that document as the proof of its tree (`HEAD^{tree}`) and does not ask for the suite's stamp:
the keys of a stamp name the root they were made in, so a stamp made in the snapshot cannot be checked from the real
root. Everything else is checked as for any proof: the tree, Neovim, the pipeline, the tool versions, the age, a clean
working tree (`ci verify` says `dirty` while the tree has uncommitted changes, however green the snapshot was). The
answer shows it: `ci verify: verified (profile full, suite stamp snapshot)`.

**The commit plus your own changes: `--with=<a,b>`.** Before committing, `testing ci --snapshot --with=lua/x.lua,TESTS/x_spec.lua`
runs the snapshot of `HEAD` with exactly these paths of the working tree laid over it (a file, a directory with everything
below it; a path the working tree no longer has is removed from the snapshot). What other sessions have lying uncommitted
anywhere else is not part of the run, so nobody waits for a clean tree. The paths are relative to the root, inside it, never
below `.git`, not `.testing.lua` (the pipeline comes from the commit, whose file the trust covered), at most 2000 files. The checkout, its index and its branches are not touched. Such a run is **never a proof**:
nothing is kept or written to the state, the document (`--json`) is partial, the sentinel is not printed, and the summary line
says `+ N file(s) of the working tree ... no proof`. `ci verify` says apart what it finds: when `HEAD` has a snapshot proof but
the working tree is dirty, it names `HEAD is proven by a snapshot run` and that the uncommitted changes are what no proof covers.

**A green run is kept per tree.** Besides `ci-<profile>.json` (the last run) the document of a green, complete run is kept
in `<state>/ci-proofs/<tree>-<profile>.json` (the last 24). A commit whose git tree has such a record is not run again: the
answer is `ci --snapshot <sha> green exit 0 (profile <p>, kept: tree <t> was green)` and the sentinel. That covers a push
that was refused for another reason and is tried again, the same commit pushed to a second branch, a commit made again
with another message, and it does not depend on the working tree, so a dirty checkout of another session changes
nothing. The record counts when it is a snapshot run on this system and this Neovim and is not older than the age of
`ci verify` (7 days); the tree holds `.testing.lua`, so the pipeline is the same, while the versions of the tools are not
asked again (the CI of the host runs everything). `--force` runs anyway; without `--snapshot` it is refused with exit 2.

**A warm snapshot per repository.** `testing ci --snapshot` does not check every file of the commit out anew: each
repository keeps one worktree (`<temp or state>/testing/snap/warm-<key>/tree`, `git worktree list` shows it) that is
moved to the next commit with `checkout --force --detach` and `clean -ffdx`, so its content is exactly the commit's
while only the files that differ are written. On Windows the first read of each new file is what costs: tasks-vault
(7863 files) took 33 to 36 s per push on a fresh worktree and 3.7 to 4 s on the warm one (2026-11-21). A lock beside
it (`warm-<key>.lock`, with the pid; a dead holder's lock is taken over, a lock whose pid is not written yet counts as
held for a minute) keeps it to one run; a second run at the same time takes a fresh snapshot as before. A warm
snapshot notes its checkout (`warm-<key>/root`): `sweep` looks at every snapshot below the base, not only those of the
repository it runs for, and removes a warm snapshot no live run holds at once when its checkout is gone (a short-lived
worktree, one per vault write, left one each: 250 of them, 24 GB, filled C: on 2026-12-08), and its entry in the
repository it came from is pruned; else when nobody used it for seven days. `testing ci commit` still uses fresh
snapshots, and it stops before the first one when less than `snapshot.MIN_FREE_BYTES` (2 GiB) is free below the base:
each commit is `INFRA` with `only <n> MB free below <base> (needs 2048 MB): ...`, instead of failing in rustc or the
linker (os error 112).

**Memory is asked before every commit, too** (`lua/testing/ci/memory.lua`). Below `MIN_FREE_PHYSICAL` free physical
memory, or on Windows below `MIN_FREE_VIRTUAL` free virtual memory (the commit limit minus what is committed, Task
Manager's "committed"), the commit is `INFRA` with `not enough memory: only <n> MB physical memory free of <total> MB
(needs <m> MB) ...` and what helps (fewer runs at once, `--profile=fast`, later), and nothing runs. A run that dies of
memory all the same (its child editors print `not enough memory`, `E41`, `E342`) names that first: `INFRA the run ran
out of memory ("E41" in its output) (free now: ...)`, the raw lines after it as notes. Before, such a run ended INFRA
with `E484 ... state` and `E41` and no word of the cause (OHANA, 2026-12-12: 2.1 GB of 15.8 GB physical and 1.9 GB
virtual free while other sessions ran). A suite's child editors commit little (5 to 20 MB each, the run itself about
180 MB); what runs short is the machine around them, so the number of children does not follow the free memory.

**A red run answers for its tree a while.** A red, complete run leaves `<tree>-<profile>.red.json` beside the proofs
for 15 minutes (`RED_KEEP_S`), with what it printed: the same tree again (the pre-push hooks of several sessions in a
shared checkout try to push the same red state; tasks-vault, 2026-11-16 to 11-19, up to nine times in five minutes, 30
to 60 s each) gets that output and `ci --snapshot <sha> red exit 1 (profile <p>, kept: tree <t> was red <n> s ago in
<steps>; run it again with: testing ci --snapshot --rev=<sha> --profile=<p> --force)` at once. Not kept: a red suite
or a step that ran out of time (load alone can make them red, and a kept flake would refuse every push of the tree),
a partial run, `--with`, an infrastructure failure. A green run of the tree (`--force`) removes the record; a kept green
proof is asked first.

A kept run also proves the **profiles it covers**: when the pipeline is the same (`pipeline_sha` of the run and of the
working tree's `.testing.lua`) and every step of the asked profile is in the run and green, a green `full` answers for
`fast` (`kept: tree <t> was green in profile full`). A part never proves the whole. **`testing ci commit` keeps its
run too**: the run at the commit is a snapshot run, so a `CLEAN` commit leaves the proof of its tree, and the pre-push
hook with `--snapshot` (below) does not run that tree again. A red, flaky or known-red commit leaves none.

Whole profiles only: `--step` and `--reuse` are refused with exit 2; `--rev` without `--snapshot` too. The trust gate
applies to the repository and to the `.testing.lua` the commit carries (a root trusted through the store is trusted for
one file, see "Check a commit"). `--rev=<rev>` runs on that commit instead of `HEAD`; its proof names that commit's
tree, so `verify` only takes it when `HEAD` has the same tree. A run that is not green prints the last 200 lines of what
the run printed: its state is gone with the snapshot, and the verdict line alone does not say what to fix.

**The whole output of a red step.** A step's `errors` in the document keep only its last 20 lines; the message of a red
case often stands before them. The output of every red, error or infra step (its last 256 KiB) is therefore written
to `ci-output/<step>.log` in the state directory, beside `ci.json`, and the step in the document names it as
`output_file`. A snapshot of `testing ci commit --keep` keeps its state directory, so the files are there too.

The pre-push hook (`testing ci hook install`) runs its profile that way by default, on each commit the push names,
instead of on the working tree: see below.

### Native apps (Rust, Svelte): the same way

A repository that is not a Lua project gets the same independence from the working tree through a `ci` section of
process steps: `testing ci commit <sha>`, `ci --snapshot [--with=...]` and `ci land` then run its `cargo test`,
`vitest` and browser tests in a worktree of their own, never in the checkout other sessions work in.

```lua
-- .testing.lua of a Rust app (tried on pult, 2026-11-12: `ci GREEN rust 2/2` in a fresh worktree, 112 s)
ci = {
  profiles = { rust = { "fmt", "test" } },
  default = "rust",
  steps = {
    fmt = { run = { "cargo", "fmt", "--all", "--check" } },
    test = { run = { "cargo", "test", "--workspace", "--locked" }, timeout = "30m" },
    -- a page: { run = { "pnpm", "--dir", "ui", "install", "--frozen-lockfile", "--prefer-offline" } }, then
    -- { run = { "pnpm", "--dir", "ui", "exec", "vitest", "run" } } (pnpm's store makes the install a matter of links)
  },
},
```

A worktree has no `target/` and no `node_modules`: set `CARGO_TARGET_DIR` to the checkout's `target` in the
environment that starts the run (cargo locks it, so two builds wait for each other rather than collide) and the
first build is an incremental one; pnpm links from its store. The machine-wide queue still applies.

When a step is red at the commit, `ci commit` runs it again at the base to tell new from known. A fresh base
worktree has nothing an earlier step would have left there (`node_modules`, a build), so the base runs the repository's
own process steps (`run = ...`) that came before the red one in the commit's run first (`page-install` before
`page-check`, a build before the suite or the `sheets` that start the program), then the red step. When the base's
pipeline lacks one of those earlier steps (the commit renamed it), the base runs the earlier ones of its own profile as
well. In-process steps (the suite, the conformance) and the linter presets are not repeated for this. If one of those
earlier steps does not pass at the base, the red step there says nothing about the commit: the verdict is
`UNCLASSIFIED`, with the step named (`a step before the red ones did not pass at the base: page-install (red)`).

The test sheets of such an app go into its `ci` section through the preset `sheets`, without the path of
testing.nvim in a process step:

```lua
browser = { "e2e", "sheets" },  -- a profile
sheets = { preset = "sheets", args = { "--all", "--engine", "browser", "--strict" } },  -- a step
```

`testing ci commit <sha> --quick` works here too, but there is no suite to narrow: without a suite step `--quick`
selects nothing and runs **every step** of the profile (`--profile=`, else `ci.default`), with no `--affected`. What
stays of `--quick` is the rest: its own lane in the queue, WSL2 by itself on Windows (`--no-wsl` keeps it there, which
a Windows-only build needs), the word `quick` in the verdict, and no proof of the tree kept. So a cheap quick check of
such a repository is a profile of the cheap steps, named: `ci = { default = "full", profiles = { quick = { "fmt",
"check", "unit" }, full = { "quick", "build", "test" } }, ... }` and `testing ci commit HEAD --quick --profile=quick`.

## The pre-push hook

```
testing ci hook install [--run=<profile>] [--verify=<profile>] [--auto-trust] [--no-snapshot] [--root=<dir>]
testing ci hook install --all --repos-root=<dir> [--run=<profile>] [--verify=<profile>] [--auto-trust]
testing ci hook remove [--root=<dir>]
testing ci hook status [--root=<dir>]
testing ci hook status --all --repos-root=<dir>
testing ci hook guard [--root=<dir>]     # the hook's own first step (the refs of the push on stdin)
testing ci hook main-red [--root=<dir>]  # the step of the hook of `testing init --hooks` (docs/HOOKS.md): names a red origin/main
```

`remove` takes `--root` only: another word, or an option of `install`, is exit `2` and the hook stays.

`install --all --repos-root=<dir>` (repeatable) installs the hook in every repository below the root whose `.testing.lua` has a `ci`
section (the ones `testing ci --repos` finds) and prints one line per repository: `installed`, `unchanged` (the same hook was
there), `replaced` (the hook of `:MyPlugins ci`) or `skipped: <why>` (a hook that is not ours is never touched, a profile the
repository does not have). Exit `0` when nothing was skipped, `1` otherwise. It only writes a file into the hooks folder, so it
runs no step; the first push of a repository is the hand test, and `git push --no-verify` skips the hook as before.

With a global `core.hooksPath` the folder git looks in is the global one. When its `pre-push` hands over to the hook of the
repository (`$(git rev-parse --git-common-dir)/hooks/pre-push`, like a guard against force pushes), `install` and `remove` use the
repository's own `hooks` folder, which that global hook runs next; the global hook is never touched. A global `pre-push` that
does not hand over is a hook that is not ours and is left alone.

The same holds for a repository with a `core.hooksPath` of its own (Husky: `.husky`), which shadows the global hooks. When its
`pre-push` runs the global one (`guard="$(git config --global core.hooksPath)"`, then `exec "$guard/pre-push" "$@"`) and that one
hands over as above, `install` writes into the repository's own `hooks` folder and a push runs all three: the repository's hook,
the global one, then this one. Neither of the first two is changed. A hook that does not run the global one, or a global one
that does not hand over, is left alone; so is a hook of somebody else already in the repository's own folder. The recognition is strict: the hand-over has to be an
`exec` (or the exit code of the chain gets lost), and before it only comments, that assignment, `echo` and `if [ ... ]; then`
may stand (anything else could take the refs from stdin).

`install` writes `pre-push` into the hooks folder git uses for the repository (a worktree, `core.hooksPath`), `remove`
deletes it. The hook computes no verdict of its own:

0. `testing ci hook guard` with the refs of the push on stdin. In a repository that lands through the hosted CI (the
   workflow at the pushed commit runs on `ci/**`, `ci.workflow.land = true`), a direct push of `main` is refused (exit
   `1`) with the `testing ci land` line to run instead: such a push would put unchecked commits on `main`, and every
   later `land` of the repository stays red until they are fixed. `testing ci land` says that its own pushes are
   one, with a proof: before each push it writes a mark into the git directory of the checkout (of a linked
   worktree its own, `<common>/worktrees/<name>`; land and the hook read it from `<root>/.git`, the folder or the
   `gitdir:` line of the file, without a `git rev-parse` a busy machine may not answer in time)
   (`testing-land-push-<nonce>.json`, one per push: a random nonce, the ref, the commit, whether it is `main` after green, valid for 10
   minutes) and pushes with `TESTING_LAND_PUSH=<nonce>`; after the push the mark goes. The guard lets a push with the
   variable through only when the push is exactly the one the mark names, and a push of `main` only with the mark
   after green. Any other push with the variable is refused: `TESTING_LAND_PUSH=1 git push` is no way around the hook.
   The refusal says which check failed (`why: no mark <file>`, `<root> has no git directory to look for the mark in (<git's reason>)`, `the mark ... expired <n> s ago`, `git handed the hook
   no refs on stdin`, `the push names <refs>, the mark <ref> <commit>`). `land` tries a push the hook refused this way
   once more with a new mark and says so (`land: the pre-push hook refused the mark of this push (<why>); once more
   with a new mark`); refused twice, it ends as a failed push. `TESTING_DIRECT_PUSH=1 git push ...` lets a direct push through on purpose. Other branches, the check branches of
   `land`, tags and deletions pass.

   When the guard lets the push through, it asks GitHub for the last completed push run of the CI workflow
   (`ci_remote.workflow`) on `origin/<ci_remote.branch>` (default `main`). Is that run red, the hook says so in one line
   before anything else runs: run id, commit, the red jobs (at most three) and the link, so that nobody pushes over a
   red `main` for hours believing their own commit is at fault. The push goes on. Only `ci_remote.main_red = "refuse"`
   in `.testing.lua` refuses it (exit `1`) while that run is red; `"off"` asks nothing. Without a token
   (`$TESTING_GITHUB_TOKEN`, else `gh auth token`; on the workstation only the variable) or without network the hook
   says in one line that it could not ask and goes on; neither ever refuses. Each request has a limit of a few seconds
   (`testing.ci.main_red`: `gh auth token` 1.5 s, the runs 2.5 s, the jobs of a red run 1.5 s). Not asked: tags,
   deletions, the pushes of `testing ci land` and an origin that is not on GitHub. Hooks of earlier installs get this
   too: the guard is the driver, loaded anew on each push.
1. `testing ci verify [--profile=<verify>]`. A state that is already proven ends the hook with exit `0`, in a tenth of
   a second, without a step. A push of `testing ci land` (its check branch, `main` after green, the deletion of the
   check branch) ends here too: when the variable names an unexpired mark of land, `verify` answers `landed`, because
   the hosted CI checks what land pushes and the working tree of the checkout land runs in must have no say (a dirty
   or red tree once blocked a land whose commit the hosted CI had seen green). The variable without such a mark is
   checked as usual. This works for hooks of every earlier install: the hook loads the driver anew on each push.
   `testing ci` itself drops the variable, so no run the hook starts sees it.
   A hook with `--auto-trust` then runs `testing ci trust --pushed`. Under land that releases commits for the
   self-hosted runner only at the push of `main` after green: the hosted CI has checked them, and they are the
   commits made here that the standing approval of `--auto-trust` covers. The push of the check branch and a deletion
   release nothing: nobody has checked those commits yet (a job of the check branch on the self-hosted runner waits
   for `testing ci trust` as before).
2. Otherwise `testing ci --profile=<run> --snapshot --rev=<sha>` (default `fast`) for each commit the push names (see
   below), or with `--no-snapshot` `testing ci --profile=<run> --reuse` in the working tree. Its exit code is the hook's:
   a red pipeline blocks the push. A push that names no commit on a branch (tags, a deletion) runs nothing.

`git push --no-verify` skips the hook. It finds testing.nvim without any Neovim configuration. `$TESTING_NVIM_DIR` with
an absolute path is taken as it is. Otherwise the checkout `install` ran from starts first: what the repository brings
is code nobody vouched for before the repository is trusted ([CONFIG.md](CONFIG.md#workspace-trust)). When there is
another testing.nvim, that checkout is asked `testing trust check`, and with a yes the other one does the work, the first
of: the repository itself when it is a checkout of testing.nvim (`scripts/testing.lua` and `lua/testing`: a worktree of
testing.nvim pushes with its own state), `<repo>/.deps/testing.nvim`, `<repo>/../testing.nvim`. With a no the checkout
`install` ran from goes on and refuses the repository as every command does. It must stay where it is: when it is gone
every push is blocked with `testing.nvim was not found where this hook was installed from`, and `install` warns
(`warning: it starts the driver of <dir>, a linked worktree: ...`) when it is a linked worktree (`git worktree add`);
install from the main checkout. Both profiles must exist
in the `ci` section, or `install` refuses (exit `2`) and writes nothing. A git that does not answer within 10 s (a full machine: killed
at the limit, or an end without a word) is not taken for a missing checkout: `ci hook` says `git did not answer within
10 s (a busy machine? ...); nothing changed, try again`, writes and removes nothing and ends with exit `3`; only a git
that says `not a git repository` gives `is not a git checkout` (exit `2`). With `--all` such a repository is named the
same way and the whole call ends with exit `3`.

A hook written before 2026-12-25 starts the testing.nvim of the repository without asking; it goes on doing so until it
is installed again. A hook written by an earlier version has no guard: `testing ci hook status` names it out of date and the `install` line
that renews it.

**The hook proves what is pushed** (the default since 2026-12-07): each commit the push names on a branch gets
`testing ci --profile=<run> --snapshot --rev=<sha>`, so uncommitted work of another session in a shared checkout
neither blocks the push nor makes it pass, and a push of another commit than `HEAD` checks that commit. A commit that
is `HEAD` asks `verify` first (a clean tree whose proof holds ends there; a dirty tree always runs the snapshot). A push
of tags or a deletion runs nothing. The first red commit blocks. `--snapshot` says the default explicitly.

`--no-snapshot` keeps the hook of before: it proves the working tree (`HEAD` plus whatever lies uncommitted in it), not
the refs a push names. Choose it only for a checkout nobody else works in; the hook carries the line
`# --no-snapshot: ...` so `status` knows it was asked for. git hands the refs on stdin either way: the guard reads them,
and so does `--auto-trust`, which releases own commits for the runner guard after a green hook:
[RUNNER-GUARD.md](RUNNER-GUARD.md#releasing-your-own-pushes-pre-push).

It runs the `--run`
profile, which writes `ci-<run>.json`, while `verify` asks for the `--verify` profile (default `ci.default`): to make
the second push of the same state pass at once, install with `--verify=<run>` or run the default profile once.

The hook is a text that does not follow testing.nvim once it is written, so a fix to it does not reach an earlier
install. `status` compares the installed hook with what this version writes for the same options, read from the hook,
changes nothing, and names the `install` line that renews it: exit `0` when nothing is out of date, `1` otherwise.
A hook that is not ours is reported and is not out of date, and neither is one installed from another checkout of
testing.nvim. A hook that runs in the working tree without the
`--no-snapshot` line (every install before the snapshot was the default) is out of date: the line `status` names
renews it on a snapshot, with its other options kept.

A pre-push hook that is not ours is never overwritten or removed (exit `1`). The hook of `:MyPlugins ci hook`
(mark `# MyPlugins ci pre-push hook`) is recognised and replaced; `remove` takes it away as well.

## In the editor

```
:Testing ci [<profile>] [--step=<a,b>] [--keep-going] [--reuse] [--root=<dir>]
:Testing ci status | verify | hook install | hook remove
:Testing ci hook install [--auto-trust] [--no-snapshot] [--all [--repos-root=<dir>]]
```

`:Testing ci hook install` takes the flags of the command line; `--all` without `--repos-root` looks below `$REPOS_DIR`.
It says when it starts, notifies the summary (`testing ci hook: <n> repositories, ...`, a warning when one was skipped)
and shows the line of every repository in a viewer.

The same pipeline, from Neovim, without ever blocking it. `:Testing ci` starts `testing ci --no-agent` in a headless
child (a step that hangs cannot take the session down), streams its output into the buffer `testing-ci://<repo>` (a
split opens, with the cursor in it, when it is not visible; a second `:Testing ci` while one runs shows that run instead of starting another; one `== <step>` section per step) and, when the child ends, reads back the document
`testing-ci/1` it wrote: the verdict is notified, and a red run fills the quickfix list with the findings of the red
steps (a red step without findings gets a text-only entry with its reason). The list opens only on red. One pipeline
runs per project at a time. `<profile>` and `--step=` complete from the project: the names come from `testing ci list
[--json]`, which runs in a child, so the editor never executes `.testing.lua` on a keypress.

The part of this a machine can check is the test sheet `TESTS/sheets/ci-editor-live.sheet.lua` ([SHEETS.md](SHEETS.md); case
`sheet:testing.ci-editor-live`): a child editor sits in a small fixture repository (a slow green step, a red one), runs
`:Testing ci`, and the sheet checks the live buffer and its progress (with a masked screen snapshot), the verdict and
the quickfix list. The look of the split and the statusline component are left to a person (`judge` / `manual`).

`:Testing ci status` shows the last result (one line per step, the findings) and says `stale` when the tree changed
since. `verify` and `hook` run the driver's subcommands of the same name and show their text.

**Statusline.** `require("testing.ci.editor").statusline()` returns `ci: ✓ full @abc1234`, `ci: ✗ luacheck`, `ci: ~ fast`
(green but partial), `ci: ! infra`, `ci: … full` while a run goes, and appends `stale` when the tree is no longer the one
the result was for. It reads a cache and blocks on nothing: every 5 seconds (`editor.REFRESH_AFTER`) and after a run it re-reads
the document and asks git for the tree of HEAD in the background, so a run in a terminal, a commit or the pre-push hook
show up (uncommitted changes do not make a result stale; `ci verify` says `dirty`). The project of the current buffer
is looked up once per buffer name (the search walks up the directories; the statusline is drawn on every redraw). Completion never waits for
`testing ci list` either: the first <Tab> after `.testing.lua` changed starts it, the next one has the names.

**Progress.** A run shows a progress indicator (`lib.nvim.progress`, in whatever style it resolves to; nothing for a
run under 150 ms): the step that just started, step n of m. The editor starts the run with `--events=<file>` and reads
the [events of the run](#events-of-a-run) while it goes, so the count needs no plan. It ends with `green`, `partial`
or `failed`. Not part of this version: the terminal.nvim view.

**Following a run from Lua.** `require("testing.ci.editor").listen(function(root, ev) end)` hands on every event of a
pipeline started from the editor while it goes (it returns the function that stops it): `run_start`, `step_start`,
`step_end` and `run_done` as the child wrote them, and `suite_progress` (`step`, `done`, `total`) when the suite step
finished a spec file. A run that ended without its `run_done` (stopped, crashed) gets one with `synthetic = true`. The
events are the words of the child, decoded and no more; the view `tests` of a tree is the reader that comes with
testing.nvim ([STATE.md](STATE.md#the-last-pipeline-run)).

**A quiet suite, and a line that says what is going on.** The `step_start` of the suite step names the file of the
suite's own events ([OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#events-stream)); the editor reads it while the suite goes.
The progress indicator says `suite 12/187` (spec files done of selected), and the **last line of the buffer** is a
status line that changes every second, so a step that is quiet for minutes does not look dead:
`   ... suite: 12 of 187 spec files done, now TESTS/x_spec.lua (1:30)`, or `   ... luacheck is running (0:04)`. It is
removed when the run ends. The buffer shows the header `== suite`, the verdict line `-- suite: ...` and right after
it `   <n> spec file(s), <m> case(s)` (with `, <k> failed` when cases failed; no such line for a suite reused from its
stamp or skipped), but not what the specs print themselves (a spec may print anything: a table, a line without an end of
line, a progress meter). Those lines are kept aside; when the run is not green, the last 40 of them follow under
`-- the last n line(s) the suite printed:`. A line longer than 400 characters is cut and says how much was left out.
The terminal (`testing ci`) shows everything as before.

## Several repositories

```
testing ci --repos=<a,b> | --repos-root=<dir> | --repos-file=<list>
           [--repos-include=<names>] [--repos-exclude=<names>] [--refresh]
           [--force] [--jobs=<n>] [--profile=<name>] [--keep-going] [--reuse] [--state-dir=<dir>]
           [--json=<file>] [--export=<dir> [--export-remote=always|never|ask]]
```

The pipelines of several repositories, one after the other. Every repository is a child process of its own, so
pipelines never share a Neovim, a global or a working directory. For each one `testing ci verify` runs first: a repository
whose state is already proven is **skipped** (`--force` runs it anyway), otherwise `testing ci` runs. After a change in
a library that is the big saving: only the repositories whose proof broke run again. Output is streamed line by line with
the repository's name in front, and every change of a repository's state is a line of its own,
`ci repos: [<done>/<total>] #<index> <event> <name>` (`verify`, `run`, then `proven`, `green`, `red`, `error` or
`infra`; `#<index>` tells apart two repositories with the same directory name); at the end there is one row per repository (`proven`/`not proven`/`forced`, the result,
the time) and a verdict line `ci repos: GREEN 3/3 (2 proven, not run)`. The exit code is the worst single result
(`0` green or proven, `1` red, `2` a usage or pipeline error, `3` infrastructure); the last line of an all-green run is
`TESTING_CI_OK`. `--json=<file>` writes the rows as the document `testing-ci-repos/1`: `verdict`, `exit`, `profile` and
`repos`, one entry per repository with `name`, `dir` (absolute), `verify`, `state` (`skipped` for a proven one),
`code`, `ms` and `doc`, the `testing-ci/1` its run wrote (`null` when it did not run or wrote none).

`--export=<dir>` writes the export folder of the repositories of this run once every run has ended, red ones too, as
`testing export --out <dir>` does ([OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#the-export-folder-testing-export---out):
manifest last, only `public` and `internal` repositories, no absolute path), and prints its summary line before the
verdict line. A folder the export would refuse (not empty and without `testing-export.json`, a manifest that is
none, a `fleet.json` the manifest does not list) is exit `2` before anything runs (a `repos/*.json` it does not list
only leaves its own repository out, with a warning), and so is a typo in
`NVIM_MACHINE_ROLE`; an export that cannot be written makes the run `3` (no sentinel). On the workstation the export
reads no local result (`local_read: false`), as `testing export` there.

By default that export also asks the CI adapter (`testing ci remote`, GitHub) and writes its record as `ci_remote`
(`--export-remote=always`). Only the repositories the export releases are asked; a failure of the adapter (no token, no
network, an API error) is a note in the documents (`remote.error`, a repository's `ci_remote.note`), never a different
exit code. `--export-remote=never` leaves `ci_remote` `null` (`remote.asked: false`). `--export-remote=ask` asks you on
the terminal before anything runs (the question on stderr, then `[Y/n]`, Enter is yes, end of input is no); when stdin
is no terminal (a pipe, a redirected file, the editor's child) it behaves like `never` and says so on stderr. `ask` is
for interactive use only: a console nobody looks at is still a terminal (`Start-Process -WindowStyle Hidden`, a
scheduled task that runs "only when the user is logged on"), and there the run waits for an answer forever. A
scheduled or background run sets `--export-remote=always` or `never`. `--export-remote` without `--export` is a usage error
(exit `2`). From the editor the value comes from the setting `ci.export_remote` (below); a terminal `testing ci` does not
read your Neovim config, so there the flag decides and its default is `always`.

Which repositories: an explicit list (`--repos`, a list file with one directory per line), or every directory directly
below a root (`--repos-root`, repeatable) whose `.testing.lua` has a `ci` section. That detection is textual (the file is
not executed by the multi-repository run), cached in the state directory and rebuilt by `--refresh`; `--repos-include`
and `--repos-exclude` narrow it by directory name (an included name that does not exist is still asked for, and fails
loudly). `--jobs=<n>` (1 to 16) runs that many repositories at the same time.

From the editor, the repositories are a setting, not a hard-wired list:

```lua
require("testing").setup({
  ci = {
    repos = { roots = { "$REPOS_DIR" }, include = {}, exclude = { "scratch" } },
    -- does `:Testing ci repos --export=<dir>` ask GitHub for ci_remote? "always" (default), "never", "ask"
    export_remote = "always",
  },
})
```

`:Testing ci repos [--force] [--jobs=<n>] [--profile=<name>] [--refresh] [--keep-going] [--reuse] [--repos-root=<dir>]
[--export=<dir>] [--export-remote=always|never|ask]` runs them in one child. With `--export` the child gets
`--export-remote` from the flag, else from `ci.export_remote`; `ask` is a question in the editor (`ui.kit` confirm, else
`vim.ui.select`) before the run starts, and the child gets the answer (`always` or `never`); Esc at that question
cancels, nothing starts. A relative `--export` is taken from the editor's current directory (the child runs in the
project root of the buffer, so it gets the absolute path). A `ci.export_remote` that is not one of the three values is
reported (`option 'ci.export_remote' ...`) and falls back to `always`; the rest of `ci` stays. The command streams the output into the buffer `testing-ci://repos-<hash>`. At the top of that buffer a
table follows the run (one row per repository with its state, `(n not started yet)` below), with a progress indicator
alongside; when the child ends, the table is rewritten from its document (verify, result, time per repository), the
verdict names the repositories that are not green, and their findings fill the quickfix list, each entry with the
repository's name in front (a repository without findings gets a text-only entry with its state and exit code). The
list opens only on red.

## Foreign code on a local runner: `testing ci runner-guard` and `testing ci trust`

A self-hosted runner runs a job with your rights. For a public repository a pull request that edits the workflow, or
the push run after a merge, would run foreign code there. `testing ci runner-guard install` puts a job-started hook
on the machine of the runner (outside every work folder, so a pull request cannot edit it): it refuses pull requests,
actors other than the maintainer, and commits of a public repository that you have not released. `testing ci trust
<owner/repo> [<sha>]` releases a commit after you reviewed it (`--show` lists what changed and which files deserve a
close look), then re-run the refused job. Commits SSH-signed by a key of your device registry (`allowed_signers`) are
released without a review. Details, the way back and the limits: [RUNNER-GUARD.md](RUNNER-GUARD.md).

`ci trust` and `ci release` look the commit up at GitHub (`gh api repos/<o>/<r>/commits/<ref>`), never in a local
clone: a diverged local `main`, a missing `remote.origin.fetch` or a worktree play no part. A `gh` call that runs out
of its 30 s wait (a machine at full load) is started once more with a 90 s wait. When GitHub does not confirm the
commit, the message names where it looked and why (`... has no commit <ref> at GitHub (gh api ...): gh timed out after
30 s and again after 90 s; nothing recorded`), and nothing is written to the list.

## The GitHub Actions status: `testing ci remote`

```
testing ci remote [<root>...] [--repos-root=<dir>] [--json] [--workflow=<name>] [--state-dir=<dir>]
                  [--wait[=<duration>]] [--history[=N]] [--sha=<commit>]
```

The latest GitHub Actions run of the CI workflow per repository, one cell per system. It runs nothing locally and
never fetches: it asks GitHub about the commit the last `git fetch` brought.

Two checkouts of the same GitHub repository (the same `owner/repo` of `origin`) are one row and the CI is asked once.
The checkout whose `origin/<branch>` commit is newer wins (a stale second clone shows an old state); on a tie one that
was named on the command line beats one found below a `--repos-root`, then the one named like the repository (a worktree
always ties with its checkout), then the first directory in byte order. The note
of the row says `further clone: <directory name>`. `testing ci overview` (also with `--no-remote`, git only) and the export (`testing export`, `call fleet`: the merged checkout is named in `info.merged`) use the same rule. In `--json`
the free texts that come from GitHub (job names, notes, errors) are redacted as `testing export` redacts them: the
token of the adapter is `<TOKEN>`, a secret of the environment `<ENV>`, a path of this machine a placeholder.

Per repository:

1. `owner/repo` from `git remote get-url origin` (`https://github.com/o/r(.git)`, `git@github.com:o/r.git`,
   `ssh://git@github.com/o/r`); any other host, or no `origin` remote, is `no_github`. A git that cannot read the
   directory (not a repository, "dubious ownership", no git, a timeout) is `unknown` with git's message, also below
   `--repos-root`: such a repository is never left out of the count.
2. The commit: the head of `origin/<branch>` (`ci_remote.branch`, default `main`). Not "the newest run of the branch":
   a fast-forward push of a commit that already ran elsewhere does not always get a second run, and the newest run of
   `main` is then an older commit's verdict.
3. `GET /repos/<o>/<r>/actions/runs?head_sha=<sha>&per_page=20`, only the runs whose workflow is named
   `ci_remote.workflow` (default `CI`, compared without case: `ci` is the same; `--workflow` overrides it for every
   repository) that a `push` started (`event == "push"`: a pull-request run of the same workflow on the same SHA is no
   verdict for the branch), the newest by `created_at`. A
   path-filtered sibling workflow (`pages`, `release-engine`) can be created after the CI run for the same push and must
   not become the verdict.
   GitHub leaves a run that waits for a runner out of the filtered lists (`head_sha=`, `status=`) while no runner of
   its labels is online (a stopped self-hosted runner): the filter answers `total_count 0`, the plain list has the
   run. Without a run of the workflow in the filtered answer, `GET /repos/<o>/<r>/actions/runs?per_page=30` is asked
   too and searched by `head_sha` (same workflow and event rules; its own ETag in the cache). Such a run is judged
   like any other, so a queued self-hosted job older than 2 minutes is `waiting_runner`, which is what the hub's
   `start_when_waiting` reads. Not asked when the filtered answer has the run, nor for a `[skip ci]` head. The limit: a waiting run further back than the latest 30 runs of the repository (`ALL_PER_PAGE`) is not found, the record says `no_run`.
4. `GET .../runs/<id>/jobs`: each job goes to the cell `ubuntu`, `windows` or `macos` by its name, else, on a
   self-hosted runner, by its labels (`Linux` counts as ubuntu), or to `other` (a hosted stylua, luacheck or publish
   job: its `ubuntu-latest` image says nothing about the ubuntu leg). A job whose name contains a
   `ci_remote.non_gating` text (default `nightly`) is listed under `non_gating` and never decides.

States, worst first; a cell has the worst state of its jobs, the repository (`overall`) the worst of its cells:

| State | When |
| --- | --- |
| `failure` | a job failed or timed out (or the run concluded `failure` although no job did) |
| `rejected` | a run that failed (`failure`, `startup_failure`, no conclusion) with **zero jobs**: GitHub found the workflow file invalid and started nothing. Counting red jobs would read it as a pass |
| `cancelled` | a job was cancelled, or the run was cancelled before any job started (often `cancel-in-progress`: a newer run took over) |
| `no_runner` | a job cancelled without a runner and without a step: no test ran in it. Usually GitHub never supplied a runner or a newer run took over; with `fail-fast` a failing leg cancels the queued ones too, so look at the other cells first. The note names `gh run rerun <id> -R <owner>/<repo> --failed`. Red like `cancelled`, shown as `not-started` |
| `unknown` | no token, no network, an API error (a redirect too: a renamed repository), git could not read the directory, an answer that is not one, a run without a job that is neither failed, cancelled nor skipped (`action_required`), a run with only non-gating jobs: never green |
| `waiting_runner` | a job queued on a `self-hosted` runner for longer than 2 minutes: the runner is off |
| `queued`, `running` | the run is not done |
| `success` | every job of the cell succeeded (skipped ones do not count against it) |
| `skipped` | every job skipped, or a head commit with `[skip ci]` (and the like) without a run |
| `no_run` | no run of the workflow for the commit, in neither the filtered nor the plain list |
| `no_github` | the origin is not on GitHub |

The table (one row per repository: repo, with the directory in front when it is named otherwise, ubuntu, windows,
macos, note; `ok`, `FAIL`, `no-runner`, `-` for a cell
without a job, `!` for a rejected run, `?` for unknown) ends with `fully green: <n> / <total>`. A `-` is no verdict,
neither `ok` nor red, and `fully green` counts the jobs that exist: a repository without a macOS job can be fully green
with `-` in that column, so the line then adds how many have none (`fully green: 3 / 3 (no macos job: 1)`). `--json`
prints the
document `testing-ci-remote/1` instead: `schema`, `generated_at`, `token_source` (`env:TESTING_GITHUB_TOKEN` or `gh`,
never the token) or `token_error`, `workflow` (the `--workflow`), and `repos`, sorted by name, each with `repo`, `owner`,
`dir`, `branch`, `workflow`, `sha`, `overall`, `run` (`id`, `url`, `status`, `conclusion`, `created_at`, `updated_at`,
`event`, `attempt`), `os` (per cell `state`, `url` and `job`: the job that decided it), `non_gating`, `note`, `error`,
`config_error` and, only for a refused run, `guard` and `trust_command` (below). Keys are sorted and the same answers give the same bytes.

**A run of one commit: `--sha=<commit>`.** `testing ci remote --sha=<commit> <root>` asks about this commit (7 to 40 hex
digits, known in the checkout) instead of the head of `origin/<branch>`: the same document, `repos[0].sha` is the long
sha of that commit, `overall`, `run` and `os` are those of its run, and the exit codes are the same. It takes exactly one
repository and neither `--wait` nor `--history`. A commit the checkout does not know is exit `2` with no document (the
stderr says so); a known commit without a run is `no_run`. A hub with a red head uses it to judge an older commit by its
own run.

**A run the runner guard refused: `guard`.** A job the job-started hook of the [runner guard](RUNNER-GUARD.md) refused
fails in its setup (`Set up runner` red, every later step skipped): no test ran. A red `Set up job` is not a refusal
(an outage, an action that cannot be downloaded); the guard never shows there (real refusals, tasks-desktop, 2026-11-22). When every job of the run is like that,
the repository carries `"guard": "refused"` (the key is absent otherwise) and a note; `overall` stays `failure`, so a
reader that does not know the key never reads it as green. The commit needs `testing ci release`, not a fix: the
note and `trust_command` give the ready `testing ci trust <owner/repo> <sha>` with the full id, the note also the
`gh run rerun <id> -R <owner/repo> --failed` that re-runs the refused jobs (the re-run has a concurrency group of its
own, a newer push does not cancel it: [WORKFLOW-CI.md](WORKFLOW-CI.md)).

**Why it was refused: `guard_why`.** Beside `guard` stands one word for the reason. The hook writes it into the job's
log (`runner-guard: refused-because: <word>`), and `testing ci remote` reads it there: the log of the first refused
job, once, read-only (the API's redirect to the log is followed without the token), and stored with the jobs of the
run. `unreviewed`: the commit is not released, a release helps. `no_answer`: GitHub did not answer the guard's
question about the signatures; the re-run alone is enough, and the note says so. `pull_request`, `event`, `actor`: a
pull request, an event the runner does not take, an actor who is not the maintainer; no release changes that.
`no_facts`: the hook got no `GITHUB_*` to decide on. `other`: a refusal without a word of its own. `unknown`: the log
could not be read, or names no word (a hook older than this line); nothing is guessed from the rest of the log, and a
log that could not be read is asked for again the next time. With `--max-age` no log is requested: a reason that was
not stored yet is `unknown`.

**Waiting: `--wait[=<duration>]`.** After a push the runs are still queued or running; `testing ci remote --wait` asks
again every 30 seconds until no run of the head commits is going any more (a run whose status is not `completed`:
`queued`, `running`, `waiting_runner`), then prints the table (or `--json`) and exits as without `--wait`. Every round
is a conditional request with the stored ETags, so an unchanged run is a free `304` and the rate limit is spared. A head
commit without a run (`no_run`) counts as going for the first 3 minutes (the run of a fresh push takes a moment to
appear), then as answered. A row GitHub did not answer this round (`unknown` without a run: a 502, a secondary
rate limit) counts as going too and is asked again; a row git could not read does not (waiting does not change it). stderr gets a line `waiting (<elapsed>): <repo> (<state>), ...` whenever that set changes.
When the waiting begins, stderr also gets one line of rule CI-10 (`CI-10: the CI runs, take the next XS/S task
meanwhile ...`), as does `testing ci land` after the push of its check branch; never with `--json`, and off with
`TESTING_CI_HINT=0` in the environment or `vim.g.testing_ci_hint = false`.
The limit is 60 minutes, or the duration given (`--wait=90s`, `--wait=10m`, `--wait=2h`); past it the table comes all
the same, stderr says `not finished after <limit>: <repo> (<state>), ...`, and the exit code is `1`. A self-hosted job
whose runner is off (`waiting_runner`) is waited for until the limit: start the runner or rely on the limit. Not with
`--history` (exit 2).

**History: `--history[=N]`.** `testing ci remote --history[=N]` (default 30, at most 100) looks at the last N completed
push runs of the workflow on the branch instead of the head commit only, and counts the jobs per system as
`ok/red/cancelled` (a run still under way is counted apart). Its point is the line `MACOS RED: ONLY/ALSO/NO PEER`: every
red macOS job is compared with the same job on the other systems of the same run. *Same job* means the job name without
the system words (`ubuntu`, `windows`, `macos`, `linux`, an image version, `latest`): `suite (macos-latest)` and
`suite (ubuntu-latest)` are one job. `ONLY`: not red on any other system, so macOS is the problem. `ALSO`: red there too,
so it is not. `NO PEER`: no such job on another system, no comparison, counted apart. Only `failure` is red (a job
cancelled by a newer push says nothing), jobs of `ci_remote.non_gating` names are left out. The same breakdown exists for
ubuntu and windows in `--json`: the document `testing-ci-remote-history/1` has `schema`, `generated_at`, `n`, `workflow`,
`token_source` or `token_error`, and per repository `repo`, `owner`, `dir`, `branch`, `workflow`, `runs` (`considered`,
`completed`, `pending`), `systems` (per system the job counts `success`, `failure`, `cancelled`, `skipped`, `other`),
`red` (per system `total`, `only`, `also`, `no_peer` and `only_runs`, the run ids where that system was red alone),
`note` and `error`. The cost is one request for the run list (conditional) and one per completed run for its jobs; the
jobs of a completed run never change, so they are stored (`history_<owner>_<repo>_<dir hash>.json` next to the other
cache files) and asked for once. The run list answers one page of 100 runs of the branch, other workflows among them:
with fewer than N runs of the workflow the record says so. Exit code `0`, or `3` when a repository could not be read
(the history reports, it does not gate).

**Which repositories.** The roots named on the command line (default: the current directory), and with
`--repos-root=<dir>` (repeatable) every directory directly below `<dir>` that has a `.github/workflows` directory and a
GitHub origin; a name containing `vault` is left out (notes, tasks, rules: no code). lib.nvim counts, it has workflows
(no `.testing.lua` needed). A repository's `.testing.lua` is loaded for its `ci_remote` section when it has one
(workspace trust applies: an untrusted one keeps the defaults and says so in `config_error`, in short: `.testing.lua not
read (the folder is not trusted): defaults used (workflow CI, branch main)`; the token and the CI are asked all the
same, an untrusted folder is no token problem).

**The token.** `$TESTING_GITHUB_TOKEN`, a fine-grained token that can only read (repository permissions *Actions:
read* and *Metadata: read*), else `gh auth token`. Never `GITHUB_TOKEN`: it is not read, and it is taken out of the
environment of `gh` (which would print it back). The token goes to curl through its configuration on stdin, never on
a command line, and appears in no output, no document, no cache file and no error. Without a token every repository
that needs GitHub is `unknown` ("could not ask"; the CI was not asked, it is not red) and the exit code is `3`. A
`gh auth token` that only timed out (exit 124, a busy machine) is asked again, three times in all, with a short pause
between and more time for each try (10, 30, 90 s). When it still does not answer, the row says `could not ask: gh did not answer in time` and the message names
the timeout, not a missing token (a token may well be there: run again when the machine is quieter, or set
`$TESTING_GITHUB_TOKEN` so `gh` is not asked).

**Cache.** Per checkout `<state>/testing/ci-remote/<owner>_<repo>_<dir hash>.json` (`--state-dir`, default
`stdpath('state')`; two checkouts of one repository keep their own) holds the ETags and the last answers (only the fields used). The runs are asked with `If-None-Match`: a `304` reuses
the stored answer and does not count against the rate limit. The jobs of a completed run whose `updated_at` did not
change are not asked again at all; an open run's jobs are asked again, conditionally. The jobs of up to 4 runs are
kept per checkout, each with its ETag: `testing ci land` with `land.also` asks the CI and the further workflows in
turn, and each keeps its stored answer. GitHub can mark a run completed
before its jobs list says so: a stored list with a job that has not completed is asked for again, without its ETag, and
until then the repository reads `running` with the note `the run completed, its jobs list not yet`. Offline, a repository is
`unknown`, never its stored state.

Exit codes: `0` nothing red, `1` a repository is `failure`, `rejected`, `cancelled` or `no_runner`, `2` usage, `3` a repository
could not be fetched ([EXIT-CODES.md](EXIT-CODES.md)).

## Was the commit of a tag green: `testing ci tag-check`

```
testing ci tag-check <repo>@<tag> [--repos-root=<dir>] [--workflow=<name>] [--state-dir=<dir>]
```

Resolves the tag (an annotated one to the commit it points at; a branch of the same name does not count) and puts two
answers side by side: the verdict `testing ci commit` kept for that commit (a full run only, a `--quick` verdict is no
proof; `clean`, `flaky`, `docs-only`, `empty` and `nothing-affected` are green, `known-red`, `regression` and
`unclassified` are red), and the hosted runs of the CI workflow on that exact commit per system (the answer of
`ci remote --sha`). `<repo>` is a directory or the name of a checkout below `--repos-root` (default `$REPOS_DIR`).
It runs nothing and is allowed on the workstation. Exit `0` green on both sides, `1` red or missing (no kept full
local verdict, no, a red or an unfinished hosted run, or the hosted answer could not be had), `2` an unknown tag or
repository or a usage error.

## Fleet overview: `testing ci overview`

```
testing ci overview [<root>...] [--repos-root=<dir>] [--include=<names>] [--exclude=<names>] [--out=<file.html>]
                    [--json] [--no-remote] [--state-dir=<dir>]
```

One static HTML page of many repositories: per repository the local state and the latest GitHub Actions run per
system, with a link to the run. It **only reads** and never starts a pipeline or a suite. That is the difference to
`testing ci --repos-root` ([Several repositories](#several-repositories)), which runs every repository that is not
proven (minutes per repository).

Per repository it reads three things:

1. The answer of `testing ci verify --json` ([Verify](#verify-is-this-state-already-proven)), asked in the same process
   (git facts and tool versions, as `verify` reads them; no step runs). The only processes it starts are `git` and the
   `--version` of a profile's tools; the CI adapter asks `gh auth token` for a token. `verify` runs the repository's
   `.testing.lua`, and its suite answer puts the repository on `'runtimepath'` and sets the cache's project key: both
   are restored after each repository, so one repository's modules never reach the next.
2. `ci.json` and `ci-<profile>.json` in the repository's state directory (the last `testing ci` and the last complete
   run of the profile, [the document](#the-document-testing-ci1)).
3. The CI adapter of `testing ci remote` ([above](#the-github-actions-status-testing-ci-remote)): the same token, ETag
   cache and states. `--no-remote` skips it (offline): the CI columns are then `?`.

A repository whose state cannot be read (a broken file, a source that fails) is `unknown` with the reason in its note;
the page is written all the same.

The local column:

| State | When |
| --- | --- |
| `proven` | `ci verify` says `verified`; the age is that of the proof (`ci-<profile>.json`) |
| `red` | the last run (`ci.json`) or the last complete run of the profile (`ci-<profile>.json`) was red (a later green partial run does not undo it; of two red ones the newer counts, also for the age); the note names the first red step (and the profile for the complete run) and says `(an older tree)` when the tree changed since, `(tree unknown)` when git cannot tell (the page reads `HEAD^{tree}` itself when `verify` did not) |
| `unknown` | anything else, with the answer of `ci verify` (`no-stamp`, `changed`, `dirty`, `rejected`, ...) and its first reason |
| `no testing.nvim` | the repository has no `.testing.lua` (lib.nvim: CI only) |

A run of several repositories (`testing ci --repos-root`) does not write each repository's state; such repositories are
`no-stamp` here until a `testing ci` ran in them.

**Which repositories.** The roots named (default: the current directory) and, below each `--repos-root` (repeatable),
the repositories with `.github/workflows` (as `testing ci remote --repos-root` finds them; one without a GitHub origin
is listed too, as `no GitHub`), those `testing ci --repos-root` finds (a `ci` section in `.testing.lua`, read uncached)
and every other one with a `.testing.lua` (a suite without a pipeline). The named-roots registry of the concept is not
read: a repository outside every `--repos-root` is named as a root. A name containing `vault` is
left out (tasks-vault, rules-vault, tricentis-vault: notes, no code; the last one is company context). Then
`ci_overview.include` (default `{ "lib.nvim" }`: it has no `.testing.lua`) and `--include=<a,b>` are taken in even when
the detection misses them (an included vault is taken in too), and `ci_overview.exclude` and `--exclude=<a,b>` are left
out. Both take directory names only (no separator, no `..`; otherwise exit `2`), as `ci_overview` does. `ci_overview` is read from the `.testing.lua` of the current directory ([CONFIG.md](CONFIG.md)). The names left
out are printed (`ci overview: left out: ...`) and listed in `--json`; the page only counts them. An included name
that no `--repos-root` has is reported on stderr.

**The page.** One self-contained file: inline CSS, no script, no font, no request (its Content-Security-Policy is
`default-src 'none'`), light and dark through `prefers-color-scheme`. The header shows `generated_at` and the counts;
one row per repository, sorted by directory name: local state with its age, ubuntu, windows, macos (`ok`, `FAIL`,
`-` for a system without a job: not configured, not red), the CI run (a link) and a note. The checkbox "nur rot (red
only)" hides every row that is neither locally red nor `failure`/`rejected` on CI (CSS only). Every text is
HTML-escaped. Free texts (the notes of `ci verify` and of the adapter) are redacted as the IR redacts a case's
message, expected and actual (`testing.run.inproc.redact_text`: the roots become `<REPO>`, `<HOME>`, `<TMP>`,
`<STATE>` (the `--state-dir` of the page), then user, host, environment values and e-mail shapes), and every absolute
path that is left becomes `<PATH>` (a drive, UNC or POSIX path, also in backticks or brackets, of one part or with a
space in it; a URL such as `https://github.com/...` stays): a repository appears by its directory name only. A note
is cut after about 300 bytes, at a character boundary. Links only to `https://github.com/`. The same inputs give
the same bytes.

**Where.** `--out=<file.html>`, default `<state>/testing/overview.html` (`--state-dir`, default `stdpath('state')`);
the path is printed (`ci overview: wrote <path>`). `--json` prints the document `testing-ci-overview/1` instead
(`schema`, `generated_at`, `counts`, `excluded`, `missing`, `repos[]` with `repo`, `local` (`state`, `verify`,
`profile`, `time`, `age_s`, `note`) and `ci` (`overall`, `os.<system>.state`/`url`, `run_url`, `note`); no absolute
path), and writes the page only when `--out` is given too.

Exit codes: `0` the page was written, or with `--json` alone the document printed (also when repositories are red: it
is a report, not a gate; `testing ci remote` and `testing ci verify` are the gates), `2` usage (an unknown flag, a root
or `--repos-root` that is not a directory, an `--include`/`--exclude` that is no directory name, no repository), `3` the
page could not be written ([EXIT-CODES.md](EXIT-CODES.md)).

## Events of a run

`testing ci --events=<file>` writes what the run is doing while it goes, one JSON object per line (NDJSON, flushed after
every line, keys sorted), for a UI that shows a run without reading its terminal text (the editor, a test explorer, a
desktop app). The file is written anew by every run that starts, also by one that stops at once (a configuration
error, a `--root` that is no directory: `run_start` and `run_done`); a command line that cannot be parsed at all leaves
it untouched. Like the suite's stream it is never part of the verdict: a file
that cannot be opened or written is one note on stderr, and the run goes on.

Every line has `v` (`1`), `event` and `ts` (unix seconds).

| `event` | Fields |
| --- | --- |
| `run_start` | `profile`, `root` (directory name, never a path), `steps` (the planned steps in order; empty for a run that stops before its first step) |
| `step_start` | `step`, `index`, `total`; the suite step also `suite_events`: the file of the suite's own events (file n of m, [OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#events-stream)), `<file>.suite.ndjson` unless `--suite-events` names one; absent for a suite reused from its stamp and when the suite's own `args` or the options after `--` bring an `--events` (nothing is written next to the run's file) |
| `step_end` | `step`, `index`, `total`, `state` (`green`, `red`, `skipped`, `error`, `infra`), `ms`, `exit` (a process step), `reason`, `findings_total`. A step that never started (skipped for this system, after a red step without `--keep-going`) has a `step_end` and no `step_start` |
| `run_done` | `verdict`, `exit`, `partial_why`, `deciding`, `first_red`; a run that stopped before its first step: `verdict`, `exit`, `problems` |

The findings themselves are in the document `testing-ci/1` (`--json`), which is complete when `run_done` is there.

## `testing lint`: the linters on the changed files

```
testing lint [<check>...] [--file=<f>...|--changed|--all] [--fix] [--on-save] [--agent|--no-agent] [--json] [--root=<dir>]
:Testing lint [<check>...] [--file[=<a,b>]|--changed|--all] [--fix] [--root=<dir>]
scripts/test.sh lint [...]      # the same, from the project's own script (a project scaffolded since 2026-11-09; older ones: `testing init --update`)
```

The lint checks without the rest of the pipeline, for the files that changed, the current file or everything.

- **Checks**: the steps of the pipeline (written or [derived](#without-writing-a-pipeline-the-derived-one)) whose
  preset lints (`stylua`, `luacheck`, `luals`), all of them by default; a step's own `args`, `needs`, `env` and
  `timeout` apply. A named check is such a step, or a lint preset the pipeline does not have (its defaults:
  `testing lint luals` in a repository whose pipeline has no `luals` step). That fallback is only for a project
  that has no pipeline at all (no `ci` section, nothing to derive): an untrusted root or a `.testing.lua` that cannot
  be used is exit `2` with the loader's problem (and `:Testing lint` asks for trust like `:Testing ci`). Anything
  else is exit `2`.
- **Scope**: `--changed` (default) the files changed against `HEAD` plus the untracked files git does not ignore;
  `--file=<f>` this file (relative to the root, or absolute below it; outside the root is exit `2`), repeatable; a
  value that names no file is split on commas (`--file=a.lua,b.lua`), so a file with a comma in its name is still
  one file; `--all` exactly what the step checks in `testing ci` (its own `args`). The scopes exclude each other. A
  check only sees the files with one of its extensions **and below the paths of its `args`** (a step with
  `args = { "--std", "luajit", "lua" }` sees `lua/...`; `.` is everything; a path that is a file matches only
  itself): a scope is never more than `--all`. The other files are listed as `not checked by <check> (outside its
  args)` in the terminal report and as `not_checked` in the document, not as findings. Nothing to check is exit `0`
  with `lint: nothing changed (...)`.
- **How a check runs**: a check that takes files (`stylua`, `luacheck`) gets the files in place of the paths of
  its `args`; the options of its `args` stay (`luacheck --formatter plain --codes --std luajit lua/a.lua`; an
  option whose value is the next argument is known per preset). `stylua` gets `--respect-ignores` before named
  files, so `.styluaignore` applies as it does for `--all` (check and fix). `luals` checks the whole workspace
  (LuaLS checks no single file) and keeps the findings of the files in scope, compared as relative paths
  (case-insensitive on Windows); it is green only when its output held findings and none was in scope: an exit `1`
  without a single finding it could read (a crash, a configuration error) is red with its last output lines. The processes are those of
  `testing ci`: the same `needs` lookup, deadline and error format.
- **`--fix`**: a check with a fix (`stylua`) checks first, runs the fix on the files that had findings (with `--all`:
  `stylua <its args>`; with named files `stylua --respect-ignores <files>`), repeats the fix until a pass changes
  nothing (a formatter may need a second pass; at most three passes, then the reason says it did not settle), checks
  again and names the files
  that changed (`fixed: lua/a.lua`); a check without one
  (`luacheck`, `luals`) runs as usual and says `<check>: no --fix`. The exit code is what is still wrong.
- **A missing tool** skips that check with a reason that names the tool and where it was searched; the other checks
  still run, and the exit code is `3`, never `0`, also next to a red check.
- **Exit codes**, the worst wins: `0` green (or nothing to check), `1` findings, `2` usage, `3` a tool is missing or
  a check could not run, `124` a check was ended at its time limit (`timeout` of its step, 10 min without one): no
  result, `state` is `infra`. LuaLS on a large repository gets there on a full machine.
- **Output**: the terminal report has a section per check (`== luacheck (2 files)`, its findings as
  `file:line:col: message`, `-- luacheck: red, 2 finding(s)`) and the verdict (`lint: GREEN 2/2`, `lint: RED luacheck
  (exit 1)`). `--agent` (the default in an agent environment, as for `testing ci`) prints the verdict first
  (`lint GREEN 2/2`, `lint RED luacheck (2 findings)`, `lint INFRA luals (...)`), then only the findings.
  `--json` prints the document `testing-lint/1` to stdout: `schema`, `root`, `scope` (`mode`, `files`), `fix`,
  `verdict`, `exit`, `deciding`, `problems` and per check `name`, `preset`, `state` (`green`, `red`, `skipped`,
  `error`, `infra`), `exit`, `ext`, `files` (`null` for `--all`), `findings` (`file`, `line`, `col`, `message`,
  `check`), `findings_total`, `fixed`, `no_fix`, `missing`, `nothing` (no file in scope), `not_checked`, `reason`,
  `errors`, `notes` (how the check ran: the library of `luals`).
- **`--on-save`**: the default set leaves out the checks whose preset says `on_save = false` (`luals`); this is what
  the editor's check on save runs.

**In the editor**, `:Testing lint` starts `testing lint --json` in a headless child (the editor never executes
`.testing.lua` and never waits) and, when it ends, fills the quickfix list "testing lint" with the findings (opened
only when there are some), sets `vim.diagnostic` in the loaded buffers with one namespace per check
(`testing.lint.<check>`; a checked file without findings has that check's diagnostics cleared) and notifies the
verdict. A bare `--file` is the file of the current buffer, `--file=a.lua,b.lua` (repeatable) names files as in the CLI; without a scope flag the changed files are checked. The check
names complete from the project (`testing ci list`, which lists its lint steps) and the lint presets. `--fix` is
refused while a buffer of a file in its scope has unsaved changes ("save first": the fix rewrites the file on disk);
after it the buffers of rewritten files are reloaded (`:checktime`). Every run (manual and on save) is numbered when
it starts, and a check's diagnostics of a file are only replaced by a run that started later than the one that set
them, so a slow `:Testing lint` never overwrites a newer save's result. When a check's findings were cut at the cap
(200), nothing of that check is cleared.

**On save** (off by default): `setup({ lint = { on_save = true } })` lints a written file (`BufWritePost` on the
extensions of the lint presets) with `testing lint --on-save --file=<file>` after 300 ms of quiet, in the
background, one run per buffer at a time: a newer save stops the older run, whose result is dropped. Only the
diagnostics change, no quickfix list opens, and a message appears only when a check could not run (exit `3`: a
missing tool). "Nothing to lint here" is silent: no child starts for a file whose root (found upwards from it) has
neither a `.testing.lua` nor a `lua/` folder, or that does not lie below it, and an exit `2` (no pipeline, an
untrusted root, a broken `.testing.lua`) says nothing on save.
`luals` never runs on save. `:checkhealth testing` lists every lint preset's tool (found or not, its path and
version). A missing tool is a warning only when a lint step of the project's pipeline needs it (read from the
`.testing.lua` table health evaluates in its sandbox, or derived from the repository; health never executes the
file); otherwise it is information: the linters are optional.

## Reports and findings

A process preset has an **error format** (Vim's `errorformat` items `%f` (a file name, no blanks), `%l`, `%c`, `%m`
and `%%`; any other item is an error; several alternatives per preset): `luacheck` `%f:%l:%c: %m`, `stylua`
`Diff in %f:`, `luals` `%F:%l:%c %m` (`%F` is our own item: a file name that may hold blanks, not at its start;
LuaLS prints `lua\my dir\a.lua:2:3 ...`). Each output line is matched as it arrives, without its colour escapes and,
for a line that redraws itself with carriage returns (LuaLS' progress text), only its last part; a relative file
name is written with forward slashes and without a leading `./`, and the **findings** (file, line, column, text; at most
200 are listed, all are counted; a finding the output lists twice, as LuaLS' pretty output can, is listed and counted
once) go into the document. The suite's findings come from its Result-IR (one per case
that is not green, at the failed assertion, with the first line of its message, and `spec`, the spec file of the case:
an assertion can sit in a helper such as a sheet's `expect`, and what reruns the case is the spec file), so they do not depend on the
reporter the suite printed with; a `--json` of yours after `--` is used for that, otherwise a temporary one. A
repository step has no error format and no findings, only its last output lines.

| Report | Shows |
| --- | --- |
| terminal (default) | the step output as it comes (`== <step>` before, `-- <step>: <state> (<duration>)` after), then one row per step, the verdict line and, after a complete green run, `TESTING_CI_OK` |
| `--agent` | the verdict as the first line (`ci GREEN full 4/4`, `ci RED luacheck (2 findings) exit 1`; `ci PARTIAL ...` for a `--step` run, a suite selection or a HEAD that moved, never `GREEN`), then only what needs a look: per red step its findings, or its last output lines. Nothing is streamed. Chosen by default in an agent environment (`TESTING_AGENT=1`, `CLAUDECODE=1`, ..., as for a run); `--no-agent` forces the terminal report |
| `--junit=<file>` | JUnit XML: one `testsuite` per step, its findings as failed `testcase`s (the step's reason in each body, one more testcase counts the findings over the cap), a skipped step as `skipped` |
| `--json=<file>` | a copy of the document `testing-ci/1` (below) |

## Exit codes

The worst step decides: `0` every step green (or skipped for this system), `1` a step red (also a timeout; a
process step's own exit code other than 0 is red), `2` a usage or pipeline error, or an in-process step that ended
with `2` (state `error`), `3` a missing tool or dependency, a step that could not start, or an in-process step that
ended with `3` (state `infra`), and a report (`ci.json`, `--json`, `--junit`) that could not be written. The last
line of a complete green run is `TESTING_CI_OK`; never after a partial run, and never when HEAD moved during the run.
HEAD is read again after the run (in the checkout or linked worktree the run was in); a git that does not answer
in time (a busy machine) is asked once more with a longer wait, and if it still says nothing the run is partial
(`HEAD could not be read after the run`), never "HEAD moved".
The headline names the step that decided the exit code. See [EXIT-CODES.md](EXIT-CODES.md).

## The document `testing-ci/1`

Written after every run to the project's state directory (`ci.json` beside `runs.jsonl`, see [STATE.md](STATE.md)),
canonical JSON, under the state lock; `--json=<file>` writes a copy. That includes a run that stopped before its first
step (verdict `error` or `infra`, its `problems`, no steps), so an old green document never stays behind. A
complete run (all its steps, not partial) is also `ci-<profile>.json`: the last complete run of that profile, which a
`--step` run or another profile never replaces. A run in a container of `testing ci --on` adds
`target`, `image` and `image_name`, and the host's document of such a run has `targets` (the document of each container
target); see [On Linux and in the devcontainer](#on-linux-and-in-the-devcontainer-testing-ci---on).

```json
{
  "schema": "testing-ci/1",
  "repo": "testing.nvim", "commit": "<sha>", "tree": "<HEAD^{tree}>", "dirty": false, "head_moved": false,
  "os": "windows", "profile": "full", "partial": false, "partial_why": null, "suite_args": [],
  "verdict": "green", "exit": 0, "first_red": null,
  "nvim": "0.12.2", "pipeline_sha": "<sha256 of the resolved pipeline>", "time": "2026-10-28T12:00:00Z",
  "steps": [
    { "name": "stylua", "state": "green", "exit": 0, "ms": 412, "tool_version": "stylua 2.5.2", "reason": null,
      "errors": [], "findings": [], "findings_total": 0 },
    { "name": "luacheck", "state": "red", "exit": 1, "ms": 980, "tool_version": "Luacheck: 1.2.0", "reason": null,
      "errors": ["..."], "findings": [{ "file": "lua/a.lua", "line": 3, "col": 7, "text": "(W211) unused variable 'x'" }],
      "findings_total": 1 }
  ]
}
```

`commit`, `tree` and `dirty` are taken before the first step (`null` when unknown: no git, not a repository);
`head_moved` is true when HEAD changed during the run, `tree_changed` when the working tree did; `deciding` is the
step that decided the exit code; `write_errors` lists reports that could not be written. `verdict` is `green`, `green-partial` (`--step` or a suite
selection, `partial_why` says which), `red`, `error` (exit 2) or `infra` (exit 3). A step's `state` is `green`,
`red`, `skipped`, `error` or `infra`; `errors` holds up to 20 of its last output lines. A suite step that left selected
spec files unrun (`--time-budget`, `--maxfail`) names their number as `unrun`, one that left files without a cache key out on purpose (`--skip-uncacheable`) as
`left_out`. A suite step that was stopped or left
files out names the selected spec files it did not run to the end as `incomplete` (a file the `--maxfail` stop cut
into counts too). With `--shard` it names the spec files of the other shards as well.

**Transition.** Where git ignores `.ci-last.json`, a run also writes it in the old format of `scripts/ci.sh` (`repo`,
`commit`, `dirty`, `time`, `state`, `note`), so readers of that file keep working: every run of the whole pipeline
(a red one always, so an old green never stays; a green-partial one as `green` with the note `partial: <why>`), and a
run that stops for a missing tool or dependency (`red`, the problem as the note, for the commit that is checked out).
A narrowed run (`--step`, suite options) and a run in which HEAD or the tree moved write nothing. Where git does not
ignore the file, nothing is written: a run never makes the tree dirty.
