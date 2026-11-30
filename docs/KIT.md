# `testing.kit`: optional building blocks for specs

Specs in many repositories write the same helpers again and again: a temporary folder with files, a stand-in for
`vim.notify` or `vim.ui.select`, a module loaded fresh, a scratch buffer. Each copy differs a little, and the most
common slip is the same everywhere: a stand-in that is put back only on the line after the checks, so a case that
raises leaves it in place for every later case of the run.

`testing.kit` is the ground for such blocks. It is **optional**: a spec that does not use it runs exactly as before,
in every dialect ([DIALECTS.md](DIALECTS.md)).

```lua
local kit = require("testing.kit")
```

## The two rules

1. **What a block replaces or creates, it undoes when the case ends**, whatever the outcome (passed, failed,
   raised), newest first. The case is the one the runner has open: the `it` of a busted spec, the whole file of a
   harness spec (`return function(H)`). Inside `kit.scope(fn)` it is undone when `fn` returns or raises. A script
   spec (dialect `script`) runs as an editor of its own (`nvim -l`), without a case of the runner: there the blocks
   need a `kit.scope(fn)` around them, and `kit.defer` outside one says so.
2. **A block that checks something books the check in the case the runner has open**, with the line of the spec that
   called the block as its place, under every dialect (the project's own `harness.lua` too). Without a runner (a file
   started with `nvim -l`) a failed check raises `FAIL <msg>`.

## Functions

| Function | Does |
|---|---|
| `kit.defer(fn)` | Undo `fn()` when the case ends (or the innermost `kit.scope`). Cleanups run newest first, each on its own; a cleanup may defer another one. A cleanup that raises is a failed check of the case (`kind = "cleanup"`, `cleanup failed: <message>`), never a lost error. Without an open case and without a scope it raises and says so, instead of leaving things behind. |
| `kit.scope(fn, ...)` | Run `fn(...)` and undo what it deferred when it returns or raises. Returns what `fn` returned; the error of `fn` is raised again unchanged; a cleanup that fails raises `testing.kit: cleanup failed: <message>` after all cleanups ran. Scopes nest. |
| `kit.check(value, msg)` | A check of a block: holds when `value` is truthy, else a failed check `msg` at the spec's line. |
| `kit.fail(msg)` | A failed check of a block. |
| `kit.active()` | Is there a case of the runner or a scope to undo things in? |

```lua
-- a stand-in that is back when the case ends, also after a failed check or an error
local orig = vim.ui.select
vim.ui.select = function(_, _, on_choice)
  on_choice(nil)
end
kit.defer(function()
  vim.ui.select = orig
end)
```

## Building blocks

### `kit.tmpdir(tree?)`: a fixture folder from a table

A temporary folder with files, its real path with `/` (the same form on every system), removed when the case ends.
`tree` maps a path relative to the folder to its content:

| Content | Becomes |
|---|---|
| a string | the file, written as it is (bytes, no newline added) |
| a list of lines | the file, each line ending with a newline (as `writefile` writes it); `{}` is an empty file |
| any value, for a path ending in `/` | an empty folder |

