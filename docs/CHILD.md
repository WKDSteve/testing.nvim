# The RPC child (`testing.rpc`)

A spec can start an **embedded, headless, isolated Neovim** and drive it the way a user (or Playwright)
would: type keys, click, wait until it is idle, read the screen, look at what it notified. This is
the surface for tests of plugins that need a real editor (UI, mappings, timers, floats), as opposed to
the per-file child of `--isolated file`, which runs a whole spec file in a fresh editor
([lua/testing/child/README.md](../lua/testing/child/README.md)).

```lua
local rpc = require("testing.rpc")

local child, err = rpc.spawn({ minit = "TESTS/minimal_init.lua" })
assert(child, err)

child.lua("require('myplugin').setup({})")
child.feed("ihello<Esc>")                       -- typed, runs to completion
child.input("gz")                               -- typed, NOT processed yet
child.settle(1000)                              -- wait for the editor to be idle
eq(child.lua_get("vim.g.result"), "done")
eq(child.screen().lines[1]:sub(1, 5), "hello")
child.kill()
```

`spawn` returns `child, nil` or `nil, err`; a handle that is not killed is killed when the editor
quits. Every call is **synchronous** from the spec's point of view (the caller waits with `vim.wait`,
the event loop keeps running) and has a **timeout**.

## Starting

```
nvim --embed --headless --clean -n -i NONE -u <testing/child/rpc_init.lua>   (ui = "before-enter": without --headless)
```

The command line is constant; everything variable travels in a JSON job file named by
`$TESTING_CHILD_JOB` (removed from the environment before your code runs). `rpc_init.lua` puts the
runtimepath in order and then runs **your minit** (`minit`), exactly like `-u minimal_init.lua`; a
minit that raises ends the child with exit code 3 and `spawn` returns `nil, "the child did not start:
..."` with the minit's own error. There is no `--listen`: nvim still opens its default server (a named
pipe on Windows, a socket in the private `XDG_RUNTIME_DIR` elsewhere), nothing here uses it.

| Option | Default | |
|---|---|---|
| `root` | cwd | working directory of the child, base of `<REPO>` in a trace |
| `minit` | none | absolute path of the project's minimal init |
| `args` | none | arguments after the editor's own (`+cmd`, a file): the child's command line, a list without a shell |
| `rtp_prepend`, `rtp` | this checkout + lib.nvim | runtimepath entries; the FIRST entry of `rtp_prepend` wins |
| `env_allow`, `extra_env`, `parent_env` | none | see Environment |
| `deterministic` | `true` | `LANG`/`LC_ALL=C.UTF-8`, `TZ=UTC`; `false` passes the parent's through |
| `call_timeout_ms` | 10000 | timeout of one call; changeable later: `child.call_timeout_ms = 30000` |
| `boot_timeout_ms` | 20000 | start plus the project's minit |
| `kill_on_timeout` | `true` | a call that times out kills the child (see Timeouts) |
| `watch_prompts` | `false` | a call held back by a prompt of the child (hit-enter, more, `confirm()`) fails at once with `testing.rpc: the child shows a <name> prompt (mode <m>): ...` instead of running into its timeout, and `screen()` reads a prompt from the UI; the child lives on (test sheets set it) |
| `ui` | `"after-start"` | when the UI is attached: with the first `screen()`, after the start (the editor runs `--headless`, `nvim_list_uis()` is empty at `VimEnter`), or `"before-enter"`: `--embed` without `--headless`, the editor waits for `nvim_ui_attach` before it sources its startup files (`rpc_init` too) and has its UI at `VimEnter`, as a start in a terminal or a GUI; the boot request follows the attach (a test sheet with `ui = "before-enter"` sets it) |
| `prompts` | `"cancel"` | `input()`, `confirm()`, ... answer "cancelled" (`"real"`: left alone; a test sheet with `prompts = "real"` sets it) |
| `notify_passthrough` | `true` | `vim.notify` is captured AND passed on |
| `track_schedule` | `true` | count scheduled callbacks (for `settle`) |
| `ts_sync` | `true` (`false` with `user_config`) | treesitter parses synchronously (`vim.g._ts_force_sync_parsing`, unless the child already set it); a real config and `testing perf` parse in steps as a real editor |
| `guard` | `{ repo = root }` | config for `testing.guard.install`; `false` installs no guard |
| `size` | `{ rows = 24, cols = 80 }` | screen size used by `screen()` |
| `trace_dir`, `run_dir`, `trace_name` | temp dir | where the trace goes, see Trace |

## Environment, determinism, sandbox

* An **allowlist**, not a copy (`testing.child.env`): `PATH`, `HOME`, `SystemRoot`, ... plus what you
  name in `env_allow` (`"MAGICK_*"`). `GITHUB_TOKEN`, `*_API_KEY`, `$NVIM`, `$NVIM_LISTEN_ADDRESS` and
  everything starting with `NVIM` never reach the child (not even through `env_allow`).
