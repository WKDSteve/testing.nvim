# Performance

What a run costs, how it is measured, and what the budgets of the concept (D.7) say against what this
machine does. The numbers are measurements, not promises: where a budget is missed it says so, and the
target is not adjusted to fit.

## Method

* **Harness** (`lua/testing/budget/harness.lua`): `vim.uv.hrtime` only, no dependency. A full garbage collection
  (so that no case pays for the one before it), one untimed warm-up call, then N timed calls (5; 3 for a case that
  starts a process; a very short case sets more: `history_append` 51; `--runs` changes it). The **median** is the
  number that counts: it ignores one antivirus scan or one GC pause. Minimum and maximum are stored so that a
  noisy run is visible. A sample is wall time, what a user waits for.
* **Check** (`testing budget`): a case fails when `median > baseline x factor` **and** `median - baseline > 1 ms`.
  `factor` is `budget.factor` (default 2.0). The 1 ms slack keeps a 0.3 ms case from failing at 0.7 ms: below a
  millisecond the clock, the GC and the scheduler decide. Exit code `1` on a regression, `2` without a baseline,
  `3` when a case cannot be measured.
* **Baseline**: `TESTS/bench/baseline.json`, written by `testing budget --update`, with the machine, the date and
  the method. It is only comparable to measurements of the **same machine**; the check says so when the CPU or
  the OS differs. Run it as a manual or nightly job, never as a blocking merge check (runner load makes it flaky
  by nature).

```sh
T="nvim -n -i NONE --headless -u NONE -l scripts/testing.lua"
$T budget .                  # check against TESTS/bench/baseline.json
$T budget . --update         # measure again and rewrite the baseline
$T budget . --filter child   # only the child editor cases
```

(`scripts/test.sh` cannot run it: it puts the root first, and a subcommand has to be the first argument.)

**Nightly job** (`.github/workflows/bench.yml`, also `workflow_dispatch`, never a merge check). The committed baseline
is the author's machine, so the job does not use it: it measures, takes the **median of the medians of the baselines
of the last 5 green runs** of the same runner type as the reference (`scripts/bench-median.lua`,
`testing.budget.median_baseline`) and checks against that. One slow night does not become the reference and a slow
drift does not move it at once. A regression turns the job red and shows the table in the step summary; no issue is
opened. Only a green run uploads its baseline (`bench-baseline-<os>`, 30 days), so a red night never lowers the bar.
The first run has no reference and only records one. A case the reference does not know yet (new or renamed) is checked with `--allow-new`, otherwise the job could never turn green again to teach the reference the case.

## The cases

| Case | What is timed |
| --- | --- |
| `doctor_startup` | `nvim -l scripts/testing.lua doctor` as a process: editor start to exit |
| `discover_100` | `testing.discover` over 100 spec files in 10 directories |
| `ir_encode_10k` | `testing.core.result.encode` of an IR with 10 000 cases |
| `history_append` | `testing.history.record` into a history that already holds 20 runs of 1 000 cases; the state directory is on `/dev/shm` on Linux, so the disk is not timed |
| `cache_hash_500` | read and `vim.fn.sha256` of 500 files of 2 KB: the work of a cache key, **without** the cache module's stat pre-check (which exists to avoid exactly this) |
| `child_spawn_cold` | `testing.rpc.spawn`: a new embedded editor to its first answer (the kill is not timed) |
| `child_kill` | `child.kill()`: ending an embedded editor with its whole process tree |
| `child_spawn_warm` | one call into an editor that is already running: what a pooled file saves compared with `child_spawn_cold` |

`child_spawn_cold` cannot be OS-cold: after the first start the executable and its libraries are in the file
cache. It is the cost of a start with a warm file cache **including** whatever the platform adds to every
process start (on Windows the antivirus scan).

## Measured on this machine

12th Gen Intel(R) Core(TM) i5-12400F, 12 threads, 48 GB, Windows_NT 10.0.26200 (x86_64), Neovim 0.12.2. Date of the measurement: 2026-10-06.

Baseline of `2026-10-06` (median of 9 runs after one warm-up; `TESTS/bench/baseline.json`):

| Case | Median | Min | Max |
| --- | ---: | ---: | ---: |
| `doctor_startup` | 105.3 ms | 100.2 ms | 130.9 ms |
| `discover_100` | 42.6 ms | 36.7 ms | 47.0 ms |
| `ir_encode_10k` | 174.7 ms | 162.9 ms | 188.8 ms |
| `history_append` | 8.11 ms | 3.60 ms | 11.1 ms |
| `cache_hash_500` | 24.4 ms | 23.5 ms | 28.1 ms |
| `cache_key_100` | 71.1 ms | 70.2 ms | 153.4 ms |
| `child_spawn_cold` | 121.7 ms | 117.8 ms | 135.1 ms |
| `child_kill` | 1.74 s | 1.64 s | 1.77 s |
| `child_spawn_warm` | 0.12 ms | 0.10 ms | 0.20 ms |

`cache_key_100` was added later (median of 5 runs, the review of the cache key). See finding 5 for the conditions of this measurement. The baseline file is the machine-readable form of this table.

Re-measured 2026-11-02 (`testing budget .`, same machine, 13 s): all nine cases inside the limit (factor 0.38 to 1.26; `cache_key_100` 89 ms, `ir_encode_10k` 214 ms, `cache_hash_500` 29 ms, `child_kill` 0.67 s). The limit is baseline x 2 and 1 ms, so a slowdown of 25 % to 99 % is not red; a tighter factor would trip on runner load. The baseline stays as it is (no silent adjustment).

