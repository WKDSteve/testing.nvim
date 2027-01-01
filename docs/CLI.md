# Command line

```sh
nvim -n -i NONE --headless -u NONE -l scripts/testing.lua [run|fast|list|doctor|budget|conformance|surface|perf|explain|stamp|verify|init] [<root>] [options]
nvim -n -i NONE --headless -u NONE -l scripts/testing.lua migrate [dry-run|apply] [<path>] [options]
nvim -n -i NONE --headless -u NONE -l scripts/testing.lua call fleet|repo [options]
nvim -n -i NONE --headless -u NONE -l scripts/testing.lua export --out <dir> [options]
```

Run it from `<root>`, the project whose specs should run: specs that look at "this repository" read
the working directory, and the runner deliberately does not change it (it says so when the working
directory is not the root). `-n -i NONE -u NONE` keep the run independent of the developer's shada,
swap files and config.

`testing <args>`, as the messages and this page write it, is the command in the checkout's `bin/` folder
(`bin/testing`, `bin/testing.cmd` on Windows; put the folder on the `PATH`). It runs exactly the line above in
the current directory and hands the exit code through; without `nvim` on the `PATH` it prints
`testing: nvim is not on the PATH: nothing ran` and exits with `3`, and an exit code above `3` (a crash of the
editor) is named on stderr.

In PowerShell a `.cmd` file has one flaw: after Ctrl-C, cmd.exe asks "Terminate batch job (Y/N)?". A function
`testing` in the PowerShell profile avoids it: it finds `testing.cmd` on the `PATH` and runs the same `nvim` line
directly (a function wins over a program of the same name). PowerShell keeps the `--` of a function call for itself
(`testing ci commit <sha> -- --cached`), so the function puts it back from the parsed call, and refuses (exit `2`)
when it cannot place it (a `@splat` before the `--`). The author's profile carries it (repository `Configs`,
`shells/pwsh/Microsoft.PowerShell_profile.ps1`, section 11); copy it from there.

For this repository `scripts/test.sh` is the same thing with an isolated state directory:

```sh
scripts/test.sh                    # every spec under TESTS/
scripts/test.sh --file config      # only spec files whose name contains "config"
```

## Subcommands

