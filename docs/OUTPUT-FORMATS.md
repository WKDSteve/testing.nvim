# Output formats: reporters and the Result-IR

A run produces one **Result-IR**: a JSON document (`schema_version = 1`) with `run`, `cases` and
`summary`. Reporters turn it into output and read **nothing else**: never the text a test printed.
They are pure functions that return lines; the runner prints or writes them. Everything that came
from the code under test is treated as hostile input (control characters, terminal escapes, bidi
overrides, invalid UTF-8, strings that look like workflow commands or XML).

| Reporter | Output | Command line |
| --- | --- | --- |
| `term` | Plain console lines (default) | `--reporter term` |
| `agent` | Compact text for coding agents: the verdict first, then only the failures | `--reporter agent`, `TESTING_REPORTER=agent`, or an agent environment |
| `github` | `::error` annotations on stdout and the Markdown step summary | `--github` |
| `junit` | JUnit XML, one `testsuite` per spec file, one `testcase` per case | `--junit <file>` |
| JSON | The Result-IR itself, validated again after writing | `--json <file>` |

A reporter that fails (unknown name, throws, cannot write its file) does not stop the others and
is never a pass: the run ends with exit code `3`.

## Events stream

`--events <file>` writes what a run is doing while it goes, one JSON object per line (NDJSON, flushed after every
line, keys sorted), for a supervisor that shows a run live (a dashboard, a statusline). It is a convenience beside
the reporters, never part of the verdict: a file that cannot be opened is a note on stderr and the run goes on, a
write that fails switches the stream off with one note, and the exit code never depends on it.

Every line has `v` (`1`), `event`, `ts` (unix seconds) and `run` (counts the runs that wrote to this file in this
process: `--watch` makes 1, 2, ...). The first run of a process truncates the file, a later one appends.