## The D.7 budgets

| Run | Target (D.7) | Measured here | Verdict |
| --- | --- | --- | --- |
| lib.nvim, in-process | < 3 s | 137.6 s (87 files; CPU shared with other runs) | **missed** |
| lib.nvim, `--isolated file --jobs 8` | < 15 s | 39.7 s (same machine state) | **missed** |
| incremental (`--changed`, `--cached`) after one spec file changed | < 1 s median | lib.nvim, one spec edited: 1.14 - 1.52 s median (1 of 87 selected). The fixed parts (editor, discovery, git, key) are about 0.9 s here: see "Incremental run". `--watch` (2026-12-07, busy machine): 3.6 s median from the write to the result, 2.0 s since the watcher keeps its discovery (under load, see "The watcher keeps its discovery") | **missed** (by 0.15 - 0.5 s) |
| incremental after one module change | < 1 s median | `--changed` after a change of `core/result.lua`: 86 of 118 files (what depends on it), 193 s; lib.nvim, a leaf module: 62 of 87 files, 67 - 83 s | the selection is a safe superset; the budget is not reachable (see "Incremental run") |
| conformance suite per plugin | median <= 3 s over the fleet (was < 2 s each) | `testing conformance`, wall clock with the editor start, warm file cache, 2026-10-31 on a shared Windows machine (CPU 30 - 40 % from other runs), after K1 kept going past a module that ends the editor and took 200 modules per editor (fc61256): 42 plugins, median 2.4 s; 13 under 2 s, 18 at 2 - 3 s, 11 above (docmap 5.5 s, sandbox 6.6 s); lib.nvim (405 modules) 4.0 - 4.8 s. Even plugins with 17 - 35 modules take 1.5 - 1.7 s: the floor is the fresh child editors a run starts (K1, probe and setup, health, load time; 150 - 250 ms each on Windows), not the checks. The budget became a fleet median because a per-plugin 2 s needs fewer child sessions (merging them) | met (median) |
| one Tier-1 feature test in the warm pool | 50 - 200 ms | 106 ms per trivial file at `--jobs 1`, 249 ms at `--jobs 4` (finding 3) | met at `--jobs 1`, **missed at `--jobs 4`** |
| fleet, 35 plugins x 30 features | 2 - 3 min | needs M6 | open |

