# Test sheets (`testing.sheet`)

A live check is a check somebody does by hand: open a dialog, look at it, press a key. A **test sheet**
writes the same check down as data, so that the part a machine can do runs with the suite (through the
RPC klicker, [CHILD.md](CHILD.md)) and only the judgement is left for a person. `testing sheets report`
turns the sheets and their last result into the checklist a person works through.

## A sheet

`TESTS/sheets/<name>.sheet.lua` returns a table:

```lua
return {
  id = "ui.option-float",                -- stable; the spec case is called `sheet:<id>`
  title = ":UI option float",
  task = "ui.nvim/try-the-ui-option-float-in-a-real-session",   -- optional: where the check comes from
  feature = "ui.option-float",           -- optional: the functionality it checks (TESTS/sheets/features.lua)
  engine = "rpc",                        -- "rpc" (default), "pty" (through a real terminal) or "manual"
  minit = "TESTS/minimal_init.lua",      -- default; relative to the project root
  sizes = { { rows = 24, cols = 80 } },  -- one run per size (default 24x80)
  args = { "+Session load x" },          -- optional (rpc): the child's command line after its own, no shell
  fakes = { "xdg-open" },                -- optional (rpc, pty): recording stand-ins first on the child's PATH (below)
  prompts = "real",                      -- optional (rpc): confirm()/input() from Lua show their prompt (default "cancel")
  ui = "before-enter",                   -- optional (rpc): the UI is there at VimEnter (default "after-start", below)
  perf = "cli",                          -- optional: it measures a headless way, its waiting is meant (docs/PERF.md)
  clipboard = "real",                    -- optional: copy/clipboard steps use this machine's clipboard (below)
  attach = { title = "Notes" },          -- optional (desktop): a window that is open already, in place of `app` (below)
  limits = { wait = 15000 },             -- optional (rpc): the default limits of the steps, ms (below)
  tmux = { allow_passthrough = true },   -- optional (pty): the terminal UI runs in a real tmux (below)
  steps = {
    { lua = 'require("ui").setup({ usrcmds = true })' },
    { keys = ":UI<CR>", note = "open the float" },
    { wait = "vim.api.nvim_win_get_config(0).relative ~= ''" },
    { screen = "float", masks = { { row = 24 } } },
    { keys = "q" },
    { expect = "vim.api.nvim_win_get_config(0).relative == ''", note = "the float is gone" },
  },
  judge = { "the rows and texts read well" },        -- criteria for a person (later an AI reviewer)
  manual = { "the cheatsheet key <M-h> of the real config opens it" },  -- steps only a person can do
}
```

The file is data, loaded **without globals** (an empty environment): `ipairs`, `pairs`, `table`, `string`, `vim` and
`require` are not there (`attempt to call global 'ipairs' (a nil value)` when it loads). What works: local tables and
functions, counting loops (`for i = 1, #steps do`), `#`, `..`, and the methods of a string (`("%dx%d"):format(c, r)`,
`s:rep(3)`), which go through the string's metatable. Code that needs more runs in the child, in a `lua` step.

