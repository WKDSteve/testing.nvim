# Processes of a plugin (`testing perf`)

`testing perf` answers: **which processes does a plugin start while it is used, and what do they cost?** It runs
the test sheets of a repository ([SHEETS.md](SHEETS.md)), the feature sheets above all, in real child editors and
records every process start with its step, its caller and its time, and samples the process tree for memory and CPU.
The report lists findings (a freeze of the editor, a burst of starts, a large or long process, one that keeps running,
the same command again) and how much of the plugin's process code the run reached.

It measures, it never gates: the exit code says whether the run could be done. It does not belong in CI either (load
on a shared runner is noise); run it on a quiet machine and compare with the last run.

```
testing perf [<root>...] [--all <dir>] [--sheet <id>]... [--feature <id>]... [--real <prog,...|all>]
             [--interval <ms>] [--json <file>] [--markdown <file>] [--baseline <json>] [--keep-traces]
testing perf scan [<root>]        the spawn sites of a repository, nothing runs
```

| Option | |
|---|---|
| `<root>` | a repository (default the working directory); several may follow |
| `--all <dir>` | every repository below `<dir>` with a `.testing.lua`, one after the other |
| `--sheet <id>`, `--feature <id>` | only these sheets / the sheets of these functionalities |
| `--real <list>` | take these programs out of the sheets' `fakes` (`all`: every one); see below |
| `--interval <ms>` | how often the process tree is sampled (default 500, 100 to 60000) |
| `--json <file>` | the document `testing-perf/1` (the next run's `--baseline`) |
| `--markdown <file>` | the report; without it the report goes to stdout |
| `--baseline <json>` | an earlier `--json`: the report adds a comparison per repository |
| `--keep-traces` | keep the trace files of the children (one JSON line per start) and print where |

Exit codes: `0` done, `2` bad usage or every root refused (workspace trust, [CONFIG.md](CONFIG.md)), `3` no sheet ran.
Bad usage, before anything starts: a `<root>` that is no directory, `--all <dir>` with no root below (it does not fall
back to the current folder), an option that takes one value given twice with two values, or without its value.
On the workstation (`NVIM_MACHINE_ROLE=workstation`) the command is refused like every run. It lowers its own CPU
priority like the other heavy runs (`TESTING_PRIORITY=normal` keeps it).

## What is measured

Each rpc sheet runs as `testing sheets run` would run it: one child editor per size, the steps in order. A missing
snapshot is a failure and is never written. On top of that:

* **The spawn trace** (`testing.perf.trace`). The child installs it before the project's minimal init (the job field
  `preload` of the RPC child, `testing.child.rpc_init`), so the starts of a plugin's `setup()` are seen too. It wraps
  `vim.system`, `vim.fn.system`/`systemlist`, `jobstart`, `termopen`, `vim.uv.spawn`, `io.popen` and `os.execute`,
  and records the starts of Ex commands through their autocmds: `:terminal` (TermOpen to TermClose, `ex.terminal`;
  a terminal of `termopen`/`jobstart` counts only there), `:make`/`:grep` with an outside program (QuickFixCmdPre to
  Post, `ex.make`, `ex.grep`) and `:!`, `:{range}!`, `:r !`, `:w !` (`ex.!`: ShellCmdPost/ShellFilterPost come after the
  command only, so it is synchronous without a duration). It writes per start: when (monotonic clock), the kind, the redacted argv (temporary folders as `<TMP>`), whether the
  editor waited for it (`sync`, a `wait()`, a `jobwait()`, an `io.popen` until its handle is closed, a `vim.wait` while
  the process runs: the keys wait as long, so it goes to the newest process that ran in it, never to a language
  server; a `vim.wait` with no process running is none) and how long, how long the process ran, its directory
  (`cwd`), its pid, and the caller:
  * `site`: the first frame outside Neovim's runtime (maybe inside lib.nvim),
  * `origin`: the first frame outside lib.nvim too (the plugin's own line), `plugin`: its repository.
  * A start asked for by a sheet step itself (an RPC chunk, `<nvim>`, before any plugin frame) or by a file below
    `TESTS/` is the sheet's **preparation** (`plugin = "sheet"`): counted apart, never a finding.
* **Editors the plugin starts with a script** (`nvim ... -l <script>`: testing.nvim's own runs, tasks, rules): the
  trace puts `--cmd "lua ..."` in front of the `-l`, so that editor installs the same trace before its script runs and
  writes its starts to a file of its own (`<trace>.child-<pid>.jsonl`, one writer per file); the run reads them with
  the measured editor's (`fold_all`), on the same monotonic clock, so they fall into the step they ran in. The argv
  recorded for the start of that editor is the one the plugin gave. The trace's modules come from a loader at the end
  of the child's `package.loaders`: the plugin's own modules are found first. An editor without `-l` (an `--embed`
  child, a plain `nvim --version`) is left as it is.
* **The steps**: their bounds are taken in the parent; every start falls into a step and the size it ran at (`start`
  before the first step of a size: that size's child booting with the plugin's setup; `after` after the last). What
  starts while a size is torn down (before the next size's child) belongs to the last step of that size, not to the
  next `start`. A `burst` counts the starts of one tick of the event loop, per step and size: the trace numbers the
  ticks (starts in one callback share one, each callback planned with `vim.schedule` gets its own), so a plugin that
  spreads its starts one per tick is no burst however many a `wait` step spans; the finding names the starts of the
  step too. A trace of an older testing.nvim (without ticks) counts per step. A live sheet's guard wraps the trace; the frames of its process
  wrappers (`guard/process_net.lua`) are not taken for the caller, the rest of `guard/` is (testing.nvim measured
  itself). The trace leaves `vim.lsp` unloaded until something requires it, and `io.type` of an `io.popen` handle
  stays `"file"`.
* **The process tree** (`testing.perf.tree`): every descendant of the running editor (the child and what it starts),
  sampled every `--interval` ms. On Windows one long-lived PowerShell (`lua/testing/perf/tree.ps1`, a CIM query per
  sample); on Linux `/proc`. It adds the largest working set and the CPU seconds to the starts it saw, and which
  processes still run when the last step is done. A process shorter than the interval may be missed: the trace still
  has it with its duration.
  The script runs under the machine's execution policy (no `-ExecutionPolicy` switch). Where that refuses local,
  unsigned scripts (`Restricted`, `AllSigned`), `testing perf` says so and the memory and CPU columns stay empty.

### Findings

| Kind | When | Default |
|---|---|---|
| `freeze` | a start blocked the editor longer than | 50 ms |
| `memory` | a process's working set peaked above | 300 MB |
| `cpu` | a process used more CPU than | 10 s |
| `left` | a process the plugin started still runs after the last step (language servers are not counted) | |
| `burst` | more starts of the plugin in one tick of the event loop (in one step and size) than | 5 |
| `repeat` | the same command line again in the same directory (`cwd` of the start) and with the same input on stdin (a digest of it; one written later is never the same) within, one line per command line (`git -C a` and `git -C b` of one call site are two), unless a git that may change that repository (`add`, `reset`, `commit`, ...: any subcommand but a read such as `status`, `diff`, `log`) ran between, or a new command of the user (a `keys`, `input`, `click`, `fill`, `press` or `drag` step after the step of the first start): two commands a sheet types right after each other may start the same process each | 2000 ms |

The same call in a loop is one line with a count (grouped by kind, program and calling line). The thresholds are
`require("testing.perf.report").THRESHOLDS`.

### Coverage

`testing.perf.scan` lists the **spawn sites** of the repository's `lua/` and `plugin/`: a line that calls a primitive
(`vim.system`, `vim.fn.system`/`systemlist`, `jobstart`, `termopen`, `uv.spawn`, `io.popen`, `os.execute`,
`vim.lsp.start`; an Ex command that starts a process in the text of `vim.cmd(...)`, `vim.cmd [[...]]`,
`nvim_command(...)`, `vim.cmd.terminal()` or `vim.cmd({ cmd = "make" })`: `terminal`, `make`, `grep` (their
abbreviations, also after a modifier or a `|`) and `!`; also handed to `pcall` as a value, `pcall(vim.system, argv)`, and also wrapped onto the next line after
`(` or `vim`), or a function of lib.nvim that starts a process. Which functions of lib.nvim those are is computed from
lib.nvim itself, **per function**: a top-level function (stylua's layout: the definition and its `end` at column 0)
whose body calls a primitive, or a spawning function of its own module or of a module it requires (a fixpoint). So
`git.run_async(...)` on `local git = require("lib.nvim.git")` (or `local ok, git = pcall(require, "lib.nvim.git")`) is
a site, `autocmd.create(...)` is not, and `require("m").f` without a call (a field read) is not either; a spawning
function bound to a name of the plugin (`local status = git.status`, `M.request = helper.request`) makes its calls
sites. A primitive inside a string literal (an error message) is no site; `xpcall` counts like `pcall`.

A library function that starts a process only on some paths (an option turns it off, `require_tool(..., { silent =
true })`; only for some data, a `python_module` in a health report; a factory whose object starts later; a fallback)
says so in a comment in the comment block right above its definition:

```lua
-- testing-perf: conditional: only without silent = true
function M.require_tool(plugin, bin, opts)
```

A function that spawns only through such a function is conditional too, with the same reason; one with a start of its
own on another path is not. An unreached call of a conditional function is listed apart in the report (`Bedingte
Startstellen`, `conditional_sites` in the JSON) and not counted in the reached sites; a reached one counts as reached.

The **clipboard** is such a hint too: `vim.fn.getreg("+")`, `setreg("*", ...)` (also `fn.getreg`, `pcall(vim.fn.getreg,
name)`) and `vim.cmd('normal! "+y')` start a program through Neovim's clipboard provider when the machine's provider
is one (win32yank, pbcopy, xclip, wl-copy; not a `g:clipboard` of Lua functions). They are listed as conditional sites
`clipboard getreg(+)`; a register from a variable (`getreg(name)`, `setreg(vim.v.register, ...)`) is listed the same
way, since it can be `+`. Another register (`getreg("a")`, `getreg()`) is no site. The trace does not see the
provider's start (it runs in Vimscript), so such a site stays a hint.

A site is **reached** when any frame of a start's stack lies on it: the start's `site`, its `origin` and every
caller up to 16 frames (a call into the plugin's own wrapper counts). A wrapped call counts on its next line too.
A **tail call** (`return git.refs(...)`) loses its frame at run time; it counts as reached when a frame on a stack
calls the function it is in: a local function by an unqualified call in its own file, a module function by a call
through an alias of that module (`require`d in the caller's file, or the file's own module table), through a name
bound to that function (`local f = require("m").f`, `local f = alias.f`), or by handing it to `pcall` as a value
(`pcall(M.spawn, ...)`). A reached module function that hands on by a tail call itself (a facade, `function M.play(p)
return require("x.core").play(p) end`) reaches what it returns into, chain after chain. `return
vim.system(...):wait()` is no tail call of the site (the chained method is). A `vim.lsp.start` is recorded as a *reach* even when it starts no process (an
in-process server whose `cmd` is a function). It is a heuristic on purpose: it finds the candidates, the run proves which
were reached; an unreached site is a functionality without a sheet, a sheet that does not go far enough, or a case for
`perf` below.

In a linked Git worktree the repository is named after its main checkout (in the progress line as in the report), and the dependencies the main checkout
resolves are passed to the child editors (`$<NAME>_DIR`), as `ci commit` does.

A sheet minit that loads the plugin from a COPY (it copies `lua/` and `plugin/` to a temp folder) puts the frames
outside the repository: a frame in a file of the same content as the repository's `lua/...`/`plugin/...` counts for
that file, and the report says so (`Hinweis: Starts aus einer Kopie des Plugins (...)`). A copy with other content
does not count.

The report also lists the functionalities of the catalog (`TESTS/sheets/features.lua`) without a sheet.

## Real or a stand-in (`--real`)

By default a sheet's processes run for real (`git`, `rg`, a language server, a child editor): that is what is
measured. What a sheet replaces stays replaced: its `fakes` (a browser, `xdg-open`, the trash) and the network stubs
of its `lua` steps. Those starts are counted, not measured.

* `--real xdg-open,open` takes these programs out of the sheets' `fakes` (one with an answer too): the real program runs (a window may open).
  `--real all` takes every fake out. A sheet that reads its fake's log then fails at that step; the starts up to
  there are measured.
* The child gets `TESTING_PERF_REAL` with the list. A step can skip its own stub when the run wants the real thing:
  `if not require("testing.perf.trace").real("network") then package.loaded[...] = stub end`.

## Functionalities that are not measured by their own sheets (`perf`)

A functionality of the catalog may say why ([SHEETS.md](SHEETS.md#feature-sheets-and-the-catalog-feature-testssheetsfeatureslua)):

```lua
{ id = "media.play", title = "Play a video in mpv", perf = "manual:opens an mpv window" },
{ id = "lsp.lensline", title = "lensline over the LSP pack", perf = "user" },
{ id = "sandbox.podman", title = "Run in a container", perf = "skip:podman is not on every machine" },
```

| `perf` | Meaning | In the report |
|---|---|---|
| `"user"` | only the installed config shows it (several plugins together, a real language server on a project): a sheet with `config = "user"` of the config measures it | listed |
| `"manual:<why>"` | a GUI, an account, real network, a container: a hand run with the process tools | listed; the hand run belongs in an acceptance task |
| `"skip:<why>"` | not worth measuring, or not allowed on this machine | listed |

A marked functionality is not counted as "without a sheet".

## Sheets of a headless way (`perf = "cli"` on the sheet)

A way that exists only on the command line (`nvim -l scripts/tool.lua ...`) is measured by a sheet that calls the CLI
in the driven editor: the trace does not follow into `nvim -l` children. The CLI waits for its result there on purpose
(a command line may stay synchronous), so its starts are no freeze of the editor. The sheet says so:

```lua
return { id = "tasks.cli-ci", title = "tasks ci", feature = "tasks.cli-ci", perf = "cli", steps = { ... } }
```

Its starts are counted apart: no `freeze` and no `burst` (a `repeat`, a large or long process and one left running
are still findings), not in "Starts" and "blockiert ms" of the repository, but in the summary (`cli_starts`,
`cli_ms`: how many and how long they ran) and as a line under the overview; their programs are named `<program> (cli)`.

## lib.nvim: reached by its consumers (`--all`)

lib.nvim has no feature sheets of its own: its process helpers run when a consumer's feature calls them. A start's
stack keeps the frames inside lib.nvim (its `site` is the first frame outside it), so `testing perf --all <dir>` sums
them up: a start site of lib.nvim (the same scan as `testing perf scan <lib.nvim>`) counts as reached when a start of
any consumer had a frame on it. A consumer that runs another checkout of lib.nvim (`.deps/lib.nvim`) counts for it
when the file has the same content. A tail call in lib.nvim (`return vim.system(cmd)`) leaves no frame of its own:
the consumer's line that calls the function reaches it. The library is `<dir>/lib.nvim`, else the one `testing.deps`
resolves.

The report has a section "lib.nvim": reached of static sites, per reached site the consumers that reached it, the
unreached sites as gaps and the conditional ones apart (not counted); the JSON document has it as `lib`. A run of
single repositories has no such section, and a site in lib.nvim is never a gap of a consumer.

## Comparing runs

```
testing perf --all E:/repos --json perf-2026-11.json --markdown perf-2026-11.md
testing perf --all E:/repos --baseline perf-2026-11.json --json perf-2027-01.json --markdown perf-2027-01.md
```

The comparison shows per repository the starts of the plugin, the blocked milliseconds, the largest process and the
reached sites, each with its change.

## Limits

* Only rpc sheets are measured; browser, desktop, webview and manual sheets are listed.
* A start from Neovim's own runtime with no plugin frame (a language server started by `vim.lsp.enable`) has
  `plugin = "?"`; its argv names it.
* The sampler sees what lives at least one interval; CPU seconds of a process are read while it lives.
* Values from a loaded machine are orders of magnitude, not budgets: the report names the machine.