* **Determinism**: `LANG`, `LC_ALL` = `C.UTF-8` and `TZ` = `UTC` are SET; the parent's `LANGUAGE` and
  other `LC_*` are dropped. A spec behaves the same on every machine. `deterministic = false` opts out.
* **Sandbox**: one directory `testing-child-<pid>-<n>` below the temp dir with `config`, `data`,
  `state`, `cache`, `run`, `tmp`; `XDG_*`, `TEMP`/`TMP`/`TMPDIR` point into it, so `stdpath()` and
  `tempname()` never touch the real ones; the editor's log (`NVIM_LOG_FILE`) is in it. Removed by
  `kill()` and when the process ended. `HOME` stays real (git needs it). On Windows the base is
  taken in its long form (`fs_realpath`): a parent `TEMP` in the 8.3 short form (`C:\Users\STEFAN~1\...`)
  would otherwise reach the child, and `glob()` finds nothing below such a path.
* **Clipboard**: `+` and `*` are two stores inside the child (`testing.child.clipboard`, installed
  before the project's `minit`; a `minit` that sets `g:clipboard` itself wins). Without it the editor
  finds a clipboard tool on the first register access (`win32yank` ships with the Windows build) and a
  spec's `setreg("+", ...)` overwrites the developer's system clipboard. The headless CLI host gets the
  same stores before the `minit` of an in-process run; `:Testing` starts such a headless runner too,
  specs never run in your editor's process. Where the fake cannot go in (the provider already ran),
  the run says so on stderr (`the fake clipboard is not in place`). An rpc child, with either value of `ui`,
  does not start then: a `--cmd` of its `args` used `+` or `*` before the fake was there. The one exception is the child of a
  test sheet with `clipboard = "real"` (`real_clipboard` of `testing.rpc.spawn`): it gets the machine's
  clipboard on purpose, and the sheet puts it back ([SHEETS.md](SHEETS.md#the-real-clipboard-copy-clipboard)).
* **Isolated home** (opt-in: `isolate_home = true`, `--isolate-home`): the sandbox gets a `home`
  directory; `HOME`, `USERPROFILE` point there, `APPDATA`/`LOCALAPPDATA` below it, `HOMEDRIVE`/`HOMEPATH`
  name it too (Windows; libuv would otherwise copy the parent's into the child) or are removed. `~` and
  `vim.uv.os_homedir()` of a spec are then the sandbox. Tools that need the user's identity (git with
  `~/.gitconfig`) do not find it: that is why it is off by default.
* **Behind a link** (`--linked-tmp`): the sandbox lies below a link to its real folder, and the child proves it when it
  boots ([ISOLATION.md](ISOLATION.md#a-temp-folder-behind-a-link---linked-tmp)).

## The handle

| Member | |
|---|---|
| `lua(code, ...)` | run Lua (`nvim_exec_lua`); `...` are the chunk's arguments (a `nil` arrives as `vim.NIL`); returns the value |
| `lua_get(expr, ...)` | value of a Lua expression: `child.lua_get("vim.fn.line('.')")` |
| `api.nvim_*(...)`, `fn.name(...)`, `cmd(c)`, `cmd_capture(c)` | the API (the `nvim_` prefix is optional), `vim.fn`, `:command` (and its output) |
| `o`, `bo`, `wo`, `g`, `b`, `w`, `t`, `v`, `env` | `vim.o` ... `vim.env`: `child.o.lines`, `child.g.x = 1`; `b`/`bo` mean the **current** buffer, `w`/`wo` the current window, at the moment of the call |
| `input(keys)` | `nvim_input`: typed like a user, queued; returns before the keys are processed |
| `feed(keys, {remap=, typed=})` | `nvim_feedkeys` with `x`: the typeahead is drained before it returns; `<Esc>` names are translated; mappings apply |
| `mouse(button, action, mods, row, col, grid?)` | `nvim_input_mouse`; 0-based screen cells |
| `settle(timeout_ms, {raise=, rounds=, interval_ms=})` | wait until idle: `true`, or `false, why` |
| `screen()` | `{ size, cursor, mode, lines, attrs, text, cells, cell_attrs, hl }`; compare it with a file through `testing.screen`, check a place with `screen.hl_check` |
| `prompt()` | the mode of the prompt the child stands in (`r` hit-enter, `rm` more, `r?` `confirm()`; `require("testing.rpc").PROMPTS` names them), nil when none: `nvim_get_mode`, which the editor answers also in a prompt; a hit-enter counts only while the editor waits for input (`blocking`), not one it passes while it still works through keys (`require("testing.rpc").prompt_mode`); Neovim 0.13 and later report `blocking` false in a waiting hit-enter too (it processes events there), so a mode `r` without it is confirmed with a request that is not fast, which only a waiting prompt answers while it is still `r` (`require("testing.rpc").waiting_prompt`) |
| `ui_screen(mode?)` | the screen as the attached UI was last told it (redraw events, no call into the child), the shape of `screen()` with `from_ui = true`; nil before the UI drew |
| `ui_quiet_ms()` | milliseconds since a redraw last changed a cell or the cursor of that screen (a redraw of the same picture does not count); nil before the UI drew. The `steady` step of a sheet waits on it |
| `notifies({clear=})`, `prompts({clear=})` | what the child notified / what it answered with "cancelled" |
| `messages()` | the lines of `:messages` |
| `effects()` | the guard's ledger `{ spawned, network, fs_outside_tmp }` (empty without a guard) |
| `guard.<method>(...)` | forward to the guard handle in the child: `guard.begin_case(ctx)`, `guard.end_case()`, `guard.collect()`, `guard.answer_prompts(...)` (plain data only) |
| `request(method, args?, timeout_ms?)` | raw msgpack-rpc call |
| `alive()`, `ensure_alive()`, `status()` | liveness (never raises / raises `child died: ...` / `{ state = running\|exited\|killed\|crashed, exit, exit_text, kill_reason }`) |
| `stderr()`, `trace()`, `write_trace(reason?)`, `trace_artifact()` | see Trace |
| `reset()`, `restart()`, `kill()`, `close_stdin()` | see Lifecycle |
| `pid`, `sandbox`, `dirs`, `boot_info()`, `rebaseline()` | facts and the settle baseline |

Return values: a `vim.NIL` at the top of a result becomes `nil`; buffer, window and tab handles are
plain integers and are **never cached** by the driver: the child checks them when the call executes
(`Invalid buffer id: 9999` is the child's message), and the accessors `b`, `w`, `bo`, `wo` re-resolve
"current" every time. An empty Lua table that nvim wants as a dictionary (`nvim_get_option_value("lines",
{})`) is converted from the API metadata.

**Errors from the child** raise in the parent with the child's message and Lua traceback:
`child error in nvim_exec_lua: Lua: ...: boom` + `stack traceback:`. The child survives them.

## `feed` versus `input`

`feed` is `nvim_feedkeys(keys, "mtx")`: keys are handled as typed, mappings apply, and the call returns
when the typeahead is empty. Work a mapping *starts* (a timer, a job, `vim.schedule`) is not part of
that. `input` queues the keys and returns at once. In both cases `settle` is how a spec waits for the
rest. Keys that leave an operator pending or wait for a prompt are the spec's responsibility: use
`<Esc>` or answer them.

## `settle(timeout_ms)`: what "idle" means, and what it does not know

The Playwright "networkidle" for Neovim. It polls a probe in the child every few milliseconds and
returns `true` after **two consecutive quiet probes**. A probe is quiet when:

1. no typed key waits (`getchar(1) == 0`),
2. no mode waits for the user (`nvim_get_mode().blocking`; a waiting hit-enter prompt of Neovim 0.13 and later, which
   says `blocking` false, through `prompt()`),
3. no callback scheduled with `vim.schedule` is pending (counted through a wrapper of `vim.schedule`
   installed at start),
4. no more libuv handles per type (timers, jobs, pipes, fs watchers, ...) are active than at the
   **baseline** taken right after the minit. nvim's own `signal`, `async`, `tty`, `idle`, `check`, `prepare`
   handles are ignored.

Otherwise it returns `false, "not idle after N ms: handles (timer=1)"` (`raise = true` raises that). A pending
`vim.schedule` is named by where it was scheduled: `scheduled 1; scheduled_by (vim/treesitter/languagetree.lua:600=1)`.

A hit-enter prompt is never idle. With `watch_prompts` settle raises its message at once. Without it, Neovim up to
0.12 holds the probe back until its timeout; from 0.13 the editor answers in the prompt, and settle returns
`false, "not idle after N ms: hit-enter prompt (mode r)"`. There a prompt counts when two probes in a row find it, so
one the keys only pass changes nothing.

Treesitter parses in steps of 3 ms and schedules the next one, so a long buffer with a highlighter kept `settle` at
`scheduled 1` on a loaded machine although the plugin was done. The child therefore parses synchronously
(`ts_sync`, default on: `vim.g._ts_force_sync_parsing = true`; the highlights are the same). A spec about the
stepwise parse itself starts the child with `ts_sync = false` or sets the variable back to `false`.
**What it cannot know:** a callback scheduled through a reference to `vim.schedule` taken before the
boot ran (a plugin's `local schedule = vim.schedule` at load time); work a plugin has not started yet (a
debounce that arms its timer on the next event); work in other processes; a plugin that keeps a
periodic timer for ever (it never settles: the message names the handle type; call `rebaseline()`
after the plugin was set up to accept it). A half typed mapping (`gq` of `gqq`) is busy until
`timeoutlen` ran out, because its timer is a handle. It is a heuristic for "nothing the editor
started is still running", not a proof.

## `screen()`

Attaches a UI on first use (`size`), forces a redraw and reads the grid with `screenstring()` /
`screenattr()`. `lines[r]` is row r (one character per cell), `text` the same with trailing blanks cut,
`attrs[r]` one letter per cell: space = no highlight, otherwise one letter per **distinct** attribute in
order of first appearance, one letter per **look** (two groups that look the same share a letter, as they always
did). Underneath, `hl_attrs[r]` / `hl_cell_attrs[r]` have one letter per **attribute** (with `ext_hlstate` the editor
keeps one per group), and `hl[letter]` says what such a letter is: `groups` (the highlight groups the attribute is
made of, a linked group by the group it ends in), `fg`, `bg`, `sp` (`#rrggbb` as drawn: the default colours where
the attribute has none, swapped for `reverse`) and the styles `bold`, `italic`, `underline`, `undercurl`,
`strikethrough`, `reverse`; `hl[" "]` is a cell without a highlight. `look_groups[letter]` are the groups drawn with
a letter of `attrs`. The UI is attached with `ext_linegrid` and `ext_hlstate`, and the harness keeps what its
`hl_attr_define` events say (a restart starts that anew). The colours of a float with `winblend` or of the popup
menu with `pumblend` are those before blending (the groups are right). `cursor` is the screen cursor (1-based).
`cells[r]` and `cell_attrs[r]` are the same row by **screen column**: one entry per column, `""` (attribute
`' '`) for the second cell of a wide character, so a column number means the same cell as on the screen.

A prompt (hit-enter, more, `confirm()`) holds every call back until it is answered, `screen()` too. With
`watch_prompts` it asks `nvim_get_mode` first and, in a prompt, answers from what the UI was told
(`grid_line`, `grid_scroll`, ... up to the last `flush`; `ui_screen()`): the same rows, letters and cursor, `mode` is
the prompt's, and `from_ui = true` says where it came from. In a prompt `screen()` waits (at most 2 s) for a picture
that shows it: a callback that redraws during a `confirm()` sends one without the line of the choices first.

From Neovim 0.13 a hit-enter prompt holds nothing back: the editor runs the call there and answers. With `watch_prompts`
the call fails all the same, with the same message: in front of each call the mode is asked by a request the editor
answers in the same place (sent together, no round trip more), and a call that caused the prompt is found while it
waits. A prompt counts when it is found twice in a row. The call itself has run then; up to 0.12 it runs once the prompt
is answered.

The start is checked the same way: `spawn` asks once more right after the boot request was answered, and a prompt open
then fails the start as up to 0.12. One that comes up later (a timer, a scheduled message) fails the next call instead,
as a prompt of that call. `spawn_async` does not look for a prompt, on any version.

## Screen snapshots (`testing.screen`)

The assertion half of the klicker: a screen is compared with a reviewed text file, like a Playwright
screenshot, but as characters plus attribute letters (deterministic, diffable, no fonts).

```lua
local screen = require("testing.screen")

child.feed(":lua require('ui.kit').confirm({ question = 'Delete?' })<CR>")
child.settle(2000)
screen.expect(H.ok, "confirm.80x24", child.screen(), {
  masks = { "%d%d:%d%d", { row = 24 } },     -- a clock anywhere; the whole command line
})
-- busted style: screen.check("confirm.80x24", child.screen(), opts) raises on a failure
```

The file is `TESTS/__snapshots__/<spec>/<name>.snap` (`<spec>` = the spec path without `TESTS/` and `.lua`; the
directory is `opts.dir`, the spec file is found on the call stack or given as `opts.file`):

```
testing.nvim screen v1
size: 80x24
cursor: 12,35
mode: n
--- text
01|
02|  Delete?
...
--- attrs
01|
02|aaaaaaaaaaa
...
```

Trailing blanks are cut in both blocks, line endings are LF (a CRLF checkout still matches). What a run does:

| Situation | Result |
|---|---|
| the file has the same bytes | pass |
| no file, not on CI | the file is **written**, pass, the message says so (review and commit it) |
| no file, `CI` set | **fail**: CI never writes a snapshot |
| it differs | **fail**, the message shows the first 12 differing lines (`-` file, `+` screen) |
| it differs, `--update-snapshots` (or `opts.update`, `TESTING_UPDATE_SNAPSHOTS=1`) | the file is rewritten, pass |
| the file is a link, a folder, larger than 1 MiB, or lies behind a linked folder outside the project | **fail**, nothing is shown or written |

**A snapshot is untrusted input** (SEC-33, like the cache entries): a pull request can write it, and CI prints the
diff into its log. So only a plain file inside the project is read (links of the folders on the way resolved; a
new file is not written through a linked folder either), at most `screen.MAX_BYTES` (1 MiB), and a control
character of the file reaches the message only as `\xNN` (no escape sequence reaches a terminal or a log viewer).

**Masks** hide what changes between runs. A string is a Lua pattern (`"%d%d:%d%d"`), `{ text = "..." }` a
literal, `{ row = 24 }` a whole row, `{ row = 1, col = 70, cols = 11, rows = 1 }` a rectangle of screen cells
(1-based). A masked cell is `#` in both blocks; masking either half of a wide character masks both. Attribute
letters are given again after masking, so a masked clock with a highlight of its own does not shift the letters
of everything behind it. `roots = { repo =, home =, tmp =, state = }` (`<REPO>`, `<HOME>`, `<TMP>`, `<STATE>`) and `replace = { { from =, to = } }` put
placeholders in the text rows (this changes their width, not the width of the attribute rows); `cursor = false`,
`mode = false` leave those lines out.

**Groups**: `groups = true` adds a block `--- groups` after the attributes, one line per letter with the groups it is
made of: every group drawn with that look (`a DiffText`, `b Comment+CursorLine`, `-` for none, `?` past the 52
letters), so a snapshot also fails when a text keeps its look but loses its group. Only the letters left after
masking are listed (a masked cell has no group). Without it the file is as before: old snapshots stay valid.

**A place, checked**: `screen.hl_check(shot, want, resolved)` checks every cell of `want.text` (its first appearance
on the screen) or of `want.row`, `want.col` (`want.cols` wide) against `group`, `fg`, `bg`, `sp` and the styles; it
returns nil or one line: `row 3, cell 5 ("c") has groups DiffAdd, fg #a0ffa0; expected group DiffText`. `resolved`
is the group `want.group` ends in after its links (a sheet asks the child for it).

Make screens comparable across machines with the child's options: a fixed `size` per snapshot (name it in the
snapshot name, `confirm.80x24`; a name is letters, digits, `_`, `-` and inner dots, up to 100 characters, and neither ends in a dot nor starts with a Windows device name such as `con` or `nul.x`, because the name becomes a file name on every platform), the deterministic locale and time zone (default), and a colour scheme the
minit sets. The cache key of a spec that loads `testing.screen` (a literal `require`, in the spec or in a project file it
loads) contains the snapshot folder of that spec (`<dir>/<spec>/`) by itself; `dir` is `.testing.lua`
`snapshots.dir` (handed down in `TESTING_SNAPSHOTS_DIR`), else `opts.dir`, else the default. A snapshot that another
spec's folder holds, or one read through a path the scanner cannot follow, still needs `-- @cache-inputs`. There are no
value snapshots (`a.snapshot`) yet.

## Notifications, messages, prompts, guard

* `vim.notify` is replaced in the child after the minit ran; each call is pushed to the parent as a
  notification, so `notifies()` is still there when the child died and the trace contains the last ones.
  A plugin that cached `vim.notify` in a local before that bypasses the capture.
* `prompts = "cancel"` (default): `vim.fn.input`, `inputdialog`, `inputsecret`, `inputlist`, `confirm`
  answer "cancelled" immediately and are recorded (`prompts()`: `{ fn, text }`). `child.fn.input(...)`
  goes through `vim.fn` and is covered; `:call input()` and Vimscript are not (a request that blocks
  on a prompt ends as a timeout, never a hang).
* `more` is off in an RPC child: it has no screen to page, and a long message in one call would wait for a key
  (`-- More --`, measured on Linux) until the call timed out. The child would be killed, and every later call could
  only say "child died". That message names the call that timed out, so look there and not at the call that reported it.
* **Guard**: if `testing.guard` exists in the child's runtimepath, `install(cfg)` is called once at
  start (config: the `guard` option). The returned handle is kept: `child.guard.begin_case(...)`,
  `end_case()`, `collect()` forward to it, `effects()` returns the ledger. When a guard is installed it
  owns the prompts (the driver's capture is off). A guard whose `install` raises makes `spawn` fail. A
  `testing.guard` module whose `install` returns no handle but has a module-level `collect()` works for
  `effects()`.

## Lifecycle

* `reset()` (warm reset): back to one tab, one window, normal mode, an empty command line, no buffers,
  the baseline working directory; the captures are cleared. It **returns what is still different** as
  readable sentences: `autocmd BufEnter in group MyGroup (pattern *)`, `global keymap n <F9>`,
  `vim.g.leaked_global`, `1 active timer handle(s)`. An empty list = clean. Autocmds, mappings,
  globals and `package.loaded` are *not* undone (a reset cannot); a non-empty list means
  `restart()`. The editor's own lazily created `nvim.*` groups are ignored.
  Callbacks the wiping itself schedules (Neovim 0.13 does, for every buffer) run before the answer, for at most
  100 ms. A callback that was already waiting when the reset began, or that does not come to an end, is
  named with the place that scheduled it: `1 scheduled callback(s) that have not run (my/mod.lua:12)`.
* `restart()`: kills the tree and starts a new process with the same options; the handle is the same
  (`pid`, `sandbox`, `dirs` change). `restart({ quit = true, keep_sandbox = true, args = { ... } })` ends the
  editor the way a person does instead (`:qall!`, so `VimLeavePre` and `VimLeave` run; an editor that has not
  quit after `quit_timeout_ms`, default 10 s, is killed and the restart raises), starts the new one in the same
  sandbox (what the first one wrote below its `stdpath` is there) and with `args` as its command line (also for
  later restarts). The step `restart` of a test sheet is this call ([SHEETS.md](SHEETS.md#a-sheet)).
* `kill()`: kills the whole **process tree** and waits until it is gone (never longer than 10 s, then
  the process is abandoned), removes the sandbox. Windows: each process is opened, ended and only then asked
  for its children, without a process start (`testing.child.winproc`; where it cannot load, a PowerShell table and
  `taskkill /PID /T /F`); POSIX: the root is
  frozen, its descendants are read from one `ps` call, the process group and every descendant get
  SIGKILL (a `jobstart`ed helper has a group of its own). A grandchild that was reparented before
  the walk is not found. A killer that ends between the freeze and the kill (`os.exit`, a deadly signal) kills the
  frozen root first; for a killer that gets SIGKILL itself, a small `sh` that stands by during the freeze does it. The
  root is never left stopped. Idempotent.
* `close_stdin()`: ends the session from the client side; an embedded editor quits by itself (exit
  code 1, reported as `exited`). Nothing hangs when the client goes away.

## Dead children and timeouts: never a hang

* The process ends while a call is running: the call raises at once `child died during nvim_exec_lua:
  it ended with exit code 139 (= 128 + signal 11 (SIGSEGV))` plus the tail of what the child left (see
  below) and the trace path. `status().state` is `crashed` (signal or non-zero exit), `exited` (code
  0, `:qa`, `close_stdin`) or `killed`. Every later call raises `child died: ...` too.
* A call that does not answer within `call_timeout_ms`: with `kill_on_timeout` (default) the whole tree
  is killed and the call raises `RPC call nvim_exec_lua timed out after 500 ms (child pid 4711 was
  killed)`. When the child was waiting on programs it started, the message names them, read from the system's
  process list before the kill (`; it was waiting on git.exe: a program it starts was slow or hung ...`): under load
  each `git` call can take seconds, and a call that starts many of them needs a longer limit, not a fix of the child.
  A process that started before its parent is not counted (`testing.proc_start`): Windows keeps a parent id after
  the parent has ended, and a pid that went to the child made `csrss.exe` and `winlogon.exe` look like its children.
  After a timeout the child's state is unknowable and every later call would queue behind the
  stuck one, so it does not stay around. `kill_on_timeout = false` leaves it (and `kill()` is yours).
* An embedded nvim forwards **no stderr** (measured on Windows and Linux): the driver reads what is
  there anyway (its pipe), the reason of a failed start (`rpc_init` writes it to a file) and the tail
  of the editor's own log in the sandbox. A stuck `input()` is a timeout. On Windows the reason is that
  Neovim gives an embedded editor a private console for stdout and stderr (`vim.uv.guess_handle(2)` is
  `tty` in the child, and only that process is attached to it): a lot of output there is paid to
  `conhost.exe` (1.5 MB took 10 to 75 s on a busy machine), not to the driver. A per-file child
  (`testing.child`, not embedded) has real pipes: the parent reads them as the data arrives, keeps the
  newest `OUTPUT_CAP` (256 KiB) per stream and never lets a noisy child block on a full pipe.
* The driver never serves a request FROM the child (it answers with an error): a spec cannot make the
  child call into the editor that runs the tests, which `jobstart({ rpc = true })` would allow. This is
  the reason for the own msgpack-rpc client, plus: `vim.rpcrequest` blocks without a timeout.

## Trace

On a timeout or crash the driver writes a small JSON file (and `trace_artifact()` returns the record
for `case.artifacts`: `{ kind = "trace", path = ... }`; `write_trace()` writes one on demand):

```json
{ "version": 1, "reason": "timeout", "child": { "pid": 4711, "exit_text": "...", "kill_reason": "timeout", "argv": [...] },
  "calls_total": 214, "calls": [ { "n": 214, "method": "nvim_exec_lua", "args": "...", "at_ms": 5120, "ms": 500, "status": "timeout" } ],
  "events": [ { "at_ms": 5001, "kind": "notify", "text": "about to hang", "level": "WARN" } ],
  "stderr_tail": "...", "truncated": false }
```

* the last **50 calls** (arguments clipped to 240 characters, outcomes `ok`, `error`, `timeout`,
  `died`), the last **100 events** (`notify`, `prompt`), the tail of stderr / start error / log;
* **bounded** to 128 KiB (SEC-32): the oldest history is dropped first, `truncated` says so;
* **redacted like the IR**: every string goes through the IR kernel (`<REPO>`, `<HOME>`, `<TMP>`,
  `<STATE>`, user and host name, environment pairs, e-mail shapes);
* written atomically into `trace_dir` (default `<tmp>/testing-traces`); the artifact path is
  `<RUN>/<relative>` when the file lies inside `run_dir`, otherwise the absolute path, which the IR
  encoder turns into `<TMP>/...`.

The runner writes the same kind of file for a **child per file** (`--isolated file`) that timed out or
died, and for a warm pool member: `trace = true` (the default; `--no-trace` / `trace = false` turn it
off) puts a `{ kind = "trace", path }` record in `artifacts` of the `timeout` / `crash` case. The file
holds the cases the child finished, how it ended (exit, kill reason) and the tail of its stderr; a pool
member's file has its RPC calls too. They go to `<stdpath('state')>/testing-traces/<run-id>/` (it
survives the run, a CI job can upload it); `<run-id>` is `<date>-<time>-<pid>` of this editor, so
parallel runs (CI jobs, the fleet) never share a folder. At most 40 files are kept per run, and whole
run folders whose newest file is older than a week are removed (looked for once per editor, at its first
trace); another run's young folder is never touched. File names carry the pid and a counter (a reused pid does not overwrite). The path in the IR
is `<STATE>/testing-traces/<run-id>/...`.

## Calls that do not block

`spawn` and every call of the handle wait with `vim.wait`: right for a spec, wrong for a supervisor
that has to keep watching other children while one of them runs a whole spec file. Three additions
serve that (the warm pool uses them; a spec can too):

* `rpc.spawn_async(opts, cb)` starts the editor and returns at once; `cb(child)` or `cb(nil, err)` runs
  on the main loop when the boot request was answered (or after `boot_timeout_ms`).
* `child.exec_async(code, args, cb)` runs Lua in the child like `lua`, without waiting: `cb(ok, result)`
  runs ONCE on the main loop, when the answer arrived or the process ended, whichever is first. A
  process that dies completes the call with `ok = false` and the death message, a call on a dead
  child fails the same way: never a hang. **It has no timeout of its own**: the caller supervises its
  deadline and kills the tree (`require("testing.child").kill_tree(child.proc())`).
* `child.proc()` is the process handle (`testing.child`: `pid`, `exit`, `kill_tree`, ...) and
  `child.death_text()` what explains its end (stderr tail, the reason of a failed start, the log tail).
* The option `defer_plugins = true` builds the runtimepath (`rtp_prepend`, `rtp`, the minit) but applies
  it only after the editor sourced its `plugin/` files, like a child started with `-c` never has the
  project on its runtimepath while the editor loads plugins. Default `false`: a real session.

## The warm pool: files after each other in one editor

`--pool-reuse` (`pool = { reuse = true }`) runs the spec files of an `--isolated file` run in pool
members instead of a child per file ([lua/testing/run/pool.lua](../lua/testing/run/pool.lua)). A member
is an RPC child as described above (embedded, headless, sandboxed, deterministic), started with
`defer_plugins`, and boots like any other child: the project's minit runs once, in the member.

One file in a member is two requests, so that the editor returns to its main loop in between (what the
file scheduled can run; the editor's own idle hooks fire):

1. `run`: soft isolation takes its snapshot, the file runs through the same runner a child per file uses
   (`testing.child.runner`: selector, guards, timeouts, fragment records), the output of `:messages` is
   kept;
2. `finish`: the soft isolation restores what the file changed and checks its own work (captures again
   and compares; modules loaded during the file are unloaded, `lib.*` included, so a lib.nvim module that
   registered an autocmd when it loaded registers it again; `vim.*`, `jit.*` and `testing.*` stay, and so
   do the editor's own `nvim.*` autocmd groups and `g:loaded_<name>_provider` flags), the **options** of every scope are put back to the values of the start (a `:set` of a
   buffer- or window-local option also changes the global default of every new buffer and window),
   `reset()` wipes buffers and closes windows (floats included) and tabs and deletes every `t:` and
   `w:` variable of the tab and window that stay (and, when `vim.diagnostic` is loaded, every
   diagnostic); the **registers** (`a-z`, `0-9`, `-`, `/` and the unnamed one) and the **abbreviations**
   are put back; the **sandbox directories** (`stdpath` config, data, state, cache) lose everything the
   file wrote, and the structure is checked: one tab, one window, one empty unnamed buffer, normal mode.
   Finally the **identity of functions** is compared with the start: a function of `vim`, `vim.api`,
   `vim.fn`, `vim.fs`, `vim.json`, `vim.uv`, `vim.ui`, `vim.keymap` (and of `vim.lsp`, `vim.diagnostic`,
   `vim.treesitter` when they were loaded already), of `string` (and its metatable), `table`, `os` and
   `io` that a file replaced, removed or added is a leak that discards the member and is named
   (`vim.fn.expand was replaced`). A function created lazily by `vim.fn` on first use is not mistaken for
   one (it is recognised by where it was defined). The member never loads `vim.lsp` or `vim.diagnostic`
   on its own account: plugin code asks `rawget(vim, "lsp")` whether that happened.

The member is used again only when everything above came back empty: nothing the soft isolation could
not restore, no active libuv handle (a timer, an fs watcher, a language server's process and pipes), no
running job (`jobstart`; libuv hides those from the handle walk, their channel is counted) and no unrun
callback more than at the start, nothing left in the sandbox, no option that would not go back. Otherwise it is
**discarded** (its process tree is killed), the next file gets a new member, and a finding on the file's
last case says why (`pool` / `pool.discarded`: `<file> leaves state the warm pool could not reset ...`;
severity follows `guards.state`: `error` fails the file, `warn` reports, `off` records it as `info`).
A member that crashes or exceeds its hard limit dies alone: the other members and the files after it
are untouched, the file is one `crash` / `timeout` case with a trace artifact (the RPC calls of the
member included).

What it does not do, and why that is the limit:

* **`script` files and `isolated = "case"` never use a member**: a script ends its own process, and a
  child per case is the point of `case`.
* It cannot see state that lives in a C library, in an upvalue the snapshot cannot reach, or in a module
  that keeps a reference to something that was restored (the runtime's own `nvim.*` autocmd groups are
  therefore never touched). A suite that depends on `package.loaded` of a plugin being fresh for every
  file gets that through the soft isolation's unload; a spec that holds on to a module table across files
  (`dofile` caches, singletons in `_G`) is what the verification exists to name.
* **Not checked at all**: marks, quickfix and location lists, highlight groups,
  `vim.diagnostic` configuration (when it was not loaded at the start), extmark namespaces, signs, a
  function that is only reachable through a closure, the state of language servers that are
  not libuv handles of this editor. (A language server a file leaves running is a libuv process with pipes, or a job: it discards the member.) The state guard names highlight and option changes per case (`warn`), but they do not
  stop a member from being reused. A project whose specs need a pristine one of these uses a child per
  file.
* The first file in a member starts with the editor already entered (`v:vim_did_enter` is 1), not like a
  `-c` child (0). A project whose specs depend on that must use a child per file. (Found in the
  fleet: ui.nvim's `menu_spec` "a setup with prewarm = false cancels a chain that has not started yet"
  counts a chain that only waits for `VimEnter` in a `-c` child; in a member that chain has started.)
* A red case in a member that already ran files carries a note naming the files before it and the
  way to tell a leak from a bug (`--no-pool-reuse`): the verification cannot see everything.
* Output of a file is what `:messages` holds, not what a child's stdout would have received.
* It costs time where it cannot be used: a suite whose files all leave something behind pays for the
  check and respawns anyway. The numbers are in [ISOLATION.md](ISOLATION.md).

Options: `--pool-size <n>` (default `min(--jobs, 4)`, never more than `--jobs`), `--pool-reuse` /
`--no-pool-reuse`, `.testing.lua` `pool = { size, reuse }`. `testing doctor` and `:checkhealth testing`
show what is in effect.

## Stand-ins for platform programs (`testing.fake_programs`)

A feature that runs `open -R`, `osascript`, `trash` or `xdg-open` can be checked for the command it would build without
a Mac or a desktop: a folder of stand-ins goes first on the `PATH`, every call is recorded (argv, working directory,
optionally stdin), and `as("macos")` makes `testing.platform` answer for another system.

```lua
local fake = require("testing.fake_programs").new({ "open", osascript = { stdout = "picked", exit_code = 3 } })
fake:as("macos", function()
  fake:with_path(function()
    feature.reveal("/tmp/a.txt")          -- runs `open -R /tmp/a.txt`
  end)
end)
-- fake:calls("open")[1].argv  == { "-R", "/tmp/a.txt" }
fake:close()
```

* `fake:path()` is the value for the `PATH` of a child editor (`env` of the child); `fake:with_path(fn)` does it for
  this process and puts the old `PATH` back.
* A stand-in is a `.cmd` on Windows and an `sh` script elsewhere. A program can be given `exit_code`, `stdout`, `stderr`;
  `stdin = true` records standard input (POSIX only; off by default, because reading an inherited terminal blocks).
* It proves what would be called, never what the system does with it. A feature that calls the program by its bare
  name (`vim.system({ "open", "-R", file })`, `jobstart`) finds the stand-in on every system, the `.cmd` on Windows
  too. On Windows every argument is recorded as the program got it (`=`, `,`, `;`, empty ones, blanks and quotes
  included: the stand-in records the raw command line, split by the C runtime's rules), except an argument without
  blanks that holds `&`, `|`, `<`, `>` or `^` (the batch shell reads it as an operator before the stand-in runs) or
  any that holds `%NAME%` of a variable that is set; a line break in an argument breaks the record on every system.
  `fake:with_path(fn)` refuses such a start on Windows with an error; `fake:with_path(fn, true)` does so on every system.
  A start by another process (a child that finds the stand-in on its `PATH`) is not checked.
* The guard (`process_net`) must allow the program names: list them in `allow_exec` or tag the case `@spawn`.

## Limits

* `settle` is a heuristic (above). `screen()` attributes are not highlight groups.
* The capture of `vim.notify` and the prompts is a monkeypatch: not a sandbox. The guard is a safety
  net, not a boundary; the boundary is the process plus the OS ([docs/GUARDS.md](GUARDS.md)).
* `messages()` needs a child that answers; after a crash only the notifications, the events and the
  log tail remain.
* The per-call timeout does not interrupt a child that is stuck in C; it kills it.
