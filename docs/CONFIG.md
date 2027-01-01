# Configuration

testing.nvim has two separate configurations. Do not mix them up.

| What | Where | Used by |
| --- | --- | --- |
| The **project file** `.testing.lua` | the root of the project under test | the command-line runner (`scripts/testing.lua`) |
| The **plugin options** of `require("testing").setup(opts)` | your Neovim config | the editor commands (`:Testing`) |

## `.testing.lua` (per project)

A Lua file in the project root that returns a table. Every key is optional; what is not named
keeps its default. This repository's own [`.testing.lua`](../.testing.lua) is a working example.

### The keys (`project` in `DEFAULTS.lua`)

```lua
-- .testing.lua
return {
  plugin = "myplugin",
  roots = { "TESTS" },
  dialect = "auto",
  minit = "TESTS/minimal_init.lua",
  deps = { "plenary.nvim" },
}
```

**Security.** Loading `.testing.lua` executes it with the privileges of the editor process, the
same trust as running the project's own specs. The runner therefore loads it only from the root
you named on the command line (or from `--config <file>`, which must lie inside that root once
symlinks are resolved), as text (never as bytecode) and below 256 KiB. `:checkhealth testing` does
not execute it: it evaluates the file in an empty environment with an instruction budget and says so
when the file needs more than a plain table.