| Subcommand | Does |
| --- | --- |
| `run` (default) | Discover and run the specs of `<root>`. |
| `fast` | A run with `--cached --order priority` (`--no-cache` still wins) and an **interim finding**: the files the priority order has a signal for (failed last time, changed, near a changed file) are phase 1, the rest is phase 2 of the same run. When phase 1 is done one line `fast: red\|green\|green-partial for the n likely spec(s) (a from cache, b ran[, c failed]) -- not final, the run goes on` is printed (stdout with the `term` reporter; stderr with `agent`, `json`, `junit`, `github`, because their stdout has a contract of its own) and written to the event stream as `phase_done`. A red file in phase 1 gives the line at once and the run goes on (with `-x` it stops). The verdict of the **whole** run replaces the interim finding; only that one decides the exit code and carries the sentinel. Without a signal (no history, no change) there is no phase 1 and no interim line. Excludes `--shuffle`. |
| `list` | List what would run, run nothing (same as `run --list`). |
| `doctor` | Print the resolved configuration and the dependency report. Evaluates `.testing.lua`. |
| `migrate` | Plan (`dry-run`, the default) or write (`apply`) the move of a plugin repository from plenary, busted or a hand-written runner to testing.nvim, specs unchanged. It has its own arguments and exit codes: [MIGRATING.md](MIGRATING.md). |
| `budget` | Measure the hot paths of a run (`testing doctor` start, discovery of 100 files, IR encode of 10 000 cases, history append, hashing 500 files, starting / ending / calling a child editor) and compare them with a stored baseline; exit `1` when one is slower than baseline x factor. See [`testing budget`](#testing-budget) and [PERFORMANCE.md](PERFORMANCE.md). `<root>` defaults to the current directory. |
| `conformance` | The conformance checks K1 .. K17 on `<root>`, reported as data and terminal lines; report only unless `--gate` or `conformance.gate`. It has **its own arguments and exit codes**, so everything after the word goes to it, not to the run options: `testing conformance [<root>] [--only K3,K7] [--skip K10] [--gate] [--json\|--markdown] ...`, see [CONFORMANCE.md](CONFORMANCE.md). |
| `status` | Is the repository (or the fleet) proven, in one call: `testing status [<repo>...] [--all] [--remote] [--json] [--state-dir=<dir>]`. One verdict line (`OK` / `NOT OK` and the counts), then one line per repository with its local proof (`proven`, `red`, `unknown`, `none`) and the reason; with `--remote` also the latest GitHub Actions run (read-only token). Without a repository: the current directory; `--all`: the repositories of the setting `ci.overview`. `--json` prints the `testing-ci-overview/1` document. Reads what `testing ci overview` reads and runs no pipeline (it asks `ci verify`, which checks tool versions, so it is refused on the workstation). Exit `0` every repository proven (and CI green with `--remote`), `1` not, `2` usage. |
| `callers` | A public function or module that went away, and who in the fleet still calls it: `testing callers [<root>] [--base=<rev>] [--head=<rev>] [--roots=<dir>[,<dir>...]] [--no-fleet]`. What went away: the Lua modules under `lua/` that differ between `--base` (default `@{upstream}`, else `HEAD`) and the working tree (or `--head`): a deleted or renamed module file takes the whole module, a changed one the exports it no longer has (`function M.name(` and `M.name = ...` at the start of a line, `M` the table the file returns). Who calls it: every `*.lua` and `*.vim` file of the project, of each checkout directly below `$REPOS_DIR` (linked worktrees are copies and skipped; run in a linked worktree, the main checkout of the same repository is skipped too, with a note: it holds the old files the worktree changes) and of `$NVIM_CONFIG_DIR`, the nvim config, which does not live below `$REPOS_DIR` (`%LOCALAPPDATA%
vim`); `--roots` replaces that fleet, `--no-fleet` looks at the project only, and an unset variable is named in a `note:` line. A call is `require("mod").name`, `X.name` or `X:name` after `local X = require("mod")` (also `pcall(require, "mod")` and `local X = require("mod").sub`), a field chain through a facade (`local g = require("gopath")` then `g.commands.resolve_and_open` is the field of `gopath.commands`), or any `require` of a module that went away. A checkout is listed with `git ls-files` (no build output, no ignored files), any other folder walked; the whole fleet takes a few seconds. Text, not a parser: a second alias or a computed name is not seen, a hit in a string is reported; a smoke detector before a push. The first line is `CLEAN` or `CALLERS`, then one line per call (`mod.name (removed)  <file>:<line>  <text>`). Runs nothing but git; allowed on the workstation. Exit `0` nothing removed is called, `1` callers found, `2` usage, `3` git cannot answer (no checkout, an unknown revision). |
| `inventory` | Which kinds of tests the fleet has, per repository: `testing inventory [--roots=<dir>[,<dir>...]] [--json=<file>] [--kind=<kind>[,<kind>...]]`. The fleet is that of `callers` (each checkout directly below `$REPOS_DIR`, linked worktrees left out, and `$NVIM_CONFIG_DIR`, shown as `nvim-config`); `--roots` replaces it. Each test file is one kind: `spec` (`*_spec.lua`; a case is an `it(` at the start of a line, or the file for the dialects `harness` and `script`), `sheet` (`*.sheet.lua` whose `engine`, the key of the table it returns, is not `manual`), `manual` (a sheet with `engine = "manual"`), `e2e` (`*.spec.*` / `*.test.*` in js, ts, mjs, cjs, jsx or tsx that imports `@playwright/test`), `js-unit` (the same names without playwright), `rust-it` (`*.rs` below `tests/`), `rust-unit` (any other `*.rs` with `#[cfg(test)]`; a case is a `#[test]`, `#[tokio::test]`, ...) and `py` (`test_*.py`, `*_test.py`). Files below `fixtures`, `__fixtures__` or `testdata` are test data and not counted. The first line is `INVENTORY`, then a table with `files/cases` per kind and repository (repositories without tests have no row), the totals, the dialects of the specs (`harness`: `return function(H)` at the top level, `busted`: `describe`/`it`, `script`: run from top to bottom with its own bootstrap and `assert`) and the engines of the sheets. `--json` also writes every test file (`path`, `kind`, `cases`, `dialect` or `engine`) with the short `sha` of its checkout. Text, not a parser: a case written in a loop counts once or not at all. Reads only; allowed on the workstation. Exit `0`, `2` usage, `3` the JSON file cannot be written. |
| `call` | A document of the machine contract `testing-export/1` on stdout, one line of canonical JSON, for an app, a web page or a hub: `testing call hello` (what this engine is, for a hub that asks first), `testing call fleet [<repo>...] [--repos-root=<dir>] [--include=<names>] [--exclude=<names>] [--export] [--remote] [--state-dir=<dir>]` (one row per repository: the last local result, the last green run, `ci.json`, the CI adapter) and `testing call repo [<dir>] [--export] [--remote] [--state-dir=<dir>]` (one repository with its red cases). The local form (default) carries the absolute `root`; `--export` gives the form of an export folder without any absolute path (refused when the leak detector still finds one) and, as `testing export`, only the repositories the data classes of this device release (`fleet` counts the others in `excluded_by` without naming them, `repo` of one that is not released exits `2`; without a usable `areas.json` the fleet is empty and a `note:` on stderr says why); `--remote` asks GitHub through `testing ci remote`'s adapter, without it `ci_remote` is `null` (not asked; asked without a record of the adapter it is `state = "unknown"`). Runs nothing: no suite, no pipeline, no `.testing.lua` of a repository (the adapter reads its `ci_remote` section); it writes nothing either, except the CI adapter's ETag cache in the state directory with `--remote`. Exit `0` printed, `2` usage (an unknown method or option, a directory that is not there, no repository) or a repository not released (`repo --export`), `3` the document could not be built (a leak, too large, an internal error). See [OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#the-contract-testing-export1). `testing call finding [<dir>] [--fp=<16 hex>] [--state-dir=<dir>]` prints the findings of the last run of a repository as documents of `testing-finding/1` (one line each; a repository the data classes do not release, or an unknown `--fp`, is exit `2`); see [OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#the-finding-testing-finding1). A hub asks `fleet`, `repo`, `finding` and `cases` with `--params=-` (one JSON object on stdin in place of the options, the repositories root in `$TESTING_REPOS_ROOT`, a repository by its key of `fleet`): [OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#hello-and-the-request-on-stdin-a-hub). `testing call cases [<dir>]` prints the files of `TESTS/cases` that differ from the last commit (`modified`, `new`, `deleted`, read from `git status`; outside git an empty list; [OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#hello-and-the-request-on-stdin-a-hub)). `testing call steps` prints the steps of a sheet per engine with their fields as `testing-sheet-steps/1`, for an editor ([SHEETS.md](SHEETS.md#the-steps-as-data-testing-call-steps)). `testing call targets [--root=<dir>]` prints the functions, methods and classes of a Lua repository as `testing-targets/1` ([below](#testing-call-targets)). `testing call usage [--root=<dir>]` prints how often each of them ran, per machine, and which specs name it, as `testing-usage/1` ([below](#testing-call-usage)). |
| `judge` | Asks a Claude model about a list of items over the Anthropic API: `testing judge <items.json> [--model=haiku\|sonnet\|<id>] [--batch [--wait]] [--send] [--out=<file>]`. **Costs money**: without `--send` nothing is sent, and `$CI` refuses it. Exit `0` answered (or nothing sent), `1` an item failed, `2` refused or usage, `3` the API call failed ([JUDGE.md](JUDGE.md)). |
| `check-start` | `testing check-start [<root>]`: asks each app of `sheets.apps` with `check_start` whether it would start, without a window (`--check-start` of an app of the kit, one line `appkit-check-start/1`); each check is a case, and the last line says that no render is proven. An app that is not built or gives no such line is a skip with its reason. Exit `0` every check holds, `1` a check failed, `2` usage, `77` nothing was checked fully ([SHEETS.md](SHEETS.md#would-it-start-check_start-testing-check-start)). |
| `act` | A finding of the last run (`testing-finding/1`, as `testing call finding` reads it) to a task, a rule or the AI, as an intent `wkd-intent/1`; the target's engine writes, testing never writes into a vault. `testing act [--root=<dir>] --list [--json] [--vault=<dir>]` prints one line per finding (`<fp>  <kind>  <title>`) and the tasks that already name it (`task <id> (<status>)`, looked up through `tasks call find` with the ref `testing-finding:<fp>`; without a vault the findings come with a note) and its rule id. `testing act [--root=<dir>] <fp> --do=task\|rule\|ai [--mode=form\|ai-draft\|agent] [--yes]` (`<fp>` or a unique prefix of 4 hex or more): `task` hands `tasks.new` to `tasks call intent` (the vault is `--vault`, else `$TASKS_VAULT`; the CLI `--tasks-cli`, else found like a dependency), `rule` hands `rules.new` to `rules.lua intent -` (`--rules-cli`, else rules.nvim next to the repository; `--family=<FAM>` when the finding names no rule, `--severity`). Without `--yes` both are a dry run ("would create ..."); a task that names the finding is "already there: <id>". `ai` writes the intent `ai.handoff` into testing's own state folder (`<state>/.../act/<fp>.json`) with `--yes` and prints the command that hands it to Claude Code; nothing is sent or started. The modes: a task takes `form`, a rule `form` and `ai-draft` (the draft in the editor, `:Testing act`), the AI `agent` and `form`. A repository that is `private` or `unclassified` in this device's `areas.json` (`--areas` for another file) gives nothing. Refused on the workstation like a run. Exit `0` done or a dry run, `1` the target's engine refused or failed, `2` usage, an unknown fingerprint or a repository the data classes do not release, `3` no engine or no vault. |
| `export` | Write the export folder of `testing-export/1` (the data source of testing-web): `testing export --out <dir> [<repo>...] [--repos-root=<dir>] [--include=<names>] [--exclude=<names>] [--remote] [--state-dir=<dir>] [--vault=<dir>]` writes `testing-export.json` (the manifest), `fleet.json`, `repos/<key>.json`, the findings of each repository (`findings/<fp>.json`) and the tasks that name them (`links.json`; the vault is `--vault`, else `$TASKS_VAULT`), the repositories found as by `call fleet`, in the export form (no absolute path, no `root`). Only `public` and `internal` repositories of this device's `areas.json` are exported (fail-closed: `private`, `unclassified`, no `areas.json` are left out and counted in `excluded_by`, never named). Atomic: written into `<dir>/.tmp-<id>/` first, moved file by file, the manifest last, put back when a step fails; files of repositories no longer exported are moved aside right before the manifest (an export that cannot move one is put back and exits `3`), and nothing the manifest does not own is ever touched (a folder that is not empty and has no manifest is refused, and so is a `fleet.json` or `repos/*.json` the manifest does not list). An unchanged state is the same bytes. On the workstation (`NVIM_MACHINE_ROLE=workstation`) no local result is read (`local_read: false`). Runs nothing. Git is asked about each repository as it is named: a `GIT_DIR` (or `GIT_WORK_TREE`, `GIT_INDEX_FILE`, ...) in the environment is not followed, the same for `testing call`. One writer per folder: the writers of one folder take a lock beside it (`<dir>.export.lock`, never in the folder; whatever their `--state-dir`); a second one waits up to a minute and then exits `2` ("another export is writing"), a lock older than ten minutes is a crashed writer's. The git questions of the fleet (commit, branch, dirty tree, root commit, shallow flag) are asked for all repositories together. One summary line on stdout. Exit `0` written (also unchanged, also an empty fleet), `2` usage (an unknown option, no `--out`, a directory that is not there, no repository, the folder refused, an `NVIM_MACHINE_ROLE` that is neither `workstation` nor `default`), `3` not built (a leak, too large) or not written. `testing ci --repos... --export=<dir> [--export-remote=always|never|ask]` writes the same folder at the end of a fleet run and by default asks GitHub for `ci_remote` (`always`; `never` leaves it `null`, `ask` is a question on the terminal before the run) ([CI.md](CI.md#several-repositories)). `testing export --mirror=<clone> [--machine=<name>]` in place of `--out` writes the folder of this machine into a mirror repository, commits and pushes it ([OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#a-mirror-repository-testing-export---mirror)). See [OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#the-export-folder-testing-export---out). |
| `history` | What ran when with which result, newest first: `testing history [<dir>] [--since=YYYY-MM-DD] [--kind=run\|ci] [--verdict=green\|red] [--limit=<n>] [--format=text\|json\|csv] [--stats] [--state-dir=<dir>]`. Every `testing run`, `scripts/test.sh` and `testing ci` adds a line to the log of the project (`runlog.jsonl` in its state folder, see [STATE.md](STATE.md)). `--stats` gives the rate of green whole runs of the last 30 days against the 30 before them, the durations, the flaky cases (red in one whole run of a commit, not in another of the same commit) the cases most often red, and of the last whole run its 5 slowest cases (`slow`) and why cases were skipped or did not apply (`skipped`, the 10 most frequent reasons, the rest as `other`). A line of the list ends with the number of skipped cases and the slowest one; `--format=json` has both in full (`slowest`, `skips`). The log is never part of a verdict. Exit `0` printed, `2` usage. |
| `queue` | The heavy runs of this machine right now: `testing queue [--json]`. Lists the runs that hold a slot (process, what runs, how long, and repository, commit and profile where the run said them) and those that wait for one, in their order with the time they have waited; a lock or ticket of a dead process is not shown, an empty queue says so. The other lanes follow, each with a header of its own and only when something runs or waits in it: `quick`, `ci` and one `land` lane per repository and branch (the entries carry the repository, branch and commit of their `meta`; in the JSON the entries of a lane carry `lane`: `quick`, `ci`, `land-<hash>`, the heavy runs none). The `ci commit` checks in WSL2, which take no turn in the queue, follow as a list of their own (in the JSON with `lane: "wsl"`); WSL2 is only asked when it runs already. Use it before a wave of child sessions: more heavy runs than slots means waiting ([CI.md](CI.md#one-heavy-run-at-a-time-the-queue)). `--json` prints the entries. Only reads; allowed on the workstation. Exit `0`, `2` usage. |
| `machines` | The machines a check can run on, what they do and what ran on them: `testing machines [--json] [--no-probe] [--timeout=<s>] [--history[=<days>] [--refresh]]`, `testing machines runs [--json] --machine=<id>\|--repo=<name> [--day=<YYYY-MM-DD>] [--limit=<1..200>] [--cursor=<next>]`. The list is the user's file (`$TESTING_MACHINES_FILE`, else `~/.config/testing/machines.lua`), the state of each ssh machine is asked side by side with a short time limit, a sleeping one is not woken by reading. `--json` prints `testing-machines/1` without address, account or MAC, `runs --json` prints `testing-machine-runs/1`. [CI.md](CI.md#machines-testing-machines). Exit `0`, `2` usage. Not allowed on the workstation. |
| `record` | One line in the metrics for a run of your own script: `testing record --verdict=<green\|red\|infra> --duration=<seconds> [--repo=<name>] [--kind=suite\|ci] [--partial] [--sha=<sha>] [--profile=<name>]`, so that `stats` and `machines --history` know it. Runs nothing and is no proof. Where the metrics are off (`TESTING_METRICS=off`, a CI service, inside another heavy run) it writes nothing and says so. Exit `0`, `2` usage, `3` the line could not be written. Not allowed on the workstation. |
| `stats` | What the heavy runs of this machine cost, across every repository: `testing stats [--since=<YYYY-MM-DD\|<n>d>] [--repo=<name>] [--repos-root=<dir> [--pushes]] [--json] [--file=<metrics.jsonl>]`. Per kind of run (`suite`, `suite-partial`, `ci`, `ci-commit`, `ci-commit-quick`, `land`) the runs, machine minutes, median duration, wait in the queue and verdicts; per day and per repository; the cache share of the suites; with `--repos-root` the pushes of each checkout below it (the "update by push" entries of its reflog of `origin/main`, `testing ci land` included) and the runs per push; `--pushes` also checks each push against the rule of one full run per push (was its state, by tree, run fully before: `ci commit`, `ci --profile=full`, a landed `land`) and lists those without. Reads the lines every heavy run of the command line appends (`testing.metrics`, [CI.md](CI.md#metrics-what-the-runs-cost)); `--json` prints `testing-stats/1`. Unlike `history` (the results of one project), it counts cost and waiting. Runs nothing; allowed on the workstation. Exit `0`, `2` usage or no metrics file. |
| `state` | Remove the state folders of projects that are gone: `testing state prune [--dry-run] [--state-dir=<dir>]`. Every project has a folder `<state>/testing/<name>-<hash12>` (last.json, runs.jsonl, ci.json, the kept results of `ci commit`), also a worktree that was removed long ago. A recorded run leaves the marker `root.json` with its project path there; `prune` removes a folder whose marker names a path that no longer exists. It keeps a folder whose project's parent folder is not there either (a drive or share not mounted now), a folder without a marker (written before markers; counted in the last line), one whose marker belongs to another folder, one with a `*.lock` younger than an hour (a run writing there), and anything not of the form `<name>-<12 hex>`. In every folder it keeps (not one with a fresh lock) it also removes `ci-commit/cache`, the cache folder `ci commit --cached` used until testing.nvim@fe9918b: since then all worktrees share the cache of the main checkout, and nothing reads or bounds the old one. `--dry-run` names what it would remove. Exit `0`, `2` usage, `3` a folder could not be removed. |
| `surface` | The plugin's surface (keymaps, commands, autocmds, ...) and how much of it the specs exercised. Own arguments and exit codes too: `testing surface [<root>] [--from ir.json] [--threshold 0.8] [--baseline b.json [--require-signed-baseline]] [--matrix] [--csv] [--write-ir out.json] [--no-tags] [--json\|--markdown]`, see [SURFACE.md](SURFACE.md). A run is tracked with `surface = { track = true }` in `.testing.lua`: every case of the `--json` IR then carries `surface.hit`. |
| `perf` | The processes a plugin starts while its sheets run: every start with its step, caller, wait and duration, the process tree's memory and CPU, findings and the coverage of the spawn sites. Own arguments: `testing perf [<root>...] [--all <dir>] [--sheet <id>] [--feature <id>] [--real <prog,...\|all>] [--interval <ms>] [--json <file>] [--markdown <file>] [--baseline <json>]`, `testing perf scan [<root>]`; exit 0 done, 2 usage or refused, 3 nothing ran. See [PERF.md](PERF.md). |
| `lint` | The lint checks of the pipeline (`stylua`, `luacheck`, `luals`) on the changed files, named files or everything: `testing lint [<check>...] [--file=<f>...\|--changed\|--all] [--fix] [--on-save] [--agent\|--no-agent] [--json] [--root=<dir>]`. `--fix` rewrites what a check can fix (stylua) and checks again; a missing tool skips its check with exit `3`; `--json` prints the document `testing-lint/1`. Exit `0` green or nothing to check, `1` findings, `2` usage, `3` a tool missing, `124` a check ended at its time limit. See [CI.md](CI.md#testing-lint-the-linters-on-the-changed-files). |
| `sheets` | The checklist of live checks from the test sheets (`TESTS/sheets/*.sheet.lua`) and their last results: `testing sheets report [<root>...] [--from <ir.json>]... [--out <file>] [--tasks <vault> [--tasks-cli <tasks.lua>] [--dry-run] [--live-checks]]` (the last results from the editor's state, or from the IR of a run with `--from`; `--tasks` also writes the state of each sheet into its live-check task through tasks.nvim, `--live-checks` names the live-check tasks without a sheet and without a reason). Red or not run, review inbox (`judge`), manual steps, automated. Runs nothing. Exit `0` written or printed, `2` usage, `3` the file could not be written. `testing sheets new --from-task <area/slug> [--repo <dir>] [--vault <dir>] [--tasks-cli <tasks.lua>] [--name <file>]` writes a draft sheet from a live-check task (one `judge` entry per acceptance checkbox), never over an existing one: exit `0` written, `2` usage or the sheet exists, `3` no vault or engine, the task could not be read, the file not written or the draft does not load. `testing sheets spec <file.case.json> [--out <file>_spec.lua]` prints or writes the `call` steps of a test case as a spec in dialect `a` ([SHEETS.md](SHEETS.md#test-cases-testscases-testing-case1)), never over a file that exists: exit `0`, `2` usage, the case does not load or holds what a spec cannot say (each point is named), `3` not written. `testing sheets lua <file.case.json> [--out <file>.sheet.lua]` prints or writes the whole case as a hand-written sheet, with the same exit codes. `testing sheets run --task <area/slug> [--root <dir>]... [--tasks <vault> [--tasks-cli <tasks.lua>] [--dry-run]] [--live] [--result]` runs the sheets of one task now (trusted roots only, missing snapshots fail, refused on the workstation unless `TESTING_ALLOW_WORKSTATION=1`) and writes their state into it: exit `0` green, `1` red or not written, `2` usage, refused or no sheet, `3` no engine; `--result` (any form of `sheets run`) prints a document of `testing-sheet-run/1` as the last line of stdout, which tells a red sheet from a task that was not written ([SHEETS.md](SHEETS.md#for-a-program-that-started-the-run---result)). `testing sheets run --all [--root <dir>]... [--engine <name>] [--json <ir>] [--strict]` runs every sheet of the roots, for a repository without a Lua spec: `--json` writes the Result-IR, `--strict` makes a skip red, `--repeat <n>` runs each sheet n times and prints the median and spread of each step and measure (also in the `--result` document, [SHEETS.md](SHEETS.md#how-long-the-steps-take---repeat-n)); `--sheet <id>` (repeatable, one id each: `--sheet a --sheet b`; instead of `--all`) runs only the named sheets, by id or file name; `--list <file.list.json>` (instead of `--all`) runs the cases of an execution list in its order, a list that does not read is exit 2 before any case starts ([SHEETS.md](SHEETS.md#test-cases-testscases-testing-case1)); `--real-desktop` (`run`, `step`; or `TESTING_REAL_DESKTOP=1`) lets sheets that touch the real clipboard or show windows run, which are `n/a` without it ([SHEETS.md](SHEETS.md#the-desktop-of-the-person-at-the-machine)); `--live` (any form) lets live sheets run with their real keys and hosts, the cost said first, never on CI ([SHEETS.md](SHEETS.md#live-sheets-live)). `testing sheets step <sheet> [--root <dir>] [--real-desktop] [--headed] [--delay <ms>] [--break <n>]... [--run [--format=json|text]]` goes through one sheet step by step, events on stdout (`testing-sheet-session/1`; with `--run --format=text` one line per step: size, number, status, ms, action, note, reason), commands on stdin (`next`, `continue`, `until <n>`, `note <text>`, `explain <n> <kind>` for the request an AI would get about a step (shown, never sent), `abort`; closed stdin is `abort`), writes nothing but the notes of the run (for `sheets report`; with `--tasks` a paragraph in the task): exit `0` green or a skip, `1` a step failed, `2` usage or refused, `3` aborted. `testing sheets scan (--app <id> [--open <url>] | --open <url|file>) [--engine browser|desktop|webview] [--size <cols>x<rows>] [--out <file>]` (or `--windows`: the windows of the running programs as `testing-windows/1`, and `--window <id> [--pick-ms <n>]`: one of them, never on the workstation) reads the accessibility tree of a page in a headless browser (or the window of an app: `desktop` through sheet-driver, `webview` through its WebView2) and writes `testing-scan/1`, each element with the target a step takes and whether it finds exactly that element: exit `0` written, `1` the scan failed, `2` usage or refused, `3` skip ([SHEETS.md](SHEETS.md#the-tree-of-a-page-testing-sheets-scan-testing-scan1)). `testing sheets prompt draft|explain` writes a hand-over document for an AI (a sheet to draft from a task, a red run to explain; a `tricentis` vault or root is refused) and `testing sheets accept --task <id> --from <file>` writes the AI's sheet only when it loads and names the task. See [SHEETS.md](SHEETS.md). |
| `ci` | The pipeline of the repository (formatting, lint, suite, conformance, ...) from the `ci` section of `.testing.lua`, run locally: `testing ci [--profile=<name>] [--step=<a,b>] [--keep-going] [--reuse] [--agent\|--no-agent] [--json=<file>] [--junit=<file>] [--on=<host,linux,darwin-like,devcontainer>] [--root=<dir>] [-- <suite options>]`; `--on` runs it on this machine and in Linux containers (Podman), one after the other, with a column per target ([CI.md](CI.md#on-linux-and-in-the-devcontainer-testing-ci---on)). Own arguments; the exit codes are the four of a run, the worst step decides. `testing ci --repos=<a,b>|--repos-root=<dir>|--repos-file=<list> [--export=<dir> [--export-remote=always|never|ask]]` runs several repositories (verify first). `testing ci verify` answers without a run whether this state is already proven. `testing ci commit <rev>... | --range=<a>..<b>` checks commits in git worktrees of their own and sorts red into new, known and fixed against the parent ([CI.md](CI.md#check-a-commit-testing-ci-commit)). `--wsl` runs it in WSL2, `--on=<machine>` on a Linux machine of `testing machines` over SSH ([CI.md](CI.md#a-check-on-a-machine-ci-commit---onid)). `testing ci remote [<root>...] [--repos-root=<dir>] [--json] [--workflow=<name>] [--state-dir=<dir>] [--history[=N]] [--sha=<commit>]` runs nothing: it reports the latest GitHub Actions run of the CI workflow per repository and system ([CI.md](CI.md#the-github-actions-status-testing-ci-remote)). `testing ci tag-check <repo>@<tag> [--repos-root=<dir>] [--workflow=<name>] [--state-dir=<dir>]` says whether the commit of a tag was green, locally (the kept full `ci commit` verdict) and on GitHub per system (exit `0` green, `1` red or missing, `2` unknown tag; [CI.md](CI.md#was-the-commit-of-a-tag-green-testing-ci-tag-check)). `testing ci overview [<root>...] [--repos-root=<dir>] [--include=<names>] [--exclude=<names>] [--out=<file.html>] [--json] [--no-remote] [--state-dir=<dir>]` runs nothing either: it writes one static HTML page of the fleet (local proof, CI per system, link to the run; filter "nur rot") from `ci verify`, `ci.json` and that adapter ([CI.md](CI.md#fleet-overview-testing-ci-overview)). `testing ci train add\|approve\|revoke\|status` keeps the list of commits that wait to land and who approved them, for several sessions on one machine; it pushes nothing ([CI.md](CI.md#a-list-of-commits-that-wait-to-land-testing-ci-train)). `testing ci hook install\|remove` manages the pre-push hook that asks it first (`install --all --repos-root=<dir>` for every repository below a root). `testing ci runner-guard check\|install\|remove\|status\|solo-check <owner/repo> [--json]` (`solo-check` is a look that writes nothing, `testing-solo-check/1`) `testing ci trust [<owner/repo>] [<sha>]` and `testing ci release [<owner/repo>] [<sha>] [--yes]` (a wizard: choose the repository and the commit, see what changed, release, re-run the refused jobs; `--repos`, `--commits`, `--show` one step, `--json` as a document of `testing-ci-release/1`) keep foreign code off a local self-hosted runner: a job-started hook that refuses pull requests, foreign actors and unreviewed commits of public repositories, and the list of commits you released ([RUNNER-GUARD.md](RUNNER-GUARD.md)). `testing ci reuse --job=<key>=<pathspecs>... [--name=<key>:<job name>] [--full]` and `testing ci superseded [--ref=main]` run nothing either: in a GitHub workflow they say which jobs a push run of an ancestor already had green with their paths unchanged (`<key>=reuse\|run` to `$GITHUB_OUTPUT`, in doubt `run`) and whether a newer commit on the branch overtook this one ([WORKFLOW-CI.md](WORKFLOW-CI.md#overtaken-runs-and-reused-jobs)). See [CI.md](CI.md). |
| `explain` | Why a spec file is selected, taken from the cache, run or left out, and what its cache key is made of: `testing explain [<root>] <spec>... [--all] [--json] [--parts]`. Display only (changes nothing). Accepts the options of a run (`--config`, `--env-allow`, `--changed`, ...), because the key depends on them. See [Explain and audit](#explain-and-audit). |
| `stamp` | A run that writes the green stamp after a **complete** green run (verdict `green`: nothing selected away, nothing skipped, nothing stopped): `testing stamp [<root>] [--out <file>] [--note] [options of a run]`. Options that select part of the suite are refused (exit `2`); a run that is not green writes no stamp and exits `1`. See [Stamp and verify](#stamp-and-verify). |
| `verify` | Is the tree still the one a green stamp proved? Answers from the cache keys, runs no spec: `testing verify [<root>] [--stamp <file> \| --from-note] [--max-age 7d] [--allow-dirty] [--require-hmac] [--allow-unsigned] [--json]`. Exit `0` and the sentinel only for `verified` (every file proven). See [Stamp and verify](#stamp-and-verify). |
| `trust` | Workspace trust: `testing trust list` (the stored roots with their state `ok`/`changed`/`missing`, the directories of `TESTING_TRUST_ROOTS`, and whether `CI` or `TESTING_TRUST` trusts everything), `testing trust check [<root>]` (exit `0` trusted, `1` not), `testing trust add [<root>]`, `testing trust revoke [<root>]` (exit `1` when it was not stored). `<root>` defaults to the current directory. Every other command refuses an untrusted root with exit `2` before any of its code runs; `--trust` (accepted by every command, before a `--`) stores the root for good and goes on (with `--state-dir <dir>` in `<dir>/testing/trust.json`); `--trust-once` lets this run go on and stores nothing. See [CONFIG.md](CONFIG.md#workspace-trust). |
| `init` | `testing init [<root>] [--force] [--hooks] [--plugin=<name>]`: scaffold `.testing.lua`, `TESTS/minimal_init.lua`, `scripts/test.sh`, a CI job and the lint configuration in a project (an existing file is kept; `--force` replaces it), or with `--hooks` the hook recipes ([HOOKS.md](HOOKS.md)). `testing init [<root>] --workflow=two-runner|two-runner-private|hosted [--force]`: write only `.github/workflows/ci.yml` in that layout of the generator (`public`, `private`, `hosted`; plain `testing init` writes `hosted`) ([WORKFLOW-CI.md](WORKFLOW-CI.md#one-pipeline-two-kinds-of-runner)). `testing init [<root>] --workflow=public [--force \| --check]`: that file generated from `ci.workflow` of `.testing.lua` (an existing one is kept, `--force` replaces it, `--check` compares byte for byte and exits `1` with a diff when it differs; exit `2` when `ci.workflow` is missing or wrong) ([WORKFLOW-CI.md](WORKFLOW-CI.md#generated-from-testinglua---workflowpublic)). `testing init [<root>] --update [--write [--force | --force-comments] | --check]\| --check]`: bring `scripts/test.sh` and `TESTS/minimal_init.lua` to the current templates, see [Updating the setup](#updating-the-setup). Exit `0` done, `1` `--check` found code out of date or `--write` held a file back, `2` bad usage, `3` nothing to update (no setup) or a file could not be rendered or written. `init` runs nothing of the project, so the trust gate does not apply (`--trust` is accepted). Also the editor command `:Testing init` ([BINDINGS.md](BINDINGS.md)). |

The subcommand is the first argument, when it is exactly one of those words. Any other first
argument is the project root; a directory that is itself called `list` is spelled `./list` or
`--root list`.

### Updating the setup

`testing init` never overwrites a file, so a fix in the templates (an exit code, the throwaway state directory, the
`ci` verb) does not reach a repository set up before it. `testing init --update` renders `scripts/test.sh` and
`TESTS/minimal_init.lua` again and shows, per file, whether it is out of date, what it keeps of the old file and the
diff; `--write` writes the files that changed, `--check` only reports (exit `1` when the CODE of one is out of date,
for a CI step: a comment of the repository's own is no drift). `--write` holds a file back, with its diff, when its
plan has a risk (a block that could not be carried over, a dependency it cannot read) or when it has uncommitted
changes (they would be gone for good; also a file git does not list, untracked under `status.showUntrackedFiles=no`
or ignored); `--force` writes it anyway. A file that a link leads outside the repository is never replaced, with
`--force` neither (the same for `testing init --force`). Filters of the repository are not run for this check
(nobody was asked to trust it), so a file with one can be held back although nothing changed: the line says so. `.testing.lua`, the CI job and the lint
configuration are never touched.

**A repository without a Lua setup needs neither file.** When both files are absent and the repository has no `lua/`,
no `*_spec.lua` under `TESTS/`, `tests/`, `spec/` or `test/` and its `.testing.lua` names no `suite` step (a native
app whose pipeline is process steps only), `--update` says `nothing to update: no Lua setup (...)`, writes nothing and
exits `0`, `--check` included. As soon as one of the three is there, a missing file is reported as `missing` (`--check`
exit `1`).

**Other sessions at work are no reason to wait.** Uncommitted changes elsewhere in the repository hold nothing back:
`--write` looks only at the two files it writes. When one of THOSE has another session's changes, do not `--force`
(they would be gone) and do not wait: update a worktree of your own (`git worktree add <dir> origin/main`, then
`testing init <dir> --update --write`, commit there, `testing ci commit HEAD --root=<dir>`, `git push origin HEAD:main`
from it). The command does not do this itself: it writes files and never commits, checks or pushes, which are the
caller's steps. Whoever holds the other change meets the update on the next `git pull --rebase --autostash` in the
same file, as with any concurrent edit.

Example of such a fix (2026-11-10): `scripts/test.sh` starts nvim in the background and waits for it, so a TERM, INT or
HUP to the script reaches nvim at once (on Windows nvim's children go with it). A script from before stops only after
nvim ended: stopping it left the suite running. `testing init --update --write` brings it.

Kept from the existing files: the dependencies (the `DEPS=(...)` line of `scripts/test.sh`, else `deps` read from the
TEXT of `.testing.lua`, which is never executed here), the plugin name (`plugin` of `.testing.lua`, else detected),
the `--sentinel '<NAME>'` of the run line, a `scripts/test.sh` that does not export `NVIM_APPNAME` on purpose (with
its own comment), and what a `TESTS/minimal_init.lua` sets up after the runtimepath. A `TESTS/minimal_init.lua` that
is not the gate yet (no lookup in the four places) is replaced by it, carrying over what it set up besides the
runtimepath, as `testing migrate` does. The new `TESTS/minimal_init.lua` is formatted with the repository's
`stylua.toml`.

The generated `TESTS/minimal_init.lua` runs a `TESTS/isolate.lua` of the repository, when there is one, after the
dependencies are found and before the plugin is on the runtimepath; an error in it ends the run with exit `1`.

**Your own lines, kept for good.** Put them between two marker lines and `--update` carries the block over unchanged
and `--check` does not count it: in `scripts/test.sh`

```bash
# testing:keep begin REPOS_DIR for the ci verb
REPOS_DIR="$ROOT"
# testing:keep end
```

(in `TESTS/minimal_init.lua` the same with `--` instead of `#`). The block is put back after the nearest line above it that the new render has exactly once (a `fi` or `end`
says nothing about where a block stood), behind the lines that stood between that line and the block, which must be the
same in the new render. If there is no such line, or the lines in between differ, the block cannot be placed: the file
gets a risk ("copy it by hand") and `--write` holds it back, nothing is lost silently and nothing moves into another
branch of the script; the same for a `begin` without an `end`. Two blocks right behind each other are one block for this purpose: put them between one pair of markers. A file that is the repository's own on purpose (the
dogfood `scripts/test.sh` of testing.nvim) says so in its first 20 lines: `# testing:keep-file <reason>` (`--` in
`minimal_init.lua`). It is left as it is, the reason appears in the report as "kept", and `--check` does not count it.

A comment of the repository's own that explains a deliberate choice (a run of `#`/`--` lines that the template has no
trace of, right above a code line the new render has exactly once and that has no comment of its own there) is put back
above that line, listed under "kept". A template comment in an older wording is not: the new wording replaces it.

**Dependencies only the test sheets load.** A dependency the specs must not see (it would answer what the specs
fake) but the test sheets load in their own child editor stays in `DEPS` of `TESTS/minimal_init.lua` (so `ci commit`
hands it over as `$<NAME>_DIR` and the cache keys on it) and is named in a line right below it:

```lua
local SHEETS_ONLY = { ["ui.nvim"] = true }
```

The gate then finds it like the others, but a missing one is not fatal, it is not put on the runtimepath, and its path
goes to `vim.g.<plugin>_sheets_<name>` (every character but a letter or a digit as `_`: `vim.g.diff_sheets_ui_nvim`),
where the sheets' helpers take it into their child. A key that is no Lua name (a plugin name that starts with a digit) is written
as `vim.g["<key>"]`; two names that give one key (`a-b`, `a.b`) are a risk and hold the file back. `--update` reads the names from that line, keeps them at the end
of `DEPS` and renders the rest (the `elseif`, the loop, the handover lines); a comment of the repository's own above the
line stays. A table it cannot read entry by entry (`= 1`, a computed name) is a risk and holds the file back. To start
using it: add the name to `DEPS`, write the line, then `testing init --update --write`. A repository without the line
gets exactly the file it had.

Anything else of the repository's own is not kept: the code lines of the old file that the new one does not have
are listed under "only in the old file" (only the exact lines an earlier template version wrote are counted
instead), and its comment lines under "comments only in the old file" (a reason written down for a deliberate
difference goes with them). Keep them by hand after `--write`, or leave that repository alone.

A run of your own comment lines that finds no place in the new render (the line below it differs or is gone, e.g. a
deliberate `local DEPS`) is listed as "lost comments", and `--write` holds the file back (exit 1) instead of dropping
the reason silently. Put the comments back by hand, or write anyway with `--write --force-comments` (`--force` covers it
too). A template comment in an older wording does not count: the new wording replaces it.

```
testing init --update E:/repos/docmap.nvim
scripts/test.sh          out of date
  kept: dependencies from scripts/test.sh: lib.nvim, runtime-analysis.nvim, ui.nvim
  kept: the run line's --sentinel 'DOCMAP_TESTS_OK'
  kept: no NVIM_APPNAME export (the file did not set one), with its own comment
  kept: 4 line(s) of an older template version replaced
TESTS/minimal_init.lua   up to date
```

## `testing call targets`

```
testing call targets [--root=<dir>] [--state-dir=<dir>]
```

One line of canonical JSON, the document `testing-targets/1`
([schema](../schemas/testing-targets/1/testing-targets.schema.json),
[types](../schemas/testing-targets/1/testing-targets.d.ts)): what a test of a Lua repository can name, for a hub that
offers it to write a case (a `call` step, [SHEETS.md](SHEETS.md#calling-a-function-call)). `<dir>` defaults to the
current directory.

- Every function of `lua/` (`@types` folders left out), with file, line, end line and parameters (with the types of
  the `---@param` annotations). `kind`: `function`, `method` (`T:m`) or `class`.
- `class`: what docmap.nvim reads as a class or an object (`T.__index = T`, a `---@class` with methods, a function that
  returns a table of functions, a comment `-- docmap: class`), and every table with a `---@class` directly above it.
  `role` says which it is (`class`, `object`, `module`, `type`; `-- docmap: table` turns a class into a `module`),
  `reason` what says so, `constructor` which function makes one, `extends` its parents, `members` its functions. A
  function that is a member names its class in `class`. With a docmap.nvim before that scan these fields are absent.
- `public`: a member of the table the module returns (`M.foo`, `M:foo`) and not `---@internal`; everything else is
  internal.
- `specs`: the `*_spec.lua` files below `TESTS`, `tests` or `spec` that require the module and name the function, each
  with `last` (`status` `pass`, `fail` or `skip`, `ts`, `stale`) from the last local run, absent when it never ran.

The functions come from [docmap.nvim](https://github.com/WKDSteve/docmap.nvim)'s extraction (beside testing.nvim, in its
`.deps/`, or `$DOCMAP_NVIM_DIR`; never from the repository that is looked at): without it the command exits `3` with the reason, never with an empty list. It also
exits `3` for a repository without a `lua/` folder. It runs nothing of the repository. Cost: about 9 ms per source
file (lib.nvim, 767 files: about 9 s on STEVESPC, 1.3 MB of output); a hub keeps the answer for as long as the sources
do not change.

## `testing call usage`

```
testing call usage [--root=<dir>] [--telemetry=<dir>] [--namespace=<name>] [--only=unnamed|unnamed-strict]
                   [--finding=<id>] [--state-dir=<dir>]
```

One line of canonical JSON, the document `testing-usage/1`
([schema](../schemas/testing-usage/1/testing-usage.schema.json),
[types](../schemas/testing-usage/1/testing-usage.d.ts)): how often each function of a Lua repository ran, from the
telemetry of [runtime-analysis.nvim](https://github.com/WKDSteve/runtime-analysis.nvim), and which specs name it. The
function with the most calls per session comes first, so the top of `--only=unnamed` is where a spec is worth most.

- The numbers come from the telemetry store of this Neovim (`stdpath("state")`) and, with `--telemetry=<dir>`, from the
  exports of other machines in that folder (`runtime-telemetry-export/1`, `<namespace>*.json`). For this machine the
  store wins over its own export; of another machine the newest export counts.
- `machines` of a function has one entry per machine that measured it: `calls`, `per_session`, `mean_ms`, `max_ms`, and
  the period (`from`, `to`, `sessions`). They are never added up, since the periods differ. `calls = 0` says that it was
  not called in that period, not that it is dead.
- `no_spec_names`: its name is in no Lua file of the spec folders, helpers included. `no_spec_loads_and_names`: no
  `*_spec.lua` requires its module and names it (more functions, more false alarms). `--only=unnamed` and
  `--only=unnamed-strict` list only those; `totals` always counts all. **Neither means untested**: a spec can reach a
  function through a command or another function. `specs` lists the files that name it, with the last local result.
- Keys of the telemetry whose function docmap.nvim does not find (renamed, removed, ambiguous) are counted and named in
  `unplaced`, telemetry files that cannot be used in `skipped` with the reason.
- `--namespace=<name>`: the name the repository is counted under, when it is neither the one in `.docmap.json`
  (`telemetry_namespace`, then `title`) nor the name of the repository.
- `--finding=<id>` (`<module>#<name>`) prints one function as a `testing-finding/1` of the kind `usage` instead, for a
  task. A function without a call in any of the periods is refused, and so is a repository the data classes do not release
  (exit `2`).

The document is for this machine: it holds personal numbers and names of machines. `testing export` and the findings of a
run never contain any of it; only `--finding` puts the numbers of one function, with the machine, into a text.

It writes nothing and runs nothing of the repository. Without telemetry the document says `available = false` with the
reason (exit `0`). It needs docmap.nvim as `testing call targets` does, in a version that can place telemetry keys (exit
`3` otherwise); runtime-analysis.nvim is found beside testing.nvim, in its `.deps/` or in `$RUNTIME_ANALYSIS_NVIM_DIR`.

## Options

Long options take their value as `--name value` or `--name=value`. The space form's value must not
start with `--` (spell `--name=--x` for that). `--` ends the options. Repeatable options accumulate;
a repeated single-value option is last-wins. An unknown option is exit code `2`.

An option that is accepted by the parser but not implemented is **refused** with exit code `2`
("not implemented yet"), never ignored. The tables below state which is which.

### Selecting what runs

| Option | Meaning |
| --- | --- |
| `<root>` / `--root <dir>` | Project root. |
| `--config <file>` | Project configuration file; must lie inside the root (default `<root>/.testing.lua`). |
| `--file <text>`, `--only <text>` | Only spec files whose **file name** contains `<text>` (literal, not a pattern); repeatable. |
| `--filter <text>` | Only cases whose name contains `<text>` (literal); repeatable. |
| `--tags <a,b>`, `--exclude-tags <a,b>` | Only cases with one of these tags / drop cases with one of them (exclusion wins). A tag is a `#word` in a busted `describe` or `it` title (`it("parses #slow input")`, applying to everything below a `describe`), or a header line `-- @tags slow integration` near the top of any spec, which tags every case of the file. |
| `--lf`, `--ff` | Only what failed last time; what failed last time first. The history lives in `stdpath("state")/testing/<project>/runs.jsonl`, is bounded, and is a convenience: it is never part of the verdict. |
| `--list`, `--dry-run` | List what would run, run nothing. |
| `--shard <i>/<n>` | Run only shard `i` (1-based) of `n`: a deterministic partition of the spec files for CI matrices, see [Sharding](#sharding). Works with `--list`. |
| `--state-dir <dir>` | The state directory of the run history, the timings and the key-flip memory (default `stdpath("state")`). `scripts/test.sh` asks the editor for the real one before it throws the state away for the specs, and hands it down here (an argument, never the environment: the specs must not inherit it), so a run through the script shows up in the editor's test explorer; an `--state-dir` you pass wins. [STATE.md](STATE.md) |
| `--cache-dir <dir>` | Base directory of the result cache (default `stdpath("cache")`; the environment variable `TESTING_CACHE_HOME` does the same, the flag wins). The project folder is below it; `cache = { project_key = ... }` in `.testing.lua` names that folder after a key instead of the checkout path. For a cache that travels between CI runners: [CI-CACHE.md](CI-CACHE.md). |
| `--cached`, `--no-cache`, `--cache-refresh`, `--cache-clear`, `--cache-stats` | The result cache: a spec file whose inputs are byte-identical to an earlier green run does not run, and its cases are reported as cached. Off unless asked for; `--no-cache` always wins. See [Result cache](#result-cache). |
| `--cache-audit <0..1\|all>` | Run that share of the cache hits anyway and compare with the stored result: a difference is the finding `cache.stale_pass` and exit `1`; the measured stale-pass rate is on the cache line and in `run.cache` of the IR. Implies `--cached`; excludes `--cache-refresh`. See [Explain and audit](#explain-and-audit). |
| `--changed`, `--since <rev>`, `--affected[=<rev>]` | Only the specs the changes can reach (working tree against `HEAD`, against `<rev>`, or the last commit). A partial run: never a sentinel. See [Affected selection](#affected-selection). `--affected` takes its revision only as `--affected=<rev>`: a bare `--affected` never swallows the next argument. |
| `--consumers <dir>` | With one of the three above: also name the specs of the checkouts below `<dir>` (the projects that use this one) that the change reaches, as asked of docmap.nvim. A hint about other repositories, printed, never part of what runs here. Also `affected = { consumers = "<dir>" }` in `.testing.lua`. See [Consumers](#affected-selection). |

### Controlling the run

| Option | Meaning |
| --- | --- |
| `-x`, `--maxfail <n>` | Stop after the first / the `<n>`th failure. Cases that did not run are not in the report, and the run says so. |
| `--time-budget <duration>` | Stop **starting** spec files after this long (`90s`, `2m`, `1h`, `1500ms`; a bare number is seconds). The clock starts when the first file is about to run (after discovery, ordering and cache keys) and is read before a file starts, never while one runs: a file that began finishes (a cut-off file would be a false green). The files not started are `not run (budget)`; the verdict is `green-partial` (exit `0`, reason named, **never the sentinel**), or `red` when a file that ran was red. Also with `--isolated` and `--jobs` (children already started finish). A rerun for `--retry-failed` is not budgeted. In CI the option is allowed (the verdict is `green-partial`, so no sentinel). |
| `--skip-uncacheable` | With the cache: leave out on purpose the spec files that have no cache key (they read the clock, a process or an environment variable that is not part of the key). They are counted as `skipped on purpose`, the verdict is `green-partial` (reason `skipped on purpose (--skip-uncacheable)`, never the sentinel). Without the option such files run every time. **Refused with exit `2` when `CI` is set** (not empty, not `false`/`0`): CI runs every file. Without a cache in use nothing is left out and a note says so. |
| `--shuffle`, `--seed <n>` | Random order; the seed is printed so a failure can be reproduced. |
| `--order priority` | The files most likely to be red run first: what failed last time, what the working tree changed, the specs that `require` a changed module (nearest first), what has not run for 7 days or never, then the rest; inside a stage the file that took the least time first. It **orders and never filters**: the set of files is the one the other options selected, and the Result-IR stays in discovery order. Without history, git or a graph the discovery order is kept and a note says so. Excludes `--shuffle` (exit `2`); `--ff` is the special case of its first stage. `--list` shows `order <rank>  <file>  (<reason>)` before the cases of each file. |
| `--order slowest-first` | With `--jobs` of 2 or more and child editors: the children of the longest files (by their remembered duration) start first. Only the start changes, the results are merged in file order; see [Worker pool](#worker-pool). |
| `--retry-failed <n>`, `--allow-flaky` | Run a red case again up to `n` times (1 to 10). A case that passes on a retry is **flaky**: the run stays red, the case is marked and listed, and it is never cached. `--allow-flaky` counts it as green (still listed). See [Retry and flaky](#retry-and-flaky). |
| `--case-timeout <ms>`, `--file-timeout <ms>` | Timeouts of one case and one spec file (defaults from `timeouts` in `.testing.lua`). A case over its limit has the status `timeout`. In this editor the guard is best effort (it interrupts Lua code and `vim.wait`, not a spec that blocks inside C); a case or file it stopped never reaches its own cleanup, so the runner ends the RPC editors (`testing.rpc`) and child processes (`testing.child`) the case (or file) started, before the guards close it, and says so in a note on the case. What the file started before the case (its `describe` body) is left alone. In a child editor (`--isolated file`) the limits are **hard**: the child and its whole process tree are killed (`file_ms` + 2 s grace; for busted files also `case_ms` + 2 s without a new case once the first one is in and until the file's final results are written: loading the file and quitting the child count only against `file_ms`). A warm-pool member that answered its file in time gets the grace once more from that moment for its reset (at most one grace longer; a reset that overruns it still discards the member). |
| `--strict` | A skipped case, a case that does not apply here (n/a convention) and a discovery finding (legacy spec location, symlink, unknown dialect) make the run red. |
| `--rtp <dir>` | Add `<dir>` to the runtimepath; repeatable. `<root>` is always added. |
| `--isolated <none\|file\|case\|soft>` | `file`: every spec file runs in a **child editor of its own** (like plenary: nothing leaks from one file into the next; a crash, a hang or a prompt ends that file only). Default `auto` (`.testing.lua` `isolated`): busted files `file`, the other dialects `none`; a `script` is always a child. |
| `--pool-reuse`, `--no-pool-reuse`, `--pool-size <n>` | The warm pool: with `--pool-reuse` the files of an `--isolated file` run share child editors that are reset and verified clean between files, instead of a child per file. `--pool-size` caps the editors (default `min(--jobs, 4)`). A member that crashes or hangs dies alone; one that cannot prove it is clean is replaced and a `pool` finding names the leak. `script` files and `--isolated case` never use it. See [CHILD.md](CHILD.md#the-warm-pool-files-after-each-other-in-one-editor). |
| `--guard <name>=<mode>`, `--allow-fs <path>`, `--allow-spawn <exe>`, `--allow-network <host>` | The guards and what they let through ([ISOLATION.md](ISOLATION.md#guards)); repeatable. |
| `--no-determinism`, `--no-trace` | A child keeps the parent's `LANG`/`LC_ALL`/`TZ` / leaves no trace artifact when it dies. |
| `--isolate-home` | A child gets a home directory of its own in its sandbox (`HOME`, `USERPROFILE`, `APPDATA`, `LOCALAPPDATA`); see [CHILD.md](CHILD.md#environment-determinism-sandbox). |
| `--linked-tmp` | The temp folder of every child is reached through a link; a child that cannot prove it ends the run with exit 3. Not with `--watch`, `--debug`, `--list`; no stamp; see [ISOLATION.md](ISOLATION.md#a-temp-folder-behind-a-link---linked-tmp). |
| `--update-snapshots` | Screen snapshots that differ are rewritten instead of failing (sets `TESTING_UPDATE_SNAPSHOTS=1`, which reaches every child); implies `--no-cache`, and a repeat command drops it. See [CHILD.md](CHILD.md#screen-snapshots-testingscreen). |
| `--jobs <n\|auto>` | Child editors running at once (default 1, `.testing.lua` `jobs`); `auto` is cores minus one (at least 1). The permits are a `lib.nvim.async.Semaphore`; the report, the printed child output and the exit code are the same for any `n`: results are merged in file order. See [Worker pool](#worker-pool). |
| `--watch`, `--watch-debounce <ms>`, `--watch-max-wait <ms>`, `--watch-poll` | Run, then re-run on every change, see [Watch](#watch). |
| `--debug[=<port>]` | Wait for a debugger (osv) on 127.0.0.1, then run in this process without timeouts or cache, see [Debug](#debug). |
| `--host <c\|l>` | How a child starts. `c` (default): like plenary's host, the spec runs from a `-c` command (`v:vim_did_enter` is 0, `expand('<cword>')` works). `l`: `nvim -l`. A `script` prefers `l` unless this is given. |
| `--env-allow <name>` | An environment variable (or `PREFIX*`) a child may inherit, on top of the allowlist; repeatable. See [child editors](../lua/testing/child/README.md). |
| `--first-run` | Keep lib.nvim's one-time "missing tools" float enabled. By default the runner switches it off in every editor it starts (`disable_first_run`); lib.nvim's own suite tests that float and needs this flag. |

#### What happens to a child

* **It finishes**: its cases are merged. **It dies** (a native crash such as a segfault in a library,
  `os.exit`, `:cquit`, a signal, an exit code other than `0`, no result): the cases it finished plus ONE
  `crash` case for the file, naming the exit (`exit code 3221225477 = NTSTATUS 0xC0000005`, `signal 11
  (SIGSEGV)`) and the tail of its stderr. The run goes on; the exit code is `1`.
* **It hangs** (a blocking C call, a language server's prompt that nobody answers: stdin is the null
  device and `input()` / `inputlist()` / `confirm()` answer "cancelled"): `file_ms` (+ 2 s) after the
  start, or for busted files `case_ms` (+ 2 s) without a new case while its cases run, the child **and its process tree**
  are killed and the file ends with ONE `timeout` case (when the file's own guard already reported the
  timeout and only the end of the child was missing, that case carries a note about the kill instead of a
  second case). A process that is still alive 10 s after the kill is abandoned: the run never waits for it.
* **It leaves a helper behind** that holds its stdout/stderr (a language server): the child counts as
  finished when its own process ended (plus 200 ms to read what was still in the pipes), not when the
  helper ends. On POSIX the leftovers of its process group are killed; on Windows they are not (no job
  objects from Lua), but they cannot hold the run any more.
* What a child printed is shown **in file order**, once, with the header `output of <file>:`.

### Output

| Option | Meaning |
| --- | --- |
| `--reporter <name>` | Terminal reporter (`term`, `github`, `junit`, `json`, `agent`). Without it: `TESTING_REPORTER`, then a coding-agent environment (`agent`), else `term`; see [Environment](#environment). |
| `--agent-budget <n>`, `--format <text\|jsonl>` | Only with the `agent` reporter (otherwise exit `2`): the character budget of the failure part (default 4000, at least 200; what does not fit is counted in a `more:` line) and the shape (`text`, or `jsonl`: one JSON object per line). When the text report leaves something out, the complete report is written to `last-failures.md` in the project's state directory and the `more:` line names that file (no second run needed). |
| `--json <file>` | Write the Result-IR (`schema_version = 1`) and validate it again. |
| `--junit <file>` | Write a JUnit XML report. |
| `--events <file\|->` | Write the events of the run while it goes (NDJSON: `run_start` with the plan, `file_start`, `case`, `file_end`, `run_done`; with `testing fast` also `phase_done`; with `--watch` also `watch_change`), for a supervisor that wants to show a run live. `-` is stdout (the reporter then prints to stderr). See [OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#events-stream). |
| `--github` | Emit GitHub Actions annotations and the step summary. |
| `--durations <n>` | Name the `<n>` slowest cases (`0` = all). |
| `--profile` | Where the time went: phases, slowest files and cases, histogram, child start cost, pool use. Text on **stderr** (so the sentinel stays the last line of stdout) and `run.profile` in the `--json` IR. See [Profile](#profile). |
| `--sentinel <name>` | Last line of a fully green run (default `TESTING_OK`). |
| `--no-timings` | Do not print the timing line. |

Reporters and the IR are described in [OUTPUT-FORMATS.md](OUTPUT-FORMATS.md).

A run that has nothing new to say for 30 s (no file started or done, no case) writes one line on **stderr** naming
what it waits for: `testing: still working after 95 s, nothing new for 30 s: running 3 spec file(s); still running:
TESTS/x_spec.lua (42 s)`, then again every 30 s while it stays quiet. It comes from a timer, so it speaks while the run
waits for its children (isolated files, the default); a spec that runs in this process (`--isolated=none`) and keeps
Lua busy holds it back until it is done.

`testing ci --state-dir=<dir>` also writes the phase and the running spec files, with the time each started, to
`<dir>/running.txt` while the suite runs; `ci commit` gives its inner run such a directory inside the snapshot. A run
that ends removes the file, so one that stands or was ended leaves it behind.

### `testing budget`

```sh
testing budget [<root>] [--baseline <file>] [--factor <x>] [--runs <n>] [--filter <case>] [--update] [--allow-new]
```

| Option | Meaning |
| --- | --- |
| `--update` | Measure and write the result as the new baseline (`budget.baseline`, default `TESTS/bench/baseline.json`). Cases that were not measured (`--filter`) keep their old entry; nothing is written when a case cannot be measured, or when `--filter` is given and the old file does not read (its other cases would be lost). |
| `--baseline <file>` | Another baseline file. |
| `--factor <x>` | A case fails when its median is above baseline x `<x>` (1..1000; default `budget.factor` = 2.0). It also has to be more than 1 ms slower: below a millisecond the clock decides. |
| `--runs <n>` | Timed runs per case (default 5, 3 for a case that starts a process). |
| `--allow-new` | A measured case that has no baseline entry yet is not an error (see the exit codes): without it the gate compared nothing for that case and says so. |
| `--filter <text>` | Only the cases whose name contains `<text>`; repeatable. |

Exit codes: `0` every case within its limit (or the baseline was written), `1` a case exceeded its limit, `2` no
baseline (write one with `--update`), no case matches, or a measured case has **no baseline entry** (a renamed case, a
corrupted entry, a new one: the gate compared nothing; `--allow-new` accepts it) or a word beside `<root>` (nothing is
measured), `3` a case could not be measured
(never a pass). Baseline entries that nobody measures any more are listed (not with `--filter`). The `machine` of the
baseline file is printed as plain, bounded text: the file is committed and a pull request can edit it. The check
is meant for a nightly or manual job, not for a merge gate: a CI runner is a different machine than the one that
wrote the baseline. [PERFORMANCE.md](PERFORMANCE.md) has the method, the cases and the numbers.

### Sharding

`--shard i/n` runs the files of bucket `i` of `n`. Every job of a CI matrix computes the same `n` buckets from the
same file list and takes its own, so together they run every spec file once and no file twice.

```yaml
strategy:
  matrix:
    shard: [1/4, 2/4, 3/4, 4/4]
steps:
  - run: scripts/test.sh --shard ${{ matrix.shard }}
```

How files are weighed is `shard.balance` in `.testing.lua` ([CONFIG.md](CONFIG.md)): `size` (default: file bytes,
the same on every job), `count`, `hash` (a new file moves no other file), or `history` (measured durations; every
job must read the SAME durations, so point `shard.durations` at a JSON file of the repository, otherwise the local
history decides and jobs can disagree). The partition is longest-processing-time-first: heaviest file first, each
to the lightest bucket. Inside a shard the files keep the discovery order. A path argument narrows a shard further;
`--file`, `--filter` and `--tags` work on top of it.

A shard that gets no file (more shards than files) is exit code `0`, says so on stderr and prints no sentinel (under
`testing ci` the suite step is `skipped`, see [CI.md](CI.md)); a path below which no shard has a spec file is refused with
exit `2`, as without `--shard`. A sharded run is a partial run: no sentinel. The durations of every complete run are remembered next to the history
(`durations.json`), which is what `balance = "history"` reads.

### Result cache

```sh
testing . --cached          # reuse what is unchanged, store what ran green
testing . --no-cache        # never read or write the cache (wins over everything else)
testing . --cache-refresh   # run everything and store the green results, never read
testing . --cache-clear     # delete the cache of this project and exit
testing . --cache-stats     # print its entries, size and folder and exit
```

`--cache-clear` takes the root only: a path beside it is exit `2` and nothing is deleted.

A spec file runs only when something it depends on changed: its own content, the files it `require`s
(transitively, also in lib.nvim and the other checkouts on the runtime path), the files it reads, the runner,
Neovim, the effective configuration (`.testing.lua`, the options that decide how a spec runs), the project's
`minit` and its harness. A file that reads the clock, starts a process or the network, or reads an
environment variable the configuration does not list, **has no key and always runs**; so does every file with a
discovery finding. What is cached is the case list of a file that passed cleanly (no retry, no guard finding of
severity `warn` or above, nothing in the effects ledger); a red file is never stored. [CACHE.md](CACHE.md) has the
rules, the limits and the format.

What a cached run looks like:

```
ok    TESTS/a_spec.lua (cached)
ok    TESTS/b_spec.lua
summary: 2 pass (2 case(s), 1 cached, not run) in 0.01 s

cache (use): 1 of 2 spec file(s) were not run: their results are from earlier green runs; 1 ran; not cacheable: 1 reads the clock. --no-cache runs everything.
```

It never reports more than a full run would:

* the verdict and the exit code are the full run's (a cached case is a `pass`, marked `cached = true` in the IR
  with the note `cached from <run id>`; `run.cache` of the IR says how many files and cases);
* a case selection (`--filter`, `--tags`, `--exclude-tags`, `--lf`) or `--strict` with discovery findings turns the
  cache off for that run, with a note on stderr, because a file that ran only some of its cases is not the file an
  entry describes; `--list` never uses it;
* nothing is stored after a run that `--maxfail` stopped;
* an entry is untrusted input: a damaged or foreign one is a miss, never a partial hit;
* `cache = { enabled = true }` in `.testing.lua` switches it on without the flag, **except in CI** (a default is
  never what decides there; the explicit `--cached` still works).

The cache lives under `stdpath("cache")/testing/<project>-<hash>/`, per user and per machine, bounded
(30 days, 64 MB, 5000 entries). `scripts/test.sh` uses a throwaway cache directory; set `TESTING_CACHE_HOME` to
keep one between invocations. A cached file is not executed, so `--profile` shows only what ran, and `--jobs`,
`--shard` and `--shuffle` work as usual (a shuffled run puts the seed into the key).

### Explain and audit

```sh
testing explain . TESTS/x_spec.lua      # selected? hit, miss (what changed), or uncacheable (file, line, way out)?
testing explain . --all                 # hit rate and the reasons of the files that have no key, most frequent first
testing explain . x_spec --json         # the same as one JSON document (--parts adds the key lines to --all)
testing . --cached --cache-audit all    # re-run every cache hit and compare: the measured stale-pass rate
```

`testing explain` takes the spec as a path, a directory or a part of a file name, plus the options of a run, because
the key depends on them (`--changed` / `--since` / `--affected` add the selection: "left out by --changed"). It runs
nothing and writes nothing; exit `0`, `2` for a spec that matches nothing and for `--shuffle` without `--seed` (the seed of a shuffled run is part of its key, and a run without `--seed` draws a new one each time, so there is no key to explain: `testing explain . x_spec --shuffle --seed 7` explains the key of that run). `--cache-audit` re-runs the given share of
the hits (`0` to `1`, or `all`; a nightly CI job on the main branch is the intended use) and compares the cases and
statuses with the stored entry; a difference is `cache.stale_pass` (with the file, the first key lines and both
possible causes: an input the key cannot see, or a flaky spec), the entry is dropped, and the run exits `1`.
A spec whose key gave two different results is marked `nondeterministic` and not cached any more (explained by
`testing explain`). [CACHE.md](CACHE.md) has the rules.

### Stamp and verify

```sh
testing stamp .                          # run everything; after a COMPLETE green run write the stamp (state directory)
testing stamp . --out ci/stamp.json --note   # a chosen file, and a git note on the tree (refs/notes/testing)
testing verify .                         # no spec runs: is the tree still the stamped one?
testing verify . --json                  # one document (testing-verify/1)
testing verify . --stamp ci/stamp.json --max-age 3d
```

`stamp` is a run (every option of a run applies, because the cache keys depend on them). When its verdict is `green` it
writes, for every spec file, the cache key or the reason there is none, plus runner digest, Neovim version, OS and
configuration digest, the commit and the tree, all taken before the first spec runs: an input that changed while the
specs ran (an editor that saved, a formatter, a spec that rewrites a source) writes nothing and exits `1` as well. Any
other verdict writes nothing and exits `1`: you asked for a stamp and did not get one. The first line of the agent
report and the `verdict:` line of the terminal report say so before anything else: `RED ... exit 1` and `verdict:
red` with `no case failed; stamp not written` (the reason is on stderr), never `GREEN` or `exit 0` for a run that exits
`1` ([OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#agent)). The stamp is only attempted when every report file of the run was
written: a failed `--json`, `--junit` or `--github` file is exit `3` and no stamp. `--changed`, `--since`, `--affected`, `--filter`, `--file`, `--tags`, `--exclude-tags`, `--lf`,
`--shard`, `--maxfail`, `--list`, `--watch`, `--shuffle` and path arguments are refused with exit `2`.

`verify` recomputes the keys (roughly editor start plus the keys: a few tenths of a second, not milliseconds) after the
`minit` of the project, as a run does, and says exactly one of

| Answer | Meaning | Exit |
| --- | --- | --- |
| `verified` | every file of the stamp has the same key now, the stamp is young enough, the tree is clean, the stamp is trusted | `0`, and the sentinel as last line |
| `partial` | nothing a key can see changed, but some files have no key (clock, process, ...): they are not proven. The command to run them is printed | `1`, never the sentinel |
| `changed` | a file has another key, is gone, or is new; for a changed file the explanation of `testing explain` (which dependency, which environment name) when the cache still holds the entry of the stamped key | `1` |
| `rejected` | runner, Neovim, OS/architecture or configuration differ from the stamp (the cause is named), or the `minit` of the project failed (the keys cannot be computed the way a run computes them) | `1` |
| `expired` | older than `--max-age` (default `7d`; `s`, `m`, `h`, `d`) | `1` |
| `dirty` | `git status` is not empty: what is checked is not the committed tree (`--allow-dirty` overrules, explicitly) | `1` |
| `untrusted` | a local stamp in CI, a CI stamp that was not written on a trusted ref, a missing or wrong HMAC | `1` |
| `invalid`, `no-stamp` | the file is not a usable stamp (size, JSON, schema, digest, time), or there is none | `1` |

A partial proof is never green. `2` is a usage error (an unknown flag, a bad duration, a secret under 16 characters), `3`
an internal failure. `--json` prints the document instead of lines (no sentinel in it). The default stamp file is
`stamp.json` beside `runs.jsonl` in the state directory of the project, not in the checkout (a file in the tree would
make it dirty). The rules and what the stamp can and cannot prove: [CACHE.md](CACHE.md#stamp).

### Affected selection

```sh
testing . --changed                 # the working tree against HEAD, untracked files included
testing . --since origin/main       # the working tree against a revision
testing . --affected                # the last commit (HEAD~1); a developer tool
testing . --affected=HEAD~3
```

The changed files come from git (`git diff --name-only`, then the untracked files, as argument lists: no shell);
the specs that can reach them come from the module graph of docmap.nvim when its contract is on the
runtime path (`require("docmap.testing")`), else from the built-in heuristic (the `require` graph of
`lua/**`, project-local). It never selects fewer specs than needed: a changed file nobody can place (a README,
`.testing.lua`, a path git prints that is not trusted), a stale graph, or git failing **selects every spec**, with
the reason on stderr. A revision with a leading `-`, a range, whitespace or shell characters is refused (exit `2`)
before git sees it.

A selection is a **partial run**: it prints `partial run: 2 of 40 spec files (--changed; no sentinel)` and never
the sentinel, even when green. When nothing is affected the run says so, runs nothing and exits `0`: that is not a
green run (no sentinel), and `--changed` is a developer tool, not a CI gate: in CI an explicit selection runs but
warns, and `--affected` is never the default there. `--changed`, `--since` and `--affected` exclude each other, and
cannot be combined with `--watch`, which does its own selection. [CACHE.md](CACHE.md#affected-selection) has the rules.

**Consumers.** A change in a library reaches the specs of the projects that use it, which are in other checkouts.
`--consumers <dir>` (or `affected = { consumers = "<dir>" }` in `.testing.lua`; the flag wins, a relative flag is
relative to the working directory, a relative key to the project root) names the directory that holds those
checkouts and asks docmap.nvim, in the same call that answers the selection, which specs of each of them the
change reaches (`affected_specs`, key `consumers`; contract: `docmap.nvim/docs/testing-contract.md`, "Other
repositories"). **The caller names the directory**: this runner does not know where your repositories are. The
answer is a hint that is only added to: it is printed (`--list`: on stdout; otherwise as `testing: note:` lines) and
it never makes the selection of this project smaller or bigger.

```
testing . --since origin/main --consumers .. --list
cross-repo: cascade.nvim: 19 spec(s) reach the change: TESTS/bindings_spec.lua, ...; its own module map is stale (run its full suite)
cross-repo: gitsuite.nvim: not measured (no committed module map): run the full suite of this repository
cross-repo: a consumer that is not below E:/repos is invisible here; a consumer that is not measured is not unaffected
```

A consumer that was **not measured** (no committed module map, a map that cannot be read) is listed with its reason
and the sentence "run the full suite of this repository": not measured is not "not affected". A consumer that is not
below the directory at all is invisible, and the last line says so. Specs of a consumer are relative to the
consumer's own root. Without docmap.nvim, with one that does not answer `cross_repo` (an older contract), with
an answer of another contract `version`, or with a malformed one (an absolute or `..` path, a control character, an
oversized list: the whole `cross_repo` is dropped) nothing else changes and a `cross-repo:` line says that no
consumer was measured. A change without a changed module (only a spec or a document) reaches no consumer, and when
git fails the consumers are not asked: both are said.

### Order

`--order priority` decides which spec file runs first; it never decides which files run (heuristics order,
only proofs such as the [cache](CACHE.md) skip). The rank of a file:

1. it failed last time (`runs.jsonl`, the same memory as `--lf`/`--ff`),
2. it was changed itself (git: working tree against `HEAD`, untracked files),
3. it reaches a changed file through `require`, nearest first (distance 1: the spec requires the changed module),
4. it has not run for 7 days, or never (`order.json`),
5. the rest.

Inside a rank the file that took the least time on its last execution comes first, a file without a known duration
after those, then the discovery order. Everything it needs is optional: with no history, no git or no usable graph
(a git failure selects "everything" and carries no distance) the discovery order is kept and a `testing: note: order:`
line on stderr says what was missing. The Result-IR and every report stay in discovery order, whatever order the
files ran in, so the report does not depend on it. `--list` shows `order <rank>  <file>  (<reason>)` before the cases
of each file. Cost: one `git` round and the affected scan (the same analysis index `--changed` uses).

`order.json` (beside `runs.jsonl`, `stdpath("state")/testing/<project>/`) remembers when each file last ran and how
long it took; `last_green.json` remembers the last full green run (see [the verdict](OUTPUT-FORMATS.md#the-verdict)).
Both are bounded, read as untrusted input, written atomically, and a failure to read or write is a note.

**Parallel runs of one project.** The state files beside `runs.jsonl` (`runs.jsonl`, `order.json`, `timings.json`,
`durations.json`, `last_green.json`, and `keys.json`, the memory of which cache key gave which result) are read, changed
and written back whole, so two runs at the same time (a CI matrix
on one machine, `watch` next to a manual run) must not overwrite each other. Every update takes a short lock
(`<file>.lock`, created exclusively), reads the file AGAIN inside the lock and merges into what it finds: the entries
of both runs survive (for `keys.json` that is what keeps a key that gave `pass` in one run and `fail` in the other
visible as a flip), and `last_green.json` keeps the record of the run that was green later (a record dated more than ten
minutes ahead of the clock was written by a wrong clock and does not count as later). A run that cannot get the lock
within 3 s prints a note (`... is locked by another run: not updated`) and leaves the file alone; a state directory that
cannot be written at all is reported as it is (`cannot lock <file>: EACCES ...`) after a second (long enough for a lock
whose delete a virus scanner still holds up on a busy Windows machine), not after the full wait; the state is a convenience, never part of the verdict, so the exit code does not change. A lock older than 10 s was left by a run that
died and is taken over.

### Retry and flaky

```sh
testing . --retry-failed 2            # a red case runs again, at most twice
testing . --retry-failed 2 --allow-flaky
```

`--retry-failed <n>` (1 to 10) repeats **only the files that have a red case** (`fail` or `error`; a `timeout` and a
`crash` are not repeated, they already cost the whole limit and are verdicts about the process, and `xpass` is a
verdict about the expectation). A case that passes on a retry is **flaky**, and flaky is never green by itself:

* the case keeps its status `fail`, gets `flaky = true`, `retries = <the retry that passed>` and a note; the run is
  **red** (exit `1`, no sentinel);
* the end of the output lists them: `flaky: 1 case(s) failed and then passed on a retry: the run stays RED`;
* a case that fails on every retry is plainly red (`retries = n`, the line `retry: ... failed on all n retries as
  well`); a case that the output of a retry does not contain at all (the file stopped early, the case was renamed)
  did not run again: it stays red, the line says `missing from the output of a retry`, and it is never reported as
  "failed on all retries";
* a file with a flaky case is **never stored in the result cache** (the cache refuses a case with `retries > 0`, and
  the run reports the file as flaky to it): a flaky result is not a proof.

`--allow-flaky` (needs `--retry-failed`) is the explicit choice to count a case that passed on a retry as green: the
passing result replaces the red one (`status = pass`, `flaky = true`, `retries = k`, a note that holds the first
failure), the exit code is recounted (`--strict` still makes a skipped case red), and the list of flaky cases is
printed anyway, never silently. They are not cached either. It never turns a case that failed on every retry green.
A run that accepted a flaky case is **`green-partial`**, never `green`: the reason `n flaky case(s) accepted
(--allow-flaky)` is part of the verdict, there is no sentinel (the agent reporter says `PARTIAL`), and the run is not
recorded as the last green run. So `green` stays exactly the run that prints the sentinel. The same holds for
`--maxfail`: a stop that left files unrun keeps the verdict partial even when a retry turned the failure green.

The retry runs the whole file again (the driver of the first run: this editor or a child editor) and looks only at
the cases that were red; what the rest of the file did the first time stands. The `--maxfail` threshold does not apply
to the rerun: a case of the file that failed this time (and not before) must not stop it before the case it is there
for has run again (that case would be `missing from the output of a retry`, not found flaky). `--retry-failed` excludes `--list` and
`--watch` (exit `2`). A quarantine (a known flaky case that is set aside until a date) is not part of this flag.

### Worker pool

`--jobs n` (or `jobs` in `.testing.lua`) caps the child editors that run at once in an isolated run
(`--isolated file`/`case`, `script` files). The permits are a `lib.nvim.async.Semaphore` (`Semaphore:with`
releases them on every path), one supervisor loop polls the deadlines, and results are merged strictly in file
order: the IR, the printed output and the exit code are the same for `--jobs 1` and `--jobs 8`
(`TESTS/testing/pool_spec.lua` proves the order, and that never more than `n` children overlap). The default is
**1**; `--jobs auto` / `jobs = "auto"` is cores minus one. With `--pool-reuse` the children are warm pool members
(`--pool-size`) that are reset and verified between files. `--profile` reports how busy the pool was.

`--order slowest-first` (with `--jobs` of 2 or more and child editors) starts the children of the **longest files
first**, by the durations the runner remembers (`durations.json` beside the history, the file `--shard` reads;
`shard.durations` in `.testing.lua` names a file of the repository instead): a file of 10 s that starts last adds
10 s to the end of the run, one that starts first overlaps with the rest. A file without a remembered duration
starts after the weighted ones, in file order; without any duration the file order is kept and a note says so. Only
the **start** changes: the results are still merged in file order, so the IR, the printed output, `--maxfail` and
the exit code are the same as without it. It orders and never filters, and excludes `--shuffle`. With `--jobs 1`, or
without child editors, there is nothing to order and a note says so.

**Slow files.** Every complete run adds the duration of each file (not a cached one) to `timings.json` beside the
history: the last 9 runs per file, bounded, read as untrusted input, written atomically. A file that takes more than
three times the median of at least three earlier runs, and at least 100 ms more than that median, is a warning on
stderr (`testing: warning: slower than usual: TESTS/x_spec.lua took 4.2 s, 3.2x its median of 1.3 s over 9 run(s)`):
never a failure, the machine may be busy. The same files are in the result as `run.time_regressions` and in the agent
report as one line (`warning: n file(s) slower than usual (over 3x their median): ...`, see
[OUTPUT-FORMATS](OUTPUT-FORMATS.md)).

### Watch

`--watch` runs the specs once, then keeps running. After every change it waits for `watch.debounce_ms` (150) of
quiet and re-runs:

* the changed spec files;
* for a changed `.lua` file that is not a spec: the specs the affected-selection names
  (`testing.affected.select`, when that module exists), otherwise **every** spec, with a note: a library change
  never silently runs nothing;
* the files that failed in the last run, **first**.

```
watching TESTS, lua (fs events, debounce 150 ms). Ctrl-C quits.
watch: run 1 finished (exit 1, failing: TESTS/a_spec.lua). Waiting for changes (Ctrl-C quits).
watch: 1 change(s) (lua/x.lua) -> running 2 file(s)
watch: run 2: 612 ms from the first change to the result (quiet 151 ms, scan and plan 38 ms, run 423 ms)
watch: run 2 finished (exit 0). Waiting for changes (Ctrl-C quits).
```

The timing line of every re-run says where the time from the first change to the result went: `quiet` (the debounce,
and a wait for a run that was still going), `scan and plan` (the snapshot of the trees and the selection) and `run`
(the run with its report). The time the file system took to report the change is not in it;
`scripts/bench-watch.lua` measures from the write ([PERFORMANCE.md](PERFORMANCE.md)).

**Cooldown.** The debounce waits for quiet, so a person (or a tool) that saves every few hundred milliseconds never
gets a run. `watch.max_wait_ms` / `--watch-max-wait <ms>` (default `0` = off) caps the wait: once the first pending
change is that old, the run starts however fresh the last event is, and the next wait begins with the next change.
A value below the debounce is raised to it: the cooldown is the longest wait, never the shortest.
With `--events` the watcher also writes a `watch_change` event (the changed files) before every re-run.

**What a re-run keeps.** The editor, the loaded runner, the configuration and the discovery stay between runs. A
changed `.testing.lua` is loaded again (workspace trust and `--config` as at the start; `watch: .testing.lua changed:
reloaded, ...`): the next run uses it and discovers every spec again. What the watcher reads only when it starts stays
as it was, and is named when it changed (`roots`, `watch`, `deps`, `deps_optional`, `cache`, `snapshots`: restart it
to use them). A `.testing.lua` that does not load (a syntax error, an error it raises, an untrusted root) does not stop
the watcher: it says why and the next run keeps the configuration it had. With `--config` naming another file a change
of `.testing.lua` reloads nothing. The discovery (every spec file and its dialect) is
done again only when a file was added or removed, `.testing.lua`, a `harness.lua` or `TESTS/run.lua` changed, or a
changed file is named like a spec the discovery does not know; an edited spec is looked at again alone, and if its
dialect or harness changed, everything is discovered again ([PERFORMANCE.md](PERFORMANCE.md)).

The watched trees are the spec roots and `lua/`. Events come from `lib.nvim.fs.watch`; a change is decided by a
snapshot diff (path, mtime, size), so a burst of saves is one run with every changed file, and an event without a
content change runs nothing. If a watcher cannot be started (`ENOENT`, `ENOSPC` = inotify watches exhausted,
`EMFILE`) the watch **polls** every `watch.poll_ms` (1000) and says so; `--watch-poll` asks for that up front
(network drives, containers). On Linux libuv cannot watch a tree recursively, so there is one handle per
directory, refreshed after every run; when the file helper of filetree.nvim is installed (`lib.nvim.fs.helper`),
each root is one helper watch instead (`lib.nvim.fs.fast.watch`), which also leaves out what `.gitignore` names:
measured in WSL on a tree with an ignored `gen/` of 3 300 folders, 32 inotify watches instead of 3 333. On
Windows and macOS one recursive handle watches each root. Closing a
handle is asynchronous in libuv (Windows keeps the directory until it ran), so the watcher closes the handles
first and lets the loop turn once before it returns.

Ctrl-C ends the watch cleanly: the handles are closed, running children are killed with their process trees
(`testing.child.kill_all`, which covers warm pool members), and the **exit code is the one of the last completed
run** (`3` when none finished: Ctrl-C in the first run is an aborted run, never a green exit). A run Ctrl-C cut short
does not replace it. A file that changes during three runs in a row (a spec that writes a Lua file below a watched
root) is taken for a product of the run, not an edit: it is ignored from then on and the status line names it, so the
watcher does not re-trigger itself for ever (restart `--watch` to watch it again). In-process runs forget the modules
that were not loaded before the first run (except `testing*`, `lib.nvim*`, `lib.lua*`), so an edit to a plugin
module is seen by the next run; child editors start fresh anyway. `--watch` cannot be combined with `--list`,
`--shard` or `--profile`.

### Debug

`--debug[=<port>]` runs the selection under a debugger. It needs osv
([one-small-step-for-vimkind](https://github.com/jbyuki/one-small-step-for-vimkind)) on the runtimepath of the run,
usually through `--rtp=<osv dir>`; without it the run ends with exit 2 and says so. Then:

* the run goes into this process: `--isolated none`, one job, no warm pool, the result cache neither read nor written
  (a cached file would not run, its breakpoints would never be hit), and no timeout (the count hook of the timeout
  guard would replace the debugger's, and a case at a breakpoint must not time out);
* osv listens on `127.0.0.1` only, on `<port>` (1024 to 65535) or on a free port the system picks, and the run names it
  on stderr once it listens: `testing debug: listening on 127.0.0.1:<port>`;
* the run waits until a client has attached and finished its configuration (dap.nvim: adapter `nlua`, `request =
  "attach"`, that host and port), then runs; a breakpoint in a spec stops it there;
* when the run is over, osv tells the client (`terminated`, `exited`) and stops, so the debugger closes its session
  instead of finding the connection broken.

From the editor `:Testing debug` does all of it for the case under the cursor ([BINDINGS.md](BINDINGS.md)). osv has no
authentication: whichever local process connects first is the debugger, as with every local debug port. The port is
open only with `--debug`, only on the loopback address and only until the attach. The run takes no place in the queue
of heavy runs. `--debug` cannot be combined with `--watch`, `--shard`, `--list`, `--profile`, `--jobs` above 1 or an
`--isolated` other than `none`, and only `run` takes it.

### Profile

`--profile` costs a few clock reads and one pass over the cases; it never changes a verdict. The text report goes
to stderr; the same numbers are `run.profile` of the IR (`--json`), an additive field: `schema_version` stays 1.

* `phases`: milliseconds of `discovery`, `run` (everything between the end of discovery and the end of the run:
  selection, minit, the drivers), `report` (reporters, history, everything after) and `total`. `report` is in the
  text only: the IR was written before it ended. A phase nobody marked is absent, never zero.
* `files` / `cases`: the 50 slowest. A file's time is the sum of its cases unless the driver reports its wall time
  (`report.file_timings`: `wall_ms`, `spawn_ms`, `load_ms`, `run_ms`); `source` says which.
* `histogram`: cases per duration class (`<= 1, 5, 10, 50, 100, 500, 1000, 5000 ms`, then open).
* `spawn`: child editors started and what that cost, from the pool statistics and the per-file timings;
  `measured = false` when the driver reports neither.
* `pool`: jobs, members started, files that reused one, members discarded and the utilisation (busy time / jobs x
  run wall time; `approx` when the busy time is case time only, which leaves out the process overhead).

`--profile-jit` adds LuaJIT's sampling profiler (`jit.profile`, the engine of `jit.p`) around every case, in this
editor and in every child (the variable `TESTING_PROFILE_JIT=1`). It implies `--profile` and `--no-cache` (a cached case
has no samples). Each case of the IR then carries `jit`: `samples` (one per millisecond of Lua time), `interval_ms`,
`top` (the five source lines hit most, `path:line`, relative to the project) and `vm` (samples per VM state: `N`
compiled, `I` interpreted, `C` a C function, `G` the garbage collector, `J` the JIT compiler). The text report prints the
hottest lines under each of the slowest cases:

```
  slowest cases:
       206.9 ms  TESTS/hot_spec.lua::hot_spec.lua [pass]
                jit  95%  TESTS/hot_spec.lua:5
                jit   2%  <runner>/lua/testing/run/timeout.lua:98
                jit   2%  TESTS/hot_spec.lua:4
```

A line of the runner itself (here the count hook of the timeout guard) is part of what the case costs.

The profiler samples the Lua VM, not the clock: a case that waits (`vim.wait`, a child process, a timer) has few
samples or none, and says so (`jit: no samples`). Sampling costs a little time of its own, so take the case durations
of a plain `--profile` run as the reference. A spec that starts `jit.profile` itself replaces this one for the rest of
its case. `--profile-jit` cannot be combined with `--watch` or `--list`, like `--profile`.

## What a run does

1. Parse the arguments and load `<root>/.testing.lua` ([CONFIG.md](CONFIG.md)); warnings about its
   keys go to stderr.
2. Resolve the dependencies (all of them, so one run reports every missing one), then run the
   project's `minit` file (if it exists) in this editor, the way the old runners did.
3. Discover the specs below the spec roots (`TESTS/` by default), with no depth limit, in a
   deterministic order (byte-wise sorted path). A symlinked directory is reported and not entered; a
   spec in a legacy place (`docs/TESTS`, `tests`, `test`, `scripts`) is run and reported; a busted
   spec below `lua/` is reported, not run. A project without a single spec is exit code `2`.
4. Sniff the dialect of every file ([DIALECTS.md](DIALECTS.md)) and run it: the files that need
   isolation (`--isolated`, `.testing.lua` `isolated`: busted files by default, every `script`) each in
   a child editor of their own, the others in this editor, one process, like the old hand-written
   runners. The result is merged in file order, so it is the same for any `--jobs`.
5. Print the result, write the requested reports, record the run for `--lf`/`--ff`, exit
   ([EXIT-CODES.md](EXIT-CODES.md)).

The last line of a green run is the sentinel, and only the verdict `green` prints it: a **complete** run with no
skipped case, no `--maxfail` stop and no case that `--allow-flaky` accepted. A selection, `--maxfail` or a skip prints a distinct line instead ("partial run ...", "N
case(s) skipped ..."), so a script that greps for the sentinel cannot read a partial run as the
verdict. The same distinction is a line of every reporter, the **verdict** (`green`, `green-partial`, `red`, with
"n from cache, m ran, k skipped on purpose"), and `green` is exactly the run that prints the sentinel
([OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#the-verdict)); the exit codes do not change. With the `agent` reporter the
first line of the output is that verdict and no sentinel is printed.

If the project still has a `TESTS/run.lua` (the old runner of the fleet), its spec list sets the
order of those files (the line it prints is not taken over: use `--sentinel`). A spec listed there but
missing on disk is a failing case. The file is never executed. Without `run.lua` the order is the
discovery order (sorted by relative path): a project whose specs depend on the order of that list
needs it kept, or `isolated = "file"`; `testing migrate` warns when the list is not alphabetical.

Discovery compares directories by their real path, **case-folded on a case-insensitive file system**
(detected by a probe: the same directory under a swapped-case spelling is the same inode), so `TESTS/`
and `tests/` are one directory there (Windows, macOS, WSL `/mnt/*`) and a spec is never listed twice.
On a case-sensitive file system nothing is folded.

## Workstation

On the Tricentis workstation (`NVIM_MACHINE_ROLE=workstation`, trimmed, any case) an EDR watches what is built and
started. `testing.machine` is the one place that decides; the command line (`testing.cli`) and the editor
(`:Testing ci`, `:Testing ci repos`) ask it. Allowed there: `export`, `call`, `stats`, `callers`, `inventory`, `ci remote`, `ci overview`, `ci tag-check`,
`ci verify --json`, `ci hook` (install, remove, status, guard: they read git and write the hook file), `lint` without
`--fix`, and the help; `sheets run` and `sheets step` pass and run only manual
sheets there, decided once the sheets are loaded ([SHEETS.md](SHEETS.md)).

Two narrow runs are allowed there as well, one at a time (they share the lane of the quick checks), on Windows only:

- chosen spec files: `testing run . --file=<text>` (`scripts/test.sh --file <text>`), without `--watch` and `--debug`;
- `testing ci commit <rev> --quick` in the default profile: not with `--wsl`, `--range`, `--since`, `--repos-root` or
  `--profile`, and not for a pipeline without a suite step (a native app: all of its steps would run).

Both stop with exit `2` before a spec starts when more than half of the project's spec files (and more than 10) are
selected: a quick check widens to the whole suite by itself when a test helper or `.testing.lua` changed.

Everything else (a whole `run`, `fast`, `ci` with a run, `ci land`, `ci repos`, `migrate`, ...) is refused with exit
`2`, a message, and nothing started. A value that is neither `workstation` nor `default` is refused as a typo, for every command. `TESTING_ALLOW_WORKSTATION=1` lifts the refusal
where it is allowed on purpose (the same switch as `testing sheets run`).

A spec's child editor knows the role as well: from a spec the `pty` engine, `app-proc-watch`, a sheet with
`config = "user"` (a skip with the reason) and a run from the editor stay away too. Only a command line that a spec
starts itself, `scripts/testing.lua` on a fixture project, is not judged by it.

The pre-push hook (`testing ci hook install`) belongs in the checkouts there too: on the workstation it runs only the
land guard (a direct push of `main` in a land repository is refused, [CI.md](CI.md)) and then lets the push go out,
since no check may run there; the hosted CI checks it. Without the hook a push from there lands on `main` unchecked.

`testing export` writes the same folder as on the private machine; without local runs only the CI state is in it and
`local` is `null`. `ci remote` takes only `$TESTING_GITHUB_TOKEN` there, a fine-grained read-only token (Actions and
Metadata read): `gh auth token` (the account's broad login) and `GITHUB_TOKEN` are not tried, and the token appears in
no output or document.

## Environment

| Variable | Effect |
| --- | --- |
| `$LIB_NVIM_DIR` | Explicit location of lib.nvim; if set but invalid the run fails (exit `3`). Every dependency has a `$<NAME>_DIR` ([CONFIG.md](CONFIG.md#dependencies)). |
| `TESTING_SHOW_OUTPUT=1` | Show what spec files print (child editors) as it arrives, for every file. Without it the output of green files is set aside and the output of red files is printed after the run. |
| `TESTING_DEBUG=1` | Tracebacks for internal errors. |
| `CI` | Set and not `false`/`0`: every root is trusted (workspace trust, [CONFIG.md](CONFIG.md#workspace-trust)). |
| `TESTING_TRUST=1` | Every root is trusted: for a launcher that is the project's own code (this repository's `scripts/test.sh` sets it). |
| `TESTING_TRUST_ROOTS` | Your own directories, a list like `PATH` (`;` on Windows, `:` elsewhere; absolute entries only): every root below one of them is trusted. |
| `TESTING_REPORTER=<name>` | The stdout reporter when `--reporter` is not given (an unknown name is exit `2`). |
| `TESTING_AGENT=1\|0` | `1` selects the `agent` reporter, `0` switches the detection below off. |
| `CLAUDECODE=1`, `AI_AGENT=<name>` | A coding agent runs this: the `agent` reporter is selected when nothing else chose one. Both variables were **observed** in a Claude Code session (2026-10-07), no vendor page promises them; the list lives in `testing.report.agent.AGENT_ENV` and an agent that is not on it sets `TESTING_AGENT=1`. Only `scripts/testing.lua` reads these variables and hands them down: the library itself never looks at the environment, so a spec that calls `testing.cli.main` is not switched by where it runs. |
| `NO_COLOR`, `FORCE_COLOR`, `CLICOLOR_FORCE` | Colour of the terminal reporter. |
| `GITHUB_STEP_SUMMARY` | Target of the step summary of `--github`. |
| `TESTING_QUEUE=off`, `TESTING_QUEUE_SLOTS=<n>`, `TESTING_QUEUE_FILE` | The queue of heavy runs: off, how many at once (default 1), another lock file ([CI.md](CI.md#one-heavy-run-at-a-time-the-queue)). |
| `TESTING_METRICS=off`, `TESTING_METRICS_FILE` | The metrics line of each heavy run (`testing stats`): off, another file ([CI.md](CI.md#metrics-what-the-runs-cost)). |
| `TESTING_EXPORT_DIR`, `TESTING_EXPORT_REPOS_ROOT` | After `ci commit` without `--quick` or `--recall`, after `ci land` and after a plain run of the whole suite (`scripts/test.sh`, `testing fast`; not after a selected run such as `--file` or `--filter`): write the export folder there, of the fleet below `TESTING_EXPORT_REPOS_ROOT` (else `REPOS_DIR`, else the folder above the repository); never under `CI`, never changes the run's exit code ([OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#the-export-folder-testing-export---out)). |
