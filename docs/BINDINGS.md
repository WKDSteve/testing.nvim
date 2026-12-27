# Bindings

Every keymap, user command and autocommand testing.nvim registers.

## Keymaps

None bound by default. Named actions exist, without a default key, so a user opts in:

| Action | Default | Does |
| --- | --- | --- |
| `hover` | none | Same as `:Testing hover`: the last result of the test under the cursor, in a float. |
| `run` | none | Same as `:Testing run`: the specs of the project. |
| `nearest` | none | Same as `:Testing nearest`: the case (or describe) under the cursor. |
| `debug` | none | Same as `:Testing debug`: the case under the cursor under dap.nvim. |
| `file` | none | Same as `:Testing file`: the spec of the current buffer. |
| `last` | none | Same as `:Testing last`: repeat the last run. |
| `failed` | none | Same as `:Testing failed`: only what failed last time. |
| `watch` | none | Same as `:Testing watch`: toggle the watch of the project. |

Actions are bound through `lib.nvim.bindings.keymap.register`; each can be moved or dropped:

```lua
require("testing").setup({
  keymaps = {
    hover = "<leader>th", -- <action> = "<lhs>" | { "<lhs>", ... } | false
    nearest = "<leader>tn",
    file = "<leader>tf",
  },
})
```

`keymaps = false` binds nothing at all.

### Keys of the matrix view

`:Testing surface --from=<ir.json> --matrix` opens a view with keys of its own, buffer-local to that view and bound
only while it is open. Each can be moved or dropped with `surface_view = { keys = { <action> = "<lhs>" | false } }`;
the winbar legend and the `?` cheatsheet are built from the same table.

| Action | Default | Does |
| --- | --- | --- |
| `jump` | `<CR>` | On a spec file column: open that spec file; elsewhere on a row: open the source of the entry at its line. |
| `status` | `s` | Status filter, round: all, hit, missing, untracked, ignored. |
| `kind` | `t` | Kind filter, round: all, binding, command, autocmd. |
| `export` | `e` | Write the shown rows as a tab separated file (asks for the path). |

`?` shows the cheatsheet, `q` and `<Esc>` close the view.

## User commands