**Validation.** Keys are checked before they are merged over the defaults. An invalid value, an
unknown key and a table where a scalar belongs each produce one warning that names the key and what
was expected; the default stays in place and the run goes on. Only a file that cannot be used at
all (syntax error, raises, does not return a table, lies outside the root) is an error: exit code
`2`.

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `plugin` | string, letters/digits/`._-` | directory name without `.nvim` | Lua module root of the project. |
| `roots` | non-empty list of relative paths without `..` | `{ "TESTS" }` | Spec roots below the project root. |
| `spec_pattern` | non-empty list of Lua patterns | `{ "_spec%.lua$" }` | What makes a file below a root a spec, matched against its project-relative path. A project whose specs lack the suffix (self-running scripts such as `TESTS/units.lua`) names its own, e.g. `{ "_spec%.lua$", "^TESTS/[%w_]+%.lua$" }`. `harness.lua`, `run.lua` and `minimal_init.lua` directly in a root are never specs; `TESTS/refs/run.lua` is one when a pattern names it. A malformed pattern (`_spec%.lua%`, `a[`, `x(`) is refused with the key named, the default stays. |
| `dialect` | one of `"auto"`, `"testing"`, `"a"`, `"b"`, `"c"`, `"d"`, `"h"`, `"busted"`, `"script"`, or a table `{ ["<path or glob>"] = "<name>", ["*"] = "<name>" }` | `"auto"` | `"auto"` sniffs the dialect per file; a name forces one dialect for every file; the table form sets it per file (a literal relative path wins over a glob with more literal characters, the lone `"*"` is the fallback; `*` is one segment, `**` crosses segments, `?` one character). See [DIALECTS.md](DIALECTS.md). |
| `assertions` | `"error"` or `"warn"` | `"error"` | A case without a single assertion: `"error"` fails it (the default, "a case that asserts nothing proves nothing"); `"warn"` passes it, records `no_assertions` and a note in the IR, and the terminal lists the cases. A migrated plenary repository uses `"warn"`: plenary let such cases pass. The same switch decides what a **busted file without a registered case** is (a spec that registers cases per platform has none on the others): `"error"` fails it, `"warn"` records one `skip` case (`no case registered on this platform`, with a warning note and a terminal listing); under `--strict` that skip makes the run red. |
| `isolated` | `"auto"`, `"none"`, `"file"`, `"case"` or `"soft"` | `"auto"` | `"file"`: every spec file runs in a child editor of its own; `"case"`: a child per case (busted; every other dialect runs as `"file"`, with a note); `"soft"`: all in this editor, what a file changed is restored before the next one; `"none"`: all in this editor, nothing restored; `"auto"`: `"file"` for busted files, `"none"` for the other dialects. A `script` is always a child. See [ISOLATION.md](ISOLATION.md). |
| `guards` | table `{ fs, state, scheduled_error, prompt, deprecation, process_net = "off"\|"warn"\|"error"; clock = boolean }` | `fs = "warn"`, `state = "warn"`, `scheduled_error = "error"`, `prompt = "error"`, `deprecation = "warn"`, `process_net = "warn"`, `clock = false` | The guards (safety nets, not a sandbox): installed in this editor and in every child, their findings are in the report and the IR (`case.guards`, `case.effects`). `--guard name=mode`. Every guard except `clock` also takes a table `{ mode = ..., <tuning> }` (no `mode`: the default one), for example `state = { mode = "warn", categories = { autocmds = "off" }, ignore_groups = { "MyPlugin" }, keep = { "MyPlugin" } }` or `fs = { allow = { "TESTS/tmp" } }`: see [Tuning a guard](GUARDS.md#tuning-a-guard-in-testinglua). An unknown key or a wrong type is one warning that names the key; the default stays. These are the **runner** defaults; the guard layer's own (`testing.guard.config`, used by a spec that calls `testing.guard.install` directly) are listed in [GUARDS.md](GUARDS.md). See also [ISOLATION.md](ISOLATION.md). |
| `guard_allow` | table `{ fs, spawn, network }` of string lists | all empty | What the guards let through on purpose: paths a spec may write below, executables it may start, hosts it may connect to. Shown in the report, never silent. `--allow-fs`, `--allow-spawn`, `--allow-network`. |
| `pool` | table `{ size = integer >= 0, reuse = boolean }` | `{ size = 0, reuse = false }` | The warm pool: with `reuse` the files of an `isolated = "file"` run share child editors that are reset and VERIFIED clean between files (a member that cannot prove it is clean is replaced, and a finding says why); `size` editors at most (`0`: `min(jobs, 4)`, never more than `jobs`). `--pool-reuse`, `--pool-size`. See [CHILD.md](CHILD.md#the-warm-pool-files-after-each-other-in-one-editor). |
| `determinism` | boolean | `true` | A child starts with `LANG`/`LC_ALL=C.UTF-8` and `TZ=UTC`; `false` passes the parent's through. `--no-determinism`. |
| `isolate_home` | boolean | `false` | A child's `HOME`/`USERPROFILE`/`APPDATA`/`LOCALAPPDATA` point into its sandbox; `false` keeps the user's (git needs the identity). `--isolate-home`. |
| `trace` | boolean | `true` | A child that timed out or died leaves a trace artifact on its `timeout` / `crash` case. `--no-trace`. |
| `soft_keep` | list of module names (`prefix*` allowed) | `{}` | Modules the soft isolation (`isolated = "soft"`, the warm pool) never unloads. |
| `jobs` | integer 1..256, or `"auto"` | `1` | Child editors running at once. The report is the same for any value. `"auto"` is cores minus one (at least 1), resolved by the command line before the run; `--jobs` overrides it. |
| `shard.balance` | `"size"`, `"count"`, `"hash"` or `"history"` | `"size"` | How `--shard i/n` weighs the spec files: file bytes (the same on every job of a CI matrix), equal counts, a stable hash of the path (adding a file moves no other), or measured durations. See [CLI.md](CLI.md#sharding). |
| `shard.durations` | relative path without `..` | absent | JSON file `{ "<spec path>": <ms> }` that `balance = "history"` reads instead of the local history. Absent on purpose (opt-in): with it, every job of a matrix reads the same durations; without it a job's own history decides, and jobs can compute different partitions. |
| `affected.consumers` | string | absent | Directory with the checkouts of the projects that use this one (absolute, or relative to the project root; `..` is fine). `--consumers` overrides it. With `--changed`, `--since` or `--affected` the specs of those checkouts that the change reaches are named (docmap.nvim); never part of what runs here. See [CLI.md](CLI.md#affected-selection). |
| `watch.debounce_ms` | integer > 0 | `150` | `--watch`: quiet time after the last change before a re-run (an editor save fires several events). `--watch-debounce` overrides it. |
| `watch.max_wait_ms` | integer >= 0 | `0` (off) | `--watch`: the cooldown. A pending change starts a re-run after at most this long, however often files keep changing; the debounce alone never fires while someone saves all the time. `--watch-max-wait` overrides it. A value below `watch.debounce_ms` acts as the debounce. |
| `watch.poll_ms` | integer > 0 | `1000` | `--watch`: polling interval of the fallback used when the file system cannot deliver events (or with `--watch-poll`). |
| `budget.factor` | number 1..1000 | `2.0` | `testing budget`: a measurement may be this many times its baseline before the check fails. `--factor` overrides it. |
| `budget.baseline` | relative path without `..` | `"TESTS/bench/baseline.json"` | `testing budget`: the baseline file `--update` writes. `--baseline` overrides it. |
| `host` | `"c"` or `"l"` | `"c"` | How a child starts: `"c"` like plenary's host (a `-c` command: `vim.v.vim_did_enter` is `0`, `expand("<cword>")` works), `"l"` like `nvim -l`. |
| `filetype` | boolean | `true` | A child runs `filetype plugin indent on` (plenary's minimal init does). |
| `disable_first_run` | boolean | `true` | Test-environment default: every editor the runner starts (each child, and this editor for an in-process run, restored afterwards) gets `vim.g.lib_nvim_deps_disable_first_run = true` **before** the project's `minit` runs. lib.nvim shows a one-time "missing tools" float on a plugin's first start when `stdpath('cache')` is empty; a child's cache is always empty, so without this the float opens windows and buffers inside a spec. A value the project (or the user) already set is left alone; `false` leaves the variable untouched. |
| `env_allow` | list of names, each optionally ending in `*` | `{}` | Environment variables a child may inherit on top of the built-in allowlist (`PATH`, `HOME`, `LANG`, `LC_*`, the tool overrides of the live checks such as `TESTING_PLAYWRIGHT_DIR`, `TESTING_CONTAINER_IMAGE`, `TESTING_WSL_DISTRO`, ...; secrets are never passed). `{ "REPOS_DIR", "MAGICK_*" }`. A bare `*` and names starting with `NVIM` are refused. `--env-allow` adds to it. |
| `minit` | `false` or relative path | `"TESTS/minimal_init.lua"` | Minimal init of the project; it runs in this editor and in every child before the spec. |
| `deps` | list of directory names | `{}` | Dependencies the run needs (see below). A missing one is exit code `3`. |
| `deps_optional` | list of directory names | `{}` | Dependencies the runner uses when they are there: found in the same places as `deps`, they go on the runner's runtimepath; a missing one is no error and no exit `3`. For `{ "docmap.nvim" }`: `--changed` uses its module graph where it is installed and the built-in heuristic elsewhere ([CACHE.md](CACHE.md#the-graph-docmapnvim-contract-soft-required)). Only the runner sees them, not the spec children. |
| `setup` | table | `{}` | Options `testing conformance` and `testing surface` call the plugin's `setup()` with. Put the options that switch every optional part on here: opt-in keymaps that the default `setup()` does not bind are not part of the surface. |
| `timeouts.case_ms` | integer > 0 | `10000` | Timeout of one case: a guard in this editor (the RPC editors and child processes the stopped case started are ended with it), **hard** in a child (a busted file whose child writes no new case for `case_ms` + 2 s is killed with its process tree). Before its first case (a skipped one counts) only `file_ms` counts, for both: a `describe` body, a `setup()` or the top of a file may build what its cases share. The hard limit also stops counting once the final results are written. |
| `timeouts.file_ms` | integer > 0 | `60000` | Timeout of one spec file; hard in a child (`file_ms` + 2 s, then the process tree is killed and the file is one `timeout` case). A spec file whose cases are slow on purpose (a browser sheet per case) names limits of its own in its header instead, within the first 30 lines: `-- @timeout case=30000 file=180000` (milliseconds, either or both). They replace `case_ms` / `file_ms` (and `--case-timeout` / `--file-timeout`) for that file only, in this editor and hard in a child; every other spec keeps the project's, so a real hang there is still reported early. |
| `conformance.load_budget_ms` | number >= 0 | `40` | K10 of `testing conformance`: `require` + `setup()` must fit in this many milliseconds. |
| `conformance.gate` | boolean | `false` | `true`: `testing conformance` exits `1` when a check failed. Off until the findings of the repository are triaged ([CONFORMANCE.md](CONFORMANCE.md)). |
| `conformance.skip` | list of check ids | `{}` | `{ "K10" }`: checks that do not run (they stay in the report as `n/a`). |
| `conformance.waivers` | list of tables | `{}` | Accepted findings: `{ check = "K4", reason = "...", rule?, file?, text? }`. A waiver **needs a reason** of at least 8 characters; one without is ignored and named. |
| `conformance.keymaps_off` | table | `{ keymaps = false }` | What K3 passes to `setup()` on top of `setup` to switch the keymaps off. |
| `conformance.timeout_ms` | integer 1000..600000 | `20000` | Timeout of one call into the conformance child editor. |
| `conformance.health_env` | list of texts | `{}` | K6: an `ERROR` line of `:checkhealth` containing one of these (plain, case-insensitive) is the environment of the child editor (a daemon that does not answer, no picker), reported as a warning with that reason. |
| `conformance.rules_bridge.rulesets`, `conformance.rules_bridge.families` | list of paths, non-empty list of prefixes | none, `{ "NEW", "REL" }` | `testing conformance --bridge`: the rule families of rules.nvim to run on top, and the rule files to use when rules.nvim has none configured of its own. |
| `conformance.config_docs` | path or list of paths | the first default page | K17: the configuration page(s) of the plugin, when none of `docs/configuration.md`, `docs/config.md`, `docs/CONFIG.md`, ... is it ([CONFORMANCE.md](CONFORMANCE.md)). |
| `surface.track` | boolean | `false` | `true`: the runner counts which keymaps, commands and autocmds the cases exercise and writes `surface = { hit = { ids... } }` into every case of the IR (in a child editor per file and in this editor; not with the warm pool, which says so). `testing surface --from ir.json` reads it ([SURFACE.md](SURFACE.md)). |
| `surface.threshold` | number 0..1 | `0` | Gate on the overall ratio of `testing surface`; `0` = only report. |
| `surface.kinds` | list of `binding`, `command`, `autocmd`, `api` | `{ "binding", "command", "autocmd" }` | The kinds counted in the ratio. |
| `surface.ignore` | list of Lua patterns | `{}` | Entry ids that are not counted. |
| `surface.tags` | boolean | `true` | `false`: `binding:`/`command:` tags of passing cases and `-- @covers` headers do not count as exercised (the same as `testing surface --no-tags`); the ratio is the tracked one only ([SURFACE.md](SURFACE.md#tags-a-case-names-the-entry-it-tests)). A value that is not a boolean is reported as a note of the report and `true` stays. |
| `surface.setup_chunk` | string | absent | Lua code the surface is read after. |
| `cache.project_key` | string | the absolute git root | Name of the cache folder (`<name>-<12 hex of sha256(name)>` below the cache base) instead of the path of the checkout: letters, digits, `_ . -`, at most 64. A name only, every entry still carries its full spec key. For a cache restored on a runner with another checkout path ([CI-CACHE.md](CI-CACHE.md)). |
| `cache.outputs` | list of strings | none | Folders relative to the root (no `..`) a run writes into, e.g. the `out_dir` of a test sheet elsewhere in the repository: like `TESTS/sheets/out` no directory digest of a cache key enters them ([CACHE.md](CACHE.md)). |
| `cache.enabled` | boolean | `false` | `true`: reuse the results of unchanged spec files without `--cached`. Ignored in CI: a default never decides there ([CACHE.md](CACHE.md)). `--no-cache` wins. |
| `coverage.bindings`, `coverage.commands`, `coverage.autocmds` | number 0..1 | `0` | Gate thresholds of `testing surface` per kind; `0` = report only. A threshold above `0` needs a tracked run (`--from` or `--hits`). |
| `ci` | table | absent (derived for a Lua project) | The pipeline of `testing ci`: `profiles`, `default`, `steps`, `container` (`image`, `network` of `testing ci --on`, [CI.md](CI.md#on-linux-and-in-the-devcontainer-testing-ci---on)); without `profiles` it adjusts the derived pipeline (`skip`, `steps`, [CI.md](CI.md#without-writing-a-pipeline-the-derived-one)). `testing ci` validates it itself and every problem there is an error (exit `2`), unlike the other keys: [CI.md](CI.md). |
| `sheets` | table | `{}` | Test sheets: `apps` (how the programs start that a sheet names), `browser` (`playwright_dir`, `channel`, `locale`), `project` (the project's name in a task's block, default the repository's folder: [SHEETS.md](SHEETS.md#into-the-tasks---tasks-vault)), `user_config = "root"` (the project is a Neovim config: `config = "user"` sheets run on the root, not the installed config). Runs nothing by itself, [SHEETS.md](SHEETS.md#apps-sheetsapps). |
| `ci_remote.workflow` | string | `"CI"` | `testing ci remote`: the GitHub Actions workflow (its `name:`) whose latest run for the head commit is reported; `--workflow` overrides it. See [CI.md](CI.md#the-github-actions-status-testing-ci-remote). |
| `ci_remote.branch` | branch name | `"main"` | `testing ci remote`: the branch whose fetched head (`origin/<branch>`, no fetch) is asked about. |
| `ci_remote.non_gating` | list of texts | `{ "nightly" }` | `testing ci remote`: a job whose name contains one of these (case-insensitive) is listed under `non_gating` and never decides a cell or the overall state (a nightly leg, testing.nvim's `lib.nvim suite via testing.nvim`). |
| `ci_remote.main_red` | `"note"`, `"refuse"` or `"off"` | `"note"` | The pre-push hooks (`testing ci hook guard`, and `testing ci hook main-red` in the hook of `testing init --hooks`): when the last completed CI run of `origin/<branch>` is red, `"note"` says so in one line and the push goes on, `"refuse"` refuses the push, `"off"` does not ask. No token or no network never refuses. See [CI.md](CI.md#the-pre-push-hook). |
| `ci_commit.docs_as_code` | list of globs | `{}` | `testing ci commit`: files that count as code although they are documentation (`*.md`, `docs/`), because a spec of the project checks them; a commit that changes only documentation is `DOCS-ONLY` and not run unless one of its files matches (relative to the root, `/` as separator, no `..`; `**` any depth). Read from the `.testing.lua` of the commit. See [CI.md](CI.md). |
| `ci_overview.include` | list of directory names | `{ "lib.nvim" }` | `testing ci overview`, read from the `.testing.lua` of the current directory: names below `--repos-root` taken in although the detection misses them (lib.nvim has no `.testing.lua`); an included vault is taken in too. `--include` adds to it. See [CI.md](CI.md#fleet-overview-testing-ci-overview). |
| `ci_overview.exclude` | list of directory names | `{}` | `testing ci overview`: names left out (a name containing `vault` is left out anyway). `--exclude` adds to it. |
| `snapshots.dir` | relative path | `"TESTS/__snapshots__"` | The default directory of screen snapshots (`testing.screen`). The runner hands it to the spec process (this host and every child) in `TESTING_SNAPSHOTS_DIR`; `opts.dir` still wins. The fs guard ignores a folder of that name like `__snapshots__`, and the cache key of a spec that loads `testing.screen` contains this spec's snapshot folder (`<dir>/<spec>/`) without a `@cache-inputs` line. |
| `backends.luals`, `backends.pty`, `backends.playwright`, `backends.webdriver` | boolean | `false` | Reserved (optional backends); the tools they need: [TIER3.md](TIER3.md). |

"Reserved" keys are validated and kept, but nothing acts on them yet. A key of the tables above that is invalid
is reported with its name and the default stays (a bad `conformance.gate` never switches a gate on).

### Child editors

With `isolated = "file"` (and for every `script` file) a spec file runs in a **child editor**:
`nvim -n -i NONE --headless -u NORC`, started from the project root with an environment allowlist
(`env_allow`) and its own `stdpath` data/state/cache/config and temp directories, stdin from the null
device. The editor's runtime plugins load (netrw, matchit, ...), the dependencies and the project's
`minit` are on its runtimepath, and the `$<NAME>_DIR` of every resolved dependency is set, so an
editor a spec starts itself finds them too. A child that dies (native crash, `os.exit`, no result)
becomes **one** `crash` case of that file; one that exceeds its limit is killed with its whole process
tree and becomes one `timeout` case. Either way the other files run on. See
[the child driver](../lua/testing/child/README.md).

### Dependencies

A dependency `<name>` (for example `lib.nvim` or `plenary.nvim`) is looked up in four places, in
this order. The first one that holds a valid checkout wins:

1. `$<NAME>_DIR`, where every character outside `A-Z0-9` of the upper-cased name becomes `_`
   (`lib.nvim` gives `$LIB_NVIM_DIR`)
2. `<root>/.deps/<name>` (what CI checks out)
3. `<root>/../<name>` (a sibling checkout)
4. `stdpath("data")/lazy/<name>` (what a plugin manager installed)

An override in place 1 that is set but not valid is a failure, not a reason to fall through: an
override that is silently ignored is a lie about which code ran. When nothing is found, the message
names all four places and what was found at each, and the exit code is `3`.

A project that is checked out where its siblings are not (a git worktree, a temporary copy) still finds
its `deps` without any `$<NAME>_DIR`: when places 2 and 3 of the project have nothing, the same two
places beside the **runner's** checkout are tried (the source reads `(beside the runner)`). An invalid
override is never replaced by this.

The generated bootstrap files of a project (`scripts/test.sh` and `TESTS/minimal_init.lua` of `testing init`) look in
two more places after those four: `$REPOS_DIR/<name>` (when the machine sets it) and, in a git worktree,
`<main checkout>/../<name>` (the siblings of the checkout the worktree was made from, found through
`git rev-parse --git-common-dir`). A worktree under `.claude/worktrees` has no siblings of its own, so a direct
`nvim -u TESTS/minimal_init.lua` there finds the dependencies without `$<NAME>_DIR`. A message about a missing
dependency names all six places. Older generated files get this with `testing init <repo> --update`.

`lib.nvim` is the runner's own hard dependency and is resolved the same way, relative to the
testing.nvim checkout. A stale copy that comes first in that order (a `.deps/lib.nvim` left over from an
earlier CI run) that lacks what the runner needs (`fs.write.atomic`, lib.nvim >= 6304829) is not used
blindly: the runner exits `3` and names the checkout, what is missing, the commit that has it and the four
places. `testing doctor` prints the resolution of everything.

The specs, though, load the **project's** lib.nvim, not the runner's, in the runner's own editor and in every child
(`--isolated`): a project that is itself a lib.nvim checkout (a worktree of it, the snapshot of `ci commit`) loads its
own checkout, even with `$LIB_NVIM_DIR` set; a project that declares `lib.nvim` loads the one it resolves. The runner's
lib.nvim stays behind it on the runtimepath for what the project's lacks. A line on stderr says when that is not the
project's own checkout: `testing: note: lib.nvim for the specs: the project itself (...)`, not the runner's; `... (stdpath('data')/lazy/lib.nvim)` or
`(beside the runner)`, not a checkout of the project's own: a worktree of a consumer checks against that state of
lib.nvim. A project lib.nvim too old for the runner (see above) is not taken: the runner's stays first, and the note
says that the specs do not load the project's.

## Workspace trust

`.testing.lua`, `TESTS/minimal_init.lua` and the specs are Lua that runs with your rights. The command-line
runner (`scripts/testing.lua`, which `:Testing` starts in a child as well) therefore runs a project only when
its root is **trusted**; otherwise every command (`run`, `fast`, `list`, `doctor`, `budget`, `explain`, `stamp`,
`verify`, `ci` and its subcommands, `conformance`, `surface`) stops with exit code `2` before anything of the
project is loaded, and names the ways to trust it. A root is trusted when, in this order:

| Rule | When |
| --- | --- |
| `ci` | `CI` is set and not empty, `false` or `0`. A CI job runs in a throwaway machine; the fleet's workflows (`bash scripts/test.sh` on GitHub Actions, where `CI=true`) run unchanged. |
| `env` | `TESTING_TRUST=1`. For a launcher that **is** the project's own code: running it already was the decision. testing.nvim's own `scripts/test.sh` sets it (its specs also start the runner on fixture projects in the temp directory, and `env_allow = { "TESTING_TRUST" }` passes it to them). |
| `root` | The root lies below a directory of `TESTING_TRUST_ROOTS` (a list like `PATH`: `;` on Windows, `:` elsewhere; relative entries are ignored with a note, they would depend on the working directory; on Windows a network folder may be written `\\server\share` or `//server/share`). For example `TESTING_TRUST_ROOTS=$REPOS_DIR` trusts all your own checkouts. |
| `store` | The trust store has the root, and the hash it stored is the sha256 of the **current** `<root>/.testing.lua` (`none` when there is none). A changed, removed or newly created `.testing.lua` is a new question. |
| `worktree` | The root is a **linked git worktree** whose main checkout is trusted by `root` or `store`. The main checkout is the parent of `git rev-parse --git-common-dir`; the root counts as a linked worktree only when its `.git` is a file `gitdir: <main>/.git/worktrees/<name>`, that directory's `gitdir` file names `<root>/.git` back, its `commondir` names `<main>/.git`, and then git says the same (a `.git` file alone, for example unpacked from an archive, borrows nothing). The files are read first: git starts in the root only once its main checkout is trusted, so nothing of an undecided root runs. Through `store` the worktree's `.testing.lua` must have the hash the main checkout was trusted with: a configuration changed in the worktree is a new question, and `testing ci commit` / `ci land` hold a worktree's commits to that file like those of the main checkout. A plain subdirectory never inherits, and a git that fails or does not answer within 10 s trusts nothing (a note says why). `testing trust check` prints `trusted (worktree of <main>, store)`. |

The store is `stdpath("state")/testing/trust.json`, filled by `testing trust add [<root>]` or by `--trust`
on any command (store **for good**, then go on), emptied entry by entry by `testing trust revoke [<root>]`; `testing trust
list` shows it ([CLI.md](CLI.md)). Roots are compared after resolving symlinks (and case-insensitively on
Windows), so a link to a trusted checkout is the same checkout. The store holds only the resolved root, the
hash and the time it was added; on POSIX it is written with mode `0600`. To trust a root for **one run only**, pass
`--trust-once` (any command, before a `--`): that run goes on, nothing is stored, and the next run asks again; with both
flags `--trust-once` wins. The refusal names both.

Reading it back treats it as untrusted data: a file that is not a regular file, larger than 1 MiB, not JSON or
not `{ "v": 1, "entries": [...] }` counts as **empty** (no trust, a note, never an error that lets a run
through), and each entry is checked field by field (absolute root of at most 1024 bytes without control
characters, a lower-case sha256 or `none`, a non-negative integer time); an invalid entry is dropped and
counted, at most 1000 are kept. `add` and `revoke` replace a store that is not JSON at all, but leave a JSON
object of another version or shape, an unreadable file, a non-file and an oversized file as they are (it may
hold roots of a newer testing.nvim) and fail with the reason; move it away to start a new store. The store path
is fixed when the command starts, so `testing ci` (whose suite step runs with a throwaway `XDG_STATE_HOME`)
sees the same store. A `--state-dir <dir>` on the command line moves the store to `<dir>/testing/trust.json` when a
store exists there (a state directory for the history only, like that of `testing ci --repos`, keeps the default store);
with `--trust` it is always that store, created if need be, so `--trust --state-dir <dir>` never writes the default one: `scripts/test.sh`
runs in a throwaway `XDG_STATE_HOME` and hands the developer's real state directory this way, so a root trusted
with `testing trust add` also runs there without `CI=true` (the specs themselves still see only the throwaway state).

Nothing is loaded from the working directory before the answer: the scripts of `scripts/` take every relative entry
out of `package.path`, `package.cpath`, `runtimepath` and `packpath` before they load a module (also one that `LUA_PATH`,
`LUA_CPATH` or an `XDG_*` variable brought). `package.path` and `package.cpath` are as before once the root is trusted and
the working directory is in it; child editors are not touched. A run started in another directory than the root keeps
the short paths in the runner's own process.

Nor is a program of the working directory started. Windows looks there for a bare name before it looks on `PATH`, so a
repository could bring its own `git.exe`: the runner and the editor commands start git, `gh`, `wsl` and the other
programs they name themselves by their full path on `PATH`. A program that is not on `PATH` counts as not installed. This
needs a lib.nvim whose `cross.executable` has `argv`; with an older one the bare name is used.

Only the entry arms the gate. A Lua caller of the library (a spec calling `testing.cli.main`, a plugin calling
`testing.config.project.load`) chose the code it runs and is not gated. `scripts/test.sh` of other projects
(the scaffold) does not set `TESTING_TRUST`: there the gate applies on your machine unless the root is
below `TESTING_TRUST_ROOTS` (the script redirects `stdpath("state")`, so a store entry is not seen from it),
and on CI the `ci` rule applies.

From the editor the refusal is a question: `:Testing <cmd>` and `:Testing ci` ask once whether to trust the root (*No*, *Only this time*, *Yes, trust it and save that*; the harmless answer first,
closing the question is a no). *Only this time* runs again like `--trust-once` and stores nothing; yes stores the root
(the store of the editor's `stdpath("state")`, which the child reads too) and runs again
([BINDINGS.md](BINDINGS.md#user-commands)). A headless nvim is never asked.

Limits: the hash covers `.testing.lua`, not the specs or the minimal init (a changed spec of a
trusted project runs); `--config <file>` is gated by the root, its own content is not hashed. The gate stops
**accidents** (testing a cloned foreign repository by mistake), not an attacker who can write to your state
directory or your environment; foreign code belongs in a container or a VM.

## Plugin options (`setup()`)

```lua
require("testing").setup({
  notify_prefix = "[testing]",
  keymaps = {},
  hover = { max_width = 80, max_height = 20, max_diff_lines = 12 },
  surface_view = { keys = { jump = "<CR>", status = "s", kind = "t", export = "e" } },
  ci = { repos = { roots = {}, include = {}, exclude = {} }, export_remote = "always" },
  lint = { on_save = false },
  tree = true,
  diagnostics = true,
  integrations = { ui_menu = true },
})
```

| Option | Type | Default | Meaning |
| --- | --- | --- | --- |
| `notify_prefix` | non-empty string | `"[testing]"` | Prefix of every message the plugin shows. |
| `keymaps` | `table<string, string\|string[]\|false>` or `false` | `{}` | Moves or drops named keymap actions; `false` binds no key at all. See [BINDINGS.md](BINDINGS.md). No action (`hover`, `run`, `nearest`, `debug`, `file`, `last`, `failed`, `watch`) has a default key. |
| `hover` | `{ max_width?, max_height?, max_diff_lines? }` | `{ 80, 20, 12 }` | Size of the hover over a test (`:Testing hover`, hover.nvim): longest line in display columns, most lines, lines of a failure diff. Positive integers. |
| `surface_view` | `{ keys?: { jump?, status?, kind?, export? } }`, each an lhs or `false` | `{ keys = { jump = "<CR>", status = "s", kind = "t", export = "e" } }` | Keys of the matrix view of `:Testing surface --matrix`, buffer-local to that view; `false` leaves one out. Two actions on the same key (with the defaults counted, `<cr>` is `<CR>`) or one on the view's own `?`, `q`, `<Esc>` is refused. The winbar legend and the `?` cheatsheet are built from the same table ([SURFACE.md](SURFACE.md#the-matrix-view-testing-surface---matrix)). |
| `tree` | `true`, `false` or `{ keys?: { run?, failed? }, compress_describes?: boolean, findings?: "text"\|"place" }`, each an lhs, a list of them or `false` | `true` | The last result in a tree view (filetree.nvim's own tree): a badge on spec files and the view `tests` ([STATE.md](STATE.md#in-a-tree-view)). `false` registers nothing. `keys` moves the keys of the view (`run`: `r`, for a test run and on the nodes of the pipeline for a pipeline run; `failed`: `R`); `false` leaves an action without a key, it stays in the tree's menu. `compress_describes = true` draws a describe whose only child is a describe as one row `outer › inner` (the row is the inner describe: `r` runs it); off by default. `findings` says what of a finding of the pipeline stays whole in a narrow tree: its text (`"text"`, the default) or its file and line (`"place"`). |
| `diagnostics` | boolean | `true` | A run from the editor (`:Testing run`, `file`, `nearest`, `failed`, `last`, `watch`) puts each red case as a diagnostic (namespace `testing`, severity ERROR) at its first failing assertion, the same place as its quickfix entry. Each file the run touched is set anew (a green file loses its diagnostics); files it did not touch keep theirs. `false`: the quickfix list only ([BINDINGS.md](BINDINGS.md)). |
| `integrations` | `{ ui_menu?: boolean }` | `{ ui_menu = true }` | What testing.nvim contributes to other plugins. `ui_menu = false`: no rows in ui.nvim's context menu (run the test here, test this file, show the last result; only in spec buffers, [BINDINGS.md](BINDINGS.md#context-menu-uinvim)). Read when the menu opens. |
| `ci.repos` | `{ roots?, include?, exclude? }`, each a list of non-empty strings | `{ roots = {}, include = {}, exclude = {} }` | The repositories of `:Testing ci repos`: every directory directly below a root (`"$VAR"` is expanded) whose `.testing.lua` has a `ci` section, narrowed by directory name. The editor passes them to the child as `--repos-root`, `--repos-include`, `--repos-exclude` ([CI.md](CI.md#several-repositories)). |
| `ci.export_dir` | a folder | none | The folder of `:Testing export` without an argument. Anything but a non-empty string is reported and ignored. |
| `ci.export_remote` | `"always"`, `"never"` or `"ask"` | `"always"` | Whether `:Testing ci repos --export=<dir>` asks the CI adapter (GitHub) and writes `ci_remote` into the export: always (only the released repositories; a failure is `remote.error`, never an exit code), never (`ci_remote` stays `null`), or ask each time (a question in the editor before the run; Esc cancels, nothing starts). Another value is reported naming `ci.export_remote` and falls back to `"always"`; the rest of `ci` is kept. Reaches the child as `--export-remote=<always\|never>`; a `--export-remote` flag of the command wins. A `testing ci` started from a terminal does not read your Neovim config: there `--export-remote` decides, default `always` ([CI.md](CI.md#several-repositories)). |
| `lint` | `{ on_save?: boolean }` | `{ on_save = false }` | `on_save = true`: a written file is linted in the background (`testing lint --on-save --file=<file>`, the checks that may run on save, never `luals`) and only its diagnostics are updated ([CI.md](CI.md#testing-lint-the-linters-on-the-changed-files)). |

A key with the wrong type, and any unknown key, is dropped and reported with a warning; the
default stays in place.