Folders on the way are made. A path that leaves the folder (`..`, absolute, a drive, `\`, an empty or `.` segment) is
refused, and nothing is made then; so is a call with no case of the runner and no `kit.scope` around it.

```lua
-- before: a history file for one case, removed only if the spec remembers to
local histfile = vim.fn.tempname() .. "-cmdlog-hist"
vim.fn.writefile({ "2026-08-24|git status", "2026-08-24|ls -la" }, histfile)
config.options.shell_history_path = histfile

-- after
local dir = kit.tmpdir({ hist = { "2026-08-24|git status", "2026-08-24|ls -la" } })
config.options.shell_history_path = dir .. "/hist"
```

### `kit.patch`, `kit.env`, `kit.module`: replace something until the case ends

| Function | Does | Returns |
|---|---|---|
| `kit.patch(target, key, value)` | `target[key] = value` (a table, or a userdata with fields such as `vim.o`) | the value it replaced |
| `kit.env(vars)` | sets environment variables, `{ NAME = "value" }` (a number is set as text); `vim.NIL` or `false` removes one. The process environment changes, so a child process sees it | the previous values (absent: not set) |
| `kit.module(name, fake)` | `package.loaded[name] = fake`, so `require(name)` returns it; `nil` unloads the module (the next `require` loads it fresh) | the entry it replaced |

Each puts the old state back when the case (or the `kit.scope`) ends, also after an error: a field patched again and
again ends with its first value, a variable that was not set is removed again, a module that was not loaded is
unloaded again. Arguments are checked before anything changes, and without a case of the runner or a scope around
the call nothing changes.

```lua
-- before: the stand-in stays when the check before the last line raises
local original_select = vim.ui.select
vim.ui.select = function(_, _, on_choice)
  on_choice(nil)
end
local ok = pcall(branch.switch)
assert(vim.wait(10000, require("gitsuite.util.gitq").idle, 10), "git still busy")
vim.ui.select = original_select

-- after
kit.patch(vim.ui, "select", function(_, _, on_choice)
  on_choice(nil)
end)
local ok = pcall(branch.switch)
assert(vim.wait(10000, require("gitsuite.util.gitq").idle, 10), "git still busy")
```

```lua
-- before
local saved_env = {}
for _, name in ipairs({ "HOME", "USERPROFILE", "APPDATA", "XDG_DATA_HOME" }) do
  saved_env[name] = vim.env[name]
  vim.fn.setenv(name, empty_home)
end
-- ... checks ...
for name, value in pairs(saved_env) do
  vim.fn.setenv(name, value or vim.NIL)
end

-- after
kit.env({ HOME = empty_home, USERPROFILE = empty_home, APPDATA = empty_home, XDG_DATA_HOME = empty_home })
```

### `kit.notifications()`: the messages of `vim.notify`

Replaces `vim.notify` until the case (or the `kit.scope`) ends and returns a list that keeps each message as
`{ msg = ..., level = ..., opts = ... }`, in order; the messages are kept, not shown. The list is a plain list (compare
it with `eq`), and it has methods:

| Method | Does |
|---|---|
| `list:has(text, level?)` | is there a message that contains `text` (plain, not a pattern), at `level` when one is given (a number of `vim.log.levels`, or its name: `"WARN"`, `"warn"`)? |
| `list:texts()` | the messages as text, in order |
| `list:clear()` | forget the messages so far; the list goes on |

A capture inside a capture gets the messages until its own case or scope ends; then the outer one gets them again.
`vim.notify_once` goes through `vim.notify` the first time for each message, so it is captured then; `:echo` and
`nvim_echo` are other channels and are not captured.

```lua
-- before: vim.notify stays replaced if anything between the two assignments raises
local warned = {}
local orig_notify = vim.notify
vim.notify = function(msg, level)
  warned[#warned + 1] = { msg = msg, level = level }
end
-- ...
H.eq(#warned, 4, "each bad-typed numeric option warns exactly once")
vim.notify = orig_notify

-- after
local warned = kit.notifications()
-- ...
H.eq(#warned, 4, "each bad-typed numeric option warns exactly once")
```

### `kit.system(script)`: `vim.system` answered from a script

Replaces `vim.system` until the case (or the `kit.scope`) ends and returns the list of calls. `script` is a list of
lines; the first line whose `match` the argv starts with answers (a line without `match` answers every argv):

```lua
local calls = kit.system({
  { match = { "git", "cat-file" }, code = 0, stdout = "tree abc\n" },
  { match = { "git" }, code = 128, stderr = "fatal: not a git repository" },
  { match = { "rg" }, error = "rg: command not found" },  -- vim.system itself raises
})
-- ... the code under test ...
H.eq(calls[1].opts.cwd, root)
```

| Line field | Default | Means |
|---|---|---|
| `match` | every argv | the argv starts with these strings |
| `code`, `signal` | `0` | the result of `wait()` and of `on_exit` |
| `stdout`, `stderr` | `""` | what the program writes |
| `error` | | `vim.system` raises it at the call (a program that cannot start) |

The stand-in keeps the contract of `vim.system`: the handle has `pid`, `wait()`, `kill()`, `is_closing()` and
`write()`, and no `code` of its own (it is on the result of `wait()`); a stream turned off (`stdout = false`) or given
a handler is `nil` in the result, and a handler gets `(nil, data)` and then `(nil, nil)`; `text = true` turns `\r\n`
into `\n`; `write` needs `stdin = true`; `on_exit` runs later, on the main loop. An argv no line matches raises an
error that names it, at the call. Each call is recorded as `{ argv, opts, stdin, line }`: `stdin` holds what was
written (`opts.stdin` first), `line` the line of the script that answered.

Not covered: `vim.fn.system`, `jobstart` and `vim.uv.spawn`; real programs in the child editor of a sheet are
`testing.fake_programs` ([CHILD.md](CHILD.md)).

### `kit.wait_until(pred, opts)` and `kit.settle(ms)`: waiting with a purpose

`kit.wait_until(pred, { timeout = 2000, what = "...", interval = 10 })` waits until `pred()` is truthy and returns its
value (a passed check `what`). If it is not true within `timeout` ms, it is a failed check
`<what>: not true after <ms> ms` at the spec's line, and the call returns `nil` (without a runner it raises
`FAIL ...`). An error in `pred` is raised, not swallowed. `kit.settle(ms)` sleeps on purpose while the event loop runs:
what `vim.wait(500, function() return false end)` means, readable as such. Times are whole ms up to 600000.

```lua
-- before: a timeout shows up as "expected true, got false"
assert.is_true(vim.wait(3000, function()
  return #vim.lsp.get_clients({ bufnr = buf, name = server.NAME }) > 0
end))

-- after: "the server attaches: not true after 3000 ms"
kit.wait_until(function()
  return #vim.lsp.get_clients({ bufnr = buf, name = server.NAME }) > 0
end, { timeout = 3000, what = "the server attaches" })
```

### `kit.fresh(name, opts)`: a module loaded fresh

Unloads `name` (with `{ prefix = true }` also every `name.*` module), `require`s it again and returns it. When the
case ends, the modules it covers are unloaded again and the entries that were there before come back, so the next
case does not inherit a configured state. A module that cannot load raises as `require` does.

```lua
-- before
package.loaded["pickers.cheatsheet"] = nil
local cheatsheet = require("pickers.cheatsheet")
-- ...
package.loaded["pickers.cheatsheet"] = nil

-- after
local cheatsheet = kit.fresh("pickers.cheatsheet")
```

Not covered: state a module leaves outside `package.loaded` (autocommands, keymaps, commands).

### `kit.buf(lines, opts)` and `kit.lines(buf)`: a scratch buffer

`kit.buf({ "# Title", "", "text" }, { ft = "markdown", cursor = { 3, 0 }, name = "x.md", current = true })` makes a
scratch buffer (no file, no swap file) with those lines, by default the current buffer with the cursor on
`{ row, col }` (row from 1, col from 0); `ft` sets the filetype (its autocommands run), `name` a name (no file is
written). The buffer is wiped when the case ends. `kit.lines(buf?)` gives all lines of a buffer (default: the current
one). A cursor needs `current = true`.

```lua
-- before
local buf = H.scratch("markdown")
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# Title", "", "text" })
vim.api.nvim_win_set_cursor(0, { 3, 0 })

-- after
local buf = kit.buf({ "# Title", "", "text" }, { ft = "markdown", cursor = { 3, 0 } })
```

Not covered: window layouts (splits, floats); they belong to test sheets ([SHEETS.md](SHEETS.md)).

### `kit.raises(fn, ...)`: expect an error, in every dialect

Calls `fn(...)`, which must raise: returns the error as `fn` raised it (a string, a table) and books a passed check;
if `fn` returns, a failed check `expected an error, got none` at the spec's line and `nil`. It asks through `a.ask` of
the open case, like `a.error`, `H.ask` and luassert `has_error`, so it works under the project's own `harness.lua` too:
a failed check inside `fn` raises there and counts as the error, it is not booked on its own. Without a runner it is a
`pcall`, and a missing error raises `FAIL expected an error, got none`.

```lua
-- before
local ok, err = pcall(config.setup, { width = "x" })
H.ok(not ok, "a string width is refused")
H.has(err, "width")

-- after
H.has(kit.raises(config.setup, { width = "x" }), "width")
```

## Notes

- The case belongs to the runner context that runs spec bodies (`testing.run.inproc`, also in a child editor of an
  isolated run). A run started inside a case (a spec of the runner itself) acts on its own cases until they end.
- A failed check inside `kit.scope(fn)` that a `pcall` of the spec asks about is booked, not raised: the scope's own
  `pcall` is the innermost protected call ([DIALECTS.md](DIALECTS.md#a-spec-that-asks-does-this-check-fail)). Ask
  such a question outside the scope, or with `H.ask` / `a.ask`.
- The kernel behind it is `a.defer(fn)` of the assertion context (`testing.core.assert`), which any dialect can use.