| Command | Arguments | Description |
| --- | --- | --- |
| `:Testing` | none | Same as `:Testing run`. |
| `:Testing run [<root>]` | `--file=<text>` (repeatable), `--filter=<text>` (repeatable), `--reporter=<name>`, `--rtp=<dir>` (repeatable), `--config=<file>`, `--cached`, `--no-cache`, `--linked-tmp`, `--changed`, `--since=<rev>`, `--shard=<i>/<n>` | Run the spec files of the project in a headless child Neovim. `<root>` defaults to the nearest ancestor of the working directory that holds `.testing.lua`, `TESTS` or `.git`. `--cached` skips spec files whose inputs did not change since a green run (their cases are reported as cached, [CACHE.md](CACHE.md)); `--changed` / `--since=<rev>` run only the specs the working tree / that revision can reach; a run with either is a partial run (no sentinel). |
| `:Testing file [<spec>]` | `--rtp=<dir>` | Run the spec file of the current buffer (or of `<spec>`). A spec is a file named `*_spec.lua` or one the last run of the project discovered (its own `roots` and `spec_pattern`; nothing of the project is executed to tell, so before the first run such a spec is not known yet). Any other file is refused: running the spec that belongs to a source file is not implemented yet. `:Testing nearest` takes the same files. |
| `:Testing last` | none | Repeat the last `run`/`file` of this session. |
| `:Testing nearest` | `--rtp=<dir>` | Run the case under the cursor of a spec buffer: its file with `--filter=::<describes>::<name>`. On a `describe` line, the cases below it (`::<describes>::<name>::`). The positions are the ones of the discovery (tree-sitter, the line scanner where no parser loads; that one knows no end of a call and takes the last position above the cursor). A case whose name is not a string literal, or a `pending` one, falls back to its closest describe with literal names; nothing literal around the cursor, or a file of one case (dialect A to D), runs the whole file. The filter is a substring of the case id, so a sibling whose name starts with the same text runs too: more, never less. The notification says what runs. |
| `:Testing debug` | `--rtp=<dir>` | The case under the cursor (as `:Testing nearest` picks it) in a child that waits for a debugger: `--debug` ([CLI.md](CLI.md#debug)) with the osv of this editor's runtimepath. When the child names its port, dap.nvim attaches (`{ type = "nlua", request = "attach", host = "127.0.0.1", port = <port> }`); breakpoints set before (`:DapToggleBreakpoint` in the spec) stop the run there. The adapter `nlua` is yours (dap.nvim's Lua setup defines it); where none is defined, a plain server adapter for that host and port is set. No timeout: a session at a breakpoint takes its time. The verdict shows like any run when the child ends. Needs nvim-dap and osv (one-small-step-for-vimkind); without them the command says which is missing and starts nothing. |
| `:Testing failed [<root>]` | `--rtp=<dir>` | Run only what failed last time (`--lf`), in the project of the current buffer. |
| `:Testing watch` / `:Testing watch stop` | none | Toggle (stop) the watch of the project of the current buffer. While it is on, a change below `lua/`, `plugin/`, `TESTS/`, `tests/`, `test/` or `spec/` (watched with `lib.nvim.fs.watch`, recursive; Linux inotify watches the top level only) or a `:write` of a buffer below the root starts, after 300 ms of quiet, one run of the specs the uncommitted changes can reach, failed first (`--changed --ff`). Never two runs at once: a change during a run starts one more when it ends. The result shows like any run (notification, quickfix). |
| `:Testing hover` | none | The last result of what is under the cursor, in a float (the `hover` keymap action does the same). On an `it` line: status, duration, age and for a red case the first failing assertion with a small diff; on a `describe` line: the cases below it; on an `xdescribe` line: the skipped group and the cases it holds (a group, not a skipped case; its body before the first case answers with the file); on any other line of a spec: the file summary (cases green/red, slowest, last run); a file that is one case (dialect A) shows its result and every failing assertion as `file:line`. A spec path written in another buffer (a note, a task, a report) answers with the file summary. Never a stale green: an outdated result (file changed or gone, or the buffer has unsaved changes) is worded in the past tense and titled `(outdated)`; a case or file without a result says `not run yet`. Cases are matched to the text by describe path and name (cleaned the way the store keeps titles; a repeated title takes the nearest recorded line), so a file that grew above them still finds them. A line inside the body of an `it` answers with that case, also in a nested `describe`; the body of a skipped case (`xit`, `pending("x", function() ... end)`) answers with that case and its status `skip`: the body is every line from below the `it` line to above its closing line, as the Lua parser (tree-sitter) reads the call, so a long string at column 0 or unformatted code belongs to it too; where no parser loads, the body is the run of deeper-indented lines under the `it` line (formatted code, like the discovery's regex backend). The closing `end)` line, a line between two cases, a one-line `it` and a `pending("why")` without a function have no body and answer with the file. A file counts when its name matches `_spec.lua` (the default `spec_pattern`) or the store has a result for it; other files under `TESTS/` (`harness.lua`, helpers) are no specs. Only plain file buffers answer: a `fugitive://`, `oil://`, `diffview://` or `term://` buffer, a scratch buffer or a UNC path does not. The `file` preview for a path in another buffer looks at `_spec.lua` names only, before any file is touched, and leaves every other file to hover.nvim's own preview. The same text is registered with [hover.nvim](https://github.com/WKDSteve/hover.nvim) softly (no `require` at load time): a position (`:Hover show`, `on_request`, never the automatic trigger) and a `file` preview for spec paths. hover.nvim is never `require`d by `setup()` (under a lazy loader that would load it): when it is not loaded yet, a retry waits in the augroup `TestingHoverRegister` (`VimEnter`, `User LazyLoad`, `User VeryLazy`) and `:Testing hover` tries on first use; `:checkhealth testing` says registered / not registered / absent. The first line of the float is coloured `HoverError` (red) or `TestingHoverWarn` (outdated, not run; linked to `DiagnosticWarn`), both defined with `default = true`. Without hover.nvim only the command and the key exist. Size from `hover = { max_width, max_height, max_diff_lines }` ([CONFIG.md](CONFIG.md)); it applies to the float as well as to hover.nvim. Titles, messages and values are cleaned of control characters and cut. Reads `testing.state` (`docs/STATE.md`), runs nothing. |
| `:Testing terminal` | none | Repeat the last `run`/`file` (else run the project) as the job of a [terminal.nvim](https://github.com/WKDSteve/terminal.nvim) terminal named `testing`: the reporter's own output to scroll and copy, nothing parsed, no quickfix list. Needs terminal.nvim. |
| `:Testing list [<root>]` | as `run`, without `--cached` and `--reporter` | List the spec files that would run; run nothing. The list opens in a viewer. Nothing runs, so there is no result cache to skip files with and no output to format: the two flags are not offered (a wrong flag is a usage error, not a silent no-op). `--no-cache` stays for `--changed` / `--since`: it analyses every file again instead of reading the stored index. |
| `:Testing init [<root>]` | `--force`, `--plugin=<name>`, `--hooks`, `--workflow=<kind>`, `--update`, `--write` | With `--workflow=two-runner`, `two-runner-private` or `hosted`: only `.github/workflows/ci.yml` in that layout of the generator (the local runner plus a hosted macOS leg, or hosted runners only) ([WORKFLOW-CI.md](WORKFLOW-CI.md#one-pipeline-two-kinds-of-runner)); `--workflow=public` generates that file from `ci.workflow` of `.testing.lua` (kept when it exists, `--force` replaces it) ([WORKFLOW-CI.md](WORKFLOW-CI.md#generated-from-testinglua---workflowpublic)). With `--update`: bring `scripts/test.sh` and `TESTS/minimal_init.lua` to the current templates, keeping what is the repository's own; a preview with the diff, `--write` writes (a file with a risk or uncommitted changes only with `--force`) ([CLI.md](CLI.md#updating-the-setup)). Otherwise: generate `.testing.lua`, `TESTS/minimal_init.lua`, `TESTS/<plugin>/load_spec.lua`, `scripts/test.sh`, `.github/workflows/ci.yml`, `stylua.toml`, `.luacheckrc` and `.gitattributes` in `<root>` (default: the working directory). An existing file is never overwritten, it is reported as kept; `--force` replaces it. With `--hooks` it writes the hook recipes instead (`scripts/hooks/{_testing.sh,pre-push,pre-commit,claude-stop}`, never over an existing file, `--force` does not apply) and prints the three commands that are left to you (`git add`, `git update-index --chmod=+x` for `pre-push` and `pre-commit` so that a clone on Linux, macOS or WSL runs them, `git config core.hooksPath`): [HOOKS.md](HOOKS.md). |
| `:Testing migrate [<mode>] [<root>]` | `--fleet-root=<dir>` | `<mode>` is `dry-run` or `apply`. Plan the move of a plugin repository from plenary / busted / a hand-written runner to testing.nvim, specs unchanged ([MIGRATING.md](MIGRATING.md)). `dry-run` (the default) writes nothing: it opens the plan (analysis, the new `.testing.lua`, `scripts/test.sh`, `TESTS/minimal_init.lua`, the CI workflow as a diff, notes, risks) in a viewer. `apply` writes it, and refuses a repository with uncommitted changes. The first word is the mode when it is `dry-run` or `apply`, else it is the root. `--fleet-root` is the directory with the sibling `*.nvim` repositories used to map `require`s to dependencies (default: the parent of `<root>`). |
| `:Testing conformance [<root>]` | `--gate`, `--only=<ids>`, `--skip=<ids>`, `--bridge`, `--markdown` | Run the conformance checks K1..K17 on the project in a headless child Neovim and show the report ([CONFORMANCE.md](CONFORMANCE.md)). Report only unless `--gate` (or `conformance.gate` in `.testing.lua`); a failed gate is a warning with the report, not an error. |
| `:Testing surface [<root>]` | `--from=<ir.json>`, `--threshold=<n>`, `--markdown`, `--matrix`, `--csv`, `--no-tags` | List the plugin's keymaps, commands, autocmds and how much of it the specs exercised ([SURFACE.md](SURFACE.md)). Without `--from` (the IR of a tracked run) nothing is measured and the report says so. `--matrix`: entries x spec files in an interactive view (filters, jumps, export; [Keys of the matrix view](#keys-of-the-matrix-view)), as text with `--csv` (a tab separated table) or `--markdown`. |
| `:Testing budget [<root>]` | `--update`, `--allow-new`, `--factor=<x>` | Measure the performance budgets of the runner and compare them with the baseline ([PERFORMANCE.md](PERFORMANCE.md)). |
| `:Testing ci [<profile>]` | `--step=<a,b>`, `--keep-going`, `--reuse`, `--root=<dir>` | Run the pipeline of the `ci` section of `.testing.lua` ([CI.md](CI.md)) in a headless child: the output streams into the buffer `testing-ci://<repo>` (a split opens when it is not visible), the verdict is notified, and a red run fills the quickfix list with the findings of the red steps (opened only on red). The editor never blocks. `<profile>` and `--step=` complete from the project (`testing ci list`, run in a child: the editor does not execute `.testing.lua`). |
| `:Testing export [<dir>]` | `--repos-root=<dir>`, `--remote=always\|never\|ask` | Write the export folder testing-web reads (`testing export`, [CLI.md](CLI.md)) in a child; the editor stays free. Runs nothing: `:Testing ci repos --export=<dir>` runs the pipelines first. The folder comes from the argument, else from the setting `ci.export_dir`; the repositories from `--repos-root`, else from `ci.repos.roots` (without its `exclude`); `--remote` defaults to `ci.export_remote`. Says the summary when it ends, warns when no repository is released, shows warnings in a viewer. It writes and commits nothing else. |
| `:Testing act` | `--root=<dir>` | A finding of the last run to a task, a rule or the AI (`testing act`, [CLI.md](CLI.md)). The target is the current quickfix entry when it points at a finding, else the line under the cursor, else a choice of the findings. Then two steps with a heading that names the target: *what* (task, rule, AI) and *how* (the modes the target takes; skipped when there is one). Nothing is written before yes: a task and a rule are a dry run of the target's engine first, then a question; a duplicate only names the task that is already there. A rule in mode `ai-draft` opens `:Rules agent --intent=<file>` when rules.nvim is loaded. The AI gets a hand-over file in testing's own state folder and the command for Claude Code in register `+`; nothing is sent or started. |
| `:Testing lint [<check>...]` | `--file[=<a,b>]`, `--changed`, `--all`, `--fix`, `--root=<dir>` | Run the lint checks (`stylua`, `luacheck`, `luals`: the lint steps of the pipeline, or the named ones) in a headless child, `testing lint --json` ([CI.md](CI.md#testing-lint-the-linters-on-the-changed-files)). Default scope: the changed files; a bare `--file` the file of the current buffer, `--file=a.lua,b.lua` (repeatable; relative to the root or absolute) the named files as in the CLI, `--all` everything. The findings fill the quickfix list "testing lint" (opened only when there are some) and become `vim.diagnostic` in the loaded buffers, one namespace per check (`testing.lint.<check>`); a checked file without findings is cleared. `--fix` rewrites what `stylua` can fix and reloads the buffers; it is refused while a buffer of a file in its scope has unsaved changes (save first). The verdict is notified; a missing tool is named. The check names complete from the project. With `setup({ lint = { on_save = true } })` a written file is checked in the background (never `luals`), diagnostics only. |
| `:Testing ci repos` | `--force`, `--jobs=<n>`, `--profile=<name>`, `--refresh`, `--keep-going`, `--reuse`, `--repos-root=<dir>`, `--export=<dir>`, `--export-remote=always\|never\|ask` | Run the pipelines of the repositories of the setting `ci.repos` one after the other, `verify` first ([CI.md](CI.md#several-repositories)); the output streams into the buffer `testing-ci://repos-<hash>` below a live table of the repositories, red findings go to the quickfix list. `--export` writes the export folder at the end; whether it asks GitHub comes from `--export-remote` or the setting `ci.export_remote` (`ask`: a question before the run). |
| `:Testing sheet step [<sheet>]` | `--headless`, `--delay=<ms>`, `--root=<dir>` | A test sheet step by step, as with a debugger: `n` next, `c` continue (to the next breakpoint), `u` until the cursor, `b` breakpoint, `N` a note on the step where the run stands (shown in its tile, any time), `E` explain the step under the cursor with AI (ai.nvim; shows the request, sends on a yes), `a` abort, `q` close; a question (`ask`) takes `y` or `n`. A browser sheet opens a visible window unless `--headless`; an rpc sheet shows the child's screen as text under the step. Closing the buffer aborts ([SHEETS.md](SHEETS.md#step-by-step-testing-sheets-step)). |
| `:Testing ci commit [<rev>...]` | `--range=<a>..<b>`, `--since=<time>`, `--repos-root=<dir>`, `--repos`, `--base=<rev>`, `--profile=<name>`, `--force`, `--quick`, `--wsl`, `--no-wsl`, `--root=<dir>` | Check commits (default `HEAD`) in a git worktree of their own, each compared with its parent ([CI.md](CI.md#check-a-commit-testing-ci-commit)): the output streams into a live buffer, the quickfix list holds only the findings that are new at the commit. The revisions complete from the latest commits. `--since` with `--repos-root` (or `--repos`: the setting `ci.repos`) checks the new commits of several repositories. |
| `:Testing ci status` | `--root=<dir>` | The last result of the project in a viewer: the verdict, one line per step, the findings. Says when the tree changed since (`stale`). |
| `:Testing ci verify` | `--profile=<name>`, `--allow-dirty`, `--root=<dir>` | `testing ci verify` in a child: is this state already proven by a complete green run? Nothing runs. |
| `:Testing ci hook install` | `--run=<profile>`, `--verify=<profile>`, `--auto-trust`, `--no-snapshot`, `--all`, `--repos-root=<dir>`, `--root=<dir>` | Install the pre-push hook (`testing ci hook install`, [CI.md](CI.md#the-pre-push-hook)). `--all` installs it in every repository with a ci section below `--repos-root` (default `$REPOS_DIR`); the summary is notified, each repository's line shows in a viewer. |
| `:Testing ci hook remove` | `--root=<dir>` | Remove it again (a hook that is not ours stays). |
| `:Testing release` | `[<owner/repo>] [<sha>]` | Release a commit for the self-hosted runner, guided ([RUNNER-GUARD.md](RUNNER-GUARD.md#releasing-a-commit)): choose the repository (this folder first) and the commit (the last 10), read what changed since the last reviewed commit in a scratch buffer (files to look at closely highlighted), answer one question; then the release and the re-run of the failed runs. Each step is a child `testing ci release ... --json`: the editor never waits. Esc or "no" releases nothing; without a UI nothing is released. |
| `:Testing assistant` | | A menu of the assistants, started from the choice (for now the release of a commit, `:Testing release`). |
| `:Testing cache stats [<root>]` | none | Show entries, size and directory of the result cache of the project, asked of a child (`--cache-stats`), so it is the folder the runs use (`cache.project_key`, `TESTING_CACHE_HOME`). For a repository that is not trusted `.testing.lua` is not executed and nobody is asked: the editor counts, and the message says when the file names another folder. |
| `:Testing cache clear [<root>]` | none | Delete the result cache of the project, in a child as a run (`--cache-clear`), so it is the folder the runs use (`cache.project_key`, `TESTING_CACHE_HOME`); the message names it. A repository that is not trusted is asked about, or nothing is deleted. It is regenerable: deleting it costs time, never correctness. |
| `:Testing health` | none | Run `:checkhealth testing`. Its section "last run" reports the stored result of the project of the current directory (`testing.health.last_run`, below). |
| `:Testing config` | none | Show the effective configuration. |
| `:Testing doctor [<root>]` | none | Show the project's resolved `.testing.lua` and where each dependency was found (or all four places that were searched). |

A word a command does not know refuses the whole call, and nothing is done (`unexpected argument`): `act`,
`assistant`, `budget`, `cache clear`, `ci`, `ci hook install`, `ci hook remove`, `ci repos`, `export`, `init`,
`migrate`, `release`, `sheet step`, `watch` and `watch stop`, the commands that remove or change something or start what
does. `sheet step` also refuses `--root` or `--delay` given twice with two values.

`:Testing` is one compound command (`lib.nvim.bindings.usercmd.composer`):
subcommands, `--flags` and their values are completed with `<Tab>`, and a wrong
subcommand prints the usage. The lists are computed when you press the key:
`--reporter=` offers the reporters the plugin has at that moment and `--file=`
offers the spec files of the project as they are now: the list the last run
discovered (so a project with its own `roots` or `spec_pattern` gets its
`TESTS/units.lua` offered, and a file that is gone since is left out) plus the
files named `*_spec.lua` below `TESTS` that the run did not list and that were
written since. Before the first run it is the files found by name. Nothing of
the project is executed for it, and the result file is read again only when it
changed (the view `tests` of a tree shows the same list). The command is
registered when the plugin loads (`plugin/testing.lua`) and again, harmlessly,
by `setup()`.

Every flag carries a one-line `desc`: the text next to it in lib.nvim's option
cheatsheet (opt-in there: `composer.setup({ help = { enable = true, keymap = ... } })`,
then press the key on the command line). A positional argument says what it is
for too: `DIR` and `FILE` explain themselves, `migrate`'s `[mode]` carries the
text of its argument type.
`TESTS/testing/usrcmds_help_spec.lua` fails for a flag or an argument without one.

Runs never happen in the editor's own process. The driver
(`scripts/testing.lua`) is started as a child with an argument list (no shell,
every value its own argument) and the project root as its working directory. The
result is shown as one notification and, when something failed, as a quickfix
list (`:copen`) with one entry per failed case, pointing at the failing
assertion, and as a diagnostic at the same line (namespace `testing`, severity ERROR; every file the run
touched is set anew, so a file that is green now loses its diagnostics, while files the run did not touch keep
theirs; `setup({ diagnostics = false })` keeps only the quickfix list). The verdict is the child's exit code: 0 green, 1 failed, 2 usage or
configuration error, 3 infrastructure error; a summary is only ever "green" for
code 0, and a run that produced no readable result says so instead of "0 failed".

A run in a root that is not trusted ([CONFIG.md](CONFIG.md#workspace-trust)) ends with exit 2 before anything of
the project runs. `:Testing <cmd>` and `:Testing ci` then ask once (`vim.ui.select`, the harmless answer first): *No* (or closing the
question) leaves the refusal as the verdict; *Only this time* starts the same run again with `--trust-once` (trusted for
that run, nothing stored, the next run asks again); *Yes, trust it and save that* stores the root like
`testing trust add <root>` and starts the same run again. A second refusal of the run that follows is not asked about again,
and a headless nvim (no UI) is never asked. `:Testing ci repos` asks once for all of them before it starts (*Yes, trust them and save that*
stores every untrusted repository of the run; *Only this time* is not offered for several repositories; *No* starts the run anyway, and an untrusted repository is then an
`error` row of its table, as on the command line: `testing trust add <dir>`, or list the parent in `TESTING_TRUST_ROOTS`).

No subcommand takes a range or a count: there is no text to act on and nothing
to repeat. `:Testing last` is the repeat.

The Lua API behind them: `require("testing").run(opts, on_done)`,
`require("testing").scaffold(root, opts)` and, for `:Testing migrate`,
`require("testing.migrate")` (`analyze`, `plan`, `render`, `to_json`, `apply`, `main`).

`:Testing migrate` runs in this editor's process: it only reads files (and, with `apply`,
writes the few files of the plan), so it needs no child process. Completion offers `dry-run`,
`apply` and directories for the first word and directories for the root. The result is
one notification (the count and whether anything was written) plus the full plan in the viewer.

## Command-line entry

Not a Neovim binding, but the other way in: `nvim -n -i NONE --headless -u NONE -l scripts/testing.lua
<root> [--json <file>] [--rtp <dir>] [--only <text>] [--sentinel <name>] [--no-timings]`, and
`testing migrate [dry-run|apply] [<path>] [--json] [--markdown] [--check] [--fleet-root=<dir>]`
(exit 0 done, 1 `--check` found work, 2 refused or bad usage, 3 unreadable root). Options and
exit codes are in the README and in `:help testing-cli`. It registers no command, keymap or
autocommand in an interactive session.

## Context menu (ui.nvim)

With [ui.nvim](https://github.com/WKDSteve/ui.nvim)'s right-click menu on (`ui.menu`), a spec buffer (a file buffer
whose name ends in `_spec.lua`, or that the last run discovered, below its project root: exactly the files `:Testing file` and `:Testing nearest` take,
so no row is offered that its command would refuse) has a fly-out `Testing` with three rows, each one of the commands
above:

| Row | Runs |
| --- | --- |
| Run the test here | `:Testing nearest`: the case (or describe) under the cursor |
| Test this file | `:Testing file` |
| Show the last result | `:Testing hover`: the last result of what is under the cursor, in a float |

In any other buffer the fly-out is not there. `setup()` registers the module `testing.integrations.menu` with
`ui.menu.register_contributor` once per session (for Lua buffers); without ui.nvim nothing happens and nothing fails.
`setup({ integrations = { ui_menu = false } })` keeps the rows out (read when the menu opens), as does ui.nvim's own
`menu = { integrations = { testing = false } }`.

## Health of other plugins

`require("testing.health").last_run(plugin)` reports the last recorded test run of a plugin into the
`:checkhealth` section that is open, for the `health.lua` of any plugin:

```lua
-- lua/myplugin/health.lua
return {
  check = function()
    vim.health.start("myplugin: tests")
    local ok, testing = pcall(require, "testing.health")
    if ok then
      testing.last_run("myplugin") -- a name on the runtimepath (myplugin, myplugin.nvim, nvim-myplugin) or a directory
    end
  end,
}
```

None recorded is `info`, red cases are `warn` with `:Testing failed <root>` as the advice, a green run is `ok`, spec
files changed since their result add an `info`. It reads the stored result only (`testing.state`, [STATE.md](STATE.md)):
nothing runs and no plugin is loaded. It returns the numbers (`root`, `run`, `ts`, `partial`, `cases`, `failed`,
`stale`, `summary`), or nil and the reason when the plugin is not found.

## Statusline

`require("testing.ci.editor").statusline()` returns the text for the project of the current buffer: `ci: ✓ full @abc1234`,
`ci: ✗ luacheck`, `ci: ~ fast` (green but partial), `ci: ! infra`, `ci: … full` while a run is going, and `stale`
appended when the tree is no longer the one the result was for. It reads the cached result only and starts nothing,
except one asynchronous refresh (`editor.refresh(root)`) the first time a project is asked about; a run refreshes it
when it ends. Example (lualine): `{ function() return require("testing.ci.editor").statusline() end }`.

`require("testing.statusline").statusline()` is the same for the last test run of the project: `test: ✓ 42` (42
cases, none red), `test: ✗ 3` (3 red cases), `stale` appended when a spec file changed since its result, `watch` when
`:Testing watch` is on, and `…` in front while a watch run goes. "" without a result and without a watch. It reads
the result every run writes (`testing.state`, from the editor or a terminal) and blocks on nothing large: every 5
seconds (`statusline.REFRESH_AFTER`) one `stat` of `last.json`, the file read only when it changed, and one `stat`
per spec file for `stale`. It never loads the watch module. Example (ui.nvim module):
`testing_run = function() return package.loaded["testing"] and require("testing.statusline").statusline() or "" end`;
ui.nvim ships it as the module `testing_verdict`, which also draws again on `User TestingRunDone`.

## Events

`User TestingRunDone` is fired when a run started from this editor has ended: `:Testing run` and its relatives
(`file`, `nearest`, `failed`, `last`, `watch`, `debug`, `require("testing").run`) and the pipeline `:Testing ci`. `ev.data`:

| Field | |
| --- | --- |
| `root` | The project, absolute, forward slashes. |
| `kind` | `"run"` (specs) or `"ci"` (the pipeline). |
| `verdict` | `"green"`, `"red"`, `"partial"` (a green pipeline that left steps out) or `"none"` (no verdict: a usage error, a crash, a kill, a project that is not trusted). A run of selected specs is green when those passed. |
| `ms` | How long it took, in milliseconds. |

```lua
vim.api.nvim_create_autocmd("User", {
  pattern = "TestingRunDone",
  callback = function(ev)
    vim.print(ev.data) -- { root = "E:/repos/x.nvim", kind = "run", verdict = "green", ms = 1830 }
  end,
})
```

It comes after the result was written, on the main loop; both statusline components show the new result when it is
heard. An autocommand that raises changes nothing about the run. A run in a terminal, in the CI or in another Neovim
sends nothing here, and neither do `:Testing terminal`, `:Testing ci commit` and `:Testing ci repos`.

## Autocommands

| Event | Group | Does |
| --- | --- | --- |
| `VimEnter`, `User LazyLoad`, `User VeryLazy` | `TestingHoverRegister` | Only while hover.nvim is not loaded yet at `setup()`: register the hover with it once it is (see `:Testing hover` above). The group is removed then. |