The lib.nvim numbers are single runs of the whole suite (`cd lib.nvim && testing .` and `testing . --isolated
file --jobs 8`), 87 spec files. One spec fails and one errors in both modes on this machine (the same counts in
both; they are lib.nvim's, not part of this measurement). The time is
dominated by a handful of files that spawn `git` or `curl`: `git_sync_spec.lua` 16.6 s, `git_status_spec.lua`
11.5 s, `git_show_spec.lua` 9.1 s, `curl_spec.lua` 7.5 s, `git_spec.lua` 6.8 s of the in-process run, which is
more than the whole 3 s budget five times over. On Windows every process start pays the antivirus scan, and
those specs start many. So the budget is not missable by the runner: it is **not reachable on this
machine** without changing what those specs do (fewer, bigger git fixtures, or a fake `git` for the parts that
do not test git). That is a finding for the budget task, not an adjustment of the number. The parallel run is
3.5 times faster than the serial one and still 2.6 times over its budget, for the same reason.

## Cache and affected selection

Windows 11, 12 threads, Neovim 0.12.2, 2026-10-06. Every number is one run of the named command, wall clock including
the editor start; "cold" is an empty cache directory, "warm" the second run. These numbers replace the ones that were
measured before the review of the cache key: that key missed hidden inputs (a module that reads a file, a path outside
the project, the spec files a lint spec reads, a changed mtime that was set back) and its hit rates were too good to
be true. The key is stricter now, and the table says what that costs.

| Suite | Files | `--no-cache` | `--cached`, cold | `--cached`, warm | Files from the cache |
| --- | ---: | ---: | ---: | ---: | ---: |
| markdown.nvim | 47 | 18.0 s | 23.7 s (+32 %) | 12.3 s (-32 %) | 27 |
| ui.nvim | 65 | 40.0 s | 42.1 s (+5 %) | 28.1 s (-30 %) | 29 |
| sandbox.nvim | 38 | 23.7 s | 28.2 s (+19 %) | 19.8 s (-16 %) | 16 |
| images.nvim | 35 | 10.5 s | 12.8 s (+22 %) | 10.4 s (-1 %) | 3 |
| casedesk.nvim | 95 | 81.6 s | 115.1 s (+41 %, two files flaked) | 82.9 s (+2 %) | 7 |
| lib.nvim | 87 | 110.0 s | 111.2 s (+1 %) | 101.0 s (-8 %) | 10 |

lib.nvim run through `testing . --first-run --rtp <runtime-analysis.nvim>` (the way CI runs it): 87 of 87 pass in 129 s.

What this says, plainly:

* The cache pays where a suite is made of many small, pure specs: markdown.nvim and ui.nvim are a third faster warm.
  Where most files are kept out of it, it does not, and `testing run --cached` prints the reason per file (`not
  cacheable: ...`), so the list of what to change is in the output. images.nvim: 23 of 35 files name an ImageMagick
  install path outside the project that exists on this machine (a spec that reads the installed tools); casedesk.nvim:
  64 of 95 files name `C:/repos`, a place that exists here; lib.nvim: 30 files run in this editor and a project module
  reads the environment by a computed name.
* Cold costs more than it did: the key now follows every project module a spec loads (files it reads, the data next to
  it, the environment it reads) and takes the whole project into the key for a spec that loads code by `:runtime`. The
  cold overhead is the first hashing of the closure; the stat pre-check (size, mtime, ctime, inode) makes every later
  key cheap.
* Keys: `testing.cache.key` of 100 spec files whose closures hold 8 modules each takes about 70 ms with a warm index
  (`testing budget`, case `cache_key_100`); the closure of lib.nvim's 87 specs takes 230 ms warm. Within one run a file
  is hashed, analysed and stat-ed once, instead of once per spec (the review measured 110 - 160 ms per spec and 8.3 s for
  118 specs before). The Neovim part of the key (version, API level, OS, architecture) is made once per process: it
  cost about 1.8 ms per key (`vim.version()` and `vim.fn.api_info()`), which the budget case does not show because it
  fixes `ctx.nvim` (measured with the real version, 100 specs with a closure of one module each, warm index, best of
  5, Windows 11, Neovim 0.12.2, 2026-10-07: 218 ms before, 41 ms after). The digests of the runtime directories of the
  project root (`ftplugin/`, `queries/`, ...) are made once per run, like every other directory digest.
* A file made to keep the scanner busy costs what any other file costs. The header directives (`-- @cache ...`,
  `-- @cache-allow`, `-- @cache-env`, `-- @cache-inputs`, `-- @require-wrapper`) used to be read with `(.-)%s*$`, which is
  quadratic in the blanks of a line (a directive and 40 000 blanks took 2.6 s for all five, 100 000 took 22 s for one;
  at the size the hash index allows, hours, with no spec run). They read the rest of the line now (linear), and a header
  line is read up to 16384 bytes. The same shape is gone from the regex fallback of the spec discovery and from the CI
  migration (`TESTS/testing/scan_hostile_line_spec.lua`: 60 000 blanks, a quarter of a second as the limit, about a
  millisecond measured).
* Redaction is linear in the length of a token. The patterns of `core/ledger.lua` (`name: value`, `name=value`, URL
  user info) and of `core/result.lua` (e-mail shapes, `Users/<name>`) used to be re-scanned from every position of a long
  run without a separator (quadratic: 20 000 hex digits in one argument took 17 s per pass, and a spawn goes through
  several passes). Each starts at a frontier or at a literal now (`TESTS/testing/guard_ledger_argv_spec.lua`,
  `TESTS/testing/core_result_redact_spec.lua`: 60 000 bytes, a second and a half as the limit, tens of milliseconds
  measured). The e-mail scan is driven by the `@` itself (one plain find per address, the local part is the run in front
  of it, the domain the text behind it), and the redaction and the validator share it. A pattern with a frontier in
  front of the local part could not read an address that begins inside the run the last one ended in
  (`a@b.com1c@d.org1e@f.org`), and the passes that were added for that stopped after a few neighbours.
  The shapes in the specs include what the first version of the fix left out: runs of separators (a prefix
  that is itself a separator is read again from every position of the run: 30 000 slashes took 8 s), the e-mail pattern
  of the **validator** (`inproc.sanitize` runs it after every redaction over every free-text field, so a 40 KB token in
  a message cost about 9 s per field), the JWT rule of the ledger (`eyJeyJ...` without dots: 60 000 bytes took 7 s; the
  scan goes on behind the run that failed instead of trying every `eyJ` of it), and the roots of a lowercase `users`.
  The rules of a profile path run only on a text that holds a `Users/` segment in some spelling, so the separator shapes
  end in one (a match, a nameless one, and one inside a word that lets the text through while no rule matches): a run
  of slashes without it never reached them.
  The path matchers of the ledger redactor (one `fs_realpath` per root) are built once per redactor, not for every text.
* The migration of an init script reads a long run of blanks once, too: the end of the code of a line is found from the
  last character that is no blank (`%s*%-%-.*$` and `%s+$` were quadratic, 30 000 blanks took 7 s), and the names a
  `local` statement introduces are read one by one (`local%s+([%a_][%w_%s,]-)%s*=[^=]` tried every length of the list
  against the blanks behind it, 4 s), `TESTS/testing/scan_hostile_line_spec.lua`.
* A hit rate counts only what is sound. The earlier version of this section reported 41 - 83 % on four of these
  suites; stale passes found in the review (a module that reads a file next to it, a `package.path` that points outside
  the spec root, `:runtime`, a path above the project, an mtime put back with `touch -r`, a lint spec that reads the
  other specs) were in that number.

The affected selection, on the last 20 commits of two repositories (the checkout of each commit, `--affected --list`
with the built-in heuristic, no module graph):

| Repository | Specs | Selected, mean | Everything | Nothing | Why everything |
| --- | ---: | ---: | ---: | ---: | --- |
| lib.nvim | 87 | 60 (70 %), 61 - 63 for a change of one leaf module, 2 for a commit that only touched two specs | 1 of 20 | 0 | one commit whose five changed files reach every spec |
| docmap.nvim | 107 | 67 (64 %) | 9 of 20 | 7 of 20 (only CI files changed) | `standalone/*.lua` and `scripts/*.lua` are not a module, a spec or a document: 7 commits; two commits whose 14 changed files reach every spec |

The selection is a superset, never a subset: a change of a document selects the specs that name it (before: everything),
a module that lists directories or loads files selects the specs that require it, a helper below a spec directory
selects every spec below the topmost directory that holds specs. The price is precision: a one-line change of a leaf
module of lib.nvim selects 61 of 87 specs, because lib.nvim loads its modules by computed names and a computed
`require` is an edge to every module below the prefix. An imprecise selection is the safe error.

### Incremental run: the D.7 budget "under 1 s median" (measured 2026-10-07)

Protocol (`scripts/bench-incremental.sh`, a manual tool, never a CI step): a copy of lib.nvim (87 spec files, 300
modules) with a throwaway cache; one untimed run builds the indexes; then per timed run one new comment line is appended
to one file, `testing . --first-run --changed --cached` is timed (wall clock, editor start included) and the file is
restored; median of 5 - 7 runs, run twice.

| One file edited | Selected | Median | Min - max |
| --- | ---: | ---: | ---: |
| `TESTS/which_key_spec.lua` (a spec that runs 0.2 s) | 1 of 87 | 1.14 s | 1.06 - 2.2 s |
| `TESTS/cache_spec.lua` (a spec that runs 0.56 s) | 1 of 87 | 1.26 / 1.30 s | 1.23 - 2.4 s |
| `TESTS/async_spec.lua` | 1 of 87 | 1.52 s | 1.51 - 1.56 s |
| `lua/lib/lua/numeral/roman.lua` (a leaf module), `--changed` | 62 of 87 | 67.5 s (one run) | |
| the same, `--affected` (HEAD~1) | 62 of 87 | 80.1 s / 83.0 s | |

**The budget is missed, and the cause is not one slow step.** Where the 1.26 s of the `cache_spec.lua` case go: editor start
0.15 s, discovery of 87 spec files 0.23 s, the selection (git and the `require` scan with a warm index) 0.13 s, the key
of the selected spec 0.38 s, the spec itself 0.56 s. Even with an empty spec the sum of the fixed parts is about 0.9 s
on this machine (Windows: every `git` is a process start, and so is the editor). Before the git commands of the
selection ran at once (`testing.affected.git.run_parallel`: five process starts, one wait) the same case took
1.47 s. What is left to win is small: the key of one spec (0.38 s: a closure of its modules, hashed with a warm
index), and the discovery that reads every spec header.

For a **module** change the budget is out of reach by a factor of 60 - 80, and the reasons are in the selection and the
cache, not in the runner:

* 62 of 87 specs are selected for *any* module of lib.nvim, even a leaf like `lib.lua.numeral.roman`. The earlier
  reading of this table blamed `lib.lua.lazy` (a computed `require` is an edge to every module) and estimated 46 of 87
  without it. **That estimate does not hold today** (re-measured 2026-10-07, see "The require wrapper" below): the
  reasons of the 62 are, counted per spec, 30 specs that reach a module which lists directories in its own
  surroundings (`lib.nvim.bindings.autocmd.docs`: any change reaches it), 15 specs that list directories or load files
  themselves, 8 that reach the parent module `lib` (a package whose `init` does `require(require("lib.config").strategy_module())`),
  6 that start a process, 2 that name the changed file, and 1 with a computed `require`.
* Only 10 of the 87 files can be cached (30 files: a module reads the environment by a computed name; 28 read the
  clock; 9 start a process), so a selected file runs again even when its key matches.

**The require wrapper (M5 lever, implemented, measured, no gain on lib.nvim).** `testing.affected.wrapped` reads the
call sites of a module that declares `-- @require-wrapper require module fn` (see [CACHE.md](CACHE.md#affected-selection)):
`lazy.require("lib.x")` with a literal is an edge to `lib.x`, the wrapper is no longer a dependency on everything, and a
file that uses the wrapper in any way the scanner cannot follow stays a dependency on everything. It is sound by
construction (the spec `affected_wrapped_spec.lua` has the uses that must stay "everything": passed on, computed or
concatenated name, undeclared member, `pcall(require, ...)`, alias bound twice, a prefix that matches the wrapper) and
costs nothing where no module declares it. On a copy of lib.nvim with the declaration added to `lib.lua.lazy`
(one comment line): `--changed --list` after a change of `lua/lib/lua/numeral/roman.lua` still selects **62 of 87**, before
and after. Switching every computed-`require` module of lib.nvim off in an experiment (`lib`, `lib.health`,
`lib.nvim.require`, `lib.strategies.*`, ...) also leaves 62: the dynamic modules are not what holds the selection.
What holds it are the four reasons above, none of which a wrapper declaration touches. The result: the lever is
in, the budget for a module change is not closer. `scripts/bench-incremental.sh` on that copy (`lua/lib/lua/numeral/roman.lua`, `--changed --cached`, 3 runs, whole suite
of the 62 files, the machine busy with other work during the run): 92.9 - 94.1 s, median 93.9 s (exit 1: the lib.nvim
specs that fail on this machine), against 67.5 - 83.0 s measured before on a quiet machine: the same 62 files, so the
difference is load, not the change. The spec edit (`TESTS/cache_spec.lua`, 5 runs, same busy machine): 2.0 - 2.3 s
median 2.05 s (first run 5.3 s), 1 of 87 selected; the 1.26 s above were measured on a quiet machine. The next levers are the ones in the list (a module that lists
directories in its own surroundings seeds every change; a package whose `init` computes its exports makes its parent a
seed of every child), and each of them needs the same test as this one: a proof that nothing is dropped.

So on lib.nvim the incremental loop is "about 1.3 s after editing a spec" and "one to two minutes after editing a
module". The budget stays missed; it is not adjusted.

### Incremental run in a long-lived process: `--watch` (measured 2026-12-07)

A watcher keeps the editor running, so the start of the editor and the loading of the runner are paid once. Every
re-run prints where its time went (`watch: run <n>: <total> ms from the first change to the result (quiet, scan and
plan, run)`, [CLI.md](CLI.md#watch)), and `scripts/bench-watch.lua` (a manual tool, never a CI step) measures from the
write of the file to the result line: it starts `testing <project> --watch <options>`, waits for the first run, then
alternately appends a comment line to the file and puts it back, and prints each change and the medians.

On a copy of lib.nvim (289 spec files today), `TESTS/cache_spec.lua`, 7 changes, `TESTING_PRIORITY=normal`, the
first run limited to that file (a path argument), Windows 11, the machine **not quiet** (CPU 88 - 99 % from four other
sessions' suites):

| Measured | Median | Range |
| --- | --- | --- |
| `--watch`: write to result | 3.60 s | 2.81 - 4.25 s |
| of which: quiet (the 150 ms debounce, plus the events of one save) | 0.18 s | 0.16 - 0.30 s |
| of which: scan and plan (snapshot diff of `TESTS` and `lua`, selection) | 0.15 s | 0.12 - 0.32 s |
| of which: run | 3.09 s | 2.33 - 3.53 s |
| the same spec, one process per run (`--file`, `--profile`, no export), 3 runs | 2.2 - 3.0 s wall | discovery 0.90 - 1.09 s, run 0.82 - 1.38 s, report 0.04 - 0.38 s |
| `scripts/bench-incremental.sh` (`--changed --cached`), 5 runs, export armed | 36.9 s | 27.6 - 51.3 s |

What this says:

- **On a busy machine nothing is near 1 s**, and the watcher saves less than its editor start: a re-run in the watcher
  is a whole `testing run` (configuration, discovery of 289 files, the run, the report), only without the process.
  Discovery alone is about 0.9 s per cycle on lib.nvim; it was computed again although the snapshot diff of the cycle
  already knows whether a file was added or removed. Since then the watcher keeps it (next section).
- **The export after a run** (`TESTING_EXPORT_DIR`, `testing.export.auto`) is armed on this machine and writes the
  export of the whole fleet (54 repositories) after **every** command-line run, a `--file` run of one spec included:
  that took 27 - 55 s here, so a one-process incremental run costs ten times its own work. The watcher does not pay it.
  Since 2026-12-13 a selected run (`--file`, `--filter`, ...) writes no export at all; only a whole run does.
  Since 2026-12-24 a whole run exports only its own repository: 1.1 s instead of 30.6 s (54 repositories, the machine
  busy with other runs). The export of all of them went from 30.6 s to 11.6 s: 39 % of it was a pattern search per
  environment variable over every state file (`core.result`, now a plain search first), 28 % were 108 `git reflog`
  processes (`stats.push_entries`, now the reflog file).
  When the folder did not fit, such a run still exported all of them, and on a full machine (every git question ran into
  its limit, each repository was asked twice) that took over 13 minutes after the verdict. Since then only `ci land` and
  `testing export` write the whole fleet.
- The numbers of a quiet machine (1.14 - 1.52 s above) are the ones to compare a change with; measure again with the
  same protocol when the machine is quiet.

### The watcher keeps its discovery (measured 2026-12-07)

The watcher now keeps the discovery between its cycles (`testing.run.watch.discovery_memo`): a cycle discovers every
spec again only when a path was added or removed, `.testing.lua`, a `harness.lua` or `TESTS/run.lua` changed, or a
changed file is named like a spec the discovery does not know. An edited spec is looked at again alone (if its dialect
or its harness changed, everything is discovered again); a changed module costs no discovery at all. The configuration
was already read once, when the watcher starts (a changed `.testing.lua` is reported: restart the watcher).

Where the discovery went on lib.nvim (289 spec files, warm file cache, CPU 100 % from other sessions): 0.88 s per
discovery, of which 0.48 s is reading the dialect of every file (sniffing), 0.04 s finding project harnesses, the rest
walking and reading the files.

Same protocol as above (`scripts/bench-watch.lua`, copy of lib.nvim, `TESTS/cache_spec.lua`, 7 changes, first run
limited to that file, `TESTING_PRIORITY=normal`, Windows 11), **under load**: CPU 80 - 100 % from other sessions'
suites, so both sides were measured directly one after the other, twice, alternating (before, after, before, after):

| Measured (median of 7) | Before (`testing.nvim@7f02e13` code) | After |
| --- | --- | --- |
| `--watch`: write to result | 3.45 s, 3.53 s | 1.95 s, 2.00 s |
| of which: run | 2.97 s, 2.94 s | 1.33 s, 1.42 s |
| of which: quiet, scan and plan | 0.35 s, 0.33 s | 0.34 s, 0.33 s |

The run of one spec in the watcher lost its discovery (about 1.5 s under this load): the median from the write to the
result dropped by 43 %. Still not under 1 s on a busy machine; what is left is the run itself (the spec, the report,
the history) and the debounce. The quiet-machine number is still to be measured with the same protocol.

## Why `--jobs` can change nothing

`--jobs n` caps the **child editors** that run at once. A run that is not isolated (`isolated = "none"`, and `"auto"`
runs every dialect except busted that way) runs all files one after the other in the one editor: `--jobs 6` then
changes nothing, which is what the suite of this repository showed (2026-10-29, Windows, 12 cores, 187 files):

| Configuration | Wall time of the suite |
| --- | --- |
| `isolated = "auto"` (one editor, one file after the other), any `--jobs` | 480 to 487 s |
| `--isolated file --jobs 6` | 120 s (two spec files were red, both fixed) |
| `isolated = "file"`, `jobs = 4` in `.testing.lua` | 146 s |

A child editor that does nothing costs about 0.2 s here (24 empty files: 4.7 s with `--jobs 1`, 2.1 s with `--jobs 4`),
so the time of the suite is the specs themselves (many start editors of their own), not the starting of the children.
The sum of the per-file times is 423 s, the longest file 30 s. A project whose specs are in one editor and slow
should try `isolated = "file"` with `jobs`; what a spec leaves behind no longer reaches the next file, and a spec that
needs state of an earlier one shows up at once.

## The worker pool

What the task text asks of `--jobs`, checked against the code and the specs:

| Statement | Status |
| --- | --- |
| permits are a `lib.nvim.async.Semaphore` | yes: `testing.run.isolated` makes `async.Semaphore.new(o.jobs)` and runs every child inside `Semaphore:with`, which releases on every path; a lib.nvim without `Semaphore:with` is refused with a message that names the stale copy |
| never more than `n` children at once | yes: `pool_spec.lua` measures the peak overlap (`jobs = 1`: 1, `jobs = 3`: at most 3) |
| deterministic order | yes: results are merged strictly in file order, so the IR, the printed output and the exit code are the same for any `--jobs` (`pool_spec.lua`: the last file finishes first and is still merged last) |
| a failing child does not stop the others; `--maxfail` kills the running ones and drops their results | yes (`pool_spec.lua`) |
| warm members that are reset and verified (`--pool-reuse`) | yes, M2 |
| `--shard i/n` for CI matrices | **added**: `testing.run.shard`, see [CLI.md](CLI.md#sharding) |
| default `--jobs` = cores minus one (D.7, task text) | **not the default**: the default stays 1, because changing it changes the behaviour of every run. What was missing was a way to ask for it: `--jobs auto` / `jobs = "auto"` is cores minus one. Making it the default is a decision for the author |
| utilisation of the pool is visible | **added**: `--profile` (`pool.utilisation`, exact when the driver reports per-file wall time, otherwise marked approximate) |

Not done, and said so: the drivers do not yet report per-file `spawn_ms` / `load_ms` / `run_ms`
(`report.file_timings`); `--profile` uses them when they are there and falls back to the sum of the case
times, which leaves out the process overhead. `--durations` and the durations of the history (`durations.json`)
exist; LuaJIT's sampler per case is `--profile-jit` ([CLI.md](CLI.md#profile)).

## Findings

1. **Ending a child editor is the most expensive thing the runner does to a process**: `child_kill` is 1.7 s
   per editor on Windows, 14 times a start (`child_spawn_cold`, 0.12 s) and 15 000 times a call into a running one
   (`child_spawn_warm`, 0.12 ms). The tree kill first asks the process table (a PowerShell start) for the
   descendants and then runs `taskkill /T /F`. A warm pool pays it once per member at shutdown and once per member
   that is discarded; a run with several timeouts pays it per timeout. The numbers belong to
   `testing.child.kill_tree`; a task for its owner: ask for the descendants with something cheaper than a
   PowerShell start (or only when the root kill leaves something behind). **Done 2026-11-10**: the tree is taken
   without a process start where `testing.child.winproc` loads (see the end of this file). What came after `/T` is gone since: a
   `taskkill` start for every descendant of the snapshot (a second each, one after the other, even when `/T` had ended
   it) became a check whether the process still exists and, for a survivor only, one call for all of them (measured
   on a loaded Windows 11 machine, a child with one helper: 5.0 - 5.4 s before, 3.2 s after).
2. **The two lib.nvim budgets are not reachable on this machine** (table above), because five spec files that
   start `git` and `curl` take more time than the whole budget. Either the budget is adjusted for Windows, or
   those specs change (fewer larger git fixtures, a fake `git` where git is not the subject). Not adjusted here.
3. **The warm pool is slower than a child per file when files are small and `--jobs` is more than 1.** 30 trivial
   spec files (`return function(H) H.ok(true, 'x') end`), whole run including the editor that runs the runner,
   median of 5:

   | Mode | Wall time | Per file |
   | --- | ---: | ---: |
   | in this editor (`--isolated none`) | 0.43 s | 14 ms |
   | a child per file, `--jobs 1` | 4.64 s | 155 ms |
   | warm pool, `--jobs 1` | 3.17 s | 106 ms |
   | a child per file, `--jobs 4` | 1.72 s | 57 ms |
   | warm pool, `--jobs 4` | 7.48 s | 249 ms |

   The pool wins at `--jobs 1` (a third less) and loses badly at `--jobs 4`. `--profile` says where the time is
   not: starting the four members is 0.67 s summed and verifying the files 0.22 s summed, of a run phase of 7.7 s.
   One call into a running member is 0.12 ms (`child_spawn_warm`). So about 250 ms per file go into the
   orchestration around a file, and it grows with the number of members. The driver does not report per-file
   `spawn_ms` / `load_ms` / `run_ms` yet (`report.file_timings`, see "Not done" above), which is exactly what would
   say which step it is. A finding for the pool's owner; the budget of 50 - 200 ms per Tier-1 test is met at
   `--jobs 1` and missed at `--jobs 4`.
4. **`ir_encode_10k`** is 18 ms per 1 000 cases (`174.7 ms`): not a problem at the sizes of a real suite; the number is
   in the baseline so that a change to `normalize`/`redact` that doubles it is seen.
5. **Measurement conditions.** The machine was shared with other test runs (CPU 45 - 60 % busy during the
   baseline, 95 - 100 % during the first attempts). The first attempt gave `doctor_startup` 255 ms and
   `child_spawn_cold` 2.4 s (the kill was inside the timed region then: finding 1); the baseline above is the
   quieter one. Two consecutive runs of the check differed by at most 13 % on every case but `history_append`
   (4 and 8 ms), well inside `budget.factor`. A baseline for a quiet machine or a CI runner has to be written on
   that machine (`--update`).

### The keys of the suite's own specs, and the child environment (2026-10)

Measured with `testing explain . --all` on this repository (`--cached` twice, then `--cache-audit all`, Windows 11,
one run takes about 5.5 minutes):

| | before | after |
| --- | ---: | ---: |
| spec files with a cache key | 33 of 139 (24 %) | 119 of 146 (82 %) |
| most frequent reason for no key | 50 files: a module the spec loads reads the environment by a computed name | 15 files: the clock (timing assertions) |
| stored by a full `--cached` run | not measured (the folder defect below applied) | 80 of 144 |
| from the cache in the second run | 0 | 79 of 144 |
| `--cache-audit all` | | 79 of 79 hits run again, 0 differ |

(Specs of other work on the same tree are in "after": 146 files against 139.) Why a key is not a hit: 37 files have a
key and are never stored, because the effects ledger sees a process they start (a child editor, `git`); the clock
takes 15 (they assert that something is fast: a cached pass would say nothing); 9 start a process the scanner sees.
What changed, in the order of the files it freed:

* The runner's own modules that read the whole environment, or a variable by a computed name, now say so (`-- @cache-env`
  for `testing.deps` and `testing.affected`, whose names are known; `-- @cache-allow env` for the snapshots, the
  redaction and the key code itself). That alone was 45 of the 50 files.
* The scanner no longer takes a table field named `environ` / `os`, a `vim.env` that is only tested, a `".."` or `"~/"`
  that is only compared, or a lone backslash for a read of the environment, of the clock or of a place outside the
  project (see "What the scanner does NOT count" in CACHE.md); 11 files.
* 25 specs carry `-- @cache-env`, `-- @cache-allow time|random|spawn|net|outside` with the reason next to it (a stubbed
  `vim.system`, relative ages of fixtures, the bad values of a path validator).
* A suite that calls `cli.main` from a spec (this one does, in 24 files) left the cache folder of the other project in a
  global, and the hosting run stored its results where its next run did not look: **0 hits in 144 files** even with every
  key stable. A run keeps the folder it started with now.

The child environment (`isolated = "file"`, every busted file): the key held one digest of the whole sanitized parent
environment, including the `LANG`, `LANGUAGE`, `LC_*` and `TZ` that the child never sees (it gets fixed values). Measured
with `testing explain --all --json` on copies of two suites that run every file in a child, once as it is and once with
`LANG=xx_XX.UTF-8 LANGUAGE=de TZ=Pacific/Fiji LC_TIME=de_AT.UTF-8`:

| | keys that survive another locale, before | after | keys that survive another `TERM`/`COLORTERM`/`DISPLAY` |
| --- | ---: | ---: | ---: |
| markdown.nvim (30 keyed files) | 0 | 30 | 0 before and after |
| ui.nvim (31 keyed files) | 0 | 31 | 0 before and after |

`PATH`, `HOME`, `TERM`, `COLORTERM`, `DISPLAY`, `WAYLAND_DISPLAY`, `NO_COLOR`, ... stay in the key: a child can read each
of them (a headless editor still derives `&term` from `TERM`, `has("clipboard")` from `DISPLAY`, tools it starts from
`PATH`) and no analysis of a spec proves it does not. Dropping them would be a guess; the price is a miss between two
terminals with another `TERM`. The lines are one per variable now (`child-env NAME=<hash>`), so `testing explain` names
the variable that changed instead of saying that "the child environment" did.

### Where the suite's own time goes on Windows (2026-11)

The whole suite of this repository, uncached (`TESTING_PLAIN=1 scripts/test.sh`, `--jobs 4`, Windows 11, 12 cores, a
self-hosted runner of another repository busy on the same machine): 730 s wall, 2682 s spec time (the sum over the
files), 269 files. The same commit in WSL2 on the same PC: 71 s wall, 260 s spec time. The pool is 92 % busy, so the
wall time follows the sum, not one long file: splitting a large file shortens nothing here. Where the time goes was
measured with a throwaway `minit` addition that logs every process a spec file starts (`vim.uv.spawn`, `vim.fn.system`,
`jobstart`) with its wall time:

| started by the spec files | processes | time | per process |
| --- | ---: | ---: | ---: |
| `nvim` (runner children of fixture projects, RPC children of sheets and pools) | 732 | 935 s | 1.3 s |
| `git` | 3026 | 631 s | 0.2 s |
| `powershell` (the process table of `testing.child.kill_tree`) | 177 | 190 s | 1.1 s |
| `bash` (generated hooks and test scripts) | 64 | 181 s | 2.8 s |
| `taskkill` (the same kill) | 178 | 126 s | 0.7 s |

**The machine's git configuration ran in every fixture repository.** A global `core.hooksPath` (here: hooks that only
hand over to the repository's own) made every `git commit` of a fixture start four shells (`pre-commit`,
`prepare-commit-msg`, `commit-msg`, `post-commit`), 0.4 s each on Windows; a `git commit` of a fixture took 0.8 to 3.9 s.
`TESTS/minimal_init.lua` now gives a spec's child editor a git configuration of its own (`GIT_CONFIG_GLOBAL`, written
from the text in the minit, so it is part of every key and no key names the place of a checkout) and sets
`GIT_CONFIG_NOSYSTEM`, as `ci_hook_spec` already did for itself: the fixtures see the same configuration on every
machine. The runner's own process, which runs the minit for the keys, keeps the machine's configuration. Whole suite, same
machine: 2682 s to 1931 s spec time (-28 %), 730 s to 538 s wall (-26 %); the files that make the most fixture commits
halved (`ci_spec` 132 s to 53 s, `ci_suite_spec` 127 s to 56 s, `ci_verify_spec` 54 s to 22 s).

**The tree kill started two processes per child editor.** Every `kill_tree` on Windows (the end of every RPC child of a
sheet, of a pool member, every timeout) read the process table with PowerShell (1.1 s) and ended the tree with
`taskkill` (0.7 s). `testing.child.winproc` does both inside the editor: Neovim's own process table
(`nvim_get_proc_children`), the creation time and the kill through an opened process handle (FFI). A tree of `cmd` and
the `ping` it started ends in about 20 ms. Whole suite, same machine: 1931 s to 1655 s spec time (-14 %), 538 s to
473 s wall; no `powershell` or `taskkill` start is left in it.

**The cache stored only half of the suite.** A `--cached` run on a fresh cache folder stored 113 of 270 files (WSL2);
80 files have a key but start `nvim`, `git` or `bash` through the runner they test, and the effects ledger kept them out.
18 of them (the most expensive on Windows: `hooks_spec`, `stamp_run_spec`, `ci_spec`, `ci_commit_ops_spec`,
`explain_spec`, ...) now vouch with `-- @cache-allow spawn`: they work on fixture projects in the temp directory, and
their key holds the tools and, through the closure of `testing.cli`, every module of this runner (checked with
`testing explain --parts`). Stored: 113 to 131 (WSL2), 133 (Windows). The first Windows measurement found every vouched
entry missed again in the next run: `bash --version` had hung for ten seconds while the keys were made, the key said
`bash=<absent>`, and the next run (with an answer) never found it; `testing.cache.tools` now asks twice and makes no key
from a silence. Windows, three runs on a fresh cache folder: 516 s (stores 133 files), then 284 s (132 from the cache,
-45 %), 337 s (132 from the cache; the machine was busier).

**The warm pool does not pay here.** Same commit, uncached, `--pool-reuse` against a child per file: WSL2 72 s against
73 s, Windows 434 s against 450 s wall (spec time 1601 s against 1589 s). The start of a child editor is not what this
suite waits for (its files wait for the editors and repositories they start themselves), and 18 files (WSL2) / 19
(Windows) leave state the pool cannot reset (`guard pool` and `guard state` findings, an error under this repository's
`guards.state = "error"`). `isolated = "file"` stays a child per file; those findings are a list of leaks for later, not
a reason for the pool.

**After all of it** (uncached, Windows, same machine): 730 s to 450 s wall (-38 %), 2682 s to 1589 s spec time (-41 %).

## Rules checked

* **PERF-11 (memoization)**: nothing measured here repeats pure work per call; the stable hash of a path is
  computed once per shard computation, `scan_dirs` is one pass per cycle. No memoization added: no measurement
  supports one.
* **PERF-13 (async instead of blocking)**: the pool acquires members asynchronously (`spawn_async`); the watch
  loop waits in 10 - 50 ms slices of `vim.wait` and does its work between them; a luv callback only sets a
  flag and a timestamp. The in-process run itself is synchronous by design.
* **PERF-40 to 47 (cache)**: the cache and its measurements are in "Cache and affected selection" above; the rules are
  checked by `cache_key_spec`, `cache_store_spec` and `integration_cache_spec`. The hash case measures the cost
  the cache is built to avoid.
* **PERF-60 (adaptive delay)**: the watch debounce is a quiet time (it restarts with every event), not a fixed
  sleep. The polling fallback uses a fixed interval (`watch.poll_ms`); an adaptive one (slower while nothing
  changes) is possible and not done, because no measurement shows the poll costing anything: one scan of a
  few hundred files is a few milliseconds per second.
* **PRIN-36 (instrumentation is never neutral)**: `--profile` is a few `hrtime` reads and one pass over the cases;
  `testing budget` measures with the same harness it reports with. Neither changes a verdict.