| Step | Does | Fails when |
|---|---|---|
| `keys = s` | typed through `child.feed` (mappings apply, returns when the typeahead is empty; the RPC limit of the keys is 60 s or `timeout` ms) | the keys left an error message (`v:errmsg`, e.g. `E492`); `ignore_errmsg = true` for keys that run `silent! cmd` on purpose (it still sets `v:errmsg`) |
| `input = s` | queued through `child.input` (returns at once); the way into insert mode (`input = "A"`, then a `wait` for the mode): `keys` feeds with `x`, which ends insert mode again | never |
| `lua = s` (`timeout` ms, default the RPC limit of 10 s) | runs in the child; `timeout` is the limit of this one call, for a command that computes before it returns (`:checkhealth`) or starts programs and waits for them: each `git` call takes 50 ms alone but up to seconds on a busy machine, so a step with ten of them needs a `timeout` of its own. A call that times out while the child waits on a program names it (`it was waiting on git.exe`): a slow program, not a hang of the child | it raises, or does not return in time |
| `call = target` (`args`, `returns`, `matcher`, `save`, `timeout` ms) | calls a function of the project in the child and compares its **first** result ([Calling a function](#calling-a-function-call)); `rpc` sheets | the result does not hold, it raises (without `matcher = "error"`), there is no such function |
| `settle = ms` | waits until the child is idle (at least the sheet's `limits.settle`). `ms` is a limit, not a pause: the child counts as idle after two quiet probes in a row, and on a loaded machine two probes need more than a short limit such as 50 ms even when the child has nothing to do. So a short settle is no filler step; for slow machines a sheet raises `limits.settle` | it is not idle in time |
| `steady = ms` (`timeout` ms, default `ms` + 2000) | waits until the screen the attached UI was told has not changed for `ms` (no cell, no colour, no cursor): what a `screen` needs when parts of the UI draw debounced after the lines (decorators), or a file watcher keeps `settle` from ever being idle. Read from the redraw events, no call into the child | the screen still changes (the line says how long ago it last did), or the UI drew nothing |
| `wait = expr` (`timeout` ms, default 2000) | polls a Lua expression in the child; one poll may wait as long as the step (a child still busy with the command before answers it only then) | it is not truthy in time |
| `expect = expr` (`timeout` ms, default the RPC limit of 10 s) | evaluates a Lua expression in the child now; `timeout` is the RPC limit of the call, as of a `lua` step | it is not truthy, it raises, or it does not return in time |
| `screen = name` (`masks`, `cursor`, `mode`, `groups`) | compares the screen with a snapshot ([CHILD.md](CHILD.md#screen-snapshots-testingscreen)); the name gets the size: `float.80x24`; `groups = true` keeps the highlight group of every attribute letter in it | the snapshot differs (or is missing on CI) |
| `hl = { ... }` | how a place is drawn: `text = "..."` (its first appearance on the screen, every cell of it) or `row`, `col` (`cols` wide), and what must hold: `group` (by its name, or the group a link ends in: `group = "FileopsConflict"` holds for a cell drawn with `DiffText` when it links there), `fg`, `bg`, `sp` (`#rrggbb` as drawn), `bold`, `italic`, `underline`, `undercurl`, `strikethrough`, `reverse` (`false` = must not be) | a cell is drawn otherwise (the line names it, what it has and what was expected), the text is not on the screen, or the group is not defined |
| `prompt = name` (`timeout` ms, default 2000) | waits until the child shows a prompt: `"hit-enter"` (a message longer than the command line), `"more"` (a long one with `'more'` set; it is off in a child), `"confirm"` (`confirm()`; one called from Lua (`vim.fn.confirm`, also `input`, `inputlist`) answers "cancelled" at once unless the sheet sets `prompts = "real"`: by default a `lua` step that calls `input()` would wait for an answer until the RPC timeout). Asked through `nvim_get_mode`, which the editor answers while the prompt holds every other call back. Answer it with `input`: `"<CR>"`, `"q"` or `" "` for more, the letter of a choice for confirm | no such prompt in time (the line names one the child shows instead) |
| `keep = expr`, `as = name` (`timeout` ms, default the RPC limit of 10 s) | evaluates a Lua expression in the child and keeps the text or number under the name: `${name}` in the steps after it ([Keeping a value](#keeping-a-value-keep-as-name)) | it gives something else, or raises |
| `measure = expr` (`name`, `min`, `max`, `unit`, `runs`, `timeout` ms: the RPC limit of each reading, default 10 s) | reads a number in the child (a Lua expression; in a browser sheet a JavaScript expression in the page), `runs` times (default 1, at most 20) and takes the median, so one reading under load does not decide; `name` says what it is (`"gopath (VeryLazy)"`), `unit` how it reads (`"ms"`). The value is kept in the result (`measures`), in the step's event (`measure`), as a note of a stepped run, and with `testing sheets run --tasks` as the notes of the run in the task's block: `- Schritt 2 (80x24): gopath (VeryLazy) = 3.2 ms (median of 3: 3.1, 3.2, 4; max 20)` | the median is above `max` or below `min` (the value is kept all the same), or the expression gives no finite number |
| `restart = true` (`args`) | quits the child as a person does (`:qall!`: `VimLeavePre` and `VimLeave` run, a session plugin writes its files) and starts it again **in the same sandbox** (its `stdpath` and temp directories stay), the UI attached again at the sheet's size; `args = { ... }` on the step is the command line of this start, without it the sheet's `args` | the editor does not quit within 10 s (it is killed), or the new one does not start |
| `rebaseline = true` | takes what keeps the child busy right now (active timers, jobs, pipes) as the new quiet of `settle`: for a plugin that keeps a timer that repeats for ever, after the step that set it up (see Pitfalls) | never |
| `shot = name` | a picture of the screen, `TESTS/sheets/out/<id>.<name>.<cols>x<rows>.png`: the screen (every cell with its colours and styles, the cursor as a block) is drawn as a page and photographed by the browser engine (node and playwright-core, as for a browser sheet); the font is the browser's, not a terminal's; a cell whose attribute the screen could not name (more than 52 attributes) is outlined dashed. The input of the AI judge and of README images. Without node, playwright-core or a browser the step is **skipped**: the other steps go on and the sheet ends as `skip` (never a green run without its picture) | the browser fails |
| `copy = s` (`html`, `image`) | puts `s` on the **real** clipboard of the machine as another program copies it, with `html` (a fragment: the header of the format is made here) and `image` (a PNG below the project root) besides; `copy = ""` puts no plain text. Every engine; it needs `clipboard = "real"` ([The real clipboard](#the-real-clipboard-copy-clipboard)) | the clipboard cannot be written, the image is not there |
| `clipboard = format` (`match`, `timeout` ms, default 5000) | reads `"text"`, `"html"` (the fragment) or `"image"` (its size, `<width>x<height>`) from the real clipboard, again and again until `match` (a Lua pattern) holds or, without one, the format is there. Every engine; it needs `clipboard = "real"` | the format is not there or does not match in time (the line shows what came) |
| `window = part` (`process`, `state`, `timeout` ms, default 15000) | waits until a window of one of the programs in `process` (process names, `{ "PDFelement", "msedge" }`) shows `part` in its title, `state` `"visible"` (default), `"front"` or `"minimized"`: what "opens in the default program" really does. A window open before the run does not count unless its title changed. rpc, desktop, multi ([Windows of other programs](#windows-of-other-programs-window-close)) | no such window in time (the line names one in another state) |
| `close = part` (`timeout` ms, default 5000) in an rpc or multi sheet | asks the one window with `part` in its title that came up in the run to close, as its close button does (never a kill), and waits until it is gone. A desktop sheet's `close` is its driver's ([Desktop sheets](#desktop-sheets-engine--desktop)) | none or two came up, the window was open before the run, or it stays (it asks something) |

A sheet and every step may name a `model` (see [Which model](#which-model-model)).

Milliseconds are whole numbers up to 600000 (10 minutes), sizes up to 1000 rows or columns (4000 pixels for a browser, desktop or webview sheet): an endless wait
is a mistake, not a check. Every step may carry a `note`; a failure names the size, the step number and the
note, and all failures of a sheet are one line. The first failed
step ends that size (the steps after it depend on it). The UI is attached before the first step, so windows
and floats are laid out for the sheet's size.

`args = { ... }` (rpc sheets) is the child's command line after its own, a list without a shell: `+cmd` and `-c cmd`
(at most 10, as the editor takes them), `--cmd cmd` (at most 9) and file names, relative to the project root, the
child's working directory. Every other option is refused when the sheet loads (`args[1]: "--listen" is refused`): the
harness owns the rest of the command line (`--embed`, `-u`, `--clean`, `-i NONE`). The commands run at startup, before
the UI is attached; so that what they lay out fits the sheet's size, as in a terminal, the harness puts
`--cmd "set lines=<rows> columns=<cols>"` first whenever there are `args` (the tenth `--cmd`).

**When the UI comes** (`ui`, rpc sheets): by default (`"after-start"`) the child starts headless and gets its UI after
its start, before the first step: at `VimEnter` (and in every `-c`/`+cmd` of `args`) `nvim_list_uis()` is empty. A plugin
that does something at startup only with a UI (a dashboard, a guide that opens itself, a background job that waits for
a screen) does nothing there. `ui = "before-enter"` starts the child as a terminal or a GUI does: the editor waits for
its UI before it reads its startup files, so the minit, `args` and `VimEnter` see one UI of the sheet's size. A message
at startup longer than the command line then stops at a hit-enter prompt, as in a real start (the start fails with the
prompt's name, the boot request waits behind it). A `restart` starts with the same `ui`.

With `restart` a sheet
checks what survives an exit, for example a session written on `VimLeavePre` and loaded by `+LastSession`:

```lua
steps = {
  { lua = "vim.cmd.vsplit('b.txt')" },
  { restart = true, args = { "+LastSession" } },
  { expect = "#vim.api.nvim_list_wins() == 2", note = "the split is back" },
},
```

`requires = { { lua = "<expr>", reason = "<n/a text>" } }` (rpc sheets) lists what the child editor must have, for example
an optional plugin: each expression is evaluated in the child before the first step, and the first one that is not
truthy makes the sheet a **reported skip** (`status = "skip"`, the case prints `n/a  <reason>`), never a green run. An
expression that raises fails the sheet. **Under CI** (`CI` set and not `0`/`false`) the skip of a sheet **with**
`feature` is **red**: the workflow provides what `requires` asks for (`ci.workflow.checkouts` below `.deps/`), so a skip
there is a mistake of the provision, not a machine without the plugin. Outside CI it stays `n/a`; a sheet without
`feature` stays a skip everywhere.

**Setting up as data** (`files`, `setup`, rpc sheets): most rpc sheets begin with a `lua` step that writes a few files
and calls the plugin's `setup`. As fields an editor shows them as a table instead of code:

```lua
files = { ["notes/a.md"] = "# A", ["b.txt"] = { "line 1", "line 2" }, ["empty/"] = true },
setup = { module = "myplugin", opts = { width = 40 } },
```

Before step 1, in each size, after `requires`:

1. `files` are written to a fresh folder in the child's sandbox, never into the project. `vim.g.testing_files` names
   that folder.
   - A path is relative, with `/` only and no `..`.
   - The content is a string or a list of lines (each ends with a newline).
   - A path ending in `/` is an empty folder (`true`).
2. Then `require(module).setup(opts)` runs. `opts` is data like the rest of the sheet; without it the call gets `{}`.

A mistake in either fails the sheet before step 1 (`setup before step 1: ...`). A `restart` does not repeat them. A
sheet without the fields runs as before.

**Shared check words** (`testing.sheet.words`, rpc sheets): one set of the words that each repository's
`TESTS/sheets/_helpers.lua` defines under its own names. `setup = { module = "testing.sheet.words" }` makes them globals
of the child before step 1, with no `dofile`:

| Word | Gives |
| --- | --- |
| `noted(part)` | whether a message so far (`vim.notify` since the setup, `:messages`) holds `part` |
| `forget()` | forgets the messages so far |
| `text(buf?)` | the lines of a buffer (default the current one), joined by a newline |
| `line(n?)` | line `n` of the current buffer (default the cursor's line) |
| `on_screen(part)` | whether the screen shows `part` within one row |
| `floats()` | how many floating windows the tab has |
| `float_text()` | the text of the first floating window (`""` when there is none) |
| `fresh(...)` | a new scratch buffer with these lines, the cursor on the first |
| `has(text, part)` | `text` holds `part`, else an error that shows the text |
| `eq(got, want)` | `got` equals `want` (deep), else an error that says what came |

```lua
setup = { module = "testing.sheet.words" },
steps = {
  { input = ":Testing nope<CR>" },
  { prompt = "hit-enter" },
  { input = "<CR>" },
  { expect = "noted(\"unknown subcommand 'nope'\")" },
},
```

A global the child already has (one of a repository's own `_helpers.lua`, loaded by its minit) keeps its value;
`opts = { override = true }` replaces it, and `opts = { only = { "noted", "text" } }` installs only these.
`require("testing.sheet.words").noted(...)` works without the globals. Their names, arguments and descriptions are data in
`testing call steps` (`words`), for an editor's dropdown.

### Calling a function (`call`)

```lua
{ call = { require = "mylib.math", fn = "add" }, args = { 2, 3 }, returns = 5 },
{ call = { require = "mylib.math", fn = "add" }, args = { 2, "x" }, matcher = "error", returns = "number" },
{ call = { require = "mylib", fn = "parse.line" }, args = { "a=1" }, returns = { a = "1" }, save = "R" },
```

`call` names the function: `require` the module, `fn` the function in it (a dotted path). `args` is a list of plain
values without `nil` (a trailing `null` of a JSON list is dropped). What must hold is in `returns` and `matcher`:

| `matcher` | holds when |
|---|---|
| `deep_eq` (default with `returns`) | the first result equals `returns`, tables compared by content |
| `eq` | `result == returns` (a table never does: refused when the sheet loads) |
| `error` | the call raises; `returns`, when given, is a part of the message |
| `type` | `type(result)` is `returns` (`"nil"`, `"table"`, ...) |

Without `returns` and `matcher` the call only must not raise. `returns` is `expect` under another name, as `expect` is a
step of its own. A `nil` result is written `matcher = "type", returns = "nil"` or `matcher = "deep_eq"` without
`returns`. `save = "R"` keeps the first result as the global `R` for later `lua` and `expect` steps (never over a global
that is not one of an earlier `save`). The module is found on the child's `runtimepath`, which the `minit` of the
sheet sets (default `TESTS/minimal_init.lua`, which puts the project root there).

### Keeping a value (`keep`, `as`, `${name}`)

A `keep` step reads a value and keeps it under a name; the steps after it use it as `${name}` in any of their texts:

```lua
steps = {
  { open = "https://shop.test/new" },
  { click = { role = "button", name = "Create" } },
  { keep = { text = "Order 4711" }, as = "title" },              -- the text of an element
  { keep = "document.querySelector('#order').value", as = "order" }, -- or what an expression gives
  { fill = "#search", value = "${order}" },
  { wait = { text = "Order ${order}" } },
}
```

* It runs in `rpc` (a Lua expression), `browser` and `webview` sheets (a JavaScript expression, or a target
  `{ role, name }` / `{ text }`: the text of the element as the page shows it, the value of a field; waited for up to
  `timeout` ms, default 2000). In a sheet with several targets every target finds the value, a `desktop` one too, and
  there a `lua` step can keep what it returns (`as`, [below](#sheets-with-several-targets-engine--multi)).
* `as` is letters, digits and `_`, from a letter, at most 30. Keeping under the same name again replaces the value.
  Every size of the sheet starts without values.
* The value is a text or a number, at most 8 KiB; anything else (`nil`, `null`, a table) fails the step.
* `${name}` puts the text in **as it is**, also inside an expression: write the quotes there yourself
  (`expect = "document.title === '${order}'"`), and keep values that hold a quote out of expressions (compare them with a
  target: `{ wait = { text = "${title}" } }`). `note` is never filled in.
* `$${name}` is the text `${name}` itself (a JavaScript template literal, for example), `$$${price}` a dollar and the
  value.
* A name no step before has kept is refused when the sheet loads, with step and field: `steps[5].value: no step before
  keeps ${oder} (kept so far: title, order); $${oder} is the text itself`. Only the address of an `open` in a sheet with
  an `app` may name something else, a value of that app (`${link}`).
* A sheet without a kept value has no placeholders: every text there is what it says.
* The failure line shows the step as it is written and appends the values: `... got false (with order=4711)`.

A browser sheet that keeps a value runs step by step instead of as one plan; its results are the same.

## The steps as data (`testing call steps`)

```
testing call steps
```

One line of canonical JSON, the document `testing-sheet-steps/1`
([schema](../schemas/testing-sheet-steps/1/testing-sheet-steps.schema.json),
[types](../schemas/testing-sheet-steps/1/testing-sheet-steps.d.ts)). It lists every action with:

- the engines it runs in,
- its fields: name, type, whether it is required, bounds (`min`, `max`), the values of an `enum`, and another type per
  engine (`by_engine`: a `wait` is Lua in an rpc sheet, JavaScript in a page and an accessible name on the desktop),
- a short description.

`note` closes the fields of every step. The types are named in `types`: `keys`, `selector`, `element`, `lua`, `js`,
`want`, `call_target`, `json`, `ms`, `enum` and the rest. An editor builds its controls from it (a dropdown of actions, a value field per
type) instead of copying them. The document comes from the catalog (`testing.sheet.catalog`) that the loading of a
sheet takes its actions from, so the two cannot drift apart. Nothing runs, and no repository is needed.

## Test cases (`TESTS/cases`, `testing-case/1`)

A sheet written by an editor instead of by hand is a **test case**: the same fields and the same steps as a
`.sheet.lua`, as JSON, in one canonical form, so that the editor writes it back byte for byte and a diff shows the one
step that changed. Hand-written sheets stay what they are; a case is for data only (no helper functions, no loops).
The files are documents of `testing-case/1`
([schema](../schemas/testing-case/1/testing-case.schema.json),
[types](../schemas/testing-case/1/testing-case.d.ts),
[examples](../schemas/testing-case/1/examples)), told apart by `kind`, each named after its `id`:

| File | `kind` | Holds |
|---|---|---|
| `TESTS/cases/<id>.case.json` | `case` | a sheet: `id`, `title`, `engine` (required, no default), the other fields of a sheet as above, `steps` |
| `TESTS/cases/<id>.module.json` | `module` | named targets of one engine (`rpc`, `browser`, `desktop` or `webview`): `targets = { name: target }` |
| `TESTS/cases/<id>.list.json` | `list` | cases to run, in order: `cases = [ id, ... ]` |

```json
{
  "schema": "testing-case/1",
  "kind": "case",
  "id": "sign-in",
  "title": "Sign in with a known user",
  "engine": "browser",
  "steps": [
    {"open":"http://127.0.0.1:8080/login"},
    {"fill":{"module":"login","target":"user"},"value":"ada"},
    {"click":{"module":"login","target":"submit"},"note":"sign in"}
  ]
}
```

**Stages of a target.** In a `browser` or `webview` sheet or module the target of `click`, `tap`, `hover`, `focus`,
`fill`, `wait` and `keep` may be a list: `["#save", { "role": "button", "name": "Save" }, "form > button"]`. The first
stage that finds exactly one visible element wins. The first has a head start, so that a page still building up is not
taken by a later one: half of the limit of an acting step (2.5 s of 5 s); a `wait` or `keep` takes a later stage only at
the end of its limit, because what a fallback matches was often there before. A step that got through on a later stage is **green with a warning** in the
notes of the case ("found by fallback stage 2 of 3 ...; update the primary locator"); it is red only when no stage finds
a single element. `testing sheets scan` gives the checked `stages` of every element.

**Modules.** Where a step takes a target (a selector, `{ role, name }`, `{ text }`, an accessible name on the
desktop, the function of a `call`), `{"module": "<id>", "target": "<name>"}` takes it from `targets` of
`<id>.module.json` next to the case. An `rpc` module names functions (`{"add": {"require": "mylib.math", "fn":
"add"}}`); in a `call` step only `call` is resolved, `args` and `returns` are data whatever their shape. A
module is for one engine, the case's. The step stays one step: a case runs as the sheet it stands for, with the step
numbers of the file, so an error names the step you see in the file (`steps[2].click: module login has no target nope`).

**Elements inside iframes.** A module of `testing-case/2`
([schema](../schemas/testing-case/2/testing-case.schema.json), [example](../schemas/testing-case/2/examples/embed.module.json))
may name a target as `{ "frames": ["iframe#checkout"], "target": "#pay" }`: the selectors of the iframes from the top
document, outermost first, as a scan gives them in `frames`, and the target inside. The step that uses it gets a
`frames` field and enters the frames for that step only; a `frame` step before it stays in force afterwards. It goes with
`click`, `tap`, `hover`, `focus`, `fill`, `wait` and `keep` (not `drag`). Only modules have a version 2; cases, lists and
modules of `testing-case/1` are read as before.

**Running.** `testing sheets run`, `testing sheets step`, the report and the spec of the sheets take the cases of
`TESTS/cases/` with the sheets of `TESTS/sheets/` (after them), and refuse what a sheet would refuse. The spec case is
`sheet:<id>` as for a sheet.

**Running a list.** `testing sheets run --list <file.list.json> [--root <dir>]... [--json <ir>] [--strict] [--live]
[--repeat <n>] [--result]` runs the cases a list names, in the order of the list (not in the order of their files),
each its own result `sheet:<id>` in the Result-IR of `--json` and in the document of `--result`; a case the list names
twice runs once, where it first stands. Without `--root` the root is the project whose `TESTS/cases` holds the list.
A list that does not read (not a list, no `cases`, an id that is none, no `<id>.case.json` next to it) or a case
that is not in the roots ends with exit 2 and the reason before any case starts. `--list` picks the cases itself:
with `--sheet`, `--all`, `--engine` or `--task` it is a usage error. Exit codes as for `--all`.

**A case as a spec.** `testing sheets spec <file.case.json> [--out <file>_spec.lua]` prints (or writes) the `call` steps
of a case as a spec in [dialect `a`](DIALECTS.md): the same calls, the same expectations, `expect` steps as checks
between them, `save` as a local, modules resolved. It is for a case that has outgrown data; one direction, once: the
spec does not follow the case, and nothing makes a case of a spec.

* Nothing is left out in silence. What the calls may depend on (any other step, `minit`, `config`, `files`, `fakes`,
  `requires`, a field this version does not know, another engine) is named and refuses the case: exit 2, nothing
  written. What they do not depend on (`sizes`, `limits`, `timeout`, `perf`, `task`, `feature`, `judge`, `manual`,
  `notes`) is named on stderr and in a comment of the spec.
* A file that exists is never overwritten (exit 2). Exit 3: the file could not be written.
* The spec runs in the editor of the suite, not in a child of its own with a UI. A failed check does not end it, as it
  ends a sheet. In a project with a `TESTS/harness.lua` of its own it runs on that one's `H.eq(got, want, msg)` and
  `H.ok(value, msg)`.

**A case as a sheet.** `testing sheets lua <file.case.json> [--out <file>.sheet.lua]` prints (or writes) the whole case
as a hand-written sheet: every field, one step per line, a text of several lines as a long string, modules resolved.
It is for a person who would rather go on in Lua, with comments and line breaks; one direction, once: the editor does
not read a `.sheet.lua`.

* What is written is read back and compared with the case before anything is printed; a case a sheet cannot say (an
  empty JSON object among the arguments of a `call`) is named and refused: exit 2, nothing written.
* A file that exists is never overwritten (exit 2). Exit 3: the file could not be written.
* The case stays where it is. Delete it when the sheet lies in `TESTS/sheets`: a run of all takes both. The steps
  stand on one line each, however long; run your formatter over the file.

**The canonical form** (`require("testing.case").encode`):

- UTF-8, LF, one LF at the end. The object has one field per line, indented by two blanks.
- The fields come in a fixed order: `schema`, `kind`, `id`, `title`, then the fields of a sheet in the order of the
  example at the top of this page (`task`, `feature`, `engine`, `app`, `attach`, `minit`, `config`, `sizes`, `args`, `prompts`,
  `ui`, `fakes`, `extension`, `chromium`, `native_host`, `media`, `touch`, `pick_dir`, `device`, `clipboard`, `requires`, `files`, `setup`, `live`, `perf`, `limits`, `tmux`), `steps`, `judge`, `manual`,
  `notes`. A module: `schema`, `kind`, `id`, `title`, `engine`, `targets`; a list: `schema`, `kind`, `id`, `title`,
  `cases`. Fields this version does not know follow, sorted by their bytes; they are kept, not dropped.
- `steps`, `cases` and `targets` have one item per line, indented by four (`[]` or `{}` when empty). Every other value
  stays on the line of its field.
- A step starts with its action, then the fields of the action in the order of `testing call steps`, then `note`,
  then fields unknown to the catalog by their bytes.
- A value on one line is compact JSON: no blank, the fields of an object sorted by their bytes, a whole number
  without a fraction (`2000`, not `2000.0`), a fraction as the shortest decimal that reads back the same (`0.1`).
  A string escapes only `"`, `\` and control characters (`\n`, `\t`, `\u0001`); `/` and non-ASCII stay as they are.

A file with a higher schema (`testing-case/2`) is refused with a note to update testing.nvim, never guessed at.
A field that takes a list (`sizes`, `args`, `media`, `requires`, `steps`, `judge`, `manual`; `cases` of a list)
refuses a JSON object, an empty `{}` too (`args must be a list (a JSON array), not an object`); `[]` is an empty list.

## Feature sheets and the catalog (`feature`, `TESTS/sheets/features.lua`)

A sheet checks one command; a **feature sheet** checks one functionality as its user meets it: a realistic start (a
file in a project, the cursor where it would be, the other window open), what the user does (the key, not the command),
and what they see (`screen`, the text of the float) plus the effect. Mechanically it is a sheet like any other; it says
which functionality it checks with `feature = "<id>"` (the form of an `id`; one functionality per sheet, a functionality
may have several sheets). Sheets without it stay valid; the report lists them as "without a feature".

The functionalities of a repository are a **catalog**, `TESTS/sheets/features.lua`, read as data like a sheet (empty
environment, the size and instruction limits):

```lua
return {
  {
    id = "hover.http-preview",
    title = "A hover over an http(s) link shows status, title and description of the page",
    surface = { "command:Hover show", "config:links.fetch" },  -- optional: the entries it rests on
    docs = "docs/FEATURES/links.md",                             -- optional: where it is described
  },
}
```

`id` is unique and has the form of a sheet id, `title` is one line (at most 300 characters); a mistake is refused with
the entry and the field named (`[2].title is required`). `perf` (optional) says why `testing perf` does not measure the
functionality through its own sheets: `"user"`, `"manual:<why>"` or `"skip:<why>"` ([PERF.md](PERF.md)). A repository without the file has no catalog and nothing is said
about features. What uses it: the section "Features" of the report (below), `testing sheets new --feature`, and K16 (a
`feature` the catalog does not know is a warning).

### Limits of a whole sheet (`limits`)

`limits = { wait = ms, lua = ms, settle = ms, expect = ms }` (rpc sheets and the rpc targets of a multi sheet) sets the
default limits of the sheet's steps, for a sheet that runs under load as a whole: `wait` is the timeout of a `wait`
(default 2000), `lua` the RPC limit of a `lua` step, `expect` that of an `expect` and of each reading of a `measure`
(both default 10 s), and `settle` the least a `settle` waits for the child to go idle (`settle = 200` in such a sheet
waits up to `limits.settle`). A `timeout` of the step goes first; any other key, and a value that is no whole number from
1 to the longest wait, is refused. A step that raises (an RPC limit that ran out) names its number and kind in the
line like a failed one: `80x24 step 12, expect vim.g.ready: RPC call nvim_exec_lua timed out after 10000 ms`.

A sheet runs at normal CPU priority, so its limits measure the plugin, not the scheduler: `testing sheets run` is not
lowered like a suite, and on Windows the child editor of a sheet inside a lowered suite goes back to normal when it
starts (Linux and WSL cannot, see [CI.md](CI.md#low-priority-for-heavy-runs)).

### Stubs in sheets

A feature that fetches something (a page behind a link) does not open a connection in a sheet. The child's guard stays
strict; the network is a stub in a `lua` step: `package.loaded["lib.nvim.net.curl"] = { fetch_raw = function(url, request,
cb) ... end }`, answering through `vim.schedule` (asynchronous like the original, so the `wait` of the sheet is real) and
writing each request to `_G.requests` for an `expect`. The answers are data in `TESTS/sheets/fixtures/http/<name>.lua`
(`{ status, status_text, headers, body }`), the hosts are `example.test` (a reserved name that never reaches the real
network), and nothing recorded with credentials goes into the repository. Why no local server: it would need a process
and a connection for the whole suite of the repository (`guard_allow.spawn`, `network`), a program per repository and a
port, and it is slower and flakier under load. The real transport is the business of the specs of the library; a sheet
keeps one `manual` line for it ("once with the real network: the title comes").

### Stand-ins for programs (`fakes`)

A feature that hands something to the system (`open`, `xdg-open`, `trash`, a browser) must not open a window or move a
file in a sheet. `fakes = { "xdg-open", "open" }` (rpc and pty, at most 8 program names, no path, no extension but `.exe`) puts a
fresh folder of recording stand-ins (`testing.fake_programs`, `.cmd` on Windows, `sh` elsewhere) first on the child's
`PATH` for each size, and names that folder in `TESTING_FAKES`. The feature calls the bare name as it always does; a
step reads what was called:

```lua
fakes = { "xdg-open" },
steps = {
  { keys = "gx" },
  { expect = "#require('testing.fake_programs').read(vim.env.TESTING_FAKES, 'xdg-open') == 1" },
  {
    expect = "require('testing.fake_programs').read(vim.env.TESTING_FAKES, 'xdg-open')[1].argv[1] == 'https://example.test/'",
    note = "the link under the cursor is handed over",
  },
},
```

A program that has to answer something gets its answer beside its name; both forms mix:

```lua
fakes = { "xdg-open", tmux = { stdout = "WezTerm 2024" }, curl = { stderr = "no network\n", exit_code = 6 } },
```

| Field | The stand-in |
|---|---|
| `stdout`, `stderr` | prints this text, as it is (no line end is added) |
| `exit_code` | ends with it (0 to 255, default 0) |
| `sleep_ms` | goes on running that long after it has printed (1 to 60000), so a sheet sees a program at work; it can be killed meanwhile |

A plain name is a stand-in that prints nothing and ends with 0. The answer is the same for every call. JSON has no table
of both forms: in a case file (`testing-case/1`) `fakes` is a list of names or an object, where a plain name is
`"xdg-open": {}`.

The child sends every start of a stand-in straight to it (`testing.fake_redirect`, installed before the minimal init):
by its bare name, with and without `.exe` (`explorer.exe`, `rundll32.exe`, a WSL call through interop), by its path in the
folder, or by a full path below the folder of Windows (`%SystemRoot%`, `%windir%`, `/mnt/<drive>/Windows` under WSL;
any case, either slash): `C:\Windows\System32\rundll32.exe` reaches the stand-in `rundll32`.
Any other full path starts what it names. On Windows the start goes to a recorder that is a real program (`nvim -l`),
not to the `.cmd` file: cmd.exe never parses the arguments, so `&`, `|`, `<`, `>`, `^`, `%`, quotes and line breaks
arrive as given and no part of an argument runs as a command, and a bare `vim.uv.spawn("curl")` reaches the
stand-in instead of the real `curl.exe`.
`rundll32` and `rundll32.exe` in `fakes` are the same program: either name catches both calls, and the call is recorded
under the name in the list. With both in the list each stands for itself.
A stand-in for `powershell` brings one for `pwsh` on Windows (`powershell.exe` brings `pwsh.exe`), with the same
answer and recorded under the name that was called: code that prefers PowerShell 7 would start the real one, and that
may open a window. It does not count against the 8 names. A sheet that wants the real one says `pwsh = false`
(a runner older than this refuses that field).

`read(dir, program?)` gives `{ program, argv, cwd }` per call, in order. It proves what would be called, not what the
system does with it: keep one `manual` line for the real effect. Covered are `vim.system`, `vim.uv.spawn`,
`vim.fn.system`/`systemlist`/`jobstart`/`termopen` called from Lua and the first word of a command string
(`io.popen`, `os.execute`, a string to `vim.fn.system`; the rest of the string goes to the shell as it would for the
real program). Not covered: a start from Vimscript (`system()`, `:!`) or one another program makes; on Windows that
one finds the `.cmd` stand-in on the `PATH`, and an argument without blanks that holds `&`, `|`, `<`, `>` or `^`
does not reach it as given.

In a sheet with `fakes` no opener of the system starts by accident: a start of `explorer`, `rundll32`, `xdg-open`, `open`,
`wslview`, `cmd /c start` or `powershell`/`pwsh` with `Start-Process` that is not in the list is prevented, and the sheet
is red, also when the plugin swallows the error:
`the start of xdg-open was prevented, an opener of the system that is not in the sheet's fakes: add "xdg-open" to fakes`.
Only the program counts, never an argument called `open`; `cmd` without `start` and
PowerShell without `Start-Process` run, and so does an `open`, `xdg-open` or `wslview` by a full path outside the folders of the system (`/bin`, `/usr/bin`, `/usr/local/bin`, `/opt/homebrew/bin`). It sees the
same starts as the stand-ins do, so not one from Vimscript, not one another program makes (`sh -c "xdg-open x"`), not a
later word of a command string for `sh`, and no `Start-Process` in a script file, behind an alias or `-EncodedCommand`. A sheet without `fakes` is not watched.

### The environment of the child

The child of an rpc sheet gets the environment of a spec child: the built-in safe names, the `*_DIR` of the
dependencies, and the names in `env_allow` of the project's `.testing.lua` (`{ "MAGICK_*" }` for an ImageMagick that
finds its modules through `MAGICK_HOME`). Secrets and `NVIM*` never; `fakes`, `live` and `config = "user"` add theirs.
In a linked Git worktree (`.claude/worktrees/<name>`, no sibling checkouts beside it) the dependencies the main
checkout resolves are set as `$<NAME>_DIR` while the sheet runs (`testing sheets run`, `sheets step`, the suite), as
`testing perf` does; a value set already wins.

### The user's installed config (`config = "user"`)

`config = "user"` (rpc sheets, no `minit`) starts the child on the **installed config** instead of the project's
minimal init, for what only shows with it: a key of the config, a plugin's setup as it is, the leader:

```lua
return {
  id = "nvim-config.smoke",
  title = "The installed config starts with its plugins",
  config = "user",
  steps = {
    { wait = "package.loaded['lazy'] ~= nil", timeout = 10000 },
    { expect = "#require('lazy').plugins() > 10" },
    -- no error: an E-numbered one, and a Lua error of a callback (no E number, but a traceback)
    { expect = "not vim.fn.execute('messages'):find('E%d+:') and not vim.fn.execute('messages'):find('stack traceback:')" },
  },
}
```

* `stdpath('config')` is the real config, seen through a link in the sandbox config folder (`XDG_CONFIG_HOME` stays
  the sandbox's, so what other tools write there stays in it); on the runtimepath with its `after/`, its `init.lua`
  or `init.vim` is the init. The installed plugins are seen through links in the sandbox data folder: lazy.nvim's
  `lazy` and `lazy-rocks`, the `site/pack`, `site/parser`, `site/parser-info` and `site/queries` of tree-sitter and
  the installed tools of mason (`packages`, `bin`, `share`, `opt`; its `registries` is a copy, mason rewrites it on
  a start). State, cache, the rest of data and temp stay in the sandbox.
* **Read only for lazy.nvim's start**: its `setup` gets `install.missing = false`, `checker.enabled = false` and
  `change_detection.enabled = false` (in every form, `setup(spec, opts)` and `setup({ spec = ... })`), and its lock
  file is a copy in the sandbox; testing.nvim and lib.nvim stay on the runtimepath when lazy.nvim resets it, behind
  the plugins (a config that loads its own lib.nvim gets that one). Not stopped: a plugin that fetches something
  **missing** by itself (a parser of tree-sitter's `ensure_installed`, a tool of mason) writes into the user's folder
  through the link, as the user's own editor would; so does a step that runs `:Lazy sync`, `update`, `clean` or
  `build`, and a config that installs another way.
* **A sheet run by a spec file** (`TESTS/sheets_spec.lua` in its own editor) puts the child's sandbox inside that
  editor's sandbox. There the config's `vim.loader.enable()` does nothing: vim.loader names a cache file after the
  module's whole path in one path component, and that deep a plugin module's name passed the 255 characters of a
  component on Windows (the write failed, the start stopped at a hit-enter prompt). Only the start is slower.
* The child gets the caller's whole environment, but a spec file's editor has only its allowlist. What a config
  usually decides by reaches the sheet from there too: `NVIM_MACHINE_ROLE`, `CLAUDECODE`, `NVIM_PROFILE`,
  `NVIM_KEYMAP_TAP`, `REPOS_DIR`, `NVIM_CONFIG_DIR`, `REPO_BACKUP_DIR`, `RULES_VAULT`, `TASKS_VAULT`,
  `TESTING_NVIM_DIR` and `MSYS2_ROOT` (the spec itself sees them only as `TESTING_OUTER_<NAME>`). Another variable a
  config takes folders from needs to be in the project's `env_allow`.
* Where: `$TESTING_USER_CONFIG` and `$TESTING_USER_DATA` (made absolute), else the platform's places
  (`%LOCALAPPDATA%\nvim` and `nvim-data`; `$XDG_CONFIG_HOME/nvim` and `$XDG_DATA_HOME/nvim`, else below `~`), where
  `nvim` is the caller's `NVIM_APPNAME` when it is set (`lazyvim`, `lazyvim-data`), as Neovim itself reads. The
  child gets the caller's whole environment, its `NVIM_*` variables too (`NVIM_MACHINE_ROLE`); only `NVIM` and
  `NVIM_LISTEN_ADDRESS` (the calling editor) stay out, `NVIM_APPNAME` and `NVIM_LOG_FILE` are the harness's. The
  determinism of every child holds: `TZ=UTC` and a C locale.
* **A skip, never green**, on CI (`CI` set, not `0` or `false`) and where there is no `init.lua`/`init.vim`; the
  reason says which. The workstation rule and the trust gate of the project root are those of every sheet. A feature
  sheet with `config = "user"` is a skip on CI too, not red: no workflow has the user's config.
* **The project's own plugin is the checked tree.** When the config loads the project of the run with lazy.nvim (the
  plugin, or its folder, has the project's name: `sheets.project`, else the repository's), it is loaded from the root of
  the run, a worktree or the commit `ci commit` checks, not from the installed checkout. With another plugin manager the
  sheet checks what is installed.
* **On the workstation** (`NVIM_MACHINE_ROLE=workstation`) the sheet is a skip, also from a spec: the config starts what
  its plugins like. `TESTING_ALLOW_WORKSTATION=1` lets it run.
* **A plugin of the config is not there**: a skip that names the plugins. A snapshot on another drive, WSL2 and a worker
  have the config but not always its checkouts, and a config without them proves nothing. `--strict` counts this skip.
* **A project that is a Neovim config** (the nvim config itself) sets `sheets = { user_config = "root" }` in its
  `.testing.lua`: its `config = "user"` sheets then run on the root of the run, a worktree or the commit `ci commit`
  checks, not on the installed config. `"root"` is the only value; another one fails the sheet. The child's
  `NVIM_APPNAME` is `nvim` either way, not the folder name of the root: a long worktree name made the cache file
  names of `vim.loader` (the encoded full path of a module) longer than a path component may be.
* A real config starts and draws slower: one call may take 30 s, the start 60 s. `settle` rarely fits (a config
  keeps timers running); `wait` for what the step needs. `v:errmsg` is set by a `silent!` too: look at `:messages`.
* **What `:messages` holds, and what not.** E-numbered errors (`E492`, `echoerr`, `nvim_echo` with `err`) are there,
  under noice too. A Lua error of a callback (`vim.schedule callback: ...`, `Lua callback: ...` of an autocmd) is there
  without an E number: `E%d+:` misses it, `stack traceback:` finds it. `vim.notify(..., ERROR)` under noice goes only
  into noice's history, never into `:messages`: read it there in a step of its own, through `package.loaded['noice']`
  (a `require` would load noice). Load such a helper in the first step, while the cwd is still the project root.
* **A start that runs out of time is marked, not hidden.** When the child of an rpc sheet does not start in time (the
  boot call or its first draw; on a busy machine, all the more with this run at its low CPU priority, `testing.priority`)
  the sheet is red, but its line says `fail (did not start, no finding)` with the load and the way out
  (`TESTING_PRIORITY=normal`), and `--result` marks it `"unstarted": true`. It stays red on purpose: a config that hangs at
  its start looks the same. Run it again when the machine is idle.

The file is read as **data**: `load` with an empty environment, so a sheet cannot call anything while it is
read (a sheet that touches `os` does not load). What runs is the Lua of its steps, inside the child editor.
`load` checks the shape and names the field of a mistake (`steps[3] has two actions (keys and lua)`).

## Which model (`model`)

`model = "opus"` on a sheet or on a step recommends a model for an AI step about it, written as the `model` of a task
(tasks.nvim): one word like `sonnet`, `opus` or `local`; a full model name stands for its family. It is a hint: it
changes no run and no result. `testing sheets prompt explain` names it in the order it writes. The rule of the machine
about models (`lib.nvim.model_rule`, "no Fable", "only Sonnet") goes first where it turns a model off, and the order
then says what to use instead; a "prefer" does not overrule a recommendation.

## A sheet from a task (`testing sheets new`)

```
testing sheets new --from-task <area/slug> [--feature <id>] [--repo <dir>] [--vault <dir>] [--tasks-cli <tasks.lua>] [--name <file>]
testing sheets new --feature <id> [--repo <dir>] [--name <file>]
```

reads the live-check task through tasks.nvim (`call task`) and writes a **draft** `TESTS/sheets/<slug>.sheet.lua`
into the repository (default the current directory):

* `id` is the task's slug (or `--name`), with what an id does not allow (`/`, spaces, non-ASCII) made `-`; the
  file is named like the id, so a second sheet of the same task (`--name`) is a case of its own. `title` is the
  task's title (the id when it is empty), `task` the id given (letters, digits, `_`, `-`, `.` and one `/`).
  Strings are quoted as Lua strings and cut to 300 characters, so any title loads.
* `steps` is a skeleton that runs as it is: the intro screen off (it names the Neovim version), a setup step to
  fill in, `settle`, one `screen`. It checks nothing yet: write what a person would do.
* `judge` has one entry per checkbox (`-`, `*`, `+` or `1.` list items) under a level 1 or 2 heading `Akzeptanz` /
  `Acceptance`, up to the next such heading (ticked or not, at most 30). Boxes in a fenced code block or another
  section do not count; fences and headings are read as CommonMark does. A task without boxes gets one entry
  from its title.
* `notes` and the header comment say `DRAFT`: drop them once the steps are real and the snapshot is reviewed.
* `--feature <id>` makes it a feature sheet: `feature` is set and the `title` is the catalog's. The id must be in
  `TESTS/sheets/features.lua` (a typo is exit 2, so is a repository without a catalog). Without `--from-task` no task
  is read: the id and the file are named after the feature (or `--name`), there is no `task`, and `judge` has one entry
  from the catalog's title.

An existing sheet is **never overwritten** (exit 2; `--name` writes another file): the file is created
exclusively, so one that appears meanwhile is not written over either. The written file is loaded right away; a
draft that does not load is removed again. The vault is `--vault`, else `$TASKS_VAULT`, else
`<repo>/../tasks-vault`; the engine is found as for `--tasks` below. Exit codes: 0 written, 2 bad usage or the
sheet exists, 3 no vault or engine, the task could not be read, the file not written or the draft does not load.

## Running sheets

For every `testing sheets` command an option that takes one value, given twice with two values (`--task a --task b`),
or followed by the next option instead of its value (`--out --dry-run`), is exit `2` and nothing is written or started;
`--root`, `--sheet`, `--from` of `report` and `--break` may repeat. `report` with `--out` or `--tasks` refuses a
`<root>` that is no directory.

Each sheet is one case of an ordinary spec, named `sheet:<id>`; the report finds its last result by that
name in `testing.state`. A busted style spec:

```lua
-- @cache-inputs TESTS/sheets/ TESTS/__snapshots__/
local sheet = require("testing.sheet")
local root = vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")))

describe("test sheets", function()
  for _, path in ipairs(sheet.files(root .. "/TESTS/sheets")) do
    local s, err = sheet.load(path)
    it(s and sheet.spec_name(s) or path, function()
      assert(s, err)
      sheet.check(s, { root = root })
    end)
  end
end)
```

`sheet.expect(H.ok, s, opts)` hands the verdict to a collecting harness instead of raising; `sheet.run(s, opts)`
returns `{ ok, status, failures, snapshots, measures, timings, browser }` (`measures`: what the `measure` steps read; `timings`: how long each step that ran took; `browser`: the version, for a sheet with `chromium`). A project whose process guard is strict lists `nvim` in
`guard_allow.spawn` (the sheet starts a child editor). A `manual` sheet runs nothing (status `manual`).

The run's report names the sheets that ran: the line of a spec file with sheet cases counts them
(`ok      TESTS/sheets_spec.lua (8 sheet:)`), and under a green file their ids follow (`sheet: a.b, c.d, ...`, at most
three lines), so a hosted job log shows that the sheets ran and which. A run that selected every spec file and ran no
`sheet:` case although `TESTS/sheets/*.sheet.lua` exists ends with a warning (`TESTS/sheets has 8 sheet(s), but no
sheet: case ran`): the hole of a green run in which no spec runs the sheets. A run of some files only (`--file`,
`--changed`, a quick run) does not warn. `--json`, `--github` and `testing-export/1` are unchanged.

## The report

```
testing sheets report [<root>...] [--from <ir.json>]... [--out <file>]
```

reads the sheets of every root (default the current directory) and the last results, and writes one
Markdown list (stdout without `--out`). The last results come from the editor's state (`testing.state`,
written by `testing run` and `:Testing`) or, with `--from`, from the Result-IR of a run
(`testing run --json <file>`). `scripts/test.sh` runs with a throwaway app name and stdpath, so its
results never reach the state: run it with `--json <file>` and pass that file. An IR says nothing about
staleness (it is one run); several `--from` files are merged by case name.

| Section | What is in it |
|---|---|
| Red, stale or not run | the case failed, its spec file, the sheet or one of its snapshots changed since it ran, it never ran, it was skipped (below), or the sheet does not load |
| Review inbox | the automated part is green and the sheet has `judge` criteria: the criteria as checkboxes and the snapshot files to look at |
| Manual | the `manual` steps (of a manual sheet, or of a green sheet without `judge`) |
| Automated | green, nothing left for a person |

**A skipped sheet is never green.** The spec case of a sheet that did not run (a live sheet without `--live` or
without its key, a `requires` that is not met, also for only one of its sizes) can end as `pass` in a result, because
a skip is no failure; what tells it apart is its `n/a` line, which the state (`na`, [STATE.md](STATE.md)) and the
Result-IR keep. The report, the block in the task and its `states` line say:

| Last result | Text | `states` |
|---|---|---|
| skipped, no earlier run known | `not run: <reason>` | `never` |
| skipped, but `testing sheets run` (with `--live`) ran it before | ``last result `pass` of <time> is not current, the last run did not repeat it: <reason>`` | `stale` |
| `testing sheets run` ran it after the skip, the sheet is unchanged since | that result | as usual |
| green, from a testing.nvim that did not keep `n/a` yet | ``last result `pass` is not proven: ...``, until the suite runs again | `stale` |

In the first and the last row nothing ran that a person could judge: the criteria and the steps by hand are listed
without a box (a box that is already ticked is kept).

With a feature catalog the list ends with a section per root, **Features (<repo>): n of m with a sheet**: each
functionality with a sheet, worst first, with its state and that of each of its sheets
(`` - **hover.copy** – green: green `hover.copy-register` ``); the state of a functionality is the worst of its sheets (red > stale > never > skipped > inbox
> manual > green; a red sheet names its message); then each functionality without a sheet, the sheets without a
feature, and a `feature` the catalog does not know (with the sheet's file: a finding, not red). A catalog that does not
load is said in its place. The section is in the Markdown only: the block in the tasks (`--tasks`) stays as it is.
When the root has the baseline of the surface gate (`surface.baseline.json`, written by `testing surface
--write-baseline`), a functionality also lists the entries of its `surface` that the baseline has as not exercised
(`; not exercised: `command:Hover copy``): a function that rests on a key no test reaches.

`testing surface` reads the catalog too: an entry under **not covered** names the functionality that rests on it and
whether that one has a sheet (`binding:Y - feature hover.copy has no sheet`; no functionality: `no feature test`),
and an entry the catalog names that the surface does not have is a note (`feature catalog: hover.copy names
binding:YY, which the surface does not have`), never a failure: the catalog is documentation.

Under a sheet whose last stepped run (`testing sheets step`) took notes, the list adds them: `notes of the stepped
run on <date> (<status>):` and one item per note (`step <n> (<size>): <text>`), also for a run that was aborted.

Text from a sheet or a result is written on one line (a newline in a title cannot start a heading or a
checkbox), and a backtick cannot end an inline code span. Nothing is run by the report: run the suite first. Exit codes: 0 written or printed, 2 bad usage, 3 the
file could not be written.

## Into the tasks (`--tasks <vault>`)

A sheet names its live-check task (`task = "ui.nvim/..."`). With `--tasks <vault>` the report also writes the state
of every sheet into that task, as a generated block in front of `## Notizen` / `## Notes` (or at the end):

```
<!-- testing:sheets:begin -->
## Test sheets

_Generated by `testing sheets report --tasks`; edit the sheet, not this block (ticked boxes are kept)._

- **:UI option float** (`ui.option-float`, `ui.nvim/TESTS/sheets/ui-option-float.sheet.lua`): automated part green, waiting for your judgement
  - Judge:
    - [ ] The rows and texts of the float read well
  - By hand:
    - [ ] In the real config the cheatsheet key <M-h> opens the same float
  - Look at: `ui.nvim/TESTS/__snapshots__/sheets/ui-option-float.sheet/float.80x24.snap`
<!-- testing:sheets:states ui.option-float=inbox -->
<!-- testing:sheets:end -->
```

* A second run replaces the block; a box ticked in the task (by hand, or by an app) stays ticked. The block has no
  date, so a task only changes when the state of its sheets does, and its paths always name the project, whatever
  roots the report was given.
* The project's name is `sheets.project` of its `.testing.lua`, else the name of the repository (its folder; the main
  checkout's for a git worktree). The nvim config lives in a folder `nvim`, but its tasks and its checkout are
  `nvim-config`: `sheets = { project = "nvim-config" }` makes its sheets `nvim-config/TESTS/sheets/...` in the block,
  where tasks-desktop looks for the snapshots. The file is read as data (an empty environment, as a sheet is read), so
  naming a project runs none of its code: a `.testing.lua` that calls something, or a name that is not letters,
  digits and `_ . -`, leaves the folder's name. The report of several roots and the hand-over to an
  AI use the same name.
* The notes of a stepped run (`testing sheets step --tasks`, `note <text>`) go into the block as a paragraph of their
  own, after the sheets and in front of the `states` line:

  ```
  ### Notizen aus dem Durchgang 2026-11-10 (`ui.option-float`)

  - Schritt 2 (80x24): the border flickers once
  ```

  Every later report keeps these paragraphs as they stand (from the first such heading to the `states` line, also what
  a person added to them); the next stepped run with notes adds its paragraph after them. A block without notes is
  unchanged (the golden block has none). A note is one line; `<!--` in it is written `<!-`, so it can neither end the
  block nor hide text. tasks-desktop does not read these lines.
* The last line inside the block is for programs: `<!-- testing:sheets:states <id>=<state> ... -->`, one entry
  per sheet (its id, or the file name of a sheet that does not load) with `red` (failed or does not load),
  `stale`, `never` (no result, or skipped), `inbox` (green, waiting for your judgement), `manual` or `green`. tasks.nvim reads this line
  (`show`, the dashboard, `list --sheet=`). **The text above it is a contract too**: tasks-desktop parses the sheet line
  (`- **<title>** (`<id>`, `<project>/<path>`): <state>`), `Judge:`, `By hand:`, `Look at:` and the checkboxes
  (`- [ ]` / `- [x]`) and writes ticks back. Their wording and layout are frozen; only additions at the end of a line
  are allowed. The golden block `TESTS/golden/sheet-block/sheet-block.golden.md` (input `entries.lua`, regenerated by
  `TESTS/golden/regenerate_sheet_block.lua`) is compared byte for byte (`sheet_block_golden_spec`); tasks-desktop keeps
  a copy checked against `SHA256` in the same folder. The prose lines (title, "Generated by ...") are not read. A sheet
  that does not load still reaches its task as `red` when its file has a `task = "<area/slug>"` line of its own
  (read as text, nothing runs), so a broken sheet never leaves the rest of the task looking green.
* Only a marker on a line of its own and outside a fenced code block counts (one quoted in prose or code is text),
  and so does only a notes heading outside a fence. Fences are read as CommonMark does (the same rule as
  tasks.nvim): up to 3 spaces, closed only by the same character, at least as long, with nothing after it. A task whose markers are broken (a begin without its end, an end
  in front of the begin, two of them) is **not written**: it is reported (exit 1) and fixed by hand, so no text
  between stray markers is ever replaced. A task file with CRLF line endings is sent back with line feeds (the
  engine keeps the file's own ending).
* Reading and writing go through the engine of tasks.nvim, never into the files: `call bodies` for every task named
  (asked again for the ids a 2 MiB page did not reach), `call ops` with a `set_body` per changed task and `if_match` =
  the version read, in requests of at most 100 operations and about 200 KiB. A task edited in between is a
  `conflict` (reported, exit 1), not overwritten.
* A task that is not open (finished or unknown) is reported (`task <id> missing`) and the list says so under the
  sheet. A sheet without `task` is left out.
* The conformance check **K16** (`testing conformance`, [CONFORMANCE.md](CONFORMANCE.md)) turns the other half of
  this into a gate: a sheet whose task is neither open nor finished, a sheet that does not load, is a finding
  (`--gate`: exit 1). A sheet without `task` is a warning there.
* The engine is found like a dependency: `$TASKS_NVIM_DIR`, `<vault>/.deps/tasks.nvim`, `<vault>/../tasks.nvim`,
  `stdpath('data')/lazy/tasks.nvim`; `--tasks-cli <path/to/scripts/tasks.lua>` names it. `--dry-run` says what would
  change and writes nothing.

```
testing sheets report <root>... --from <ir.json>... --tasks <vault> [--dry-run] [--live-checks]
```

`--live-checks` also looks the other way, from the tasks to the sheets: which live-check tasks of the vault (open, not
`parked`, with the tag `needs-live-test` or `needs-user`) have neither a sheet nor a line that says why. A task has a sheet
when a sheet of the roots names it or its block lists one, so give it the roots of all your projects. The line stands by
itself in the text of the task, a list mark or a date may be in front, and the last one counts:

```
Testblatt: nein (<class>): <a sentence>
Testblatt: offen: <what is missing>
```

The classes are `urteil`, `hardware`, `langzeit`, `macos`, `konto`, `workstation` and `keine-pruefung`; another one is named.
A line `Blatt-Bewertung` or `Testblatt-Prüfung` of an earlier round counts too. It is one line with the numbers and one
per task to look at. It writes nothing and changes no exit code, also when the vault gives no answer.

Exit codes: 0 done, 1 a task could not be written (conflict, refused, a body too long to send back), 2 bad usage, 3
the engine could not be reached or the file not written.

The report writes the block of EVERY task a sheet of the roots names (in testing.nvim also the hand-run tasks of the
workstation), not only the one you care about. To fill one task, run its sheets instead: `testing sheets run --task
<area/slug> --tasks <vault>` (below) writes that task's block and no other.

## One task, now (`testing sheets run`)

```
testing sheets run --task <area/slug> [--root <dir>]... [--tasks <vault> [--tasks-cli <tasks.lua>] [--dry-run]] [--live] [--real-desktop] [--result]
```

runs the sheets that name the task (a sheet that does not load too) and, with `--tasks`, writes their state into
the task's block: no suite, no second command. tasks.nvim's `:Tasks sheet-run` calls it.

* The roots are `--root` (repeatable), else the task's area as a repository: `$REPOS_DIR/<area>`, else
  `<vault>/../<area>`. With `--tasks` the projects the task's block already names join them (found the same way):
  the block is written whole, so a sheet of the task in another project runs too instead of dropping out. A project
  that is not found is refused (pass `--root`). The engine is found before a sheet runs.
* Each root passes the workspace trust gate first (a sheet runs the project's minimal init).
* A missing snapshot is a failure, as on CI: a run from a task never writes a reference image (run the spec once).
* On the workstation (`NVIM_MACHINE_ROLE=workstation`, trimmed, any case) only **manual sheets** run
  (`engine = "manual"`: questions and steps for a person, nothing is started for them). The decision waits until every
  sheet of the run is loaded as data: one rpc, browser, desktop or webview sheet among them, or one that does not load, refuses
  the whole run (exit 2, nothing ran), unless `TESTING_ALLOW_WORKSTATION=1`. With `--tasks` the result is written
  through the engine of tasks.nvim (`nvim -l`, as `:Tasks` does there). A value that is neither `workstation` nor
  `default` is refused as a typo.
* A red sheet carries its first failure line into the block (`red: 80x24 step 3, keys ...`).
* `--real-desktop` lets the sheets that touch [the desktop](#the-desktop-of-the-person-at-the-machine) run.
* `--live` lets the [live sheets](#live-sheets-live) among them run (with their variables set, never on CI); without it
  they are skips.

Exit codes: 0 green (or waiting for a person) and written, 1 a sheet is red or the task could not be written, 2 bad
usage, refused (trust, workstation) or no sheet names the task, 3 the engine of tasks.nvim could not be reached.

### For a program that started the run (`--result`)

Exit 1 is a red sheet and a task that could not be written alike, and the lines above are for a person. With
`--result` (any form of `sheets run`) the command prints one more line, the last one on stdout: a document of
`testing-sheet-run/1` ([schema](../schemas/testing-sheet-run/1/testing-sheet-run.schema.json),
[types](../schemas/testing-sheet-run/1/testing-sheet-run.d.ts); a reader ignores unknown fields):

```json
{"schema":"testing-sheet-run/1","exit":1,"task":"ui.nvim/float","sheets":[{"id":"ui.float","status":"pass"}],"red":false,"tasks":[{"id":"ui.nvim/float","outcome":"failed","message":"conflict: stale"}],"written":false}
```

| Field | Meaning |
| --- | --- |
| `exit` | the exit code of the command |
| `task` | the task of `--task`; `null` for `--all` and `--sheet` |
| `sheets` | each sheet of the run with its `status`: `pass` (also one that waits for a person), `fail` (also one that does not load, named by its file), `skip` |
| `sheets[].browser` | only of a sheet with `chromium`: the version it ran in |
| `sheets[].notes` | only when there are any: remarks that change no verdict (a clipboard outside the child, [The real clipboard](#the-real-clipboard-copy-clipboard)) |
| `red` | a sheet is red; under `--strict` a skipped one too (not one skipped by a gate CI closes on purpose) |
| `tasks` | with `--tasks`: each task with its `outcome` (`changed`, `unchanged`, `would_change`: the block stands; `failed`, `missing`, `truncated`: it does not) and, when it does not, the `message` |
| `written` | every block stands; `false`: one does not, or tasks.nvim could not be reached (`problem`, exit 3); `null`: nothing was to be written (no `--tasks`) |
| `sheets[].runs`, `.timings`, `.measures` | only with `--repeat`: how often it ran, and per step and per measure the readings with median and spread ([How long the steps take](#how-long-the-steps-take---repeat-n)) |

So `red: false, written: false` with exit 1 is "the sheets are green, the task does not say so". A run that was
refused or could not start (exit 2, or 3 before a sheet ran), or whose Result-IR (`--json`) could not be written,
prints no document. Without `--result` nothing changes:
tasks.nvim's `:Tasks sheet-run` reads the lines as before.

## Hand over to an AI (`testing sheets prompt`, `testing sheets accept`)

Stage 0 of the AI link: no model is called here (ai.nvim's headless entry comes later). The commands write a Markdown
document a person pastes into the AI of their choice, and take the answer back only through a check.

```
testing sheets prompt draft --from-task <area/slug> [--repo <dir>] [--vault <dir>] [--out <file>]
testing sheets prompt explain --task <area/slug> [--root <dir>]... [--tasks <vault>] [--out <file>]
testing sheets accept --task <area/slug> --from <file> [--repo <dir>] [--name <file>]
```

* `prompt draft`: asks for a sheet for the live check. The document holds the task (title and body, without the
  generated block of the last report, cut at 32 KiB), the rules of the sheet format and the skeleton
  `testing sheets new` would write; the answer asked for is one ```lua block that returns the sheet.
* `prompt explain`: runs the task's sheets as `testing sheets run` does (trust gate, workstation rule, as on CI) and
  writes nothing into the task. For each red sheet the document holds every failure line (a snapshot failure shows
  the first differing rows), its snapshot files and its source; the answer asked for is the cause and, for a bug of
  the plugin, one ```task block (`title:`, `summary:`) that tasks.nvim turns into a bug task after confirmation. No
  red sheet: nothing is written (exit 0, a note on stderr).
* `accept`: takes the answer's last ```lua block (at the start of a line, any case; the whole text when it has
  none) and writes `TESTS/sheets/<id>.sheet.lua` of the area's repository (`--repo`, else `$REPOS_DIR/<area>`, else
  beside `--vault`) only when it loads (`sheet.load`, as data; reading stops after a million instructions, so a loop
  in a draft ends), names the task and no sheet of that name exists (created exclusively).

What the model sees is exactly the document: the task's title and body, the sheet format, the skeleton, and for
`explain` the failure lines, snapshot file names and the sheet's source. A project's path is written as its name
(`ui.nvim/TESTS/...`). The failure lines show what the child editor showed or returned (a snapshot's differing rows,
`got <value>`): what a sheet puts on the screen goes to the model too. A vault or root whose path names `tricentis`,
as written, made absolute or resolved (a link, `--vault .`), is refused (exit 2): its tasks may carry customer data,
and nothing of them is handed to an AI.

### Test cases for one function (`prompt cases`, `accept --cases`)

```
testing sheets prompt cases --target <id> [--root <dir>] [--out <file>]
testing sheets accept --cases --from <file> [--root <dir>]
```

* `prompt cases`: for one target of `testing call targets` (`<module>#<name>`). The document holds the function with
  its annotations (cut at 32 KiB), its parameters, the case files under `TESTS/cases` that call it, the specs that
  touch it with their last result, and the format of the step `call`; the answer asked for is one ```json block with a
  list of cases. Only a public function: a method, a class or a local function is refused (a case cannot call it).
* `accept --cases`: the cases of the answer's last ```json block (or the whole text) become
  `TESTS/cases/<id>.case.json`, all or none: every case must pass the check of a case file, ids must be new and
  differ by more than letter case, and an existing file is never overwritten. A written case is marked `DRAFT` in its
  notes; read its steps before you commit it, they run code.

Here the model also sees source code. `prompt cases` is therefore refused on the workstation
(`NVIM_MACHINE_ROLE=workstation`, or a value that is no role), and both refuse a root whose path names `tricentis`.

## Step by step (`testing sheets step`)

```
testing sheets step <sheet> [--root <dir>] [--headed] [--real-desktop] [--delay <ms>] [--break <n>]... [--run [--format=json|text]] [--tasks <vault> [--tasks-cli <tasks.lua>]]
```

runs one sheet the way a debugger runs a program: it stops before a step, says what the step will do, runs it when
told to and says what came of it. `<sheet>` is a file, or an id or file name below `<root>/TESTS/sheets` (the root is
`--root`, else the project of a file below `TESTS/sheets`, else the current directory). The workstation rule and the
trust gate are those of `testing sheets run`.

This is about the declarative steps of a sheet. Debugging the Lua code of a spec is another level: `--debug`
(breakpoints through osv and dap.nvim).

Every surface is a client of the same two streams. **stdout** has one JSON object per line
(`testing-sheet-session/1`, [schema](../schemas/testing-sheet-session/1/testing-sheet-session.schema.json); a reader
ignores unknown events and fields and refuses a higher schema), written as it happens:

| Event | Says |
|---|---|
| `start` | the whole sheet: id, title, engine, sizes, every step with its number, action, value and note |
| `size` | the target of a size is `open`, `failed` to start, or the sheet is a `skip` |
| `step-before` | size, number, action, value, note: what is about to happen |
| `paused` | waiting for a command; `reason` is `start`, `step`, `break`, `until` or `failed` |
| `step-after` | `status` (`pass`, `fail`, `skip`: an rpc `shot` without a browser), `ms` (as the driver measured it next to its target, where it does: the browser runner), a browser `wait` also `after_ms` since the last acting step `after_n`, `measure` what a `measure` step measured (`name`, `value`, `values`, `unit`, `min`, `max`; a `note` with its text follows), on a failure or a skip `reason` and on a failure the `failure` line of a normal run; `shot` the file of a `shot` step; `image` the picture of the target after this step (browser, desktop and webview sheets; a folder per sheet under `stdpath("cache")`, emptied by the next stepped run, `sheet.run` makes none); `screen` the child's screen as text, one string per row (rpc sheets) |
| `ask` | a question to a person (`ask` step): `size`, `n`, `text`. The run waits for `answer` |
| `note` | a note was taken: `size`, `n` (the step the run stands before, else the one that ran last), `text`, `time` (UTC) |
| `task` | with `--tasks`: what became of the task's block (`id`, `outcome`, `message`) |
| `explain` | the answer to `explain <n> <kind>`: `size`, `n`, `kind`, and the request an AI would get about that step (`system`, `prompt`), for the client to show. Nothing was sent, and it is not part of the recording |
| `error` | a command it could not do; the run stays paused |
| `end` | `status` (`pass`, `fail`, `skip`, `manual`, `aborted`), `ok`, `verdict`, `failures`, `snapshots`, `skipped`, `ms`, `answers`, and `notes` when there are any. The target is gone by then |

**stdin** takes one command per line:

| Command | Does |
|---|---|
| `next` | runs this step, stops before the next one |
| `continue` | runs on, to a `--break`, a failed step or the end |
| `until <n>` | runs on and stops before step `n` of a size |
| `break <n>`, `clear <n>` | sets or removes a breakpoint, as `--break` does, in every size; the run stays paused |
| `answer yes\|no [text]` | answers a question; a no fails the step, with the text as its reason |
| `note <text>` | a note on the step the run stands before (after a failure: the failed one), one line of at most 1000 bytes, at most 200 notes in a run; taken at once, also while a step runs or under `continue`; the run stays where it is |
| `explain <n> what\|watch\|result` | answers with an `explain` event: the request an AI would get about step `n` of the size the run stands in (the same one `E` builds in the panel, see below). Read while the run is paused or waits for an answer; `result` only for a step that ran. Sends nothing; the run stays where it is |
| `abort` | ends the run at once |

* Closed stdin is `abort`, and so is a client that dies or stops reading stdout: nothing stays behind. An abort reaches a
  running `wait` and a running browser step at once, any other step when it returns.
* A failed step pauses even under `continue`, before the next size or the end takes the target away, so a person can
  look at it. The first failed step still ends its size.
* `--break <n>` stops before step `n` of every size. `--delay <ms>` waits before each step that does not stop, to give
  the eye a chance. `--run` starts as if `continue` had been said and reads no commands at all, not even a closed
  stdin (`--break` is refused with it): for watching, not for a client.
* `--format=text` (only with `--run`) writes lines for a person or an agent instead of the JSON events: the sheet, each
  size, one line per step that ran, `<size> <n>/<total> <status> <ms> ms <action> <value>`, then `# <note>` and
  `: <reason>` (the failure line, or why it was a skip) when there are any, `=> <value>` of a measure, notes, the task, and at the end
  `end <status> <ms> ms` with the failure lines under it. A value longer than 80 bytes is cut; the screen of a step
  is not shown (the JSON events have it).

  ```
  sheet cli.red: Red in the middle (rpc, 3 steps, 80x24 40x10)
  size 80x24 open
  80x24 1/3 pass 41 ms lua vim.g.a = 1
  80x24 2/3 fail 1003 ms expect false # never: 80x24 step 2, never (expect false) ...
  ```
* `--headed` opens a visible window for a browser sheet, with Playwright's Chromium, else an installed Chrome or Edge;
  an rpc sheet has none, its child editor shows up as the `screen` text of each step.
* Notes stay beside the pictures of the run (`notes.json` in its folder under `stdpath("cache")`, emptied by the
  next stepped run of the sheet), also after an abort: `testing sheets report` shows them. With `--tasks` a run that
  counts adds them to the task's block as a paragraph (see above); an aborted one writes nothing into the task.
  `notes.json` knows its project by `root_hash` (the sha256 of the root), not by the path.
* The run is recorded beside its pictures too: `events.jsonl`, every event of `testing-sheet-session/1` as one JSON
  line in order, whatever `--format` the client asked for, an aborted run as far as it got. It names no path of this
  machine (`root` left out, `path` relative to the root, a picture by its file name in that folder), and neither does
  `notes.json`, so the folder can be handed on: a page without a hub plays a run back from it instead of following it live.
* It writes no state and no snapshot (a missing snapshot is a failure, as on CI). `verdict` in `end` says whether the run
  counts as one: only a run that went through without an abort. Only such a run writes anything: with `--tasks <vault>`
  its state goes into the task's block and a question answered yes ticks its box (a no leaves it, and the sheet is red).
  The block is written whole, so a task with another sheet is refused before anything runs (`testing sheets run --task`).
* Exit codes: 0 green or a skip, 1 a step failed, 2 bad usage or refused (nothing ran, no event, the reason on stderr),
  3 aborted.

From the editor: `:Testing sheet step [<sheet>]` ([BINDINGS.md](BINDINGS.md)) is a client of this command, with the steps
in a buffer and, under them, what the step under the cursor did and its notes (`N` takes one). Debugging the Lua code of a spec stays `--debug`.

**Watching a run.** The child editor of an rpc sheet runs unseen; what it shows is the `screen` of each `step-after`, the
tile of the step in the panel (and in testing-desktop's "Step by step" page). There is no window of its own and no
colour, only the text (decision E3 of the live-watch plan). To follow a run by eye, step with `n`, set breakpoints, or
let it run with `--delay=<ms>` (`:Testing sheet step --delay=500`), which waits before each step that does not stop.

**Explain a step with AI (`E`).** In the panel, `E` on a step asks ai.nvim to explain it. Nothing is sent on its own:

1. pick the question: what the step does, what to watch out for, or (once it ran) what its result means;
2. the whole request appears in a buffer beside the panel with where it goes (`ai.nvim, provider <id>`): the sheet, its
   steps (the one in question marked), the step's status, time, reason, failure line, a measured value, the child's
   screen as text (at most 60 rows) and the notes of the step. Pictures are not sent;
3. only `Send` sends it, through `require("ai").stream` (ai.nvim's providers, keys and policy, ai-desktop included as
   its provider `ai_desktop`); the answer streams in under the request.

A client that is not the editor (testing-desktop's "Step by step" page) gets the same request with the command
`explain <n> <kind>` and shows it; the command line itself never sends one.

The run is not touched: it stays paused or goes on. A new question ends the one before. Without ai.nvim, or when the
provider has no key, the panel says so and works as before. A live sheet never runs step by step, so none of its
secrets can reach a request. For a red run as a whole there is `testing sheets prompt explain` (see
"Hand over to an AI").

Underneath is `require("testing.sheet.session")`: `open(s, opts)`, `peek()` (the next step, starting the target of a
size when needed), `step()`, `close()` (always), `result()` (the shape of `sheet.run`), `cancel()`. `sheet.run` of an
rpc sheet is the loop over it. A browser sheet runs one step at a time through `browser_runner.mjs --driver`, which
speaks `testing-sheet-driver/1` ([schema](../schemas/testing-sheet-driver/1/testing-sheet-driver.schema.json): one JSON
line per command on stdin, `open`, `step`, `close`, one answer on stdout; the end of stdin means close). `sheet.run` of a
browser sheet still runs the plan in one go, through the same step function: the suite has no use for a channel
that could hang.

## The tree of a page (`testing sheets scan`, `testing-scan/1`)

```
testing sheets scan (--app <id> [--open <url>] | --open <url|file>) [--engine browser|desktop|webview]
                    [--size <cols>x<rows>] [--wait-ms <n>] [--max <n>] [--root <dir>] [--out <file>]
testing sheets scan --windows [--out <file>]
testing sheets scan --window <id> [--pick-ms <n>] [--wait-ms <n>] [--max <n>] [--out <file>]
```

Reads the accessibility tree of a page and writes it as data, each element with the target a step of the engine
takes: what an editor (the module editor of testing-desktop) offers to pick from, instead of a selector typed by hand.
`--app` starts the app of `sheets.apps` as a sheet does (built, `ready`, its folder of the run) and scans its
`${link}`, or the page `--open` names (`--open '${link}settings'`); without `--app`, `--open` is a URL or a file below
the root. The browser engine reads the tree with Playwright's aria snapshot (`playwright-core` and a browser as for a
browser sheet, `sheets.browser` of `.testing.lua`); `--wait-ms` waits after the load, `--max` (default 500) caps the
elements.

Per element the document `testing-scan/1` (`schemas/testing-scan/1/`, with a `.d.ts`) has its role, accessible name,
own text, test id (`data-testid`), parent and depth, and `target`: the first of `{ role, name }` (or `{ role }`), the
CSS selector of the test id (`[data-testid="save"]`) and `{ text }` that finds exactly this element (checked against
the element itself: a text that finds the span inside a list item is no target of the item). When none does, the
engines `browser` and `webview` fall back to a **CSS path** to the element's place in the page (the shortest one from
the element upwards: an id that does not look generated, else the tag with its place among its siblings; into an open
shadow root behind the path of its host, browser only), checked the same way; such a target is `unique` and the element
carries `fragile = true`, since a changed layout breaks it (give the element a test id to get rid of it). Where that
fails too, `target` is the first there is, `unique` is false and `matches` says how many it finds.

An element inside an iframe (engines `browser` and `webview`) carries `frames`: a CSS selector per iframe, outermost first. Its
`target` is checked and holds inside that frame, so a sheet reaches it after one `{ frame = "<selector>" }` step each
(`{ frame = false }` leads back to the page). `suggested` is a name for the target in a module, unique within the document: the whole test id (unless it
is a number, as the window handle a WinForms control without a `Name` has there), else the first four words of the name
or text (a sentence gives `dieser_tab_ist_nicht`), at most 40 characters and cut only between words; umlauts and accents
are written out (`Größe` is `groesse`). Elements without a role of their own (`generic`, `none`) are kept only with a
test id; the others hang on their nearest kept ancestor.

Without `--out` the document is one line on stdout; with it, the file, and one line on stderr. Exit `0` written, `1`
the scan failed (the app did not start, the page did not load), `2` bad usage or an untrusted project, `3` a skip
(what the engine needs is missing: node, playwright-core or a browser; sheet-driver; msedgedriver; the reason on
stderr). It runs the project's `.testing.lua` under the trust gate and is refused on the workstation, as `sheets run`
is.

**Which engine.** `--engine` names it. Without it, `--open` alone is a page and scanned in a browser, and `--app` (as
the hub of testing-desktop asks: `sheets scan --app <id> --max 500 --root <root>`) takes the engine of the app: the
one its sheets take (the sheets below `TESTS/sheets` that name it; when they take two, the scan asks for `--engine`,
exit 2), else `desktop` for an app with a `window` in `sheets.apps`, else `browser`.

**The window of an app (`--engine desktop|webview`).** These two take `--app` only (no `--open`): the app starts as a
sheet of the engine starts it, its driver opens it at `--size` and answers the command `scan` of
`testing-sheet-driver/1` (`{ "cmd": "scan", "max": n }`, added to the protocol; a driver without it answers an
unknown command, and the scan says to build a newer one). The document is the same `testing-scan/1` in every engine;
what differs is what its fields hold:

| | `browser`, `webview` | `desktop` |
|---|---|---|
| `role` | the ARIA role (`button`, `textbox`, `link`) | the UI Automation control type (`button`, `edit`, `slider`) |
| `testid` | `data-testid` | the AutomationId (not a target) |
| `target` | `{ role, name }`, `[data-testid="..."]` or `{ text }` | the whole UIA name, as a step takes it (`"Mute"`) |
| `url` | the page's address | the window's title |

* `desktop`: `sheet-driver` of appkit (`$TESTING_DESKTOP_DRIVER`, else on the PATH; UI Automation on Windows) walks
  the control view of the window. `role` is the control type in English and lower case (`button`, `checkbox`, `edit`,
  `text`, `slider`, `tabitem`, `window`; not the localized name), `testid` the AutomationId (for the reader: a desktop
  step does not take it), `url` the window's title. `target` is the whole name, the string a desktop step takes
  (`click = "Mute"`), and `unique` is true when a step by that name finds exactly this element: the driver asks as a
  step asks (every element below the window with that name) and compares the one it finds with the element. The
  window itself and elements without a name have no target. With more elements than `--max` a problem says the rest
  is left out (a name counted once may be there again).
* `webview`: the page in the app's WebView2, through `webview_runner.mjs` (node and msedgedriver, as a webview sheet).
  Roles and names are what a webview step finds them by (the `role` attribute or the usual role of the tag, the name
  from aria-label, a label, alt or the text); the visible elements with a role or a test id are kept, `target` is the
  first of `{ role, name }`, `[data-testid=...]` (counted over the whole page: a CSS target takes the first match) and
  `{ text }` that finds exactly this element.

**A window that is open already (`--windows`, `--window`).** In place of an app the scan starts, a program that runs:
`--windows` writes the list of the windows a person could choose from (`testing-windows/1`, `schemas/testing-windows/1/`:
`id`, `title`, `program`, `minimized`; no tool windows, none the system hides), `--window <id>` the tree of one of them
as `testing-scan/1` with `engine = "desktop"` and `app = null`. The window is read as it is, neither sized nor focused
(`size` is its own); an id is good as long as the window is open, and a minimized one does not answer (exit 1).

With `--pick-ms <n>` (at most 60000) the person then points: the window comes to the front, the element under the pointer
gets a frame, a click takes it, a right click or the time ends it without one. `picked` is the id of the element or null,
`pick_end` one of `taken`, `left`, `timeout`; all elements are in the document either way. The program does not get the
click: a window of the driver, all but invisible, lies over it while the person points. No hook is set.

This starts nothing of the project and does not read its `.testing.lua`. It needs a `sheet-driver` that knows the
commands `windows` and `attach` (an older one answers an unknown command, exit 1, and the message says to build a newer
one), and it is **refused on the workstation** (exit 2), also with `TESTING_ALLOW_WORKSTATION=1`: reading the windows of
other programs is what an EDR watches for. A title may hold what you work on: the list stays on this machine.

## Questions (`ask`)

`ask = "text"` is a step in every engine: what only a person can judge, at the place where it can be judged.

* In a stepped run it stops and asks, under `continue` too. Yes goes on; no fails the step, and the note of the answer is
  the reason.
* In any other run (the suite, `sheets run`, `--run`) nobody can answer: the step passes over and the text is a `judge`
  criterion of the sheet, with the same line in the task and the same inbox.
* A sheet with `engine = "manual"` can hold questions and nothing else: a guided walk through what no machine can do.

## Apps (`sheets.apps`)

A browser sheet can run against a program of the project. The sheet stays data and only names it (`app = "demo-hub"`,
and `open = "${link}"`); how it starts is in `.testing.lua`, which runs under the trust gate anyway:

```lua
return {
  sheets = {
    browser = { playwright_dir = "tools/page-check", channel = "chrome" },
    apps = {
      ["demo-hub"] = {
        build = { "cargo", "build", "-p", "pult-hub", "--example", "demo-hub", "--locked" },
        run = { "target/debug/examples/demo-hub.exe" },
        env = { PULT_PORT = "0", PULT_CONFIG_DIR = "${temp}" },
        ready = { stdout = "^http", as = "link" },
      },
    },
  },
}
```

* `build` and `run` are argv lists, never a shell, and run in the project root. A program named by a path is relative
  to the root; a bare name comes from the PATH, on Windows through PATHEXT too, so `pnpm` finds `pnpm.cmd`. `build` may
  also be a list of such lists, run one after the other (`build = { { "pnpm", "--dir", "ui", "build" }, { "cargo",
  "build" } }`); the first one that fails ends it and the failure names its number. A batch file (`.cmd`, `.bat`) is run by
  `cmd.exe`, which reads its arguments again: one with a quote, `%`, `&`, `|`, `<`, `>`, `^` or a line break is
  refused, not quoted.
* `${temp}` is a folder of this run, removed afterwards: the user's real settings stay untouched. It can be used in `prepare`, `cleanup`, `run`
  and `env`.
* `ready` waits (`timeout_ms`, default 30 s) for a line on the app's stdout that matches the Lua pattern `stdout`; `as`
  makes the trimmed line available in the `open` steps of the sheet. Only fixed names are filled in, an unknown one
  fails the step, no Lua runs.
* `prepare` (an argv or a list of them, like `build`) runs in the project root after the folder of the run exists and
  before the app starts, with `${temp}` filled in: what the app should find there, such as a settings file or a
  recording (`prepare = { "node", "tools/sheet-prepare.mjs", "${temp}" }`). A step that fails ends the start, with what
  it said.
* `cleanup` (the same form) runs after the app and its tree have ended and before the folder of the run is removed,
  `${temp}` filled in: for what the app left outside its tree, such as an Explorer window the shell opened on a folder of
  the run. Best effort: a step that fails is no failure of the sheet.
* `start = "link"` starts the program the way a link or a double click does on Windows: no standard handles, and a
  parent without a console. A window program of appkit then has nobody to write to and shows an error in a message
  box, which a desktop sheet can read. A small starter stands between (`lua/testing/sheet/link_start.lua`, an editor
  of its own, detached); it says the pid of the program, so the sheet works in the program's window, and ends with
  the program's exit code. There is no stdout, so it takes no `ready`. A console program gets a console without a
  window (a real link would show one). On other systems the program starts as usual.
* Without `start`, on Windows the program starts with a pipe on each standard stream and its window as from a link
  (`SW_SHOWDEFAULT`); only the console of a console program is hidden. Not through `vim.system`: that starts every
  process with `SW_HIDE`, and a window program whose first `ShowWindow` takes that value (WinForms `ShowDialog`)
  showed no window, so the desktop engine ended with "shows no window ... in 30000 ms".
* One app for the whole sheet, all sizes. At the end its stdin is closed, then the whole process tree is ended, and the
  next sheet starts only after the app's process has ended (up to 5 s): its ports are free again.
* An rpc sheet may name an app too (`app = "fake-provider"`), such as a local server the plugin's real request tools
  talk to instead of the network. The app starts before the first child editor and ends with the sheet; the child
  finds `TESTING_APP_<AS>` in its environment (`TESTING_APP_LINK` for `ready.as = "link"`, as it is) and the folder of
  the run as `TESTING_APP_TEMP`, for its `lua`, `wait` and `expect` steps
  (`vim.env.TESTING_APP_LINK .. "repos/x"`). A manual sheet starts no app.
* An app that does not build, does not start or does not get ready fails the sheet, with what it said.
* `installed = true` marks a program that is installed on the machine, not built by the project (`run[1]` an absolute
  path such as `%LOCALAPPDATA%\docmap-desktop\docmap-desktop.exe`, or a name on the PATH): where it is missing the sheet
  is a **reported skip** `<program> is not installed`, checked before any build or folder. Without it a missing program
  fails the sheet as above: the project's own app must start.
* Each step of `build` may take 10 minutes; `build_timeout_ms` (a whole number, at most an hour) gives the app another
  limit, for a release build that takes longer when the machine is busy. A step past it fails the sheet with
  `its build did not finish in N s (sheets.apps["<name>"].build_timeout_ms, default 600000)`, not with an exit code.
* `sheets.browser`: `playwright_dir` is the folder (relative to the root) whose `node_modules` holds `playwright-core`;
  `channel` runs an installed browser (`chrome`, `msedge`) instead of Playwright's Chromium, and without it the sheet is
  a skip, not a run in another browser. A sheet with an `extension` leaves `channel` aside and always runs in
  Playwright's Chromium: branded Chrome refuses an unpacked extension. `chromium` names other Chromium programs for such
  a sheet ([An extension](#browser-sheets-engine--browser)). `locale` is the language of the browser (default
  `en-US`, never the machine's): a page that reads `navigator.language` shows its text in it, so the `{ role, name }`
  targets of `testing sheets scan` (whose document names it in `locale`) are the ones a run of the same repository finds,
  on a German machine and in an English CI alike. A page that takes its language from a setting of its app is not
  affected.
* `window` is a part of the title of the app's window, for a desktop sheet (`false`: the app shows no window, only an
  icon in the notification area, for the steps `tray` and `notice`), and `window_ms` how long the sheet waits for
  that window to appear (default 30 s; a program that shows its first window late, such as a message box after a start
  that gave up); `ended_early` see [Desktop sheets](#desktop-sheets-engine--desktop).
* `control` is the folder where the app's hub writes `hub.json` and `control.secret` (the control interface of the
  appkit family), usually `"${temp}"` with the app's `<APP>_CONFIG_DIR = "${temp}"` in `env`: the `control` steps of a
  desktop, webview or browser sheet read it ([The control interface](#the-control-interface-of-an-app-control)).

A repository without a Lua spec needs no suite for its sheets:

```
testing sheets run --all [--root <dir>]... [--engine <name>] [--json <ir>] [--strict] [--repeat <n>]
testing sheets run --sheet <id> [--sheet <id>]... [--root <dir>]... [--json <ir>] [--strict] [--repeat <n>]
testing sheets run --list <file.list.json> [--root <dir>]... [--json <ir>] [--strict] [--repeat <n>]
```

runs every sheet of the roots, with `--engine` only those of that engine (default the current directory; trust gate and workstation rule as above) and writes
the Result-IR `testing sheets report --from` reads. `--sheet <id>` (repeatable, one id each: `--sheet a --sheet b`) runs only the named sheets, by id or
file name (`ci-editor-live` for `TESTS/sheets/ci-editor-live.sheet.lua`), as `--all` would run them; a name that is
no sheet of the roots is refused before anything runs (a sheet that does not load has no id: the refusal names each
such file with its load error, file and line), and `--sheet` takes no `--task` (the block of a task is
written whole, with every sheet of it). `--strict` makes a skip red, for a CI job that exists to prove
something: without it a missing browser would leave the job green. A skip from a gate that CI closes on purpose (the
real clipboard, `clipboard = "real"`; a live sheet; a window step; a phone, `device`) is not counted: it is a decision
of the sheet, not a missing proof, and stays listed under "not run" with its reason; every other skip (no browser, no
node or Playwright, a missing tool) stays red. Exit codes: 0 green, 1 a sheet is red (or a skip
with `--strict`), 2 bad usage, refused or no sheet, 3 the IR could not be written.

Every form of `sheets run` keeps the last result of each sheet and case it ran (status, when it ended, the first
failure line, how long it took) in the state directory of the project (`<state>/testing/<project>/sheet-results.json`,
never in the repository): a later run replaces the result of what it ran and keeps the others. A skip keeps the last
result that was none beside it (`proven`), so a run without `--live` does not forget the live one. `--state-dir <dir>`
(or `--state-dir=<dir>`, any form of `sheets run`) keeps them in `<dir>` instead of `stdpath('state')`, the folder
`testing run --state-dir` and `testing call cases --state-dir=<dir>` take: a hub with a state folder of its own gives
all three the same one. `testing call cases`
answers them for the cases below `TESTS/cases` (field `results`, docs/OUTPUT-FORMATS.md), so a hub shows the last result
of each case after a restart. A store that cannot be written is said on stderr; it does not change the run's exit code.

### How long the steps take (`--repeat <n>`)

`--repeat <n>` (or `--repeat=<n>`, 1 to 50; with `--all`, `--sheet` or `--task`, not with `--tasks`: N runs measure,
they are no state of a task) runs each sheet `n` times in a row and prints, after its status line, how long each step
took: the median, min, max and the sample standard deviation over the runs, in milliseconds, and the same for each
`measure` (one reading per run, the median of its own `runs`, in its `unit`). A red or skipped run ends the repeats of
that sheet (`stopped after run 2 of 5`) and decides its status; the steps it got to still count.

```
$ testing sheets run --sheet app.save --root . --repeat 5
sheet app.save: pass
timings of app.save (5 runs, ms): median, min, max, sd
  1000x700     1  open page.html                                       33.9    25.4    38.8     4.9
  1000x700     2  save (click #save)                                  129.8    74.0   378.0   117.9
  1000x700     3  wait !document.getElementById('saved').hidden        309.5   302.7   311.3     3.5
  1000x700     3  wait !document.getElementById('saved').hidden since step 2   440.3   376.7   687.6   119.4
  1000x700     4  measure save in the page (ms)                         308.4   307.7     310   1.049
```

* A step is timed next to its target, not in the process that asked for it: the browser runner in node, around the
  step itself; an rpc step by the session around its driver call. A red step has no time (the size ends there).
* A browser `wait` has a second row, `since step <k>`: from the start of the last step before it that acts on the page
  (`open`, `press`, `click`, `hover`, `drag`, `focus`, `blur`, `scheme`) to the moment the condition held. That is the
  time a person waits after the click, including what the driver needs for the click itself (Playwright first checks
  that the element is visible, steady and enabled, which can take tens of milliseconds and more under load).
* For the time of the page alone, without the driver, measure it in the page with `measure` (see
  [Browser sheets](#browser-sheets-engine--browser)): `performance.now()` around the action, awaited until its result
  shows.
* With `--result` each sheet in the document has `runs`, `timings` (per step: `size`, `n`, `step`, `kind` `step` or
  `after` with `after_n`, and `runs`, `median`, `min`, `max`, `sd`, `values`) and `measures` (per measure: `size`, `n`,
  `name`, `unit` and the same numbers). Without `--repeat` neither the lines nor the document change.

### Would it start? (`check_start`, `testing check-start`)

Starting an app with its window for every run is slow (seconds) and puts a window in front of the person. An app of the
kit answers `--check-start` instead (appkit's `appkit_core::check_start`): one line `appkit-check-start/1`, with no
window and no work of its engine. It says whether its configuration reads, its page is embedded, its engine is found
and the WebView2 runtime is there. An app of `sheets.apps` names that question:

```lua
apps = {
  docmap = {
    run = { "src-tauri/target/release/docmap-desktop.exe" },
    check_start = { exe = "src-tauri/target/release/docmap-desktop.exe", args = { "--check-start" } },
  },
},
```

`testing check-start [<root>]` asks every app that has it (`exe` below the root or a name on `PATH`, `args` default
`{ "--check-start" }`). It waits for the process, since a window program on Windows does not behave like a console
program. The program gets the `env` of the app's entry, `${temp}` a folder of this question that is removed after it:
a build older than its `--check-start` that starts as a plain app then starts as in a sheet (off the screens, its config
in the run's folder), never with the window and the folders of whoever runs it. Each check of the answer is a case of its own (`ok   docmap/engine  ...`, `FAIL docmap/assets  missing: ...`).
The last line says that the start was checked without a window and that **no render is proven**: no WebView was made, no
window shown, no start script and no IPC ran. So the real start stays in the full run and in the smoke of the CI.

An app whose program is not there (not built yet), that gives no answer within 30 s, or that answers with no line of
`appkit-check-start/1` is a **skip with its reason**, never green. Exit `0` every check holds, `1` a check failed, `2`
usage or a `.testing.lua` that does not load, `77` nothing was checked fully. In the pipeline it is the preset step
`check-start`: a repository puts it into its fast profile (`ci = { profiles = { fast = { "check-start", ... } } }`), and a
skip there is a skipped step, not a red one ([CI.md](CI.md)).

## Pty sheets (`engine = "pty"`)

A pty sheet is an rpc sheet seen and typed **through a real terminal**. Per size the child starts as for an rpc sheet
(sandbox, `minit`, `requires`, `files`, `setup`, `args`, `fakes`, `config`); then Neovim's own terminal UI attaches to
it from inside a pseudo-terminal of the same size (`nvim --remote-ui --server <v:servername>`), and the terminal's
screen is libvterm's (a terminal buffer of the running editor). What the child draws goes through the real TUI as
terminal bytes; keys go the other way, as the bytes a terminal sends, through the TUI's own key parser. That is what a
program in a terminal of the editor needs (fzf, lazygit, tmux): its screen exists only as a byte stream, and its width
is that of the cells the terminal gives each character (an emoji takes two).

The first key goes in only when the TUI is ready for it: the child writes a mark through it (`nvim_ui_send`, Neovim
0.12; an unknown OSC the terminal ignores) and the sheet waits until the terminal shows it, so the TUI has handled what
the child sent on attach (`ttimeout`, `ttimeoutlen`). Keys it read before that would lose a trailing `<Esc>` (`the
child read 9 of 10 keys`); a TUI that does not get there in 30 s fails the size (`the terminal UI did not get ready for
keys`). Neovim 0.11 has no `nvim_ui_send`: there the title of the terminal carries the mark, and `'title'` and
`'titlestring'` are put back before the first step.

```lua
return {
  id = "emojis.pick-fzf",
  title = "pick an emoji with fzf",
  engine = "pty",
  requires = { { lua = 'vim.fn.executable("fzf") == 1', reason = "needs fzf" } },
  steps = {
    { keys = ":Emojis<CR>" },
    { see = "> ", note = "fzf's prompt" },
    { keys = "grinning<CR>" },
    { cell = "😀", row = 1, col = 1 },
    { cell = "x", row = 1, col = 3, note = "the emoji takes two cells" },
  },
}
```

| Step | Does | Fails when |
|---|---|---|
| `keys = s` (`timeout` ms) | written into the terminal as the bytes a terminal sends for the Vim notation (`<Esc>`, `<CR>`, `<C-x>`, `<M-x>`, `<S-Tab>`, `<F1>`..`<F12>`, arrows with modifiers, `<PageUp>`, ...); a lone `<Esc>` is followed by a pause, so the TUI reads it as an escape, not as an alt. Done when the child has read every key, has none left and the terminal is quiet | an unknown key (`<Leader>` too: write the key it is), the child does not read them in time, the keys end at a prompt (the line names it), or they left an error message (`v:errmsg`; `ignore_errmsg = true` as for rpc) |
| `see = s` (`timeout` ms, default 2000) | waits until the terminal shows the text on some row | it does not, in time (the line shows the screen) |
| `cell = s`, `row`, `col` (`timeout` ms, default 2000) | waits until the text at cell `col` of row `row` (both from 1) starts with `s`; a wide character takes two cells, the second of which is no place of its own | the cell shows something else, or it is the second half of a wide character (the line says so, with the screen) |
| `screen = name` (`masks`) | compares the terminal's screen (its text, without colours or the cursor) with a snapshot, as for rpc | the snapshot differs (or is missing on CI) |
| `send = s` (`timeout` ms, `ignore_errmsg`) | writes raw bytes into the terminal, in escape notation (`\e`, `\xHH`, `\r`, `\n`, `\t`, `\a`, `\\`): what a terminal's own protocol sends and no Vim notation names, such as `\e[121;6u` (`<C-S-y>` in the kitty keyboard protocol, CSI u) or `\e[27;6;121~` (the same in xterm's modifyOtherKeys). The child's TUI parses them as a terminal's keys. Behind them goes a probe (`\e[24;6~`, which the TUI reads as `<F48>`; the child drops it, no mapping sees it), and the step waits until the child has it: then the TUI has passed the bytes on (Neovim 0.11; before, as `keys` without a count). Then nothing left to read and the terminal quiet | an unknown escape, the TUI does not pass them on or the child does not read them in time, or they left an error message |
| `stream = s` (`row`, `col`, `absent`, `timeout` ms, default 2000) | waits for a byte sequence (same notation) in what the TUI wrote since the last `keys` or `send` began: what no screen shows, such as an image (`\e]1337;File=` of iTerm2/WezTerm, `\e_G` of the kitty graphics protocol) or a hyperlink (`\e]8;`). `row`/`col` require the cell it belongs to: a cursor move that follows it before any text (ConPTY writes a hyperlink before the move to its cell), else the last one before it. `absent = true`: the sequence does not come within `timeout` | it does not come in time (the line shows the last bytes), it belongs to another cell (both are named), or with `absent` it comes |

Every other step of an rpc sheet (`lua`, `wait`, `expect`, `settle`, `steady`, `prompt`, `measure`, `rebaseline`,
`ask`) runs as there, in the same child. `input`, `hl`, `shot` and `restart` are not steps of a pty sheet.

* **Windows and Linux/macOS.** The pseudo-terminal is ConPTY on Windows and a pty of the system elsewhere. Where the
  system gives none, or the child's Neovim has no `--remote-ui` (before 0.9), every size is a **skip** with the reason,
  never green. On the workstation (`NVIM_MACHINE_ROLE=workstation`) a pty sheet is a skip even with
  `TESTING_ALLOW_WORKSTATION=1`: it starts a terminal and, on Windows, sets the standard handles of its own process
  for the moment of that start (through LuaJIT's FFI).
* The terminal UI ends with its size, after a failure or a timeout too: no process of a sheet outlives it. On Linux and
  macOS a program that has written nothing to its terminal yet is ended with SIGKILL, not by closing the terminal:
  until its exec it is a fork of the running editor, with its signal handlers, and the hangup would end the editor.
  The same holds when its first byte came after something was sent to it: that may be the terminal's echo.
  A program that writes nothing even after its exec (`cat`) gets SIGKILL too, not SIGHUP; what it started still gets
  the hangup, because the terminal closes when the program ends.
* **A program the sheet needs** (fzf, lazygit; for tmux see below) is named in `requires`: without it the sheet is a skip with the
  reason. Such a sheet has no `feature`: a skip on a machine without the program must not count against the catalog.
* **A typed command that fails** (`:NoSuchCommand<CR>`) leaves the TUI at a hit-enter prompt, as in a terminal; the
  `keys` step fails with the prompt. An rpc sheet does not see it. Answer it in the next `keys`, or type `:silent! ...`
  when the error is meant.
* The TUI gets an allowlist of the environment (`PATH`, the system and home directories, `TEMP`, the locale,
  `VIMRUNTIME`) and `TERM=xterm-256color`. It attaches to the server every child opens anyway; a child without one (on
  Linux the run directory of a sandbox can be too long for a socket path) starts one by a short relative name in its
  own run directory, and the TUI starts in that directory. The socket stays in the sandbox and goes with it, no
  `--listen`: a pty sheet reaches nothing an rpc sheet does not.

### In a real tmux (`tmux`)

`tmux = { allow_passthrough = true }` runs the terminal UI in a tmux of its own: the terminal of the sheet shows
`tmux attach`, and tmux runs Neovim. `stream` then reads what **tmux** writes to the terminal, so a sheet sees whether an
image a plugin wraps for tmux (`\ePtmux;...\e\\`, every escape inside doubled) really comes out:

```lua
return {
  id = "images.in-tmux",
  title = "an image inside tmux",
  engine = "pty",
  tmux = { allow_passthrough = true },   -- the option of tmux: true is on, false or left out is off (as tmux has it)
  steps = {
    { keys = ":Images show a.png<CR>" },
    { stream = [[\e_G]], note = "unwrapped: tmux took the envelope off" },
    { stream = [[\ePtmux;]], absent = true },
  },
}
```

With the option off the same sequence does not come out: `{ stream = [[\e_G]], absent = true }` passes. A sheet for both
is two sheets.

* **The child is in tmux from its start:** `TMUX`, `TMUX_PANE` and `TERM=tmux-256color` are set before it loads its
  config, and `tmux show -gv allow-passthrough` in it answers for this tmux.
* **A tmux of the sheet's own:** a private socket, a configuration of its own (no `~/.tmux.conf`), one per size, ended
  with it. No status line (the pane has the size of the sheet), no prefix and no binding (`<C-b>` reaches the child).
* **`row` and `col` of a `stream` step:** tmux passes a sequence on where the terminal's cursor happens to be, not where
  the pane's is. A cursor move counts only inside the envelope, for a terminal as for the step.
* **A skip with the reason** (`n/a`), never green: without tmux, with a tmux before 3.3 (it has no `allow-passthrough`),
  and on Windows (ConPTY drops the DCS sequence of the envelope). A tmux that is there but starts no session fails the
  sheet.

**What it does not check:** keys that only a keyboard layout makes (a dead key, an IME): the sheet writes bytes, it
presses no key; what a terminal's protocol sends for a key (CSI u, modifyOtherKeys) it writes with `send`.

**ConPTY (Windows) drops APC and DCS sequences.** It renders what the program writes and passes on text, cursor moves
and OSC sequences (an OSC 8 hyperlink gets an id, `\e]1337;File=` goes through), but no APC (`\e_`: the kitty graphics
protocol) and no DCS (`\eP`: sixel, the passthrough envelope of tmux). A `stream` step on such a sequence is a skip
there, with the reason, never a pass of an absent one; on Linux and macOS the stream carries them as written. Colours and the cursor are not part of the
screen. The terminal is libvterm, not the terminal a person uses: what another terminal draws differently (a font's
widths, ligatures) stays a check by hand.

**fzf under Windows drops a typed character outside the BMP** (an emoji such as 😀, U+1F600): the child passes it on
whole, a program that reads the console as UTF-16 (Python) gets it, but fzf reads its keys through tcell v2, which turns
each half of the UTF-16 surrogate pair into a rune of its own and loses both (tcell `console_win.go`; fixed only on its
v3 line, gdamore/tcell#1103). A BMP character (ö) arrives, and so does a non-BMP one on Linux and macOS. A sheet that
needs such a glyph in fzf's query on Windows gives it as `--query` (fzf-lua's `query` option) instead of typing it.

## Desktop sheets (`engine = "desktop"`)

A sheet with `engine = "desktop"` works in the real window of a program, the way a screen reader does: by accessible
name, through `sheet-driver` (appkit; UI Automation on Windows). What it can operate is what a screen reader can
operate. It names its app (see [Apps](#apps-sheetsapps)), and `window` in the app's entry is a part of its title.

```lua
return {
  id = "pult.demo-window",
  title = "pult: the window with the demo desk",
  engine = "desktop",
  app = "demo-window",
  sizes = { { cols = 1300, rows = 800 } },       -- the size of the window in pixels
  steps = {
    { wait = { name = "Spotify.exe mute" }, timeout = 15000, note = "the desk is there" },
    { toggle = "Spotify.exe mute" },
    { expect = { name = "Spotify.exe mute", state = "on" } },
    { set = "Spotify.exe gain dB", value = -12 },
    { expect = { name = "Spotify.exe gain dB", value = -12 } },
    { click = "Matrix" },
    { shot = "matrix" },
  },
}
```

| Step | Does | Fails when |
|---|---|---|
| `wait = name` or `{ name, state, focus, value, text }` (`timeout` ms, default 2000) | waits until the element is there and holds what is asked; `state` is `on` or `off` for a toggle, `expanded` or `collapsed` for what folds; `focus` is whether the keyboard's focus is on it; `text` is the whole text of a field; `contains` in place of `name` names a text by a part of it | it does not in time |
| `expect = ...` | the same, for 1 s: a window draws a change in a later frame | it does not |
| `toggle = name` | switches a toggle | the element has no toggle |
| `click = name` | invokes a button or selects a tab; a menu button opens its menu, whose items are then buttons of their own (`click = "Scene"`, `click = "Abend"`); what can only unfold and fold (a button with `aria-expanded` in a WebView2 page) does the one it is not | it can do none of these |
| `set = name`, `value = n` | sets a slider | it has no settable range |
| `fill = name`, `value = "text"` | puts the whole text into a field (UI Automation `ValuePattern.SetValue`, as a screen reader's edit does: no keys, no focus) | no element of that name takes text, or two do, or it is read only |
| `press = key` | presses a key in the app's window, which needs no focus for it: `Space`, `Enter`, `Escape`, `Tab`, `Backspace`, `Insert`, `Delete`, `Home`, `End`, `PageUp`, `PageDown`, `ArrowLeft` (`Right`, `Up`, `Down`), `F1` to `F12`, or one character (`j`, `#`, `?`); before it `Shift+`, `Control+`, `Alt+` | the driver does not know the key, or the keyboard layout of the window has no key for the character |
| `tray = part of the tooltip` (`timeout` ms, default 2000) | waits until exactly one icon of the notification area has that part in its tooltip, those behind the arrow counted too; `count = n` for another number (`0`: none). With `activate = true` it then does what a click on the icon does, with `item = "Quit"` it opens the icon's menu and chooses that entry | there are more or fewer icons in time; the app shows no menu, or the menu has no such entry, two of them or a greyed out one |
| `notice = sender` (`title`, `text`, `timeout` ms, default 5000) | waits until a notification of that sender is on the screen whose title and text hold the parts named | none came in time: the line says what the sender's last one said |
| `pause = ms` | waits this long (1 to 60000) and looks at nothing: for what must not change while the app polls or draws again (a half-typed form), where a `wait` would return at once | never |
| `exit = code` (`timeout` ms, default 5000) | waits until the app has ended by itself with this exit code (`press = "Escape"`, then `exit = 0`) | it still runs, or it ended with another code: the line names the code and the end of what the app wrote on stderr |
| `shot = name` | a picture of the window, `TESTS/sheets/out/<id>.<name>.<w>x<h>.png` | never |
| `control = "/route"`, `at = "a.1.b"`, `min`, `max` (`timeout` ms, default 2000) | reads a number through the app's control interface until it holds ([below](#the-control-interface-of-an-app-control)) | it does not hold in time; a skip without an interface |
| `procs = "clean"` | asks app-proc-watch about the app's process tree up to here: no shell (cmd, powershell, ...) as a descendant, no console window; a later `procs` judges from this step on | it found one: the line names the program, its PID and command line, or the window |
| `close = part of a title` (`timeout` ms, default 2000) | asks the one window of another program with that part in its title to close, as its close button does, and waits until it is gone | no such window in time, two of them, or it is still open 5 s later (it asks something) |

* A name that is not there fails the step, and so does a name that is there twice: a guess would act on the wrong control.
* `contains` in a `wait` or `expect` (`{ contains = "EOF while parsing" }`) in place of `name` finds the one text
  (UI Automation control type Text) whose name holds that part: the wording of a message holds paths of the run, so its
  whole name is not known before. No such text, or two of them, fails the step as a name does; the failure line says
  `no text contains "..."`. It needs a driver that knows it (appkit's `sheet-driver` from `91a6d66` on); an older one
  says it names no element.
* `window` in a `wait` or `expect` (`{ name = "report.txt", window = "Downloads" }`) looks into the window of another
  program instead: the one visible window of another process (never the app's own) whose title contains that part,
  opened by what the app did
  (Explorer, a browser, a mail program). The driver only reads there: it neither sizes nor focuses that window, and
  `toggle`, `click`, `set` and `shot` stay in the app's own window. No such window yet, or two of them for a moment,
  keeps a `wait` waiting; at its deadline (and in an `expect`) two of them fail the step, as two elements do. The failure line says `in "Downloads"`.
* `close` is the one thing the driver does to another program's window: what a sheet opened there ("Open result" in the
  default player) does not stay open after the run. It goes through UI Automation (`WindowPattern.Close`), never a kill
  or keys, and never touches the app's own window. A program that asks before it closes (unsaved work) stays open and
  the step is red. Whether the file opened in the *right* program is the machine's default program: the sheet sees only
  that a window with that title came (`{ wait = { name = ..., window = "clip.mkv" } }` or the `close` itself).
* A sheet with a `procs` step runs its app under app-proc-watch, a PowerShell 7 tool named by `$TESTING_PROC_WATCH`
  (the path of `app-proc-watch.ps1`; the author's tasks-vault, `TOOLS/scripts/app-proc-watch/`), in attach mode. A
  desktop sheet's app is watched from before it runs: the starter (`lua/testing/sheet/link_start.lua`, for every such
  app, not only with `start = "link"`) waits until the watch is on it and then starts the app, so a shell or console
  window of the app's very start is found too, also of a launcher that is gone after seconds. The app is a descendant
  of what is watched, so an app that is a shell itself counts. A webview sheet watches its driver process, which starts
  the app. A later `procs` step watches the app's own process. Without the tool, pwsh or Windows, and on the
  workstation (`NVIM_MACHINE_ROLE=workstation`: process snapshots there can read as an attack), the sheet is a
  reported skip. Attach mode polls every 10 ms: a child that starts and ends between two scans is not seen; what the
  app opens through the shell (Explorer, a player) is not its descendant and does not count.
* The driver is `$TESTING_DESKTOP_DRIVER`, else `sheet-driver` on the PATH (`cargo install --path crates/sheet-driver` in appkit). Without one, the sheet is a reported skip.
* The driver names what it can as one number (`{ "cmd": "version" }` answers `level`). Below the level this testing.nvim
  expects (`require("testing.sheet.desktop").LEVEL`, 1: shots of the client area from appkit `8e32a85`, `scan`, `fill`),
  the start of a desktop sheet warns once per driver file (`vim.notify`, stderr in a headless run) and runs on: an
  old driver installed with `cargo install` stays on the PATH and its shots show a frame without anything going red.
  A driver from before the command counts as level 0.
* `press` needs a driver of level 2 (appkit `5c6a2ff`). A sheet with a `press` step is a reported skip with an older
  one, before the app starts; the other sheets run on with it.
* A driver of level 3 knows `focus` and the states `expanded` and `collapsed`: a sheet that asks for one is a
  reported skip with an older driver. Two more things of it cannot be told from the sheet, so an older driver is red
  there: a `click` on what can only unfold and fold, and a `press` in an app whose window is a web page (Tauri,
  WebView2). The page takes its keys in a window of its own, and the key goes there; with two pages in the window the
  step is red.
* `press` is green when the key went to the window, whatever the app makes of it: check the effect with a step after it
  (`wait`, `expect`, `control`, `exit`). A key that ends the app is pressed all the same.
* `tray` and `notice` need a driver of level 4 and the taskbar of Windows 11 (22H2 on); with an older driver the sheet
  is a reported skip. An app that shows no window has `window = false` in its entry
  ([Apps](#apps-sheetsapps)): the driver then takes the process as it is, and a step on its window fails.
  Such an app needs level 4 too, whatever its steps are.
* `tray` names a part of the tooltip, since the shell does not say which program an icon belongs to: take a part no
  other program has. The menu has to be the app's own process's and one of the system (`TrackPopupMenu`, which Tauri's
  tray uses too); a menu the app draws itself is not seen, an entry of a submenu is not reached. To look behind the
  arrow the driver opens that flyout and closes it after the step, so such a sheet is seen on the screen and does not
  run beside a person at the machine. An icon whose program was killed stays until the pointer moves over it: `count = 0`
  is red then, as the person would see it.
* `notice` reads only notifications of the sender named; those of other programs reach no report. The sender is the name
  the notification shows, which can differ from the title of the window. Do not disturb holds notifications back: the
  step is red then and says so.
* `exit` is not the driver's: testing.nvim started the app and sees it end. It does not ask the app to end, a step before
  it does. After it only what is not in the app's window can be checked (`close`, a `wait` with `window`); with several
  `sizes` the next size starts the app anew. An app that a signal ended (Linux, macOS) has the code 128 and the signal.
* `ended_early` in the app's entry is the text of a skip for a program that ends at once with success, like a second
  instance that hands over to a running one. Without it that is a failure, except for an app without a window
  (`window = false`) whose sheet starts with an `exit` step of exactly this code (a start from a link that puts a hub in
  the background and ends): there the step judges the end and the sheet goes on. "At once" is 1.5 s after the start on a
  machine without load; behind the starter of `start = "link"` the watch grows with the load (the starter's own time to
  the pid, against about 0.1 s without load), up to 15 s, since on a loaded machine a program that hands over takes
  seconds to end too.
* `fill`: a Win32 field takes the name of its label, so two elements share it; `fill` takes the one that takes text.
  A `wait` or `expect` with `text` on such a name still finds two elements and fails: read the text back where the
  field has a name of its own (egui's `TextEdit` with a label or hint). egui takes `SetValue` on a `TextEdit` from
  0.37 on (its source says so); measured against a Win32 field, not yet against an egui app (pult has no text field).
  It needs a driver that knows it (appkit's `sheet-driver` from `054c268` on).
* What a desktop sheet cannot do: drag as a real gesture (that needs the mouse, the foreground and the hit test; a
  fader or a knob is set with `set`, which egui's widgets take through AccessKit), type a text key by key (`press` is
  one key, `fill` a whole text), or open a context menu of the right mouse button. Measured against `pult-app --demo` (2026-12-07): `click = "Scene"` opens the scene menu,
  its items `Abend` and `Laut` come into the tree as buttons and `click = "Abend"` closes it again; `set` on a fader
  holds (`expect` reads -12).
* The window does not need the focus and may be covered, but starting the program takes the focus. A minimized window or
  one in the tray does not answer: its icon and menu are `tray`, the rest belongs on the app's control interface or to a person. An action goes around
  the hit test of the mouse, so a covered button "works": whether it looks right is `shot` and `judge`.
* A window on the runner is a question of its own: `testing sheets run --all --engine browser` leaves desktop sheets out of a
  CI job (a sheet that does not load stays in, it is red in every job).

### A window that is open already (`attach`)

`attach = { title = "Notes", program = "notes.exe" }` in place of `app` runs the steps in a program that is running: a
part of the title of its window, the file name of the program (the case and a missing `.exe` do not count), or both. The
sheet starts and ends nothing, and the window keeps its size, so it takes no `sizes`; the lines of the run name the size
the window has.

* No window fits, or the one that does is minimized: a reported **skip** with the reason, never green. Two fit: a
  **failure**, no step goes to a window nobody named.
* The result says in its `notes` that it ran in a window that was open already: what the person had open there is part
  of what it proves, so it proves less than a sheet with its own app.
* The steps are those of a desktop sheet, except `exit`, `procs` and `control`, which need an app the sheet starts. They
  act in the person's program for real: a sheet that saves or deletes there does so.
* It needs a `sheet-driver` that knows the command `windows` (an older one: a skip). Never on CI, and never on the
  workstation, also not with `TESTING_ALLOW_WORKSTATION=1`.

### The control interface of an app (`control`)

What a window does not show (dropouts, levels, counters, an app in the tray) the app may say through its control
interface: the hub of an appkit app writes `hub.json` (its port) and `control.secret` into its config folder, and a
local program pairs with the secret. A `control` step reads a route there and checks a number in the answer:

```lua
{ control = "/api/pult/state", at = "dropouts_per_hour", max = 0, timeout = 10000, note = "no dropouts" },
{ control = "/api/pult/state", at = "inputs.1.peak_db", min = -60, max = 0 },
```

* The sheet stays data: it names the route and the place, `at` (keys and list positions from 1, joined by `.`). Where
  the folder is, is the app's entry in `sheets.apps` (`control = "${temp}"`); the secret stays in that folder and
  reaches no sheet, no driver and no report.
* The step pairs as a local program does (`POST /api/control/pair` with `Authorization: Bearer <secret>`, then
  `POST /auth/exchange` with the code and an `Origin` of the hub) and reads the route with the token, again and again
  (every 100 ms) until the number holds or `timeout` is over (default 2000 ms). `min` and `max` are bounds that hold on
  the bound itself; without them the value only has to be a number. A refused session pairs again.
* Red, with the last reading: the number is out of its bounds (`dropouts_per_hour is 2.5, above 0 (in 10000 ms)`), it
  is no number, the place is not there or null (pult says the level of silence as null), the route gives another status than 200, or the hub never wrote its files.
* A reported skip: the sheet names no app, or the app's entry has no `control` (pult's demo window has no control
  interface). The other steps still run; the sheet is a skip, as a `requires` one.
* The step runs in testing.nvim, not in the driver, and only against 127.0.0.1. A browser sheet with
  such a step runs step by step through the driver, not as one plan: after a click on the page it checks what the app
  itself holds.

## Webview sheets (`engine = "webview"`)

A sheet with `engine = "webview"` works in the page inside the WebView2 of an app (Tauri on Windows and Linux), with
the steps of a browser sheet: what the desktop engine cannot reach by accessible name (an edge of an SVG graph, a
`<details>`, a canvas) is a CSS selector or JavaScript here. `click`, `hover`, `focus`, `fill` and `wait` take a target
by role or text as in a browser sheet ([Browser sheets](#browser-sheets-engine--browser)). It goes through W3C WebDriver: `webview_runner.mjs`
(node, no client library) starts the driver, and the driver starts the app: on Windows `msedgedriver` itself, elsewhere
`tauri-driver` with `msedgedriver` as its native driver. On Windows tauri-driver does nothing but map `tauri:options`
to `ms:edgeOptions`, and it cannot pass `excludeSwitches`; the runner does that mapping and excludes msedgedriver's
default switch `--enable-logging`, with which `msedgewebview2.exe` would open a console window of its own and take the
focus. So tauri-driver is not needed on Windows. Every program the runner starts is hidden (`windowsHide`). A second
node, the guard, ends those programs when the runner is killed or crashes and cannot do it itself (on Windows it asks
the system for what they had started, some seconds, so that the app goes too when the driver is already gone). The app is
named as in a desktop sheet ([Apps](#apps-sheetsapps)): its `build` runs here, its `run` and `env` (with `${temp}`
filled in) go to the driver, which starts it; `ready` and `window` do not apply. The driver gets 45 s to answer on its
port (a loaded machine starts node slowly), the whole `open` 60 s; a driver that misses its 45 s is named
(`msedgedriver did not answer on <url> in 45000 ms`).

```lua
return {
  id = "docmap.engine-panel",
  title = "docmap-desktop: the engine panel",
  engine = "webview",
  app = "window",
  sizes = { { cols = 1400, rows = 900 } },   -- the window, in pixels
  steps = {
    { wait = "document.querySelector('#engine-panel') !== null", timeout = 15000 },
    { click = "#engine-panel summary" },
    { expect = "document.querySelector('#engine-panel').open" },
    { shot = "engine-panel" },
  },
}
```

* The steps are `press`, `click`, `hover`, `focus`, `blur`, `frame`, `wait`, `expect`, `shot` and `ask`, as in a browser
  sheet (`frame` is WebDriver's Switch To Frame: an iframe of another origin, such as a page the app serves from
  `http://127.0.0.1:<port>`, is reached the same way).
  There is no `open` (the app shows its own page), no `scheme` and no `drag`: WebDriver has neither the media
  emulation nor HTML5 drag and drop.
* `procs = "clean"` works as in a desktop sheet ([app-proc-watch](#desktop-sheets-engine--desktop)), but the driver
  starts the app, so the watch is on the driver process from its start on: the runner, the driver (msedgedriver, and
  tauri-driver off Windows) and the app with its WebView2 are all its descendants (a console program's `conhost` is no
  finding).
* `control` reads a number through the app's control interface, as in a desktop sheet
  ([below](#the-control-interface-of-an-app-control)).
* `wait` and `expect` are JavaScript expressions, run as the body of a function (no `eval`, which the app's
  Content-Security-Policy may refuse); a promise is awaited. A selector that matches nothing is waited for 5 s.
  A `wait` whose expression throws fails at once with that error, as in an rpc and a browser sheet: ask for the element
  first (`document.querySelector('#a')?.textContent === 'x'`). The first `wait` waits until the page has loaded
  (`document.readyState`), and a poll that a navigation or a reload cut off is repeated on the new page.
* `press` takes Playwright's key names (`Enter`, `Tab`, `Escape`, `ArrowDown`, `Control+k`, one character).
* The driver programs are `$TESTING_NODE`, `$TESTING_TAURI_DRIVER` and `$TESTING_MSEDGEDRIVER`, else on the PATH
  (`testing doctor` lists them); msedgedriver's version must match the installed WebView2 (after an update of WebView2 every
  session fails with "session not created", and the failure says so and names `$TESTING_MSEDGEDRIVER`). Without one of them, and on
  macOS (Tauri has no WebDriver there), the sheet is a reported skip.
* The app runs with the user's real folders unless its `env` moves them: give it a folder of the run (`${temp}`) for
  everything it writes, and `WEBVIEW2_USER_DATA_FOLDER` for the page's storage.
* The window appears on the screen and takes the focus: like a desktop sheet, not for a CI job without a desktop.

## Sheets with several targets (`engine = "multi"`)

A sheet with `engine = "multi"` drives editor children and pages in one run: a change in the editor and what a page
shows of it, or two editors that share one page. It names its `targets`, each with an engine of its own (`rpc`,
`browser`, `webview`, `desktop`), a `size` (default as for a sheet of that engine) and an `app` of `sheets.apps`; every
step says with `on` which target it runs on, and the step must be one of that target's engine:

```lua
return {
  id = "mdview.mirror",
  title = "mdview: what the editor marks, the page shows",
  engine = "multi",
  targets = {
    editor = { engine = "rpc", size = { rows = 30, cols = 120 } },
    editor2 = { engine = "rpc" },
    page = { engine = "browser", size = { rows = 700, cols = 1000 } },
  },
  steps = {
    { on = "editor", keys = ":MDView start<CR>" },
    { on = "editor", lua = "return vim.g.preview_url", as = "link", note = "the editor names its page" },
    { on = "page", open = "${link}" },
    { on = "page", wait = "document.querySelector('.mdview-cursor-bar') !== null" },
    { on = "editor2", expect = "vim.g.preview_url == '${link}'", note = "the second editor shares the page" },
    { ask = "does the band read well over a code block?" },
  },
}
```

* `as = name` on a `lua` step of an rpc target keeps what the chunk returns (a text or a number; anything else fails the
  step), as a `keep` step does with what it reads ([Keeping a value](#keeping-a-value-keep-as-name)): later steps of
  every target find it as `${name}` in their texts. In an `open`, a name no step kept stays for the target (the
  `${link}` of its app); anywhere else it is refused, and `$${name}` writes it as a text. The failure line of such a step shows it as the sheet wrote it and appends the values it ran
  with: `... (expect ... === '${first_bg}'): got false (with first_bg=rgb(30, 30, 46))`.
* The targets start in the order of their names, each with its own size; the first one that is skipped or does not
  start ends the run, and its failure line names it (`editor2: 80x24: the child did not start`). At the end they close
  in reverse. A sheet has no `sizes`: the run has one, the first target's, which names it in the report.
* The rpc fields of the sheet (`minit`, `requires`, `fakes`, `args`, `files`, `setup`, `config`, `prompts`, `ui`) hold
  for each rpc target; a sheet without an rpc target has none of them. `app` is per target; `extension`, `media` and
  `pick_dir` do not belong to a multi sheet. `live` is said once and holds for every target (see
  [live sheets](#live-sheets-live)); its targets are rpc, browser or webview ones.
* A question (`ask`), the clipboard steps (`copy`, `clipboard`) and `window` need no `on`: they belong to the machine;
  nor does a `close` of a window of another program (a `close` with `on` is that desktop target's). The picture of a stepped run is the one of the step's target.
* `testing sheets run --all --engine <name>` leaves a multi sheet out unless the name is `multi`.

## The desktop of the person at the machine

Some sheets would touch what the person at the machine is using: the real clipboard (`clipboard = "real"`), programs on
their screen (`window` and `close` steps) or the window of an app (`engine = "desktop"` or `"webview"`, also as a target
of a multi sheet). Such a sheet does not run by itself. A suite, `sheets run`, `sheets step` and a measuring run report
it as a skip that starts with `n/a:`, which `--strict` does not count. It runs only when asked for:
`--real-desktop` (`sheets run`, `sheets step`) or `TESTING_REAL_DESKTOP=1` (any way, also the suite; `1` alone). Under
CI nothing changes: the clipboard and the window steps stay closed there.

## The real clipboard (`copy`, `clipboard`)

Copy and paste with another program: `copy` puts something on the clipboard of the machine the way another program
copies it, `clipboard` reads a format back as another program would paste it. Both run in every engine (rpc, pty,
browser, webview, desktop, multi), in this process and not in the target, between the target's steps:

```lua
return {
  id = "hover.copy-real",
  engine = "rpc",
  clipboard = "real",
  steps = {
    { copy = "before", note = "another program copied something" },
    { keys = "Y", note = "the plugin copies" },
    { clipboard = "text", match = "^line 01 of the target\n", timeout = 5000 },
    { copy = "", html = "<b>bold</b>", image = "TESTS/fixtures/a.png" },
    { keys = '"+p', note = "paste what the other program copied" },
  },
}
```

* The steps write the clipboard of the person at the machine, so they run only where the sheet says
  `clipboard = "real"`. Without it, on CI (`CI=true`: a shared machine whose runs go in parallel) and on a system the
  clipboard is not built for, the sheet is a reported **skip** before anything starts, never green; a feature sheet
  skipped this way is no failure of the CI's provision.
* Before the first size the run keeps what the clipboard holds (every format that is data: texts, streams, lists of
  files) and puts it back when it ends: after a green run, a red one, an abort and the time limit of the case. A
  harness that is killed cannot. A suite that runs its files in processes of their own kills one 2 s after its limit:
  so while a sheet holds the clipboard, the limits of the case and the file come 8 s earlier (at most half of the time
  that is left), and that time is for putting it back.
* What it kept lies in a folder of its own below `<state folder>/testing/clipboard-kept` (`$XDG_STATE_HOME`, else
  `~/.local/state`) and is deleted once it is back. When putting it back fails twice, or the harness is killed, the
  folder stays; the failure names it. A sheet that keeps the clipboard later deletes such folders after 7 days.
  In a suite the fs guard lets writes into this one folder pass while such a sheet holds the clipboard; a write
  beside it stays a finding.
* One run of the machine holds the clipboard at a time, from keeping it until it is back: two at once would keep each
  other's content, and the person's would be lost. A lock file beside the kept clipboards names the holder (pid, host,
  time). Another sheet waits 30 s and then fails with that line; the lock of a run that was killed is taken over, and so
  is one that stays unreadable for 10 s. A sheet that is skipped for a missing prerequisite of its helper (node,
  playwright-core, the browser) keeps nothing; in a multi sheet the clipboard is kept before its targets are asked.
* A limit that ends early for this names the time it ended after and why
  (`case exceeded 52000 ms ...; 8000 ms before its 60000 ms limit, kept for putting the clipboard back`).
* A sheet that `requires` or the gate of a live sheet skips leaves the clipboard alone: it is kept after both, and
  before `files` and `setup`. In a sheet with `requires`, its minimal init, its `app` and the expressions of `requires`
  run before that, so they must not write the clipboard. A multi sheet with `requires` opens its rpc targets first.
* The programs that do this (PowerShell, `wl-copy`, `xclip`) belong to the harness: `guard_allow.spawn` of the project
  needs no entry for them.
* The child editor of an rpc or pty sheet with `clipboard = "real"` has no fake clipboard
  ([CHILD.md](CHILD.md#environment-determinism-sandbox)): its `+` and `*` reach the machine's (win32yank on Windows, `wl-copy` or
  `xclip` on Linux).
* A sheet without `clipboard = "real"` whose init or step sets `g:clipboard` to a provider of Neovim's own (`"xclip"`,
  `"osc52"`) or to a table that runs a known clipboard program gets a **note** in the run and in its JSON, once, and
  keeps its status: its `+` and `*` leave the child. A table with functions or a program of the project gets none.
* A browser sheet with these steps runs step by step through the driver, not as one plan, and with a window:
  headless Chromium keeps a clipboard of its own (measured: `navigator.clipboard.write` of a headless page never
  reached the machine's, the same page in a window did).
* `text` is read with LF line ends (Windows keeps CR LF); `html` is the fragment of CF_HTML (the header counts bytes
  of UTF-8: `ä` arrives as `ä`); `image` is a PNG, set as PNG and as a bitmap, read back as its size.
* **Windows:** one `powershell.exe` per operation (about a second), with the constant text of
  `lua/testing/sheet/clipboard.ps1` as its command; what varies goes through the environment and files.
* **Linux:** `wl-paste` and `wl-copy` (package `wl-clipboard`) under Wayland, else `xclip`, under Wayland too (through
  Xwayland). Without them the sheet is a skip that names them. Both offer **one format at a time**; a plain text under
  all of its names (`UTF8_STRING`, `STRING`, `text/plain`, ...) counts as one. So:
  * a `copy` step with two of text, `html` and `image` makes the sheet a skip that says so. One of them works: a text, or
    `copy = ""` with `html` or with `image`; `html` is offered as `text/html`, without the header of CF_HTML, `image` as
    the PNG alone;
  * a clipboard that holds several formats when the sheet starts (what a browser copies is a text and its HTML) could
    not be put back: the sheet fails before anything runs, with the formats it found. Copy a plain text first;
  * an empty clipboard comes back empty under Wayland; under X11 as an empty text (`xclip` cannot give it up).
  * an image a GTK program copied is offered as many formats (`image/png`, `image/jpeg`, ...), and is refused too;
  * what was put back stays with the harness: one `xclip` (or `wl-copy`) process serves it until the next copy;
  * under X11 a sheet in a suite runs in a child editor, which gets `DISPLAY` but `XAUTHORITY` only when the project
    names it (`env_allow = { "XAUTHORITY" }`); without it the X server refuses `xclip` where the authority file is not
    `~/.Xauthority`;
  * under Wayland that child editor has a runtime folder of its own, while the socket of the compositor lies in the real
    one: the harness gives `wl-copy` and `wl-paste`, and the editor of a sheet with `clipboard = "real"`, the socket as
    an absolute path in `WAYLAND_DISPLAY`. Not with `--isolate-home`: no variable names the real folder there, and the
    sheet fails with the message of `wl-paste`.
* **macOS:** not built yet, a skip that says so.

## Windows of other programs (`window`, `close`)

What "opens in the default program" really does: a step opens something (`gF` on a PDF, a URL), `window` waits for
the window of the program the machine opens it in, `close` closes it again.

```lua
local BROWSERS = { "chrome", "msedge", "firefox" }
steps = {
  { lua = [[_G.on("read https://gopath-sheet.example.test/a?b=1 please", 8)]] },
  { keys = "gF" },
  { window = "gopath-sheet.example.test", process = BROWSERS, timeout = 30000 },
  { close = "gopath-sheet.example.test" },
}
```

* Which program is the default depends on the machine: `process` names the ones the sheet accepts (process names,
  case and `.exe` do not matter; the Photos app of Windows draws its window in `ApplicationFrameHost`).
* The windows open when the run begins (as for the clipboard: after `requires` and the live gate) are taken first and
  do not count, unless their title changes (a browser that
  opens a page in a tab of a window it had). `close` closes only a window that came up during the run, one alone (two
  of that title are not guessed between), through UI Automation as its close button does; it never kills.
* The steps open real programs on the screen of the person at the machine: never on CI (a reported skip, no failure
  of a feature sheet) and Windows only so far: `powershell.exe` with UI Automation (`lua/testing/sheet/windows.ps1`,
  one process per sheet, which ends with it), no sheet-driver needed. In a desktop sheet `window` works the same, `close`
  stays the driver's.
* A program that is not there or broken shows as what it is: no window comes (a `.pdf` bound to a program that is not
  installed opens nothing, by hand either).

## Pitfalls when writing a sheet

* On macOS `tempname()` lies under `/var` and `getcwd()` under `/private/var` (a link): a sheet that compares a root
  with the working directory compares the resolved paths (`vim.uv.fs_realpath`).
* Two `nvim_input_mouse` clicks on one cell within `'mousetime'` are a double click: wait that long between them, or
  click another cell.
* A command that computes for a long time (`:Bindings check`, `:checkhealth`) may go in as `keys`: they wait for an
  empty typeahead, so their RPC limit is 60 s (`timeout` sets another), not the 10 s of other calls
  (`:checkhealth testing` takes 7 s on a quiet machine, `:checkhealth cmdlog` passed 10 s under load). A `lua` step
  takes 10 s unless it has a `timeout`; `input` returns at once.
* Without a message plugin (noice) a message of several lines becomes a hit-enter prompt: the editor holds every call
  back until it is answered. A step that runs into one fails at once with `the child shows a hit-enter prompt; answer
  it with { input = "<CR>" } ... (the screen says: ...)`, quoting the last lines of the screen, so the message
  behind it is named in a suite run too (the child lives on); a `screen` while it is up is read from what the UI was told,
  so the prompt itself can be a snapshot. Check it with `{ prompt = "hit-enter" }`, answer it with
  `{ input = "<CR>" }`, or keep it away (`cmdheight` in the sheet's setup) when it is not what the sheet is about.
* A text search in a chooser or list hits the first matching line, not the meant one: search for the field name at the
  start of the line.
* Temporary paths change on every run: mask them in a screen snapshot.
* A plugin that starts a timer that repeats for ever never lets `settle` be idle (`not idle after N ms: handles
  (timer=1)`). color_my_ascii.nvim sets itself up on the first `FileType` and starts a cleanup timer of 30 s then: a
  sheet on a markdown buffer that `settle`s after opening it fails. Put `{ rebaseline = true }` after the step that set
  the plugin up (the file is open, its `FileType` ran): that timer is the new quiet, anything started later still
  counts. Never call the internal `require("testing.child.rpc_boot").rebaseline()` from a `lua` step.
* `not idle ...: scheduled 1; scheduled_by (...)` names where the pending `vim.schedule` came from. Treesitter's
  stepwise parse is not one of them: the child parses synchronously (`vim.g._ts_force_sync_parsing`, see
  [CHILD.md](CHILD.md)), so a sheet on a markdown or code buffer needs no recipe of its own.
* To run one sheet while you work on it: `testing sheets run --sheet <id>` (one line of result), or
  `testing sheets step <id> --run` to see each step.

## Live sheets (`live`)

Some live checks only make sense against a real service: the `stop_reason` of a real model, a translation with a real
key. No sheet does that by default (its child gets no secret of the environment and no sheet runs on CI with one). A
sheet that needs it says so, and what it needs:

```lua
return {
  id = "ai.thinking-tokens",
  title = "Completion: thinking tokens against max_tokens 512",
  task = "ai.nvim/completion-thinking-tokens-gegen-max-tokens-512-live-messen",
  live = {
    env = { "ANTHROPIC_API_KEY" },          -- the variables the child gets, nothing else of the environment
    hosts = { "api.anthropic.com" },        -- the only hosts it may reach
    cost = "about 0.01 USD: three short requests",
  },
  steps = { ... },
}
```

* It runs only with `testing sheets run --live` (with `--task`, `--sheet` or `--all`): never in the suite, never in
  `testing sheets step`, never where `CI` is set (not even with `--live`). Otherwise, and when one of its variables is
  not set, it is a **reported skip** with the reason, never a green run. Before it runs, the command says on stderr which
  keys, which hosts and what it costs (`live sheet <id>: real keys (...) and network (...); cost: ...`, `no keys` for a
  sheet without variables).
* Its child gets exactly the named variables, their values as they are (not rewritten as paths: a URL keeps its
  `//` on Windows too), and a network guard (`testing.guard.process_net`, mode error, the other
  guards off) that lets it reach the named hosts only: a Lua connection to another host is blocked, `curl` goes through
  only when every URL of its arguments names one of them, any other program is blocked unless the sheet names it in `programs`. A blocked attempt fails the
  step: `the live sheet reached what it does not name (live.hosts): ...`. A safety net, not a sandbox: what a started
  program does on its own (a `curl -K` file with another URL) is not seen.
* The values never leave the run: every failure line, the screen of every step and the screen a `screen` or `hl` step
  compares are masked (`<ANTHROPIC_API_KEY>` padded with `*` to the length of the value, so a screen keeps its columns;
  a piece of a value cut by the end of a row too). So they reach no task block, no note, no snapshot file. A value
  shorter than 6 bytes is not masked (it would mask ordinary text). A live sheet takes no `shot`: a picture cannot be
  masked.
* `live` belongs to an rpc, browser, webview or multi sheet. `env` names (letters, digits, `_`, never `NVIM*`) are a
  list of 0 to 10, `hosts` a list of 1 to 10, `cost` a text of up to 300 bytes.
* In a browser, webview or multi sheet the gate and the masks are the same, every failure line masked whole (the text
  of the step with it), and no picture of a failed step is kept. The page reaches the named hosts and this machine
  (`localhost`, `127.0.0.1`, `[::1]`: the app of the sheet) only:
  * browser: a request to any other host (http, https, ws, wss; a page it opens too) is aborted, and the step that made
    it fails: `the page reached <host>, which the live sheet does not name (blocked)`. Such a sheet runs step by step
    (as one with the real clipboard), not as one plan;
  * webview: WebView2 gets `--host-resolver-rules` through `WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS`, so any other host
    does not resolve and the page sees its request fail or its navigation end on `chrome-error://` (no step names it).
    msedgedriver sets that variable for an app it starts and drops the inherited one, so for a live sheet the runner
    starts the app itself (its `run`, `env` and `${temp}` as always), the rule and a free debugging port added after
    what the app's `env` (or the run) already put in the variable, and msedgedriver only attaches to that port
    (`ms:edgeOptions.debuggerAddress`); the app ends with the sheet. Checked against a real WebView2 (docmap-desktop,
    2026-12-13): a named host loads, any other does not resolve. Only on Windows: elsewhere the page cannot be held to
    its hosts this way, and the sheet is a reported skip. An app whose CSP allows no other host
    (`connect-src`) reaches none anyway;
  * the app of the sheet runs as it always does: it inherits the environment of the run (the named variables with it),
    and what it reaches on its own is not watched. In a multi sheet an rpc target gets the guard above.
* `programs = { "gh", "git" }` (1 to 10 names) lets those programs start; every `http://` / `https://` URL of their
  arguments has to name a host of `hosts` (a command without one, `git commit`, goes through). Where the program goes
  on its own (`gh` to `api.github.com`, `git push` to the remote of the repository) is not seen: name those hosts all
  the same, the notice says them. A shell or an interpreter (`bash`, `pwsh`, `cmd`, `nvim`, `python`, `node`, ...) is
  refused: it runs whatever it is told. The notice names the programs.
* Real CI runs: the public throw-away repository
  [WKDSteve/testing-sandbox](https://github.com/WKDSteve/testing-sandbox) is there for them (hosted runners, free on a
  public repository). `TESTS/sheets/ci-sandbox-live.sheet.lua` pushes a red and a green commit on a branch `sheet-*`
  and checks the conclusion of each run (through `gh`, branches of an earlier run removed first);
  `ci-land-also-live.sheet.lua` lands through `testing ci land` with `land.also` there (red holds main, green moves
  it, a workflow that does not run on `ci/**` ends the land after 5 minutes). A child's git reads a global config of its own: a sheet that pushes sets `credential.helper` to
  `!gh auth git-credential` in its clone, so the push uses the `GITHUB_TOKEN` it names.
* A sheet that needs the network alone (a page of a public host, no key) leaves `env` out or writes `env = {}`: it still
  runs only with `--live`, its child gets no variable of the environment, and the notice says `no keys`.

## Limits

* The engines are RPC, pty, browser, desktop and webview, and a sheet of several targets (`multi`). A pty sheet
  presses no key: what only a keyboard layout or a terminal's own key protocol makes is not checked
  ([Pty sheets](#pty-sheets-engine--pty)).
* `judge` is for a person; an AI reviewer that pre-sorts the inbox does not exist yet.
* A step's Lua is code: review a sheet like a spec.

## Browser sheets (`engine = "browser"`)

A sheet with `engine = "browser"` opens a page in a real chromium (Playwright) and presses keys there. The steps are
data like the others, but they are a different set; `wait` and `expect` are JavaScript expressions **in the page**:

| Step | Does | Fails when |
|---|---|---|
| `open = target` | loads a URL, or a file (relative to the project root); a file may carry a query and a fragment (`page.html?x=1`, `page.html#tab`), which stay as written; a file whose own name holds such a sign is found first | the page does not load |
| `press = key` | a key by Playwright name (`Tab`, `Shift+Tab`, `Escape`, `Control+k`) | never |
| `click = target` | clicks the element (a target: below the table) | none matches in 5 s, or more than one matches a `{ role }` or `{ text }` |
| `tap = target` | taps the element with a finger (Playwright `tap`, the same target search as `click`): `touchstart`/`touchend` and then the click the browser derives from them. Only in a sheet with `touch = true` (below) | none matches in 5 s, more than one matches a `{ role }` or `{ text }`, or the sheet has no `touch = true` (Playwright: the page does not support tap) |
| `hover = target` | moves the pointer over the element and leaves it there: a later `expect` or `shot` sees its `:hover` state (JavaScript cannot trigger `:hover`) | none matches in 5 s |
| `drag = { from = selector, to = selector }` | presses the pointer on `from`, moves it a few pixels there (the drag starts), scrolls `to` into view, moves onto it and lets go there: HTML5 drag and drop (`draggable`, `drop` events) and pointer handlers both see it, also when `to` lies outside the viewport | either does not match in 5 s, or is not visible |
| `focus = target` | gives the element the keyboard focus (`:focus`, the focus ring) | none matches in 5 s |
| `fill = target`, `value = text` | clears the field and enters the text (input events fire as for typing) | none matches in 5 s, or it is no field |
| `blur = true` | takes the keyboard focus from whatever has it (the next key goes to the page): the way back from a `focus`, without an `expect` that does it on the side | something but the page itself holds the focus afterwards (a handler gave it to another element) |
| `frame = selector` or `false` | the steps after it (`click`, `hover`, `drag`, `focus`, `blur`, `wait`, `expect`, `shot` of an `element`) act in the iframe the selector names, also one of another origin; a frame inside it is a second `frame` step; `false` goes back to the window. `press` and a whole `shot` stay with the page, an `open` starts in the window again. A step that takes a target may instead name `frames = { selector, ... }` (from the top document, outermost first): it enters them for itself alone | none matches in 5 s, or it is no iframe |
| `scheme = "light"\|"dark"` | the page's `prefers-color-scheme` from now on, without a reload | never |
| `wait = js` or `target` (`timeout` ms, default 2000) | waits until the expression is truthy, or until the target is there and visible | it is not truthy (not there) in time |
| `control = "/route"`, `at = "a.1.b"`, `min`, `max` (`timeout` ms, default 2000) | reads a number through the control interface of the sheet's `app` until it holds ([above](#the-control-interface-of-an-app-control)) | it does not hold in time |
| `expect = js` | evaluates the expression now | it is not truthy |
| `keep = js` or a target, `as = name` (`timeout` ms, default 2000 for a target, 5000 for an expression) | keeps the text or number the expression gives, or the text of the element (of a field its value), under the name: `${name}` in the steps after it ([Keeping a value](#keeping-a-value-keep-as-name)) | it gives something else, or the element does not come |
| `measure = js` (`name`, `min`, `max`, `unit`, `runs`, `timeout` ms per reading, default 2000) | reads a number in the page, `runs` times, and takes the median, as in an rpc sheet; an expression that gives a promise is awaited, so it can time an action in the page itself: `(async () => { const t = performance.now(); document.querySelector('#save').click(); while (!saved()) await new Promise((r) => setTimeout(r, 5)); return performance.now() - t })()` | the median is above `max` or below `min` (the value is kept), the expression gives no finite number, or a reading takes longer than `timeout` (`<name>: no reading within <ms>ms`) |
| `shot = name` | a screenshot `TESTS/sheets/out/<id>.<name>.<w>x<h>.png` (the input of the AI judge) | never |

**A target** is a CSS selector (`"#save"`), or as an end-to-end test finds an element:

- `{ role = "button", name = "Save" }` by its role and its accessible name (exact; `name` may be left out),
- `{ text = "Saved" }` by its own text (exact).

A target by role or text that matches more than one element is a failure of the step, not a guess; a CSS selector takes
the first element that matches, in both engines. In a browser sheet
Playwright finds it (`getByRole`, `getByText`). In a webview sheet a script in the page finds it, since WebDriver has no
such locator. That script knows the usual implicit roles of HTML (button, link, textbox, checkbox, radio, combobox,
listbox, heading, img, list, listitem, dialog, navigation, main) and the common sources of a name (`aria-label`,
`aria-labelledby`, a `<label>`, `alt`, the value of an input button, the text, `title`, `placeholder`). It does not
follow the whole accessible-name computation; a page that needs more names its element with a selector.

```lua
{ fill = { role = "textbox", name = "Name" }, value = "Ada" },
{ click = { role = "button", name = "Save" } },
{ wait = { text = "Saved Ada" } },
```

**No network stand-in in a sheet.** An end-to-end test often replaces the answers of a server (Playwright's
`page.route`, in about a quarter of the E2E files of the fleet). A sheet does not: a sheet is data and starts nothing,
and an answer per URL is logic (status, body, a delay, a count of calls) that would make it a program. A page that needs
a stand-in server stays a Playwright file, or the sheet opens a page of the project that brings its own fixture data.

The runner gets as long for the whole plan as its steps may take, for every size, and 60 s for the browser: a `wait`
its `timeout`, a `measure` its `timeout` times its `runs`, an `open` 30 s, any other step 5 s; never less than 120 s.
A sheet that times slow actions gives its `wait` and `measure` steps the timeouts they need, and the plan grows with
them. A plan that runs past it anyway ends as `the browser runner failed (exit 124): the plan ran past its limit of
<ms> ms`.
The runner writes its answer before it closes the browser and gives the closing 5 s: Chrome as installed on Windows can
take half a minute and more to shut down, an empty one too, and that time no longer counts against the plan (Playwright
ends the browser when the runner leaves).

A `shot` name is part of a file name: letters, digits, `_` and `-` only; `open`, `press`, `click`, `hover` and `focus`
(and `fill`) must not be empty and `scheme` is `light` or `dark` (all of them are refused when the sheet loads). The looks of a
control in one sheet: `{ scheme = "dark" }`, `{ hover = "#save" }`, `{ shot = "save-hover-dark" }`, `{ focus = "#save" }`,
`{ shot = "save-focus-dark" }`, `{ blur = true }`, and a `judge` line for the person who looks at the shots.

`sizes` are the viewport in pixels (`cols` = width, `rows` = height; default 1000 x 700, at most 4000 each). A step of the other engine
is refused when the sheet loads (`steps[2]: keys is not a step of a browser sheet`). The first failed step ends a
size. Each step that ran is timed by the runner next to the page: the result has `timings` (`size`, `n`, `step`, `ms`,
and for a `wait` `after_ms` since the last acting step `after_n`), a stepped run has them on the step's event
(`step-after`), and `testing sheets run --repeat <n>` gives their median and spread
([How long the steps take](#how-long-the-steps-take---repeat-n)). The runner is `lua/testing/sheet/browser_runner.mjs` (node + `playwright-core`). `playwright-core` is looked up in this order:
`$TESTING_PLAYWRIGHT_DIR`, the project, `../mdview.nvim` beside it; in a linked git worktree (an app's
`D:\ClaudeWorktrees\<repo>\<name>`, which has no `node_modules` of its own) then its main checkout and `mdview.nvim`
beside that. Without node, `playwright-core` or chromium the sheet
is a **reported skip** (`status = "skip"`, the case prints `n/a  <reason>`), never a green run; without
`playwright-core` the reason lists the folders it looked in. There is no
`prepare` step on purpose: a sheet is data and must not start programs; a page a sheet needs is a file the project
produces (a fixture, a build output), or a program it names (`app`, see [Apps](#apps-sheetsapps)).

**An extension** (`extension = "fixtures/ext"`, a folder with `manifest.json` relative to the project root; browser
only): Chromium starts with that unpacked extension loaded, in a profile of its own that is thrown away at the end
(Playwright's persistent context), so a sheet can check what the extension does to a page, or open one of the
extension's own pages (`open = "chrome-extension://<id>/page.html"`; a `key` in the manifest fixes the id). It needs
Playwright's full Chromium (the new headless mode; the project's `channel` does not apply): the headless shell cannot load
extensions, and branded Chrome refuses `--load-extension` (`ERR_BLOCKED_BY_CLIENT`). Where that Chromium cannot start
the sheet is a reported skip.

**In a Chromium of its own choice** (`chromium = "chrome-116"`, with an `extension`): the sheet runs in the program that
`.testing.lua` gives that name, for example the oldest version the manifest allows (`minimum_chrome_version`), as a build
of Chrome for Testing. The sheet names it, the path stands in the project's trusted file:

```lua
sheets = { browser = { chromium = { ["chrome-116"] = vim.env.CHROME_116 or "" } } }
```

* The path is absolute or relative to the project root. Without one, or when the file is not there, the sheet is a
  reported skip with the reason, never a run in another browser. testing.nvim downloads nothing: the CI job (or the
  person) puts the program there and checks its hash.
* The run says the version the browser gives (`sheet ext.oldest: pass [Chromium 116.0.5845.96]`, `sheets[].browser` with
  `--result`, `browser` of the result of `sheet.run`), so a path that points at another version shows.
* How old a version may be is up to the `playwright-core` of the project; it promises only its own Chromium.
* With a `native_host` on Windows: the host is registered under the key of Chromium, and whether another build reads
  that key is not measured.

**Its native messaging host** (`native_host = { name = "io.example.app", path = "target/debug/app-host${exe}" }`, with an
`extension`; `path` relative to the project root, `${exe}` is `.exe` on Windows and nothing elsewhere, `name` by
Chromium's rule): the extension talks to a host of this
build for the run, without an installed app. The runner writes the host's manifest (`allowed_origins` is the
extension's id, so its manifest needs a `key`) and registers it before Chromium starts: on Windows under
`HKCU\Software\Chromium\NativeMessagingHosts\<name>`, which Playwright's Chromium reads before
`Software\Google\Chrome` (measured with Chromium 156), so an installed app's host under Chrome's key is neither used nor
touched; on Linux and macOS in the run's profile folder (`NativeMessagingHosts/`), no registry. After the run, however
it ended, the key goes when it still points into the run's folder. A key of that name under Chromium's key that is not
of an earlier run refuses the run (red, left alone); the leftover of a crashed run goes. The host must be built before
the run (`build` of an app, or by hand); a missing program is red. `env = { NAME = "value" }` in it is the environment
Chromium starts with, and so the host's (its values may use the sheet's app, `${temp}`, as steps do): a host that finds
its app through a variable (a folder of the run) never reaches the app the person has installed.

* Without `native_host`, an extension sheet that asks for a host still finds one: Chromium falls back to the hosts of
  `Software\Google\Chrome` on Windows, where an installed app registers its own. Such a host then runs with the
  person's settings; a sheet that pairs or talks to a host names it with `native_host` (and its `env`).

* From a packaged app on Windows (the Claude desktop app is an MSIX package), what it installs under `%LOCALAPPDATA%`
  lands in the package's copy, and Windows cannot start Chromium from there ("side-by-side configuration is
  invalid"): install Playwright's browsers outside it and name the folder with `PLAYWRIGHT_BROWSERS_PATH`.

**Touch screen** (`touch = true`, browser only): the page runs on a phone-like touch screen, as Playwright's `hasTouch` and
`isMobile` make it: `matchMedia('(pointer: coarse)')` and `(hover: none)` are true, `ontouchstart` exists, the page
takes the mobile viewport rules, and the `tap` step sends touch events. Without the field nothing changes (mouse, `pointer:
fine`). It sets up the context of the run, so it is a field of the sheet, not a step; it does not go with `device`
(the real phone has its own screen) or `extension` (a persistent context). It stands in for a real phone only as far as
Chromium goes: Safari, the thumb and the real frame rate need the device
(`testing.nvim/browser-blaetter-am-echten-android-handy-ueber-adb`).

**Camera, microphone, screen** (`media = { "camera", "microphone", "screen" }`, browser only, each at most once):
`getUserMedia` and `getDisplayMedia` answer without a prompt, with Chromium's own test devices (a moving test picture,
a beep, a screen stream), never the real camera or screen. Chromium has one switch for all three, so the list says
what the sheet needs rather than switching devices one by one. Without the field the page gets `NotAllowedError`, as
it would with a prompt nobody answers.

**A picked folder** (`pick_dir = "fixtures/vault"`, a folder relative to the project root; browser only):
`window.showDirectoryPicker()` answers at once with a handle on a throwaway copy of that folder, made fresh for each
size and removed after it. The page lists, reads, writes, creates and removes in the copy; the fixture is never
written. The handle is a stand-in (`lua/testing/sheet/pick_dir.js`, run before the page's own scripts), not
Chromium's: the origin private file system, the only real handle Chromium makes without a dialog, refuses `file://`
pages. It answers as the real one does where apps use it:

* `entries`/`keys`/`values`/`for await`, `getFileHandle`, `getDirectoryHandle` (with `create`), `removeEntry` (with
  `recursive`), `resolve`, `isSameEntry`, `getFile`, `createWritable` (`write`, `seek`, `truncate`,
  `keepExistingData`); `queryPermission` and `requestPermission` answer `granted`. The errors carry the real names
  (`NotFoundError`, `TypeMismatchError`, `InvalidModificationError`); `instanceof FileSystemDirectoryHandle` holds.
* A handle put into IndexedDB comes back as a handle on the same path, so an app that remembers its folder finds it
  after an `open` of its page again.
* Every path goes through the runner, which refuses one outside the copy.
* Without the field the real picker opens, and a headless Chromium answers it with `AbortError`.

**On an Android phone** (`device = "android"`, browser only): the steps run in Chrome on a real phone over adb instead
of a browser of this machine (`lua/testing/sheet/android.mjs`, the way of the device suite of tasks-desktop):

* adb is `$ADB`, else the one in `$ANDROID_HOME` (or `$ANDROID_SDK_ROOT`) `platform-tools`, else `adb` on the PATH. The
  phone is the one `adb devices` lists as ready (one phone on the cable and over the network counts once, by its USB
  entry), or `ANDROID_SERIAL`. No adb, no phone, or two phones without `ANDROID_SERIAL` is a skip that says why.
* A phone in use is left alone: unless a tab of Chrome, the home screen or nothing is in front, the sheet is a skip
  (`the phone is in use (<app> is in front)`). Otherwise Chrome comes to the front.
* Playwright drives Chrome through its DevTools socket (`adb forward`), behind a filter: it sees the tabs the sheet opens
  and the workers of its app's origin, and every other tab of the person is let go at once, never changed. Input goes
  to the sheet's tab over DevTools, never to the screen. The tab is closed at the end; Chrome and the person's tabs
  stay.
* The ports of the sheet's app (its links, `ready.as`, on `127.0.0.1` or `localhost`) are reachable on the phone at the
  same port (`adb reverse`); a rule that was there before stays as it is, and only the rules the run added go.
* The page has the phone's screen: `sizes` names the run, it does not size the page. `extension`, `native_host`,
  `media`, `pick_dir` and the real clipboard need this machine's Chromium and do not go with it. The run goes step by
  step, as one with the real clipboard. The WebSocket server of the filter is the one playwright-core brings
  (`playwright-core/lib/utilsBundle`).
* Stays by hand: an iPhone or Safari, the camera scanning a QR code, and a tap on the screen itself (a gesture of the
  system such as the back swipe; `history.back()` in the page does what it does in the tab).