| `event` | Fields |
| --- | --- |
| `run_start` | `project` (directory name, never a path), `files_total`, `files_selected`; the plan: `files` (the selected spec files in run order, at most 2000, `plan_truncated` when there are more), `cases_estimate` and `cases_estimated = true` (the cases the files will probably produce, counted from the `describe`/`it` positions of the source, one for a file without them: an **estimate**, shown as a guess and replaced by what the stream says) |
| `file_start` | `file`, `cases_estimate` (+ `cases_estimated`): the file begins to run. With `--jobs` several files can start before the first `case` |
| `case` | `file`, `id`, `status` (the Result-IR statuses), `duration_ms`, `cached` (`true`: not executed, from the result cache; cached cases are announced after the run's cache step) |
| `file_end` | `file`, `cases`, `failed`, `duration_ms`: after the last `case` of the file |
| `run_done` | always after a `run_start` (an empty one when the run ended before it began); `exit_code`, `verdict` (`green`, `green-partial`, `red`; absent when the run ended before one existed), `summary` (a counter per status; absent likewise), `aborted` (`true` when the editor was quit during the run) |
| `phase_done` | `testing fast` only, once, when the likely files (phase 1) are done and before the rest is finished: `phase` (`1`), `verdict` (`green`, `green-partial` or `red` **of phase 1 alone**: an interim finding, not the verdict of the run), `specs` (files in phase 1), `from_cache`, `ran`, `failed` (files with a red case). A reader takes the verdict of the run from `run_done`, never from here. Not sent when there is no phase 1. |
| `watch_change` | `--watch` only, between two runs and only when a run follows (a change that runs nothing is not announced): `files` (at most 20, project-relative), `count`; carries the number of the run it leads to |

The order: `file_start` of a file comes before its cases and `file_end` after them; the `case` lines of one file are
consecutive; the `file_start` of a later file can come before the `file_end` of an earlier one (the start is
announced when the file begins, the end with the next file's first case or at `run_done`), so a reader keeps a **set**
of open files, not a stack. A file that began and produced no case (the run stopped) is closed at `run_done`.

`--events -` writes the stream to **stdout**, one flushed line per event, for a supervisor that spawns the run and
reads the pipe. Stdout then belongs to the stream alone: the reporter's text and the `--watch` status lines go to
stderr. The editor being quit while a run is going (`:qa`, Ctrl-C that reaches the exit guard) ends every open
stream with `run_done` carrying `exit_code = 3` and `aborted = true`. A process killed hard cannot write anything: a
stream that ends without `run_done` was aborted, and whoever kills the process must kill its tree (child editors
are not told). A reader skips lines that are not JSON: a spec that runs in the runner's own editor and writes to
stdout itself can still reach the pipe.

It never carries assertion text, error messages, notes, program output or absolute paths. Case ids and file names
come from the code under test: control characters, bidi overrides and invalid UTF-8 are defused and every string is
capped at 500 bytes. A reader ignores fields and events it does not know; the details of a finished run are in the
[Result-IR](#result-ir) of `--json`. With `--list` nothing is written.

**Reading it in an editor.** `testing.run.events_reader` turns the bytes of `--events -` (as `vim.system` hands them
to a stdout callback, in any chunking) into validated events: a line buffer across chunk boundaries, a limit per line
(`MAX_LINE`, 64 KiB: a longer line is dropped as a whole and reported once), `pcall(json.decode)` and a type check per
kind (a line that fails is a *problem*, never an event or an error), control characters and bidi overrides replaced in
every word of the project under test, unknown kinds ignored and unknown versions refused. `finish(exit_code)` says how
the stream ended: a stream without `run_done` (the driver was killed or crashed) ends with a `run_done` of the
reader's own (`aborted = true`, `synthetic = true`, the exit code of the process), so a UI never waits for an end that
will not come, and the cases announced before the kill stay what they were.

```lua
local reader = require("testing.run.events_reader").new({
  on_event = function(ev) end,       -- run_start, file_start, case, file_end, run_done, watch_change
  on_problem = function(msg) end,    -- optional; at most 20 are reported, `reader.problems` counts all
})
vim.system(cmd, { stdout = function(_, data) if data then reader:feed(data) end end },
  function(obj) reader:finish(obj.code) end)
```

## Result-IR

* Statuses: `pass`, `fail`, `error`, `skip`, `xfail`, `xpass`, `timeout`, `crash`.
* A case with no assertion is a failure, not a pass.
* Encoding is deterministic (sorted keys): the same IR is the same bytes.
* Paths are normalized: the repository, home, temp and state directories become `<REPO>`,
  `<HOME>`, `<TMP>`, `<STATE>`, so the file is the same on every machine.
* With `--json` the free text is **redacted** by the kernel: user and host name, environment
  `NAME=value` pairs, e-mail addresses (also several that follow each other without a separator,
  `a@b.com1c@d.org`, each one goes whole), and every `Users/<name>` segment of a path in free text
  (a spec about an anonymizer that asserts about a Windows profile path is no leak: the segment
  becomes `<USER-PATH>`, the rest of the path and the text around it stay readable). Which `users` is
  a profile folder is decided on the side of privacy, but a project must stay readable:
  * `Users` with a capital U is one wherever it stands (after a drive letter, in `/mnt/c/Users/x`, in a
    URL, in a path a spec asserts about).
  * `users` in any other spelling (`users`, `USERS`) is one only as the **first folder below a root** of
    a file system that does not tell the spellings apart: `c:\users\x`, `/mnt/c/users/x`,
    `/cygdrive/c/users/x` and the share of a UNC path, `\\host\users\x` or `//host/users/x`. A share
    written with a backslash is a UNC path wherever it stands. One written with forward slashes is one only
    where a path can begin: at the start of the text, behind a blank, a quote or a bracket (`"`, `'`, `(`,
    `[`, `{`) or behind one of `=`, `,`, `;`, `<`, `>`, `|`. Behind anything else (a `:`, a letter, a
    digit, a `/`) it is the tail of a URL or of a path and stays: `https://host/users/x`, `x//host/users/x`.
  * Everywhere else it is a directory of the project or a route and stays as it is: `GET /users/42`,
    `https://host/users/42`, `lua/app/users/model.lua:12`, `D:\data\users\x`. A `users` folder deeper in a
    drive (`D:\data\users\maria`) is not read as a profile folder, because `lua/myapp/users/` of a project on
    a Windows drive looks the same.
  The validator (`abs_path_leak`) looks for the same shapes, so it neither lets one through nor refuses a
  project directory (`TESTS/testing/core_result_redact_spec.lua`). The validator still refuses a structurally broken IR (exit 3), but a privacy finding it cannot
  remove (for example a user-home path in a case id) never discards the verdict: the IR keeps every case and gets a top-level
  `warnings` list (paths of the findings, never the leaked text), and the terminal prints a note.
  `--junit` and `--github` read the same sanitized IR.
* `effects` of a case (what the code under test did to the editor and the file system) are filled by the guard
  layer ([GUARDS.md](GUARDS.md)); a case says in its notes when a guard that fills them is off, and an empty list
  is then not a measurement.
* Additive fields (`schema_version` stays 1):
  * `cases[].describe` (a list of strings, the describe titles outermost first) and `cases[].name` (the case name): the
    words of the id, so a tree can be built without cutting the id apart. Absent where a dialect has no describe
    level; a reader falls back to the id ([STATE.md](STATE.md)).
  * `cases[].flaky = true` with `retries = k`: the case failed and then passed on retry `k` (`--retry-failed`). Its `status` is
    `fail` (the run is red) unless `--allow-flaky` replaced it by the passing result (`status = pass`); either way it is never
    cached. A case that failed on every retry has `retries = n` and no `flaky`.
  * `cases[].na` (a string, the printed `n/a  <reason>` line): the case (`status = skip`) or its rest (`status = pass`)
    does not apply here. Counted in `run.verdict.cases.na`, never a reason for `green-partial`, red under `--strict`.
  * `cases[].cached = true`: the case was **not executed** in this run, its result comes from the result cache
    ([CACHE.md](CACHE.md)); `status` is `pass`, a note says `cached from <run id>`, and no guard or ledger saw it.
    `run.cache = { mode, files_cached, cases_cached, files_ran, stored }` summarizes it. With `--cache-audit` (a
    share of the hits ran anyway) it also carries `audit_rate`, `audited`, `stale_pass`, `stale_pass_rate` (the
    measured stale-pass rate: differences over audited hits), `audit_skipped` (picked, but nothing to compare) and
    `findings` (`{ code = "cache.stale_pass", file, key, message, parts }`, the first 20, `findings_total` counts all); `nondeterministic` counts files that were not stored because their key gave another result
    before (only when there were some).
  * `cases[].surface = { hit = { ids... } }`: the keymaps, commands and autocmds the case exercised, with
    `surface.track = true` ([SURFACE.md](SURFACE.md)).
  * `run.profile` with `--profile` ([PERFORMANCE.md](PERFORMANCE.md)).
  * `run.time_regressions = { { file, ms, median, runs }, ... }`, only when a file took more than three times its
    median of earlier runs ([CLI.md](CLI.md), "Slow files"); the agent report prints it as a `slower` notice.
  * `run.verdict`, the verdict of the run, see [The verdict](#the-verdict).

## The verdict

Every reporter says the same thing about the run, from `run.verdict` of the IR (the run driver fills it,
a reporter handed an IR without it derives a smaller one from the cases):

| Kind | Means | Exit code | Sentinel |
| --- | --- | --- | --- |
| `green` | Every spec file ran green in this run or has a valid cache hit; nothing was selected away or skipped. | `0` | printed |
| `green-partial` | Exit `0`, but not everything was looked at: a selection (`--file`, a path, `--shard`, `--changed`, `--since`, `--affected`), a case filter (`--filter`, `--tags`, `--lf`), a skipped case, files a stop left unrun. The reasons are named. | `0` | never |
| `red` | A case failed, errored, timed out or crashed. | `1` | never |

The kind never changes an exit code (`0` green and partial, `1` red, `2` and `3` as before), and `green` is
exactly the run that prints the sentinel. One run exits `1` without a failed case: `testing stamp` for a run that was
not given its stamp. The stdout reporters (`term`, `agent`) show it as `red` with the reason `stamp not written` (and
`no case failed`), so the kind they print is the exit code the process has; the report files keep the verdict of the cases. The counts are in spec files: `n from cache, m ran, k skipped on
purpose` (`k` = files that were not selected). A skipped case is never green: it makes the run `green-partial`. A case
that does not apply here (the n/a convention: a printed `n/a  <reason>` line, `case.na` in the IR) is the exception: it
is counted as `, j case(s) n/a here` and listed with its reason, but the run stays `green` (red under `--strict`).

```
verdict: green (380 from cache, 32 ran, 0 skipped on purpose; 412 spec file(s))
verdict: green-partial (10 from cache, 5 ran, 30 skipped on purpose; 45 spec file(s)): 30 spec file(s) not selected (--changed); no sentinel
verdict: red (0 from cache, 3 ran, 0 skipped on purpose; 3 spec file(s))
last green run: 2026-10-07 12:00:03Z at 3f2a1b9; 2 file(s) changed since: lua/a.lua, TESTS/a_spec.lua
```

`run.verdict = { kind, exit_code, files = { total, selected, cached, ran, skipped, unrun }, cases = { total,
skipped, na? }, reasons?, last_green?, changed_since? }` (`cases.skipped` leaves out the n/a cases, `cases.na` counts
them and is absent at 0). For a `red` run the driver adds `last_green = { ts, sha? }`
(the last run that was `green`, remembered in `last_green.json` beside the history) and `changed_since = { count,
files }` (git: what differs from that commit, working tree and untracked files included, minus files that were
already modified at the green run and have the same content now; at most 12 names, the count is complete). Both are
hints for finding the cause, never part of the verdict, and absent when there is no git or no green run.

How the reporters show it: `term` prints the `verdict:` line after the summary (and the `last green run:` line for a
red run); `github` puts it in the step summary (heading `passed (partial, ...)` for `green-partial`) and adds a
`::notice` for a partial run; `junit` adds a `verdict` property to every `testsuite`; `--json` carries `run.verdict`;
`agent` makes it the first line.

## `term`

```
ok    TESTS/a_spec.lua
FAIL  TESTS/b_spec.lua
      TESTS/b_spec.lua:12  values differ
        expected:
          1
        actual:
          2

1 spec(s) failed
```

* A file that came from the result cache prints `ok    name (cached)` and the summary says how many cases
  were not run (`2 pass (2 case(s), 1 cached, not run)`).
* The `ok    name` / `FAIL  name` / `N spec(s) failed` shapes are those of the transitional lib.nvim
  runner. A file with only skipped cases prints `skip`, never `ok`; an unexpected pass (`xpass`)
  fails its file.
* Multi-line `expected` / `actual` get a line diff, with equal head and tail trimmed first and the
  work bounded, so a huge value cannot stall the report.
* Lines are truncated by display width (CJK and emoji count as two columns).
* **Hostile input**: text from the code under test (messages, errors, tracebacks, expected/actual values, diff
  lines, skip reasons, process command lines) is cleaned like in every reporter (control characters, escape
  sequences, C1, bidi overrides, invalid UTF-8). Every line that would start with `::` (a workflow command, which
  the runner of GitHub Actions also reads behind indentation, ASCII or Unicode) is written with `\x3A:`, so a
  failure message cannot forge an annotation or switch the real ones off with `::stop-commands::`. A line that
  begins that way is two columns wider than the width. The legacy form `##[error]...` is read by the runner at
  any position of a line, so every `##[` is written `#\x23[` (three columns wider each).
* Colour is off unless asked for. The convention: an explicit option, then `NO_COLOR`, then
  `FORCE_COLOR` / `CLICOLOR_FORCE`, then whether stdout is a terminal.

## `agent`

A compact form for coding agents, where every line costs tokens. `--reporter agent`, `TESTING_REPORTER=agent`,
or no reporter at all inside a recognised agent environment (see [CLI.md](CLI.md#environment)):

```
RED | 3 fail, 1 error, 412 pass, 2 skip | 380 from cache, 32 ran, 0 skipped on purpose | 4.1 s | exit 1
last green run: 2026-10-07 12:00:03Z at 3f2a1b9; 2 file(s) changed since: lua/a.lua, TESTS/a_spec.lua
FAIL TESTS/cfg_spec.lua:42  cfg::parses nested keys
  values differ
  differs at line 3 of 7/7:
     b = 2,
  - c = 3,
  + c = 9,
  rerun: nvim -n -i NONE --headless -u NONE -l scripts/testing.lua . --file TESTS/cfg_spec.lua --filter 'cfg::parses nested keys'
ERROR x40 module 'lib.nvim.foo' not found  (first: lua/x/init.lua:3  case; 39 more: --json <file>)
  rerun: ...
GUARD x2 TESTS/b_spec.lua  [state warn] leaves autocmd BufEnter in group G
more: 12 failure group(s) (30 case(s)) not shown (budget 4000 chars); all of them: --json <file> or --agent-budget <n>
```

* **The first line is the verdict** (`GREEN`, `PARTIAL`, `RED`) with the full sums, the files from the cache / run /
  skipped on purpose, the duration and the exit code. It is computed from the whole run before anything is cut: a
  shortened report can never read as green. A `PARTIAL` run names its reasons on the second line, a `RED` run adds
  the `last green run:` line ([the verdict](#the-verdict)).
* **Only failures.** A green file, a passing case and what a green spec printed do not appear; neither do the `ok`
  lines, the timing line, the `partial run` line or the sentinel (the first line says the same). Paths are relative to
  the project root. What a green run still has to say is on stdout as well, one line each: `flaky: n case(s) failed and
  then passed on a retry: ...` (`--retry-failed`), `warning: n case(s) passed without asserting anything
  (assertions = "warn"): ...` and `warning: n file(s) registered no case on this platform ...` (at most five names
  each; in `--format jsonl` an object of the kind `flaky`, `unasserted` or `no_case` after the verdict),
  `note: ...` for a remark of a test sheet (kind `note`), and
  `warning: n file(s) slower than usual (over 3x their median): ...` for a file that took more than three times its
  median (kind `slower`; a warning, never a failure).
* **A report file that cannot be written** (`--json`, `--junit`): the first line is printed only after the files are
  written. When one cannot be, the exit code is `3` and the line says so (`INFRA | cannot write ... | exit 3`, in
  jsonl an object of the kind `infra`), never a verdict with another exit code. The line is ONE line whatever the
  reason holds (an IR that failed validation names the offending ids on several lines: the first line and ` ...`
  are on stdout, all of it is on stderr).
* **A stamp that was asked for and not written** (`testing stamp`, [CLI.md](CLI.md#stamp-and-verify)): the process
  exits `1` although no case failed (an `--out` that cannot be written, a run that is not complete). The first line
  then says `RED ... exit 1` and the second line `no case failed; stamp not written ...` (in jsonl the verdict
  object has `"verdict":"red"`, `"exit_code":1` and the reason in `reasons`; the terminal reporter prints
  `verdict: red`), never `GREEN` or `exit 0`. The reason itself is on stderr (`testing: stamp: not written: ...`).
  The report files (`--json`, `--junit`, `--github`) are written before the stamp step and describe the cases:
  they keep the verdict of the cases.
* **One entry per cause**: failures with the same status, message (first line) and top frame (the assertion site, or
  the first frame of the traceback) are one entry with a counter (`ERROR x40`), the first case, and the hint that the
  rest is in the `--json` file. Several failed assertions of one case: the first, plus a count. A case that ended with
  an error after a failed check (busted assertions collect, so the body runs on) names that check under the error:
  `failed before the error: <file>:<line>  <message>`, with its values.
* **`expected` / `actual`**, one line each; multi-line values are cut to the first differing line with one line of
  context before it.
* **`rerun:`** the entry script as it was called, the arguments of the run without what selects or shows (`--file`,
  `--filter`, `--tags`, `--lf`, `--cached`, `--changed`, `--shard`, the reporter and report options, `-x`, `--shuffle`,
  `--order`, the path positionals), then `--file <file>` and `--filter '<case>'`. Every word is quoted for bash and
  PowerShell (7 and Windows PowerShell 5.1) alike: bare when it only
  holds `[A-Za-z0-9_./:=+-]`, else in single quotes (nothing inside them is interpreted: `$(...)`, backticks, `$var`
  and `%` stay literal, spaces are kept as they are). A word with a single quote, a double quote, a control
  character, an empty word or a backslash at the end of a word that holds a space has no safe spelling (Windows
  PowerShell 5.1 loses the quote, drops the empty argument and lets the trailing backslash swallow the rest of the
  line): a `--filter` is left out, and for a file or argument the line says that there is no command. A value that
  starts with `--` is written `--filter='--help prints usage'` (the argument parser would take it for the next option
  in the `--filter <value>` form). A case name longer than 200 bytes is cut to that many: the filter is a plain
  substring of the case id, so the prefix still selects the case, and the line stays short.
* **`--agent-budget <n>`** (default 4000, at least 200) bounds the characters of everything after the verdict lines.
  An entry that does not fit in full is tried in short form (head line and `rerun:`); what still does not fit is
  counted in the last `more:` line, never dropped silently.
* **Stable**: the order is the order of the IR (file order, the same for any `--jobs`); the same IR gives the same lines.
* **`--format jsonl`**: the same data, one JSON object per line: `{"kind":"verdict",...}`, one `{"kind":"failure",...}`
  per cause (`count`, `where`, `case`, `message`, `expected`, `actual`, `rerun`), `{"kind":"guard",...}`, and
  `{"kind":"omitted",...}` when the budget cut something.
* **Hostile input**: case names, messages, values and file names go through the same cleaning as `term` (control
  characters, escape sequences, C1, bidi overrides, invalid UTF-8), are cut to one line, and a line that would start
  with `::` (a workflow command) is written with `\x3A:`. That holds after any whitespace, ASCII or Unicode (a
  no-break space, an ideographic space, U+2028: the runner of GitHub Actions trims all of it before it looks for
  `::`), and for every line the run writes to stderr, a line after a line break inside a message included. The
  legacy form `##[command]` is found by the runner anywhere in a line, so every `##[` is written `#\x23[` (in the
  `jsonl` form `##[`, a JSON escape: the line stays valid JSON and decodes to the original text). The same holds
  for the diagnostics of the run itself (`--list`, the notes about cases without an assertion, the `timings:` line,
  the findings, the retry notes) and for the IR that `--reporter json` prints on stdout. A `rerun:` command cannot
  spell a word that holds `##[`: the `--filter` ends in front of it (a prefix still selects the case), and a file
  name that holds it gets a note instead of a command.
* **No sentinel.** `GREEN` is printed exactly where the sentinel would be. A script that greps for the sentinel
  uses `--reporter term` (or `TESTING_AGENT=0`).

Measured on 2026-10-07 (stdout bytes of the reporter; roughly 4 bytes per token for this kind of text, no
tokenizer was run): on lib.nvim's own suite run without its `runtime-analysis.nvim` dependency (87 files, one
`error`, 80 guard warnings of passing specs) `term` printed 9 818 bytes and `agent` 3 892 (-60 %); on a copy of this
repository with three modules broken on purpose (18 files ran, 1 `fail` and 13 `error` of ten different causes)
`term` printed 23 309 bytes and `agent` 3 932 (-83 %). Both fit the default budget of 4000 characters, which is why
that is the default: it holds the verdict and about a dozen failure causes in full, and a guard-heavy run gives up
guard lines first (they come last). What the reporter cannot shorten is what a spec prints itself in the editor
process (`--isolated none`): that reaches the terminal as it is, in every reporter.

Choosing it: `--reporter`, then `TESTING_REPORTER`, then `TESTING_AGENT` (`1` on, `0` off), then an agent
environment (`AI_AGENT` set, or `CLAUDECODE=1`; both were observed in a Claude Code session, the list is
`testing.report.agent.AGENT_ENV`), else `term`. Only `scripts/testing.lua` reads the environment, so the library
and its specs are never switched by where they run.

## `github`

Workflow commands are parsed from stdout, so the text is escaped as the runner expects, and other
control characters are made visible first: a test name holding `\n::set-output ...` can never start a
second command. At most 10 annotations are emitted (the GitHub limit per type and step), then one
warning says how many were left out. The step summary table is **appended** to
`$GITHUB_STEP_SUMMARY` (other steps share the file) and capped in size.

Cases that did not apply here (n/a: a missing tmux, Podman image, browser or tool) keep a run green, so on a CI
runner they would go unnoticed. The reporter adds one warning for them, outside the cap of 10, that names each reason
once with its count and a first case (`::warning title=testing: n/a here::3 case(s) did not apply here and did not
run: ...`), and the step summary gets a section "Not applicable here" with the same list. `annotate_na = false` (an
option of the reporter) leaves the warning out; the summary section stays. In GitHub Actions (`GITHUB_ACTIONS=true`) a
run without `--github` prints that one warning too (and nothing else of this reporter, no step summary), so the fleet's
workflows show a live check that stopped running without changing their run line.

## `junit`

* `fail` and `xpass` become `<failure>`; `error`, `timeout` and `crash` become `<error>`; `skip` and
  `xfail` become `<skipped>`. All counters are derived from those elements.
* Well-formed XML for any input: invalid UTF-8 becomes U+FFFD, characters XML 1.0 forbids become a
  visible `\xNN`, attributes are escaped, bodies are CDATA with `]]>` split and size-capped.
* Deterministic: no timestamp, no host name, fixed attribute order, times in seconds.
* On stdout (`--reporter junit`) the document is a CI log: no line may hold a workflow command. The legacy `##[` is
  written `#&#35;[` in an attribute and `#]]><![CDATA[#[` inside a body, and a body line that starts with `::` gets the
  two colons apart (`:]]><![CDATA[:`); an XML parser reads the original text back. A file (`--junit <file>`) is no
  log and keeps the text as it is.

The module-level reference for authors of reporters is
[`lua/testing/report/README.md`](../lua/testing/report/README.md).

## The contract `testing-export/1`

The documents an app, a web page or a panel reads: the fleet, one repository, the manifest of an export folder. They
are the only interface for such a client: it reads no `last.json`, no `runs.jsonl` and no IR. testing.nvim writes them,
never the app. The JSON Schema is
[`schemas/testing-export/1/testing-export.schema.json`](../schemas/testing-export/1/testing-export.schema.json)
(draft 2020-12); the golden files of a synthetic fleet are in
[`TESTS/golden/testing-export-1/`](../TESTS/golden/testing-export-1/) (an export folder byte for byte; regenerate them on
purpose with `nvim -n -i NONE --headless -u NONE -l TESTS/golden/regenerate_export.lua` and commit them with the code
change, a changed golden file is a changed contract).

```sh
nvim -n -i NONE --headless -u NONE -l scripts/testing.lua call fleet --repos-root=E:/repos [--export] [--remote]
nvim -n -i NONE --headless -u NONE -l scripts/testing.lua call repo <dir> [--export] [--remote]
```

`testing call` prints one line of canonical JSON on stdout ([CLI.md](CLI.md#subcommands)); `testing export --out <dir>`
writes an export folder ([below](#the-export-folder-testing-export---out)). The Lua API is `testing.export`:
`fleet(opts)`, `repo(dir, opts)` (in the export form both ask the data classes like `export`: the fleet holds only the
released repositories, `repo` of one that is not released gives `nil, why, testing.export.REFUSED`), `export(opts)`
(the files of an export folder and the manifest, with the data classes asked; `opts.previous(path)` gives the folder's current file texts so that an unchanged document keeps its
bytes, `opts.classes` the options of `lib.nvim.data_classes.load`, `opts.no_local` reads no local result), `release`
(the repositories that may leave this machine), `encode`, `read`, `validate`, `leaks`, `repo_key`; and
`testing.export.folder`: `write(dir, opts)`, `inspect(dir)`.

### Head

Every document starts with the same fields:

| Field | Meaning |
| --- | --- |
| `schema` | `"testing-export/1"`. |
| `plugin` | `"testing.nvim"`. |
| `kind` | `fleet`, `repo` or `manifest`. |
| `form` | `local` (for a process on this machine: carries `root`) or `export` (a folder, a web page, a panel: no absolute path anywhere). A manifest is always `export`. |
| `generated_at` | UTC, `YYYY-MM-DDTHH:MM:SSZ`. For `ci_remote` this is also the time of the GitHub answer. In an export folder written again (`export` with `previous`), a document whose digest did not change keeps the `generated_at` and `engine` of its file: the time its content was first written. |
| `engine` | `{ version, git, nvim }` of testing.nvim. |
| `rev` | What the sources looked like (`last.json`, `last_green.json`, `ci.json` with the paths of this machine replaced by their placeholders, the CI run). |
| `digest` | `sha256:<16 hex>` of the content **without** `generated_at` and `engine`: two documents of an unchanged state have the same digest, whenever and wherever they were made. The manifest's `rev` and `digest` follow the path and digest of each of its files, not their bytes (which hold `generated_at`). |
| `capabilities` | What this engine writes (`ci_commit`, `data_classes`, `fleet`, `fleet_metrics`, `manifest`, `metrics`, `repo`, `spec_files`); a client shows only what is listed. `ci_commit`: every row carries `ci_commit` and `ci_proof`. `data_classes`: the fleet carries `excluded_by` and `classes`, fleet and repo carry `local_read`. `metrics`: a repo document carries `metrics`. `fleet_metrics`: the fleet carries `metrics` too. `spec_files`: a repo document carries `spec_files`. |
| `root` | Only in the local form: the repos root (fleet, when exactly one `--repos-root` was named) or the repository (repo). |

The bytes are canonical (`lib.nvim.json.canonical`): keys sorted by byte value, no whitespace (stdout, the form that is
hashed), or indented by two spaces with a final line feed (the files of an export folder). A document is at most
8 MiB; a bigger one is an error, never a cut document.

### `fleet`

`repos[]`, one row per repository, sorted by directory name; `excluded` (how many were left out: vaults,
`--exclude` and, in the export form, the data classes; their names are not in the document); `excluded_by =
{ selection, private, unclassified }` (the same by reason: `selection` the vaults and excludes, and in an export folder a repository whose
`repos/<key>.json` is someone else's file in the way, `private` and
`unclassified` what the data classes kept on this machine; both `null` when the data classes were not asked, as in
the local form, never 0; the export form, of `testing call --export` too, always asks them); `classes = { checked, problem }` (whether the data classes were asked and why nothing or
less was released: no `areas.json` on this device, an unusable one, named by its kind only); `local_read` (`false`
on the workstation: no local result was read, see below); `remote = { asked, error }` (whether the CI adapter was
asked and why it failed, redacted). The repositories are found as `testing ci overview` finds them: below each `--repos-root`
every directory with workflows, a `ci` section or a `.testing.lua`, no vault (a name containing "vault"), `lib.nvim`
taken in, `--include`/`--exclude` on top; or the directories named.

A row:

| Field | Meaning |
| --- | --- |
| `key` | `<basename>-<12 hex of sha256(basename, a line feed, root commit)>`: the same in every clone of the repository, below any folder, on any machine (no path goes into it); without git the root commit is empty. Not the name of the state directory (that one hashes the absolute path). Its limits: [below](#the-repository-key-and-its-limits). |
| `name` | The directory name. |
| `root` | Only in the local form: the absolute directory. |
| `head` | `{ sha, branch, dirty }` of the checkout now (git); `null` when it is no checkout. |
| `local` | The last local result (`last.json`, merged over partial runs): `run_id`, `ts`, `verdict` (`red` when a case is red; `green-partial` when the last run was partial or a case was skipped; else `green`), `summary` (all eight statuses), `cases`, `files`, `partial`, `stale` (spec files changed, gone or without a result since), `commit` (the commit of the last green record when it is this run, else `null`). `null`: no result recorded. |
| `last_green` | `{ run_id, ts, sha }` of the last completely green run (`last_green.json`), or `null`. |
| `ci_local` | The last local pipeline run (`ci.json`): `verdict`, `profile`, `partial`, `commit`, `tree`, `dirty`, `first_red`, `time`; or `null`. There is no `verified` field: it would need `testing ci verify`, which runs the tool checks of the repository's `.testing.lua`, and the export runs nothing (it runs on the workstation too). A client that needs it compares `ci_local.tree` and `dirty` with `head`, or asks `testing ci verify --json` on the machine where the repository lives. |
| `ci_commit` | The youngest kept result of `testing ci commit` (`ci-commit/` of the state directory: quick or full, any base, also one a check in WSL2 brought back), by the time the file was written: `verdict` (only the kept ones: `clean`, `flaky`, `known-red`, `regression`, `unclassified`, `docs-only`, `empty`, `nothing-affected`; an `error` or `infra` is never kept), `sha`, `base` (`null`: none named), `quick` (a clean quick result is no proof of the tree), `profile`, `origin` (`snapshot`: a worktree of the commit on this system, `wsl`: `ci commit --wsl`), `system` (`windows`, `linux`, `macos`, `null` unknown), `time` (of the run; `null` for a result without one, `docs-only`). `null`: nothing kept, or `local_read: false`. Capability `ci_commit`; a row of an engine before it has no such field (unknown, not "none"). A client shows it with its origin and age next to `ci_local`, which is the last run of `testing ci` (working tree or `--snapshot`). |
| `ci_proof` | The youngest proof of a tree (`ci-proofs/`: a green, complete run of `ci --snapshot`, a clean `ci commit`, or one from WSL2; a red record `.red.json` is none), by the time the file was written: `tree`, `commit`, `profile`, `origin`, `system`, `time`. Whether it proves the head now: compare `tree` with the head's tree (`testing ci verify`); the export runs nothing. `null`: none kept, or `local_read: false`. Capability `ci_commit`. |
| `ci_remote` | The CI adapter's record (`testing ci remote`, only with `--remote`; `testing ci --repos... --export=<dir>` asks by default, `--export-remote=never` does not): `state` (its states), `repo` (`owner/name`), `sha`, `branch`, `workflow`, `os.{ubuntu,windows,macos}` (`{ state, url, job }`, `null` without a job for that system), `run` (`id`, `url`, `status`, `conclusion`, `created_at`, `updated_at`, `event`, `attempt`), `note`, and `guard` (`"refused"`, only when the runner guard refused every job of the run: no test ran, the commit waits for its release; `state` is `failure` then and the key is absent otherwise). `null`: not asked (no `--remote`, or `--export-remote=never` / `ask` answered no). Asked, but the adapter gave no record for the repository (it failed, see `remote.error`): `state = "unknown"`, `os` all `null`, `run: null`, a `note` that says so. Links only to `https://github.com/`; the token is in no document. |
| `counts` | `{ fail, flaky }` of the last result (`flaky`: cases marked flaky in it), `null` without a result. |

### The repository key and its limits

The key (`testing.export.repo_key`, `testing.export.deps.identity`) is `<basename>-<12 hex of sha256(basename, a line
feed, root commit)>`. The root commit is `git rev-list --max-parents=0 HEAD` (the smallest one when the history has
several roots). It needs no path, no remote and no configuration, so the same repository has the same key in every
full clone, below any folder, on any machine; a reader (testing-web, a results repository) follows a repository across
exports by it. This is decided and stays so; exports are made from full clones (the private machine, the
workstation). Three limits come with it:

- **A shallow clone has another key.** In a clone made with `--depth` (`git rev-parse --is-shallow-repository` is
  `true`; the default checkout of GitHub Actions is one), the oldest commit is the shallow boundary, not the root
  commit, and it moves with every fetch. `testing export`, `testing call --export` and `testing ci --export` export it
  all the same, and warn on stderr (`warning: <name> is a shallow clone: ...`, with `git fetch --unshallow` as the
  remedy); nothing of this is in a document. The local form does not warn.
- **A repository git cannot read has no key of its own.** When a directory holds a `.git` but git is missing, does
  not answer or refuses it (WSL2 on `/mnt/...`: dubious ownership, `safe.directory`), its identity is unknown and its
  key would be that of a directory without a commit: a second, orphaned file beside the repository's real one. The
  export form leaves it out (`warning: <name> has a .git that git cannot read (<why>): left out of the export` on
  stderr; `<why>` says whether git did not answer within 10 s, the limit of the export's other git questions, or
  refused it; a repository git reads but whose root commit git did not give in time is left out the same way,
  `warning: <name> git gave no root commit (git did not answer within 10 s ...)`) and counts it in `excluded_by.selection`; when git reads none of the repositories, nothing is exported (an error,
  `git cannot read any of the <n> repositories ...`). `testing call repo --export` of such a repository gives no
  document. A repository without a commit (`git init` only) is read and keeps its key. The local form does not ask.
- **Two clones of the same repository in one export have the same key**, and the documents could not tell them apart
  (two `repos/<key>.json` of one name). This is an error, never a document: `two repositories have the key <key>
  (<dir> and <dir>): two clones of the same repository ...` (one checkout inside the other, or the same repository
  below two `--repos-root`); export only one of them, for example by naming the directories. Two checkouts of one GitHub repository (the same `owner/repo` of `origin`) are not that case: they are one repository, the newer checkout (`origin/<branch>` commit) is exported and the other is left out.

### `repo`

The row of one repository as `repo`, and its red cases (`fail`, `error`, `timeout`, `crash`, `xpass`) by file and line
as `cases[]`: `id`, `file`, `line`, `status`, `name`, `describe`, `duration_ms`, `flaky`, `message`, `expected`,
`actual` (line breaks kept), `fails[{ line, msg }]`, `fails_total`. At most 500 cases; `cases_red` counts all,
`cases_omitted` those left out (both `0` when `local_read` is false: required integers of version 1, read as unknown). `notes` says why a source of the state could
not be used. `history` is the log of its runs (`testing history`). A run in it may carry `slowest[{ id, ms }]` (the at most
5 slowest cases that ran) and `skips` (reason -> number of cases skipped or not applicable, the 10 most frequent reasons,
the rest as `other`); both are optional, a run logged before 2026-12-24 has neither.

`spec_files[{ file, status, stale, ts }]` (capability `spec_files`) says what is known of each spec file that is still
there, by name, so that a reader can show green because it is proven and not because nothing red is listed:

| Field | Meaning |
|---|---|
| `status` | The worst status of its cases: `crash`, `timeout`, `error`, `fail`, `xpass`, `skip`, `xfail`, `pass`. A case that does not apply on this machine (n/a) does not count; a file with nothing else is `skip`. |
| `stale` | Not proven for the file as it is now: it changed since its last whole run, it never ran as a whole, or that run was not green and only a selection of its cases was seen green since. |
| `ts` | When the last run that ran the whole file started, taken before it looked at any input: a source changed after it is not tested. A file answered from the cache counts as run. `null`: unknown (a result from before 2026-12-25). |

Green is `pass` or `xfail` with `stale: false`. A run of a selection (`--filter`, `--lf`, a stop at `--maxfail`) can make a
file red, never green. A spec file without an entry is unknown: it never ran, or only in a selection that was not red.
At most 5000 files, the red ones first, and none with a path over 500 bytes; `spec_files_omitted` counts the rest.

`metrics` (capability `metrics`) is what the heavy runs of this repository cost on this machine (docs/CI.md,
"Metrics"): the lines of `metrics.jsonl` whose `repo` is the directory name, summed up like `testing stats` does.
`runs`, `minutes` (machine minutes), `first`, `last`, `backfilled` (lines entered afterwards, part of `runs`),
`kinds[{ kind, runs, minutes, median_s, wait_minutes, waited, verdicts[{ verdict, n }] }]` sorted by kind (a kind this
version does not know is `other`, a verdict that is no short word is `other`: the file is untrusted),
`days[{ day, runs, minutes, green, red }]` (the days with a run of the 90 days that end at the last run; `green` counts
the runs with a verdict `green`, `green-partial`, `clean` or `landed`, `red` those with `red` or `regression`, every
other verdict neither; both optional in the schema, an export before 2026-12-08 has neither). A day also carries
`wait_minutes` and `waited` (the wait in the queue) and `new_red` (`red` or `regression`), `known_red` and `flaky`,
these three without the narrow runs (`suite-partial`), optional as well. `cache = { selected, cached, ran, hit_rate, by_kind[{ kind, selected, cached,
ran }] }` counts the spec files of the whole runs: `suite` and the suite step of `ci`, `ci-commit` and
`ci-commit-quick` (`hit_rate` in percent or `null`); a `suite-partial` run (`--file`, a filter) is listed in `by_kind`
and left out of the sums. `steps[{ step, minutes, runs }]` sums the steps of the checks (the 20 that cost the most; the
rest, and a name that is no short word, is `other`). `pushes` is the number of pushes of main since the day of the first run, from the checkout's reflog of
`origin/main` (`null`: not known), and `runs_per_push`.
In `history.stats` a day carries `full_n`, `full_green` and `full_red` (the whole runs among its runs) and an entry of
`red_top` carries `n_full` (how many of its `n` were whole runs); both optional.
Like `history` it ends at the last run and the first day, not at the clock: an export without a new run or push is the
same bytes. `null`: no run recorded for it, or `local_read` is false. Which file: `$TESTING_METRICS_FILE`, else the
user's data folder; `TESTING_METRICS=off` exports none (a suite's children have it, so a spec never reads the user's
file).

The fleet carries the same part `metrics` for all its repositories together (capability `fleet_metrics`): the lines of
every repository of the document (one that was left out, by selection or by its data class, is not counted, nor is a
line of a repository that is not in it), `pushes` summed over their checkouts (`null` when one of them cannot be read),
`days` the sum per day: the trend of the whole fleet. `null`: no line of any of them, or `local_read` is false.

### `manifest`

The table of contents of an export folder, `testing-export.json`:
`files[{ path, sha256, bytes }]`, sorted by path. A reader reads the manifest first and checks every file against its
sum, so it never sees half an export. The folder:

```
<dir>/
  testing-export.json        kind manifest
  fleet.json                 kind fleet (export form)
  repos/<key>.json           kind repo, one per repository of the fleet
  findings/<fp>.json         testing-finding/1, one per finding the repositories name
  links.json                 kind links, the tasks that name these findings
```

### The findings and `links.json` (capability `findings`)

The red and flaky cases and the red pipeline of each exported repository are files of their own, documents of
`testing-finding/1` (see *The finding* below). The `repos/<key>.json` they belong to names them:
`findings: { fps: [<fp>...], omitted }`, or `null` when they are unknown (no local result was read, the workstation).
An engine without the capability leaves the field out, and `testing call repo` does too: there are no files beside it.

- Only a repository that is exported has findings here. A `private` or `unclassified` one gives no file and no entry in
  the manifest, and its files leave with it, also after a run of another repository.
- The text is redacted as every document of the export. A finding that still holds a path of this machine is left out.
- At most 50 findings and 64 KiB per repository: the red pipeline first, then the red cases, then the flaky ones. What
  is not in the folder is counted in `omitted`.

`links.json` is the way back: `links[{ fp, tasks[{ id, status, location }], private }]`, sorted by `fp`. `location` is
`open` or `done`. A task is named only when its area is `public` or `internal` in the `areas.json` of this device; the
others are the number `private`. No title is exported. **A finding without an entry was never asked about, which is not
the same as a finding without a task** (that one has an entry with an empty `tasks`).

The task vault (`--vault=<dir>`, else `$TASKS_VAULT`) is asked once per export, for at most 50 findings, with a limit of
15 s; under a CI service and in the processes of a suite only `--vault` names one. The export after a run of one repository asks nothing and keeps the
links there are. `answer` says what became of the question at the last whole export: `vault` (answered), `not_asked`
(there was no whole export with a finding yet), `nothing` (no finding), `no_vault`, `timeout`, `failed`. A vault that
does not answer changes nothing else: the export is written and the links of the export before stay.

A checkout of testing.nvim from before this capability refuses such a folder and leaves it as it is: `testing export`
ends with exit `2`, and after `ci commit`, `ci land` or a suite run the line is

```
export (TESTING_EXPORT_DIR): not written (testing export: <dir>/testing-export.json names a file this command never writes (findings/<fp>.json): refused); the verdict above stands
```

Its verdicts are not touched, but the folder no longer follows its runs: update that checkout (`git pull`).

### `hello` and the request on stdin (a hub)

`testing call hello` says what this engine is, for a hub that asks before its first question (the hub of
testing-desktop, through `appkit_hub::engine::CliEngine`): the head without `form`, `rev` and `digest` (it describes the
engine, not a state), `schemas` (the versions of `testing-export` it writes, as numbers: `[1]`) and `capabilities`
(`data_classes`, `finding`, `fleet`, `hello`, `manifest`, `params`, `repo`). It reads nothing. Never in an export folder.

A hub starts the engine as its child with an allow-listed environment, so the child cannot find the state folder or
the data classes of the editor by itself. It asks `testing call fleet|repo|finding --params=-` with one JSON object on
stdin (`--params=<json>` takes it inline), alone, in place of the options:

| Key | Type | Methods | What |
| --- | --- | --- | --- |
| `state_dir` | whole path | fleet, repo, finding | the state folder (as `--state-dir`) |
| `areas` | whole path | fleet, repo (with `export`), finding | the `areas.json` of the data classes; without it the child asks its own (none: nothing is released) |
| `metrics` | whole path | fleet, repo | the `metrics.jsonl` of the heavy runs, for the part `metrics`; without it the file the child's environment names (a hub's child has none: `metrics` is `null`) |
| `export` | boolean | fleet, repo | the export form (as `--export`) |
| `remote` | boolean | fleet, repo | ask the CI adapter (as `--remote`) |
| `github_token` | a GitHub token | fleet, repo, with `remote` | the token the adapter takes before `$TESTING_GITHUB_TOKEN` and `gh auth token`, for a child without an environment. Only on stdin (`--params=-`): inline it is refused, there is no switch. In no document, no message, no cache; redacted as `<TOKEN>` like every token of the adapter. `hello` names it as the capability `remote_token`. |
| `remote_max_age` | whole seconds, 1 to 86400 | fleet, repo, with `remote` | stored answers of the commit younger than this stand in for a request: however often a hub asks, GitHub is asked at most once in that time per repository. A failed request stores nothing and is tried at the next asking. |
| `sha` | 7 to 40 hex | repo, with `remote` | `ci_remote` is about this commit instead of the head of `origin/<branch>` (as `testing ci remote --sha`): `ci_remote.sha` is its long id, `state`, `run` and `os` are those of its run; a known commit without a run is `no_run`. Its answers are stored in place of those of the head, which the next asking about the head fetches again. The rest of the document stays that of the checkout. A commit the checkout does not know is exit `2`, without a document. `hello` names it as the capability `remote_sha`. |
| `include`, `exclude` | list of directory names | fleet | as `--include`, `--exclude` |
| `repo` | a key of `fleet` | repo, finding, cases | the repository below `$TESTING_REPOS_ROOT` with that key |
| `fp` | 16 hex | finding | as `--fp` |
| `telemetry` | whole path | usage | as `--telemetry` |
| `namespace`, `only`, `finding` | string | usage | as `--namespace`, `--only`, `--finding`; `state_dir` and `repo` are taken too, `areas` only with `finding`. `hello` names the method as the capability `usage`. |

The repositories root comes in `$TESTING_REPOS_ROOT`: `fleet` reads it when it is given no root, `repo`, `finding` and
`cases` find `params.repo` below it. A request that is not exactly a request of the method (not an object, an unknown key, a
wrong type, a path that is not whole or climbs with `..`, a key that is no key, more than 64 KiB, a switch beside it)
is exit `2` before anything is read.

A hub reads one document per question, so `finding` by `--params` answers with one document, kind `findings` (`form`
`export`, never in an export folder): `repo` (the key) and `findings`, the documents of `testing-finding/1` sorted by
`fp`. No finding is an empty list; an `fp` that is not there, and a repository that is not released, are exit `2`. By the
switches `finding` keeps its form, one line per finding (see *The finding* below).

`testing call cases [<dir>]` (or `cases` with `params.repo`) answers with one document, kind `cases` (`form` `export`,
never in an export folder), for an editor that marks the test cases not committed yet without running git itself:
`repo` (the key) and `files`, the files below `TESTS/cases` that differ from the last commit, sorted by `file` (the
path below the folder, with `/`), each with `state` `modified` (differs, a conflict too), `new` (untracked, or only
added to the index) or `deleted` (gone from the worktree or the index); a renamed file is its old name `deleted` and
its new name `new`, an ignored file is never named. It reads `git status` (read-only, 10 s per git question) and runs
nothing of the repository. A directory outside git and a repository without `TESTS/cases` give an empty list (exit
`0`); git out of time or failing is exit `3` with the reason on stderr, never an empty list. Beside `files` it answers
`results`: the last result of each case below `TESTS/cases` that `testing sheets run` ran on this machine (`--all`,
`--sheet`, `--list`), sorted by `file`, each with `id`, `status` (`pass`, `fail`, `skip`), `ts` (when the run of it
ended), `message` (the first failure line, or why it did not run; redacted, missing on `pass`) and `duration_ms`. Every
run keeps them in the state directory of the project (`<state>/testing/<project>/sheet-results.json`, never in the
repository; `--state-dir` / `params.state_dir` replace `stdpath('state')`, and `testing sheets run --state-dir <dir>`
keeps them there), so a hub shows them after a restart; a later
run replaces the result of each case it ran and keeps the others. A case that never ran is not listed. An engine before
this field leaves it out. `features` is the catalog `TESTS/sheets/features.lua` in its order, each with `id` and `title`,
for the choice of the field `feature`; it is missing when the repository has none or it does not load (then stderr says
why). `hello` names the document as the capability `cases`. Golden:
`TESTS/golden/testing-export-1-cases/cases.json`.

### The export folder (`testing export --out`)

```sh
nvim -n -i NONE --headless -u NONE -l scripts/testing.lua export --out <dir> [<repo>...] [--repos-root=<dir>]
     [--include=<names>] [--exclude=<names>] [--remote] [--state-dir=<dir>] [--vault=<dir>]
nvim -n -i NONE --headless -u NONE -l scripts/testing.lua ci --repos-root=<dir> ... --export=<dir>
     [--export-remote=always|never|ask]
```

**Written by itself after a final check.** With `TESTING_EXPORT_DIR` set, `testing ci commit` without `--quick` (the
final check before a push, `--wsl` too), `testing ci land` and a plain suite run of the whole suite (`scripts/test.sh`, `testing fast`; not
a selected run, not the suite step of `testing ci`, not the processes a suite starts) end with `testing export --out $TESTING_EXPORT_DIR
--repos-root=<root>` (root: `TESTING_EXPORT_REPOS_ROOT`, else `REPOS_DIR`, else the folder above the repository) and one line `export (TESTING_EXPORT_DIR): ...`. The same code and the same data classes as by
hand, reading the run's state directory: the `--state-dir` of the command line (`scripts/test.sh` names the real one
there and points `stdpath("state")` at a throwaway folder, which would hold no runs and no cases); a check in WSL2
exports from the Windows process, never from inside WSL. Nothing is committed or pushed. A failing export (another writer, a refused folder) is that line and nothing else:
the verdict and the exit code of the run stand. A selected run (`--file`, `--filter`, `--changed`, ...) writes no export since 2026-12-13
(`export (TESTING_EXPORT_DIR): not written after a selected run ...`): the export of the whole fleet took up to a minute
under load, plus up to a minute for the folder's lock, after every partial run; the hubs get the state with the next
whole run. **After `ci commit` and a suite run only the repository that ran is exported anew**: its document and its row in
`fleet.json`; the documents of the others stay byte for byte as the folder holds them (checked against the manifest),
and so do the counts of `excluded`. Two runs that end together both keep their entry (the folder is read under its
lock). Every repository is exported by `testing export` and after each `ci land`, never after `ci commit` or a suite
run. When the folder does not fit (there is none yet, a file is not the one the manifest lists, a repository in it is
gone, the one that ran is new), it stays as it is, and the line names the reason and the command that puts it right:
`not written (<reason>; the whole export puts it right: testing export --out ...)`. A repository that is no longer
released leaves the folder with the next run of any other. Every question to git has a time limit there: a repository
git does not answer for keeps its entry and is not asked a second time, and the pushes of the fleet are `null` when they
could not be read within 10 s. A run waits for another writer of the folder up to 30 s, a whole export up to a minute. Never under a CI service (`CI` set) and never for a library call of
`cli.main` (only the command-line entry arms it). Point hub-desktop's `testing_export` at the same folder and its lights
follow each push.

The folder testing-web reads (and a results repository such as `testing-results` commits): the layout above, every
document in the export form, indented by two spaces with a final line feed. The repositories are found as for
`testing call fleet`; then **only those whose data class is `public` or `internal` are exported**
(`lib.nvim.data_classes`, the per-device `areas.json` of the desktop apps, fail-closed): `private` and
`unclassified` (no entry, no `areas.json` on this device, a file that cannot be used, a lib.nvim without the reader)
are left out and counted in the fleet's `excluded` and `excluded_by`, never named. Without an `areas.json` nothing is
exported: the fleet has no repository, `classes.problem` says why, and the command says so on stderr (exit `0`).

A repository git does not answer for within its limit (10 s, a loaded machine) keeps the entry the folder holds, with a
warning; it is left out only when the folder has none.

Atomic, and nothing of someone else is touched:

- Every file that changed is written into `<dir>/.tmp-<id>/new/` first, then moved into place file by file, **the manifest last**.
  A file whose bytes did not change is not touched. A file that is replaced is moved to `<dir>/.tmp-<id>/old/` first;
  when a step fails, every file already moved is put back: the old manifest stays valid and matches every file it
  lists (exit `3`, "the folder is as it was"). Only when the folder cannot be put back either is `.tmp-<id>` kept (the
  message names it; the old files are in its `old/`). A reader that checks every file against the manifest's
  `sha256` never sees half an export, not even after a crash in the middle.
- A `.tmp-<id>` an earlier write left behind (a crash, one it could not remove, one kept because the folder could not
  be put back) can hold the documents of a repository that is no longer released, and a results repository would
  commit it: **the next write removes it first, fail-closed**, before anything else happens, and says so on stderr
  (a warning per removed folder: it may be the one a failed write named as the place of the old files). Only a
  name of the shape a write makes is a leftover (`.tmp-<pid>-<hex>`; a `.tmp-review/` of yours is never touched,
  and without a manifest it makes the folder one that is not empty). Only a plain directory whose entries are all
  of the shapes a write creates there is removed (`new/` and `old/`, below each `fleet.json`, `links.json`,
  `testing-export.json`, `repos/<key>.json` and `findings/<fp>.json`), entry by entry; one that cannot be removed fails the
  export (exit `3`, nothing written). A `.tmp-<pid>-<hex>` that holds anything else (another file, another
  directory, a link) or is no plain directory (a file, a link) refuses the folder (exit `2`, the message names the
  entry, nothing is removed: remove it by hand). A folder without a manifest that holds nothing but such leftovers
  (a crash in the very first export) is an empty one.
- One write at a time per folder. The `.tmp-<pid>-<hex>` of a write that still runs (its process is alive, or it
  is a write of the same process that is not done) is never taken for a leftover: the folder is refused (exit `2`,
  "a write that is still running", nothing is removed; try again when it is done). A pid that a dead write left
  behind and another process got since keeps the folder refused until that process ends (remove the folder by
  hand if no write runs).
- The files of repositories that are no longer exported (they left the selection, or became `private`) are moved
  to `<dir>/.tmp-<id>/old/` right before the manifest goes in, and are gone with it. When one cannot be moved (a
  reader holds it on Windows), everything is put back and the export fails (exit `3`, the old manifest still owns
  it and the next export tries again): a file of a repository never stays next to a manifest that no longer lists
  it. Only files the old manifest listed, and only of the shapes this command writes (`fleet.json`, `links.json`,
  `repos/<key>.json`, `findings/<fp>.json`), are ever replaced or removed.
- Refused with exit `2`, before anything is written: a folder that is not empty and has no `testing-export.json`
  (an empty or missing folder is fine: export into a subfolder of a results repository), a `testing-export.json`
  that is no manifest of this contract, a manifest that names another file (`../x`), a `repos` or `findings` that is a link, a
  `fleet.json` or `links.json` that the manifest does not list (in the way: every export writes them), a `.tmp-*` that is no leftover
  of a write (above).
- A `repos/<key>.json` that the manifest does not list (someone else's, or the rest of an aborted export of another
  engine) is never touched and **blocks only its own entry**: the repository of that key is left out of this export
  (counted in `excluded_by.selection`), every other one is written (exit `0`). One warning on stderr names every such
  file at once (remove them by hand if they are no one's) and the repositories left out; `testing ci --export` and
  the export after `ci commit`/`ci land` (`TESTING_EXPORT_DIR`) say it too. A reader ignores a file the manifest does
  not list. A `findings/<fp>.json` in the way leaves out only that finding (counted in `omitted`). (Until 2026-12, one such file refused the whole folder, and each refusal named only the first of them.)
- The folder's current texts are passed as `previous`: a second export of an unchanged state writes the same bytes
  and the same `digest` (nothing is moved; no git diff), whenever and on whichever system it runs.

No absolute path in any file, and no `root`: the leak detector refuses a document that still holds one (exit `3`);
the suite exports a fixture below `$HOME` and greps the folder for a drive letter, `/home/`, `/Users/`, the home
directory and the user name (with a positive control that must hit).

On the workstation (`NVIM_MACHINE_ROLE=workstation`) the export reads no local result (there are no local runs):
`local_read` is `false`; `local`, `last_green`, `ci_local`, `ci_commit`, `ci_proof` and `counts` are `null`, a repo document has no case, `spec_files` is empty and
`cases_red`/`cases_omitted` are `0` (required integers of version 1, never widened to `null`: with `local_read:
false` a client shows them as unknown); `--remote` still asks the CI adapter. Another value than `workstation` or
`default` is refused (exit `2`). The export never starts a test run, on any machine.

#### Classifying a new repository

A repository that is not in the data classes of the device is `unclassified` and is left out (the summary line says
`unclassified N`; fail-closed, so it is also missing from a hub's traffic light). To release it, add an entry to
`areas.json` of tasks-desktop (Windows `%APPDATA%/tasks-desktop/areas.json`; the file `testing export` reads through
`lib.nvim.data_classes`), keyed by the area name, with the repository directory name in `repo`:

```json
"my-new-repo": { "class": "internal", "repo": "my-new-repo" }
```

`class` is `public`, `internal` (both exported) or `private` (never exported). When unsure, use `internal`: a
repository that is public on GitHub is still fine as `internal`. A `"default"` key of the file does not classify
anything. Run `testing export --out <scratch> --repos-root=<dir>` again: `unclassified 0` means every repository found
has a class.

### A mirror repository (`testing export --mirror`)

```sh
git -C <clone> config testing.exportMachine laptop      # once per machine
nvim -n -i NONE --headless -u NONE -l scripts/testing.lua export --mirror=<clone> --repos-root=<dir> [--remote] ...
```

For a reader without a hub (testing mobile): a git repository of its own with one folder per machine, each an export
folder as `--out` writes it, with the same documents, data classes, leak check and workstation rule (`local_read: false`
there). The command writes `<clone>/<machine>/`, commits it when something changed (`export: <machine>`) and pushes. Use
a private repository. When `gh` says that the mirror is public, the command warns before it writes; when that cannot be
found out without a prompt (no `gh`, no login, a remote that is not on GitHub), a note says so. It pushes either way.

- **The name** of a machine is chosen: `testing.exportMachine` in the configuration of the clone, which no commit
  carries, or `--machine=<name>`. It is a-z, 0-9 and `-`, at most 32 characters. Without a name nothing is written; the
  host name, or a name that holds it, is refused. Every machine needs a name of its own.
- **Only its own folder.** Committed are the manifest, the files it lists and the removal of those it no longer lists. A
  clone with other uncommitted changes is refused, and so is a push when an unpushed commit changes a path outside the
  folder.
- **Only a mirror.** The clone is refused (and the push, when only the remote shows it) unless the repository holds
  nothing but folders of machines, each with a `testing-export.json`, and README, LICENSE, `.gitattributes` or
  `.gitignore`: a mistyped path does not put the export into a code repository.
- **Several machines** push to the same branch. A commit is rebased on what the others pushed, and a push that lost the
  race is sent again, up to five times; never a force push. A rebase with a conflict means that two machines use one
  name: it is taken back and nothing is pushed.
- **The bytes stay.** The clone's own `info/attributes` gets `/<machine>/** -text`, so `core.autocrlf` does not change
  the files whose sums the manifest lists.
- **The history keeps what left.** A repository that is no longer released leaves the folder, not the history of the
  mirror; a note says so. When a repository became private, create the mirror anew.

Exit `0` written and pushed (or nothing new), `2` usage, no name or the clone refused (nothing written), `3` not built,
not committed or not pushed. A commit that could not be pushed stays and goes out with the next run. Nothing calls this
command by itself.

### Redaction and paths

`last.json` keeps messages as the code under test wrote them, with absolute paths. Every free text of a document
(messages, expected, actual, notes, names, the CI adapter's notes) is redacted as the IR redacts a message
(`testing.run.inproc.redact_text`: the repository is `<REPO>`, the home directory `<HOME>`, the temporary directory
`<TMP>`, the state directory `<STATE>`, user and host name, `NAME=value` pairs of the environment), the token the CI
adapter used for the document becomes `<TOKEN>` (whatever its source: `$TESTING_GITHUB_TOKEN` or `gh auth token`, which
is no environment variable; the adapter hands it over, it masks its own error texts as well), the bare value of
every environment variable whose name says it is a secret (`TOKEN`, `SECRET`, `PASSWORD`, `AUTH`, `API_KEY`, ...; at
least 8 bytes) becomes `<ENV>`, then every absolute path left becomes `<PATH>` (a drive path, a UNC path with either
slash, a POSIX path, also right after a `>` that closes no placeholder, a `file:` URI); a failure text is cut to 4 KiB, a note to 300 bytes. That holds in both forms. The absolute `root`
exists only in the local form. Before an export-form document is handed out, a detector looks at every string and key
for the same shapes (a drive path, a UNC path with either slash, an absolute POSIX path, a `file:` URI), the home
directory and the roots of the repositories (as whole paths: `/root` is not in `rootless_spec.lua`), the token of the
CI adapter, a secret of the environment and the user name (not in the name, the key and the file of a repository, names the user chose); a finding refuses the document (`testing call` exits `3`), it is never written with the leak.

### Rules for a reader

- Refuse a higher `schema` (`testing-export/2` is a break); read a lower one.
- Ignore unknown fields: additions come within version 1 and are announced in `capabilities`.
- A missing or `null` value is unknown, never 0 (`local: null` is "no result", not "0 cases"). `cases_red` and
  `cases_omitted` of a repo with `local_read: false` are unknown too (they stay integers of version 1).
- Refuse a document bigger than 8 MiB and an unknown `kind`.
- Refuse a `fleet` in the export form whose `classes.checked` is not `true` (or that has no `classes`): every export
  form asks the data classes of the device, so such a document comes from an engine before `testing.nvim@8e623df`,
  whose `testing call --export` did not filter, and may hold repositories that must not leave the machine. The
  schema says so (`if form = "export" then classes.checked = true`, `$defs/classes_checked`); the local form, which
  stays on this machine and does not ask, may carry `checked: false`.

`testing.export.read(text)` implements the rules of reading; `testing.export.validate(doc)` checks a document against
the JSON Schema (the schema describes exactly what this version writes, so a field nobody listed fails there, not in a
reader). The suite validates every golden file and every form against it with a Lua validator of the keywords the
schema uses (`testing.export.schema`); an unknown keyword is an error of the schema, not a pass.

### Where the schema is checked, and the TypeScript types

The schema is checked twice, by two validators that must agree:

- in the suite (Neovim, no Node): `testing.export.schema`, against every golden file, every form the engine builds,
  and documents that break the contract (`TESTS/testing/export_contract_spec.lua`);
- from the outside, as a client meets it: [`contract/check.mjs`](../contract/check.mjs) with Ajv in strict mode
  (draft 2020-12, so a mistake in the schema itself fails), every file of `TESTS/golden/testing-export-1/`, and
  negative cases that must be refused. Its own CI job (`contract` in `.github/workflows/ci.yml`) runs it on every
  push and pull request; `ci-verified` moves only when it is green.

```sh
cd contract
npm ci              # the pinned versions of package-lock.json: ajv, ajv-formats, json-schema-to-typescript
npm run check       # node check.mjs: checks everything, writes nothing, exit 1 on any failure
npm run generate    # node check.mjs --write: regenerates schemas/testing-export/1/testing-export.d.ts
```

The TypeScript types for a client (testing-desktop, testing-web) are generated from the schema by
`json-schema-to-typescript` and committed as
[`schemas/testing-export/1/testing-export.d.ts`](../schemas/testing-export/1/testing-export.d.ts); `npm run check`
compares the generated text with the committed file byte for byte. A schema change is therefore: the schema, the
golden files if the engine writes something else, `npm run generate`, and the regenerated `.d.ts` in the same commit.
`contract/node_modules/` is never committed.

## The finding (`testing-finding/1`)

One finding of a repository (a red case, a flaky case, a guard, a red CI run, a lint finding, a sheet) in a redacted form
for the three actions (a task, a rule, the AI). Schema: `schemas/testing-finding/1/` (`.schema.json`, `.d.ts`); module:
`testing.finding`.

| Field | Meaning |
| --- | --- |
| `fp` | 16 hex of `sha256(kind, repo, identity)`; the identity is the case id, the check id or workflow+job, never the commit or a line number: the same failure after a commit that only moves lines has the same `fp`. |
| `kind` | `case`, `flaky`, `guard`, `ci-run`, `lint`, `sheet`, `usage` (a function that ran, with the specs that name it: only from `testing call usage --finding=<id>`, never among the findings of a run or in an export, since its `excerpt` holds numbers of use and the names of the machines). |
| `repo`, `area`, `sha`, `class` | The directory name; the area of this device's `areas.json` (`null` when no entry names the repository); the 40-hex commit or `null`; `public` or `internal`. A `private` or `unclassified` repository gives no finding (`testing call finding`: exit `2` with the reason). |
| `where` | `{ file, line }` repository-relative, or `null`. |
| `run` | `{ source: local\|ci, id, os, url }` or `null`; `url` only `https://github.com/...`. |
| `title`, `excerpt`, `repro`, `rule` | At most 120 characters; the redacted text, at most 4 KiB cut at a UTF-8 boundary (no absolute path, no home directory, no secret); a command or `null`; a rule id or `null`. |

`testing call finding [<dir>] [--fp=<16 hex>] [--state-dir=<dir>]` prints the findings of the last run of a repository, one
line of canonical JSON each (sorted by `fp`), or only the one with `--fp` (exit `2` when there is none). It reads the state
(`last.json`, `ci.json`) and runs nothing. The findings of guards, lint and sheets are built by `testing.finding.build`
from the records those parts already hold.
