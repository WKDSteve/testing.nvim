---@module 'testing.sheet'
---@brief Test sheets: a live check written down as data and run by the RPC klicker.
---@description
--- A live check used to be prose ("open :UI, look whether the rows read well"). A sheet keeps the
--- same check as data in `TESTS/sheets/<name>.sheet.lua`, so that the part a machine can do runs with
--- the suite and only the judgement is left for a person:
---
---   return {
---     id = "ui.option-float",                -- stable; the spec case is called `sheet:<id>`
---     title = ":UI option float",
---     task = "ui.nvim/try-the-ui-option-float-in-a-real-session",
---     engine = "rpc",                         -- "rpc" (testing.rpc), "pty" (the same child in a real terminal) or "manual"
---     sizes = { { rows = 24, cols = 80 } },   -- one run per size; default 24x80
---     args = { "+Session load x" },           -- the child's command line after its own (rpc; no shell)
---     steps = {
---       { keys = ":UI<CR>", note = "open the float" },
---       { wait = "vim.api.nvim_win_get_config(0).relative ~= ''" },
---       { screen = "float", masks = { { row = 24 } } },
---       { keys = "q" },
---       { expect = "vim.api.nvim_win_get_config(0).relative == ''", note = "the float is gone" },
---     },
---     judge = { "rows and texts read well" },  -- criteria for a person (or later an AI reviewer)
---     manual = { "press <M-h> in the real config" },  -- steps only a person can do
---   }
---
--- Steps (exactly one action each, `note` optional):
---
---   keys = s      typed through `child.feed` (mappings apply; returns when the typeahead is empty);
---                 an error message the keys cause (`v:errmsg`) fails the step, unless
---                 `ignore_errmsg = true` (a mapping that runs `silent! cmd` on purpose still sets it);
---                 `timeout` ms raises the RPC limit of the keys (a command that computes, `:checkhealth`)
---   input = s     queued through `child.input` (returns at once)
---   lua = s       run in the child (`child.lua`; `timeout` ms raises the RPC limit of this call)
---   settle = ms   wait until the child is idle (`child.settle`; not idle is a failure; at least `limits.settle`)
---   steady = ms   wait until the screen the UI was told has not changed for `ms` (`timeout` ms, default ms + 2000)
---   wait = expr   poll a Lua expression in the child until it is truthy (`timeout` ms, default 2000)
---   expect = expr a Lua expression in the child must be truthy now (`timeout` ms raises the RPC limit of the call)
---   screen = name compare the screen with a snapshot (`testing.screen`; `masks`, `cursor`, `mode`
---                 pass through, `groups = true` adds the highlight group of each attribute letter);
---                 the name gets the size: `float.80x24`
---   hl = { ... }  how a place on the screen is drawn: `text = s` (its first appearance, every cell of it) or
---                 `row`, `col` (`cols` wide), and what must hold: `group` (by name or the group a link
---                 ends in), `fg`, `bg`, `sp` (`#rrggbb`), `bold`, `italic`, `underline`, `undercurl`,
---                 `strikethrough`, `reverse`
---   prompt = name wait until the child shows a prompt: "hit-enter", "more" or "confirm" (`timeout` ms, default
---                 2000); asked through `nvim_get_mode`, which the editor answers in a prompt too. Answer it
---                 with `input` (`<CR>`; `q` or a space for more; the letter of a choice for confirm). A `screen`
---                 while it is up is read from what the UI was told. Any other step that runs into a prompt fails
---                 with its name, how to answer it and the last lines of the screen, instead of waiting for the
---                 RPC timeout
---   restart = true  quit the child as a person does (`:qall!`, `VimLeavePre` runs) and start it again in the
---                 same sandbox (its stdpath and temp directories stay), the UI attached again; `args = { ... }`
---                 on the step is the command line of this start, without it the sheet's `args`
---   keep = expr   read a value (Lua; in a page JavaScript or a target) and keep it under the name `as`: the texts of
---                 the steps after it take it as `${name}` (`testing.sheet.keep`)
---   rebaseline = true  take what keeps the child busy right now (a plugin's timer that repeats for ever) as the
---                 new quiet of `settle`; after the step that set the plugin up
---
--- `args` (of the sheet and of a restart) is a list, no shell: `+cmd` and `-c cmd` (at most 10, as the editor takes),
--- `--cmd cmd` (at most 9: the harness puts the sheet's size first, `set lines=.. columns=..`, so that what runs at
--- startup lays out for it) and file names; any other option is refused, the harness owns the rest of the command line.
---
--- The file is loaded as DATA: `load` with an empty environment, so a sheet cannot call anything
--- while it is read; what runs is the Lua of its steps, in the child editor. `load` checks the shape
--- and names the field of a mistake.

local testing_paths = require("testing.paths")
local M = {}

M.VERSION = 1
---The engines whose size is a window or a viewport in pixels, not cells.
M.PIXEL_ENGINES = { browser = true, desktop = true, webview = true }
M.ENGINES = {
  rpc = true,
  pty = true,
  manual = true,
  browser = true,
  desktop = true,
  webview = true,
  multi = true,
}
---The engines whose target is the child editor of `testing.rpc` (`pty`: seen through a real terminal).
M.CHILD_ENGINES = { rpc = true, pty = true }
---The engines a target of a multi sheet may have (`targets = { name = { engine = ... } }`).
M.TARGET_ENGINES = { rpc = true, browser = true, webview = true, desktop = true }
---At most this many targets in a multi sheet.
M.MAX_TARGETS = 8
-- the actions and the steps of each engine come from the catalog (`testing.sheet.catalog`, `testing call steps`): what
-- loading a sheet accepts and what an editor is offered cannot drift apart
local catalog = require("testing.sheet.catalog")
M.ACTIONS = catalog.actions()
---The steps of each engine: `wait` and `expect` exist in all of them, in a page they are JavaScript.
M.ENGINE_ACTIONS = catalog.engine_actions()
M.DEFAULT_MINIT = "TESTS/minimal_init.lua"
M.DEFAULT_WAIT_MS = 2000
---The most runs of a `measure` step.
M.MAX_RUNS = catalog.MAX_RUNS
---The prompts a `prompt` step waits for (`testing.rpc.PROMPTS`).
M.PROMPT_NAMES = { ["hit-enter"] = true, more = true, confirm = true }
M.MAX_BYTES = 256 * 1024
M.MAX_LOAD_INSTRUCTIONS = 1000000
---The form of an `id`, a `feature` and an id of the feature catalog.
M.ID_PATTERN = "^[%w][%w_.%-]*$"

---@class Testing.Sheet.Step
---@field on? string multi: the target the step runs on (`testing.sheet.multi`).
---@field keys? string
---@field input? string
---@field lua? string
---@field settle? integer
---@field steady? integer Milliseconds the screen the UI was told must stay unchanged.
---@field wait? string|table A text, or a target of the engine (desktop: `{ name, state, value, text, contains, window }`).
---@field timeout? integer Milliseconds of a `wait` or an `exit` (one poll may take as long), the RPC limit of a `lua` or `keys` step, how long a `close` waits for its window, or the limit of one reading of a `measure`.
---@field call? { require: string, fn: string } A function of the project to call in the child (rpc).
---@field returns? any What a `call` must return (matcher `error`: a part of the message, `type`: a Lua type name).
---@field matcher? "deep_eq"|"eq"|"error"|"type"
---@field save? string Keep the first result of a `call` as this global.
---@field expect? string|table A text, or a target of the engine (desktop: `{ name, state, value, text, contains, window }`).
---@field screen? string
---@field open? string
---@field press? string
---@field click? string|table A selector, or a target of the engine.
---@field tap? string|table A selector or target the touch screen taps (browser, a sheet with `touch = true`): a finger, not the mouse.
---@field hover? string A CSS selector the pointer moves over (browser): a later `shot` shows the `:hover` state.
---@field drag? { from: string, to: string } Drags the element `from` onto the element `to` (browser, CSS selectors).
---@field focus? string A CSS selector that gets the keyboard focus (browser).
---@field frames? string[] Only this step: the iframes from the top document to its element, outermost first (browser, webview).
---@field frame? string|false Later steps act in the iframe this CSS selector names (in the frame they act in now); `false` goes back to the window (browser, webview).
---@field blur? boolean Takes the keyboard focus from whatever has it (browser); red when something but the page itself holds it afterwards.
---@field scheme? "light"|"dark" The page's `prefers-color-scheme` from now on (browser).
---@field shot? string
---@field toggle? string
---@field set? string
---@field close? string A part of the title of the one window of another program to close (desktop).
---@field tray? string A part of the tooltip of the app's icon in the notification area (desktop); with one of the next three.
---@field count? integer How many such icons there must be (default 1; 0: none).
---@field activate? true What a click on the icon does.
---@field item? string The entry of the icon's menu to choose.
---@field notice? string The sender of a notification that comes on the screen (desktop), with parts of its `title` and `text`.
---@field title? string
---@field text? string
---@field exit? integer The app has ended by itself with this exit code (desktop), within `timeout` (default 5000).
---@field procs? "clean" No shell and no console window of the app up to this step, by app-proc-watch (desktop; webview: of the driver process, which starts tauri-driver and the app).
---@field control? string A route of the app's control interface (`/api/pult/state`) whose answer holds a number
---(`testing.sheet.control`; desktop, webview, browser).
---@field at? string Where the number of a `control` step is in the answer: keys and list positions (from 1) joined by
---`.` (`inputs.1.peak_db`).
---@field value? number|string What a `set` step sets.
---@field fill? string|table The target of a `fill` step (a selector, or a target of the engine).
---@field pause? integer desktop: ms to wait without looking at anything
---@field ask? string A question to a person: asked in a stepped run, a `judge` criterion in any other.
---@field masks? (string|table)[]
---@field cursor? boolean
---@field mode? boolean
---@field note? string
---@field model? string As the sheet's `model`, for this step.
---@field ignore_errmsg? boolean
---@field see? string A text the terminal shows (pty).
---@field cell? string The text from a cell of the terminal on (pty), at `row` and `col`.
---@field send? string Raw bytes written into the terminal, in escape notation (pty).
---@field stream? string A byte sequence the terminal's program writes, in escape notation (pty); `row`/`col`: its cell.
---@field absent? boolean The `stream` sequence does not come within `timeout`.
---@field row? integer
---@field col? integer
---@field restart? boolean Quit the child and start it again in the same sandbox.
---@field rebaseline? boolean Take the handles that are active now as the quiet of `settle` (a plugin's endless timer).
---@field prompt? "hit-enter"|"more"|"confirm" Wait until the child shows this prompt.
---@field measure? string A Lua expression in the child (rpc) or a JavaScript expression in the page (browser, an async
---one is awaited) that gives a number (`name`, `min`, `max`, `unit`, `runs`).
---@field keep? string|table A Lua expression in the child (rpc), a JavaScript expression or a target in the page (browser,
---webview): its text or number is kept under the name `as` (`testing.sheet.keep`).
---@field as? string The name later steps read the value by, `${name}` (a `keep` step; a `lua` step of a multi sheet).
---@field name? string
---@field min? number
---@field max? number
---@field unit? string
---@field runs? integer
---@field args? any[] Arguments of a `call`; the command line of a `restart` (strings; else the sheet's `args`).
---@field hl? table How a place on the screen is drawn (`testing.screen.hl_check`).
---@field groups? boolean A `screen` step also compares the highlight groups of the cells.
---@field copy? string What a `copy` step puts on the real clipboard as plain text (`""`: none).
---@field html? string The HTML fragment a `copy` step puts on the clipboard besides.
---@field image? string A PNG below the project root that a `copy` step puts on the clipboard besides.
---@field clipboard? "text"|"html"|"image" The format a `clipboard` step reads from the real clipboard.
---@field match? string A Lua pattern the clipboard's content must hold (`clipboard`).
---@field window? string A part of the title of a window of another program (`window` step).
---@field process? string[] The process names whose windows a `window` step looks at.
---@field state? "visible"|"front"|"minimized" The state of the window a `window` step waits for.

---What a step yields, from a driver, the clipboard or the windows of other programs (`testing.sheet.session`).
---@class Testing.Sheet.StepOut
---@field reason? string Why the step failed.
---@field raised? string What the step raised.
---@field skip? string Why the step could not be done here.
---@field screen? string[] The screen after the step (a stepped run).
---@field shot? string The file a `shot` wrote.
---@field ms? number How long the step took, measured next to its target.
---@field after_ms? number From the start of the last acting step to the moment a `wait` held.
---@field after_n? integer The number of that acting step.
---@field measure? Testing.Sheet.Measure What a `measure` step read.
---@field fallback? integer Which stage of a target found the element (2 and on).

---@class Testing.Sheet
---@field id string
---@field title string
---@field task? string
---@field feature? string The functionality of the plugin this sheet checks, an `id` of the repository's feature
---catalog (`TESTS/sheets/features.lua`, `testing.sheet.features`); a sheet with it is a feature sheet.
---@field engine "rpc"|"pty"|"manual"|"browser"|"desktop"|"webview"|"multi"
---@field minit? string Relative to the root (default `TESTS/minimal_init.lua`).
---@field config? "user" The child runs the user's installed config, read only, instead of the minit (rpc only).
---@field live? Testing.Sheet.Live Real keys and network, only with `testing sheets run --live` (`testing.sheet.live`).
---@field extension? string An unpacked browser extension (folder with `manifest.json`, relative to the root) Chromium loads: browser only.
---@field chromium? string The Chromium an extension sheet runs in, by its name in `sheets.browser.chromium` of `.testing.lua` (the path stands there); without it Playwright's own.
---@field touch? boolean The page runs on a phone-like touch screen (Playwright `hasTouch` and `isMobile`): `(pointer: coarse)` and `(hover: none)` hold, `ontouchstart` exists; browser only. A `tap` step needs it (Playwright refuses a tap on a page without touch support).
---@field media? string[] Fake camera, microphone and screen for getUserMedia/getDisplayMedia, no prompt: browser only.
---@field pick_dir? string The folder (relative to the root) window.showDirectoryPicker answers with, as a throwaway copy: browser only.
---@field device? "android" Chrome on a real Android phone over adb instead of a browser of this machine: browser only.
---@field clipboard? "real" Its `clipboard` steps write and read the clipboard of this machine (`testing.sheet.clipboard`); without it they are a reported skip.
---@field native_host? { name: string, path: string } The extension's native messaging host for the run: a program of
---the project, registered before Chromium starts and removed after (`testing.sheet.native_host`).
---@field prompts? "cancel"|"real" rpc: `confirm()`, `input()`, `inputlist()` from Lua answer "cancelled" at once (default) or show their prompt (`"real"`, for a `prompt` step).
---@field fakes? table<integer|string, string|Testing.FakeProgram|false> Programs the child finds first on its `PATH` as recording stand-ins (`testing.fake_programs`): names, and `name = { stdout, stderr, exit_code, sleep_ms }`; rpc and pty.
---@field args? string[] The child's command line after its own (`+cmd`, `-c cmd`, `--cmd cmd`, a file): rpc only.
---@field limits? { wait?: integer, lua?: integer, settle?: integer, expect?: integer } rpc: the default limits of the steps (ms); a step's `timeout` goes first, `settle` waits at least this long.
---@field perf? "cli" the sheet measures a headless way (a CLI in the editor) whose waiting is meant (`testing perf`)
---@field ui? "after-start"|"before-enter" rpc: when the child gets its UI: after its start (default, `nvim_list_uis()` is
---empty at `VimEnter`) or before it sources its startup files, as a start in a terminal has it (`testing.rpc` `ui`).
---@field sizes { rows: integer, cols: integer }[]
---@field targets? table<string, Testing.Sheet.Target> multi: the targets of the sheet by name (`testing.sheet.multi`).
---@field steps Testing.Sheet.Step[]
---@field judge string[]
---@field manual string[]
---@field notes? string
---@field requires? Testing.Sheet.Requirement[] Conditions the child editor must meet, else the sheet is a reported skip.
---@field model? string The model recommended for an AI step about this sheet (testing.sheet.model), a hint.
---@field app? string The name of a program in `sheets.apps` of the project's `.testing.lua` (`testing.sheet.app`).
---@field attach? Testing.Sheet.Attach desktop: a running program's window in place of an `app` (`testing.sheet.attach`).
---@field files? table<string, string|string[]|true> rpc: files in a fresh folder of the child before step 1 (`vim.g.testing_files`).
---@field setup? { module: string, opts?: table } rpc: `require(module).setup(opts)` in the child before step 1.
---@field tmux? { allow_passthrough?: boolean } pty: the terminal UI runs in a tmux of its own, whose `allow-passthrough` is on or off (default off, as tmux has it); `stream` reads what tmux writes to the terminal (`testing.sheet.pty_tmux`).
---@field path? string Where it was loaded from.

---@class Testing.Sheet.Target
---@field engine "rpc"|"browser"|"webview"|"desktop"
---@field size? { rows: integer, cols: integer } Its one size (default as for a sheet of its engine).
---@field app? string Its program of `sheets.apps`.

---@class Testing.Sheet.Requirement
---@field lua string A Lua expression evaluated in the child before the first step; falsy = the sheet is skipped.
---@field reason string The `n/a` text.

---@class Testing.Sheet.Measure
---@field size? string
---@field n? integer
---@field name string
---@field value number The median of `values`.
---@field values number[]
---@field unit? string
---@field min? number
---@field max? number

---@class Testing.Sheet.Result
---@field ok boolean
---@field status "pass"|"fail"|"manual"|"skip"|"aborted" `aborted` only from a session that was cancelled.
---@field skipped? string Why a sheet was skipped (a browser sheet without node, Playwright or chromium).
---@field skip_ci? boolean The skip comes from a gate CI closes on purpose (real clipboard, live, windows, phone).
---@field unstarted? true Every failure is a child that did not start in time (a busy machine, a low CPU priority): the sheet is red, but its steps did not run (`testing.sheet.driver_rpc.unstarted_failure`).
---@field failures string[] One line per failed step (size, step number, what).
---@field snapshots string[] The messages of the screen steps (written, matched, updated).
---@field browser? string The version of the Chromium a sheet with `chromium` ran in, as that browser says it.
---@field measures? Testing.Sheet.Measure[] What the `measure` steps measured, in order.
---@field timings? Testing.Sheet.Timing[] How long each step that ran took, in order.
---@field notes? string[] Remarks that change no verdict (a clipboard outside the child).

---@class Testing.Sheet.Timing
---@field size string The size it ran in (`1000x700`).
---@field n integer The number of the step.
---@field step string What the step is (`click #save`), as a failure line names it.
---@field ms number How long the step took, measured next to the target (the browser runner, the session).
---@field after_ms? number A `wait`: from the start of the last acting step before it (a `click`, a `press`, ...) to the
---moment its condition held, e.g. a click until the page shows its result.
---@field after_n? integer The number of that acting step.

local STEP_KEYS = {
  keys = "string",
  input = "string",
  lua = "string",
  settle = "number",
  steady = "number",
  wait = "string",
  timeout = "number",
  expect = "string",
  screen = "string",
  open = "string",
  press = "string",
  click = "string",
  tap = "string",
  hover = "string",
  drag = "table",
  focus = "string",
  fill = "string",
  blur = "boolean",
  frame = "string",
  frames = "table",
  scheme = "string",
  shot = "string",
  toggle = "string",
  set = "string",
  close = "string",
  tray = "string",
  count = "number",
  activate = "boolean",
  item = "string",
  notice = "string",
  title = "string",
  text = "string",
  exit = "number",
  pause = "number",
  procs = "string",
  control = "string",
  at = "string",
  value = "number",
  ask = "string",
  masks = "table",
  cursor = "boolean",
  mode = "boolean",
  note = "string",
  ignore_errmsg = "boolean",
  restart = "boolean",
  rebaseline = "boolean",
  prompt = "string",
  measure = "string",
  name = "string",
  min = "number",
  max = "number",
  unit = "string",
  runs = "number",
  args = "table",
  hl = "table",
  groups = "boolean",
  see = "string",
  cell = "string",
  send = "string",
  stream = "string",
  absent = "boolean",
  row = "number",
  col = "number",
  copy = "string",
  clipboard = "string",
  window = "string",
  process = "table",
  state = "string",
  html = "string",
  image = "string",
  match = "string",
  call = "table",
  returns = "table",
  matcher = "string",
  save = "string",
  keep = "string",
  as = "string",
  model = "string",
}
---The fields a step may have and their Lua type (the catalog's fields are checked against it: `sheet_catalog_spec`).
M.STEP_KEYS = STEP_KEYS
local SHEET_KEYS = {
  id = "string",
  title = "string",
  task = "string",
  engine = "string",
  minit = "string",
  sizes = "table",
  steps = "table",
  judge = "table",
  manual = "table",
  notes = "string",
  requires = "table",
  app = "string",
  attach = "table",
  model = "string",
  args = "table",
  config = "string",
  feature = "string",
  live = "table",
  fakes = "table",
  extension = "string",
  chromium = "string",
  native_host = "table",
  media = "table",
  touch = "boolean",
  pick_dir = "string",
  device = "string",
  clipboard = "string",
  prompts = "string",
  ui = "string",
  files = "table",
  setup = "table",
  perf = "string",
  targets = "table",
  limits = "table",
  tmux = "table",
}

---The steps whose default limit a sheet's `limits` sets (rpc): `wait` its timeout, `lua` and `expect` (and `measure`)
---the RPC limit of the call, `settle` the least it waits for the child to go idle.
M.LIMIT_KEYS = { "wait", "lua", "settle", "expect" }

---The `files` of a sheet: a path below a fresh folder of the child (`/` only, no `..`) to its content, a string or a
---list of lines; a path ending in `/` is an empty folder (its value `true`).
---@param files any
---@return string|nil err
function M.check_files(files)
  if files == nil then
    return nil
  end
  local relpath = require("testing.kit.relpath")
  for rel, content in pairs(files) do
    local problem = relpath.problem(rel)
    if problem then
      return ("files: %s (%s)"):format(problem, tostring(rel))
    end
    if rel:sub(-1) == "/" then
      if content ~= true then
        return ("files[%q]: a folder (a path ending in /) takes true"):format(rel)
      end
    elseif type(content) == "table" then
      if not vim.islist(content) then
        return ("files[%q]: a list of lines"):format(rel)
      end
      for i, line in ipairs(content) do
        if type(line) ~= "string" then
          return ("files[%q][%d] must be a string"):format(rel, i)
        end
      end
    elseif type(content) ~= "string" then
      return ("files[%q]: a string or a list of lines"):format(rel)
    end
  end
  return nil
end

---Whether a value is plain data a child can be handed: strings, numbers, booleans and tables of them (no function).
---@param v any
---@param depth integer
---@return boolean
local function plain(v, depth)
  local t = type(v)
  if t == "string" or t == "number" or t == "boolean" then
    return true
  end
  if t ~= "table" or depth > 20 then
    return false
  end
  for k, x in pairs(v) do
    if (type(k) ~= "string" and type(k) ~= "number") or not plain(x, depth + 1) then
      return false
    end
  end
  return true
end

---The `setup` of a sheet: `{ module = "x", opts = { ... } }`, `require(module).setup(opts)` in the child before the
---first step. `opts` is data, as the rest of the sheet.
---@param setup any
---@return string|nil err
function M.check_setup(setup)
  if setup == nil then
    return nil
  end
  for k in pairs(setup) do
    if k ~= "module" and k ~= "opts" then
      return ("setup: unknown field %s (module, opts)"):format(tostring(k))
    end
  end
  if type(setup.module) ~= "string" or not setup.module:match("^[%a_][%w_.%-]*$") then
    return "setup.module must be the name of a Lua module"
  end
  if setup.opts ~= nil and (type(setup.opts) ~= "table" or not plain(setup.opts, 0)) then
    return "setup.opts must be a table of plain data (strings, numbers, booleans, tables)"
  end
  return nil
end

---@param v any
---@return boolean
local function is_list(v)
  if type(v) ~= "table" then
    return false
  end
  -- every key an integer 1..n and n keys: `{ nil, x, y = 1 }` has `#v == 2` and two keys, yet
  -- `ipairs` sees nothing of it
  local n = 0
  for k in pairs(v) do
    if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then
      return false
    end
    n = n + 1
  end
  for i = 1, n do
    if v[i] == nil then
      return false
    end
  end
  return true
end

---Upper bounds: an endless wait (`timeout = 1/0`) or a screen of a billion rows is a mistake, not a check.
M.MAX_MS = catalog.MAX_MS
M.MAX_CELLS = 1000
---A browser, desktop or webview sheet's size is pixels, not cells: a page taller than a screen is a normal thing to shoot.
M.MAX_PIXELS = 4000

---@param v any
---@param max number
---@return boolean
local function pos_int(v, max)
  return type(v) == "number" and v == math.floor(v) and v >= 1 and v <= max
end

---@param list any
---@param what string
---@return string|nil err
local function check_strings(list, what)
  if list == nil then
    return nil
  end
  if not is_list(list) then
    return what .. " must be a list of strings"
  end
  for i, s in ipairs(list) do
    if type(s) ~= "string" or s == "" then
      return ("%s[%d] must be a non-empty string"):format(what, i)
    end
  end
  return nil
end

---@param list any
---@return string|nil err
local function check_requires(list)
  if list == nil then
    return nil
  end
  if not is_list(list) then
    return "requires must be a list of { lua = ..., reason = ... }"
  end
  for i, r in ipairs(list) do
    if type(r) ~= "table" then
      return ("requires[%d] must be a table"):format(i)
    end
    for k in pairs(r) do
      if k ~= "lua" and k ~= "reason" then
        return ("requires[%d]: unknown field %s"):format(i, tostring(k))
      end
    end
    if type(r.lua) ~= "string" or r.lua == "" then
      return ("requires[%d].lua must be a non-empty string"):format(i)
    end
    if type(r.reason) ~= "string" or r.reason == "" then
      return ("requires[%d].reason must be a non-empty string"):format(i)
    end
  end
  return nil
end

M.MAX_ARGS = 20
M.MAX_ARG_BYTES = 1000
---How many `+cmd` and `-c cmd` the editor takes.
M.MAX_ARG_COMMANDS = 10
---How many `--cmd cmd` a sheet may give: the editor takes 10, the first is the harness's (the sheet's size).
M.MAX_ARG_PRE_COMMANDS = 9

---The child's command line: a list without a shell, `+cmd`, `-c cmd`, `--cmd cmd` and file names. Every other
---option is refused: the harness owns the rest of the command line (`--embed`, `-u`, `--clean`, `-i NONE`), and an
---option such as `--listen`, `-l` or `-s` would change what the sheet is a check of.
---@param list any
---@param at string
---@return string|nil err
function M.check_args(list, at)
  if not is_list(list) then
    return at .. " must be a list of strings"
  end
  if #list > M.MAX_ARGS then
    return ("%s: at most %d arguments"):format(at, M.MAX_ARGS)
  end
  local commands, pre, i = 0, 0, 1
  while i <= #list do
    local a = list[i]
    local here = ("%s[%d]"):format(at, i)
    if type(a) ~= "string" or a == "" then
      return here .. " must be a non-empty string"
    end
    if #a > M.MAX_ARG_BYTES or a:find("%c") then
      return ("%s: at most %d bytes, no control character"):format(here, M.MAX_ARG_BYTES)
    end
    if a == "-c" or a == "--cmd" then
      local v = list[i + 1]
      if type(v) ~= "string" or v == "" or v:find("%c") or #v > M.MAX_ARG_BYTES then
        return ("%s: %s takes a command after it"):format(here, a)
      end
      if a == "-c" then
        commands = commands + 1
      else
        pre = pre + 1
      end
      i = i + 2
    elseif a:sub(1, 1) == "+" then
      commands, i = commands + 1, i + 1
    elseif a:sub(1, 1) == "-" then
      return ("%s: %q is refused (only +cmd, -c, --cmd and file names)"):format(here, a)
    else
      i = i + 1
    end
  end
  if commands > M.MAX_ARG_COMMANDS then
    return ("%s: at most %d commands (+cmd, -c)"):format(at, M.MAX_ARG_COMMANDS)
  end
  if pre > M.MAX_ARG_PRE_COMMANDS then
    return ("%s: at most %d --cmd (the first is the sheet's size)"):format(
      at,
      M.MAX_ARG_PRE_COMMANDS
    )
  end
  return nil
end

---The states a desktop `wait` or `expect` can ask for: of a toggle, and of what folds.
local WANT_STATES = { on = true, off = true, expanded = true, collapsed = true }

---What a desktop `wait` or `expect` asks of an element; `window` looks into another program's window (read only).
---`contains` names a text by a part of its name instead of `name` (a message whose wording holds paths of the run).
---@param v table
---@param at string
---@return string|nil err
local function check_want(v, at)
  for k in pairs(v) do
    if
      k ~= "name"
      and k ~= "contains"
      and k ~= "state"
      and k ~= "focus"
      and k ~= "value"
      and k ~= "text"
      and k ~= "window"
    then
      return ("%s: unknown field %s"):format(at, tostring(k))
    end
  end
  if v.contains ~= nil then
    if v.name ~= nil then
      return at .. " names an element by name or by contains, not both"
    end
    if type(v.contains) ~= "string" or v.contains == "" then
      return at .. ".contains must be a part of a text, a non-empty string"
    end
  elseif type(v.name) ~= "string" or v.name == "" then
    return at .. ".name must be a non-empty string"
  end
  if v.state ~= nil and not WANT_STATES[v.state] then
    return at .. '.state must be "on" or "off", "expanded" or "collapsed"'
  end
  if v.focus ~= nil and type(v.focus) ~= "boolean" then
    return at .. ".focus must be true or false"
  end
  if v.value ~= nil and type(v.value) ~= "number" then
    return at .. ".value must be a number"
  end
  if v.text ~= nil and type(v.text) ~= "string" then
    return at .. ".text must be the whole text of a field, a string"
  end
  if v.window ~= nil and (type(v.window) ~= "string" or v.window == "") then
    return at .. ".window must be a part of a title, a non-empty string"
  end
  return nil
end

---The engines of a page (browser, webview): an element step there names its element by a target.
local PAGE_ENGINES = { browser = true, webview = true }
---The fields whose value may be a target table in a page: `{ role = r, name = n }` or `{ text = t }`.
local TARGET_FIELDS =
  { click = true, tap = true, hover = true, focus = true, fill = true, wait = true, keep = true }

---A target of an element step in a page, other than a CSS selector: `{ role = "button", name = "Save" }` (`name`
---optional: the accessible name) or `{ text = "Save" }` (the element whose own text is exactly this). A list of targets
---(CSS selectors and such tables) are the **stages** of one element: the first is the primary one, a later one is tried
---when the ones before find no single element, and a step that got through on it says so.
---@param v table
---@param at string
---@return string|nil err
function M.check_target(v, at)
  if v[1] ~= nil then
    if not vim.islist(v) then
      return at .. ": stages are a list of targets, with nothing beside them"
    end
    for i, stage in ipairs(v) do
      local where = ("%s[%d]"):format(at, i)
      if type(stage) == "table" and stage[1] == nil then
        local err = M.check_target(stage, where)
        if err then
          return err
        end
      elseif type(stage) ~= "string" or stage == "" then
        return where .. ": a stage is a CSS selector or a target table"
      end
    end
    return nil
  end
  for k, x in pairs(v) do
    if k ~= "role" and k ~= "name" and k ~= "text" then
      return ("%s: unknown field %s (role and name, or text)"):format(at, tostring(k))
    end
    if type(x) ~= "string" or x == "" then
      return ("%s.%s must be a non-empty string"):format(at, k)
    end
  end
  if (v.role ~= nil) == (v.text ~= nil) then
    return at .. ": a target is { role = r, name = n } or { text = t }"
  end
  if v.name ~= nil and v.role == nil then
    return at .. ": name belongs to a role"
  end
  return nil
end

---A path below the project root: not empty, not absolute, no `..`, no control characters.
---@param p string
---@return boolean
function M.relative_path(p)
  return not (p == "" or p:find("^[/\\]") or p:find("^%a:") or p:find("%.%.") or p:find("%c"))
end

---The fields of a `copy` and a `clipboard` step (`testing.sheet.clipboard`), and that only they have them.
---@param step table
---@param action string
---@param at string
---@return string|nil err
function M.check_clipboard_step(step, action, at)
  if (step.html ~= nil or step.image ~= nil) and action ~= "copy" then
    return at .. ": html and image belong to a copy step"
  end
  if step.match ~= nil and action ~= "clipboard" then
    return at .. ": match belongs to a clipboard step"
  end
  if action == "copy" and step.image ~= nil and not M.relative_path(step.image) then
    return at .. ".image: a PNG relative to the project root (no '..', not absolute)"
  end
  if action == "copy" and step.copy == "" and step.html == nil and step.image == nil then
    return at .. ': a copy step puts something: a text, or "" and html or image'
  end
  if
    action == "clipboard"
    and step.clipboard ~= "text"
    and step.clipboard ~= "html"
    and step.clipboard ~= "image"
  then
    return at .. '.clipboard: "text", "html" or "image" (the format to read)'
  end
  if action == "clipboard" and step.match ~= nil then
    local ok = pcall(string.find, "", step.match)
    if not ok or step.match == "" then
      return at .. ".match: a Lua pattern"
    end
  end
  return nil
end

---@param step any
---@param i integer
---@param engine string
---@return string|nil err
local function check_step(step, i, engine)
  local at = ("steps[%d]"):format(i)
  if type(step) ~= "table" then
    return at .. " must be a table"
  end
  for k, v in pairs(step) do
    local want = STEP_KEYS[k]
    if not want then
      return ("%s: unknown field %s"):format(at, tostring(k))
    end
    if k == "model" and not require("testing.sheet.model").word(v) then
      return at .. ".model: one word like opus or sonnet"
    end
    if engine == "desktop" and (k == "wait" or k == "expect") and type(v) == "table" then
      local werr = check_want(v, ("%s.%s"):format(at, k))
      if werr then
        return werr
      end
    elseif PAGE_ENGINES[engine] and TARGET_FIELDS[k] and type(v) == "table" then
      local terr = M.check_target(v, ("%s.%s"):format(at, k))
      if terr then
        return terr
      end
    elseif k == "value" then
      -- a number for a `set`, the text of a `fill`: which belongs to which is checked below
      if type(v) ~= "number" and type(v) ~= "string" then
        return at .. ".value must be a number (set) or a text (fill)"
      end
    elseif k == "returns" then
      -- any JSON value: what a call returns (`check_call` checks it against the matcher)
      if not plain(v, 0) then
        return at .. ".returns must be a JSON value (string, number, boolean or table)"
      end
    elseif k == "frames" then
      if not PAGE_ENGINES[engine] then
        return at .. ".frames: only in a browser or webview sheet"
      end
      if type(v) ~= "table" or not vim.islist(v) or #v == 0 then
        return at .. ".frames: a list of CSS selectors of iframes, the outermost first"
      end
      for depth, selector in ipairs(v) do
        if type(selector) ~= "string" or selector == "" then
          return ("%s.frames[%d]: a CSS selector of an iframe"):format(at, depth)
        end
      end
    elseif k == "frame" then
      if v ~= false and (type(v) ~= "string" or v == "") then
        return at .. ".frame must be a CSS selector of an iframe, or false (back to the window)"
      end
    elseif type(v) ~= want then
      return ("%s.%s must be a %s"):format(at, k, want)
    end
  end
  local action
  for _, a in ipairs(M.ACTIONS) do
    if step[a] ~= nil then
      if action then
        return ("%s has two actions (%s and %s): one per step"):format(at, action, a)
      end
      action = a
    end
  end
  if step.frames ~= nil and action and not TARGET_FIELDS[action] then
    return ("%s.frames: only with a step that takes a target (click, tap, hover, focus, fill, wait, keep), not %s"):format(
      at,
      action
    )
  end
  if not action then
    return at .. " has no action (one of " .. table.concat(M.ACTIONS, ", ") .. ")"
  end
  if
    (action == "settle" and not pos_int(step.settle, M.MAX_MS))
    or (action == "steady" and not pos_int(step.steady, M.MAX_MS))
    or (step.timeout and not pos_int(step.timeout, M.MAX_MS))
  then
    return at .. ": milliseconds must be a whole number from 1 to " .. M.MAX_MS
  end
  if step.ignore_errmsg ~= nil and action ~= "keys" and action ~= "send" then
    return at .. ": ignore_errmsg belongs to a keys or send step"
  end
  if step.absent ~= nil and action ~= "stream" then
    return at .. ": absent belongs to a stream step"
  end
  if action == "send" or action == "stream" then
    local _, uerr = require("testing.sheet.pty_term").unescape(step[action])
    if uerr then
      return ("%s.%s: %s"):format(at, action, uerr)
    end
  end
  if action == "stream" and step.absent and (step.row ~= nil or step.col ~= nil) then
    return at .. ": an absent stream has no cell (row, col)"
  end
  if
    step.timeout
    and action ~= "wait"
    and action ~= "prompt"
    and action ~= "close"
    and action ~= "tray"
    and action ~= "notice"
    and action ~= "exit"
    and action ~= "lua"
    and action ~= "keys"
    and action ~= "steady"
    and action ~= "measure"
    and action ~= "expect"
    and action ~= "control"
    and action ~= "see"
    and action ~= "cell"
    and action ~= "send"
    and action ~= "stream"
    and action ~= "clipboard"
    and action ~= "window"
    and action ~= "call"
    and action ~= "keep"
  then
    return at
      .. ": timeout belongs to a wait, prompt, close, exit, lua, keys, steady, measure, expect, keep, call, control, clipboard, window, tray or notice step"
      .. " (in a pty sheet also see, cell, send or stream)"
  end
  if (step.row ~= nil or step.col ~= nil) and action ~= "cell" and action ~= "stream" then
    return at .. ": row and col belong to a cell or stream step"
  end
  if
    action == "stream"
    and (
      (step.row ~= nil and not pos_int(step.row, M.MAX_CELLS))
      or (step.col ~= nil and not pos_int(step.col, M.MAX_CELLS))
    )
  then
    return ("%s: row and col of a stream step are whole numbers from 1 to %d"):format(
      at,
      M.MAX_CELLS
    )
  end
  if
    action == "cell" and not (pos_int(step.row, M.MAX_CELLS) and pos_int(step.col, M.MAX_CELLS))
  then
    return ("%s: a cell step names its row and col (whole numbers from 1 to %d)"):format(
      at,
      M.MAX_CELLS
    )
  end
  if action == "prompt" and not M.PROMPT_NAMES[step.prompt] then
    return at .. '.prompt: "hit-enter", "more" or "confirm"'
  end
  local merr = M.check_measure(step, action, at)
  if merr then
    return merr
  end
  if
    (step.masks or step.cursor ~= nil or step.mode ~= nil or step.groups ~= nil)
    and action ~= "screen"
  then
    return at .. ": masks, cursor, mode and groups belong to a screen step"
  end
  if action == "hl" then
    local herr = M.check_hl(step.hl, at .. ".hl")
    if herr then
      return herr
    end
  end
  if action == "screen" and not step.screen:match("^[%w][%w_%-]*$") then
    return at .. ".screen: letters, digits, '_' and '-'"
  end
  -- `shot` is a part of a file name (`<id>.<shot>.<size>.png`): no path separators, no `..`
  if action == "shot" and not step.shot:match("^[%w][%w_%-]*$") then
    return at .. ".shot: letters, digits, '_' and '-'"
  end
  if
    (
      action == "open"
      or action == "press"
      or action == "click"
      or action == "tap"
      or action == "hover"
      or action == "focus"
      or action == "fill"
      or action == "toggle"
      or action == "set"
      or action == "close"
      or action == "tray"
      or action == "notice"
      or action == "ask"
      or action == "see"
      or action == "cell"
      or action == "send"
      or action == "stream"
    ) and step[action] == ""
  then
    return ("%s.%s must not be empty"):format(at, action)
  end
  if action == "drag" then
    for k, v in pairs(step.drag) do
      if k ~= "from" and k ~= "to" then
        return ("%s.drag: unknown field %s (from and to)"):format(at, tostring(k))
      end
      if type(v) ~= "string" or v == "" then
        return ("%s.drag.%s: a CSS selector"):format(at, k)
      end
    end
    if not (step.drag.from and step.drag.to) then
      return at .. ".drag: from and to, each a CSS selector"
    end
  end
  if (step.at ~= nil) ~= (action == "control") then
    return at .. ": a control step takes at (where its number is), nothing else does"
  end
  if action == "control" then
    local control = require("testing.sheet.control")
    if not control.valid_path(step.control) then
      return at .. ".control: a route of the app from / (/api/pult/state), no blanks, no .."
    end
    if not control.valid_at(step.at) then
      return at .. ".at: keys and list positions (from 1) joined by . (inputs.1.peak_db)"
    end
  end
  local cerr = M.check_clipboard_step(step, action, at)
  if cerr then
    return cerr
  end
  if (step.process ~= nil or step.state ~= nil) and action ~= "window" then
    return at .. ": process and state belong to a window step"
  end
  if action == "window" then
    local p = step.process
    local good = type(p) == "table" and #p > 0 and vim.tbl_count(p) == #p
    for _, name in ipairs(good and p or {}) do
      good = good and type(name) == "string" and name:match("^[%w._ -]+$") ~= nil
    end
    if not good then
      return at .. '.process: a list of process names ({ "PDFelement", "msedge" })'
    end
    if
      step.state ~= nil
      and step.state ~= "visible"
      and step.state ~= "front"
      and step.state ~= "minimized"
    then
      return at .. '.state: "visible", "front" or "minimized"'
    end
  end
  if action == "pause" and not pos_int(step.pause, catalog.MAX_PAUSE_MS) then
    return ("%s.pause: milliseconds, a whole number from 1 to %d"):format(at, catalog.MAX_PAUSE_MS)
  end
  local serr = M.check_shell_step(step, action, at)
  if serr then
    return serr
  end
  if
    action == "exit"
    and (step.exit < 0 or step.exit > catalog.MAX_EXIT or step.exit ~= math.floor(step.exit))
  then
    return ("%s.exit: the exit code of the app, a whole number from 0 to %d"):format(
      at,
      catalog.MAX_EXIT
    )
  end
  if action == "procs" and step.procs ~= "clean" then
    return at .. '.procs: "clean" (no shell, no console window of the app up to here)'
  end
  if action == "scheme" and step.scheme ~= "light" and step.scheme ~= "dark" then
    return at .. '.scheme: "light" or "dark"'
  end
  if (step.value ~= nil) ~= (action == "set" or action == "fill") then
    return at .. ": a set or fill step takes a value, nothing else does"
  end
  if action == "set" and type(step.value) ~= "number" then
    return at .. ".value of a set step must be a number"
  end
  if action == "fill" and type(step.value) ~= "string" then
    return at .. ".value of a fill step must be the text to enter"
  end
  if action == "restart" and step.restart ~= true then
    return at .. ".restart must be true"
  end
  if action == "rebaseline" and step.rebaseline ~= true then
    return at .. ".rebaseline must be true"
  end
  if action == "blur" and step.blur ~= true then
    return at .. ".blur must be true"
  end
  if action == "keep" then
    if step.keep == "" then
      return at .. ".keep must not be empty"
    end
    if not require("testing.sheet.keep").is_name(step.as) then
      return at .. ".as: the name of the value (letters, digits, '_', from a letter, at most 30)"
    end
  elseif step.as ~= nil then
    return at .. ": as belongs to a keep step (or to a lua step of a multi sheet)"
  end
  if action == "call" then
    local cerr2 = M.check_call(step, at)
    if cerr2 then
      return cerr2
    end
  elseif step.returns ~= nil or step.matcher ~= nil or step.save ~= nil then
    return at .. ": returns, matcher and save belong to a call step"
  end
  if step.args ~= nil and action ~= "call" then
    if action ~= "restart" then
      return at .. ": args belongs to a restart step"
    end
    local aerr = M.check_args(step.args, at .. ".args")
    if aerr then
      return aerr
    end
  end
  return nil
end

---What is wrong with the fields of a `tray` or `notice` step, or that another step has one of them.
---@param step Testing.Sheet.Step
---@param action string
---@param at string
---@return string|nil err
function M.check_shell_step(step, action, at)
  local tray = (step.count ~= nil and 1 or 0)
    + (step.activate ~= nil and 1 or 0)
    + (step.item ~= nil and 1 or 0)
  if action ~= "tray" and tray > 0 then
    return at .. ": count, activate and item belong to a tray step"
  end
  if action ~= "notice" and (step.title ~= nil or step.text ~= nil) then
    return at .. ": title and text belong to a notice step"
  end
  if tray > 1 then
    return at .. ": a tray step has one of count, activate and item"
  end
  if step.activate == false then
    return at .. ".activate must be true"
  end
  local max = catalog.MAX_ICONS
  if
    step.count ~= nil
    and (step.count < 0 or step.count > max or step.count ~= math.floor(step.count))
  then
    return ("%s.count: a whole number from 0 to %d"):format(at, max)
  end
  for _, k in ipairs({ "item", "title", "text" }) do
    if step[k] == "" then
      return ("%s.%s must not be empty"):format(at, k)
    end
  end
  return nil
end

---How a call step compares (`matcher`); `deep_eq` without one.
M.MATCHERS = { deep_eq = true, eq = true, error = true, type = true }
local LUA_TYPES = {
  ["nil"] = true,
  boolean = true,
  number = true,
  string = true,
  table = true,
  ["function"] = true,
  userdata = true,
  thread = true,
}
local LUA_KEYWORDS = {}
for _, w in ipairs({
  "and",
  "break",
  "do",
  "else",
  "elseif",
  "end",
  "false",
  "for",
  "function",
  "goto",
  "if",
  "in",
  "local",
  "nil",
  "not",
  "or",
  "repeat",
  "return",
  "then",
  "true",
  "until",
  "while",
}) do
  LUA_KEYWORDS[w] = true
end

---The fields of a `call` step: the function, its arguments, what it must return and what keeps it.
---@param step table
---@param at string
---@return string|nil err
function M.check_call(step, at)
  local t = step.call
  for k in pairs(t) do
    if k ~= "require" and k ~= "fn" then
      return ("%s.call: unknown field %s (require and fn)"):format(at, tostring(k))
    end
  end
  if type(t.require) ~= "string" or not t.require:match("^[%a_][%w_.%-]*$") then
    return at .. ".call.require: the name of a Lua module"
  end
  if type(t.fn) ~= "string" or not t.fn:match("^[%a_][%w_.]*$") then
    return at .. ".call.fn: the name of a function of the module (a dotted path)"
  end
  if step.args ~= nil and not is_list(step.args) then
    return at .. ".args: a list of values without nil (JSON array)"
  end
  if step.args ~= nil and not plain(step.args, 0) then
    return at .. ".args: plain data (strings, numbers, booleans, tables)"
  end
  local matcher = step.matcher
  if matcher ~= nil and not M.MATCHERS[matcher] then
    return at .. '.matcher: "deep_eq", "eq", "error" or "type"'
  end
  if matcher == "eq" and type(step.returns) == "table" then
    return at .. '.matcher: eq compares a table by identity and can never hold, use "deep_eq"'
  end
  if matcher == "error" and step.returns ~= nil and type(step.returns) ~= "string" then
    return at .. ".returns of matcher error is a part of the message, a string"
  end
  if matcher == "type" and not LUA_TYPES[step.returns] then
    return at .. ".returns of matcher type names a Lua type (nil, string, number, table, ...)"
  end
  if step.save ~= nil then
    if not step.save:match("^[%a_][%w_]*$") or LUA_KEYWORDS[step.save] then
      return at .. ".save: a Lua name (letters, digits, '_', from a letter, no keyword)"
    end
    if matcher == "error" then
      return at .. ".save: a call that must raise returns nothing to keep"
    end
  end
  return nil
end

local HL_KEYS = {
  text = "string",
  row = "number",
  col = "number",
  cols = "number",
  group = "string",
  fg = "string",
  bg = "string",
  sp = "string",
  bold = "boolean",
  italic = "boolean",
  underline = "boolean",
  undercurl = "boolean",
  strikethrough = "boolean",
  reverse = "boolean",
}

---The table of an `hl` step: one place (`text`, or `row` and `col`) and at least one thing that must hold.
---@param hl table
---@param at string
---@return string|nil err
function M.check_hl(hl, at)
  for k, v in pairs(hl) do
    local want = HL_KEYS[k]
    if not want then
      return ("%s: unknown field %s"):format(at, tostring(k))
    end
    if type(v) ~= want then
      return ("%s.%s must be a %s"):format(at, k, want)
    end
  end
  if (hl.text ~= nil) == (hl.row ~= nil) then
    return at .. ": a place is text = s or row = n, col = n (one of them)"
  end
  if hl.text == "" then
    return at .. ".text must not be empty"
  end
  if hl.text and (hl.col or hl.cols) then
    return at .. ": col and cols belong to row"
  end
  if hl.row and not hl.col then
    return at .. ": row needs col"
  end
  for _, k in ipairs({ "row", "col", "cols" }) do
    if hl[k] ~= nil and not pos_int(hl[k], 10000) then
      return ("%s.%s must be a whole number from 1"):format(at, k)
    end
  end
  if hl.group == "" then
    return at .. ".group must not be empty"
  end
  for _, k in ipairs({ "fg", "bg", "sp" }) do
    if hl[k] and not hl[k]:match("^#%x%x%x%x%x%x$") then
      return ("%s.%s must be a colour #rrggbb"):format(at, k)
    end
  end
  local checks = 0
  for k in pairs(hl) do
    if k ~= "text" and k ~= "row" and k ~= "col" and k ~= "cols" then
      checks = checks + 1
    end
  end
  if checks == 0 then
    return at .. ": nothing to check (group, fg, bg, sp or a style)"
  end
  return nil
end

---The names of a multi sheet's targets, sorted: the order in which they start.
---@param targets? table<string, Testing.Sheet.Target>
---@return string[]
function M.target_names(targets)
  local names = {}
  for name in pairs(targets or {}) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

---A name of a target or of a value kept by `as`: letters, digits, `_`, from a letter.
local NAME = "^[%a][%w_]*$"

---Why the `targets` of a multi sheet are wrong, nil when they are right; fills each target's default size.
---@param targets any
---@return string|nil err
function M.check_targets(targets)
  if type(targets) ~= "table" or next(targets) == nil or is_list(targets) then
    return 'a multi sheet names its targets: targets = { editor = { engine = "rpc" }, page = { engine = "browser" } }'
  end
  local n = 0
  for name, t in pairs(targets) do
    n = n + 1
    if type(name) ~= "string" or not name:match(NAME) or #name > 30 then
      return ("targets: %s is no name (letters, digits, '_', from a letter)"):format(
        vim.inspect(name)
      )
    end
    local at = "targets." .. name
    if type(t) ~= "table" then
      return at .. " must be a table"
    end
    for k in pairs(t) do
      if k ~= "engine" and k ~= "size" and k ~= "app" then
        return ("%s: unknown field %s (engine, size, app)"):format(at, tostring(k))
      end
    end
    if not M.TARGET_ENGINES[t.engine] then
      return at .. ".engine must be rpc, browser, webview or desktop"
    end
    local pixels = M.PIXEL_ENGINES[t.engine]
    t.size = t.size or (pixels and { rows = 700, cols = 1000 } or { rows = 24, cols = 80 })
    local max = pixels and M.MAX_PIXELS or M.MAX_CELLS
    if
      type(t.size) ~= "table"
      or not pos_int(t.size.rows, max)
      or not pos_int(t.size.cols, max)
    then
      return ("%s.size must be { rows = n, cols = n } with 1 <= n <= %d"):format(at, max)
    end
    if t.app ~= nil and (type(t.app) ~= "string" or not t.app:match("^[%w][%w_.%-]*$")) then
      return at .. ".app: letters, digits, '_', '-', '.'"
    end
    if (t.engine == "desktop" or t.engine == "webview") and not t.app then
      return ("%s: a %s target names its app"):format(at, t.engine)
    end
  end
  if n > M.MAX_TARGETS then
    return ("targets: at most %d"):format(M.MAX_TARGETS)
  end
  return nil
end

---Why a step of a multi sheet is wrong: `on` names its target, whose engine checks the rest; `as` keeps what a `lua`
---step of an rpc target returns. A question (`ask`) needs no target.
---@param step any
---@param i integer
---@param targets table<string, Testing.Sheet.Target>
---@return string|nil err
local function check_multi_step(step, i, targets)
  local at = ("steps[%d]"):format(i)
  if type(step) ~= "table" then
    return at .. " must be a table"
  end
  local bare = {}
  for k, v in pairs(step) do
    if k ~= "on" and (k ~= "as" or step.keep ~= nil) then
      bare[k] = v
    end
  end
  local names = table.concat(M.target_names(targets), ", ")
  local engine
  if step.on == nil then
    -- a question and the clipboard belong to the run, not to a target
    if
      step.ask == nil
      and step.clipboard == nil
      and step.copy == nil
      and step.window == nil
      and step.close == nil
    then
      return ("%s names its target: on = one of %s"):format(at, names)
    end
    engine = "rpc"
  elseif type(step.on) ~= "string" or not targets[step.on] then
    return ("%s.on: %s is no target (one of %s)"):format(at, vim.inspect(step.on), names)
  else
    engine = targets[step.on].engine
  end
  local err = check_step(bare, i, engine)
  if err then
    return err
  end
  for _, a in ipairs(M.ACTIONS) do
    if bare[a] ~= nil and not M.ENGINE_ACTIONS[engine][a] then
      return ("%s: %s is not a step of the %s target %s"):format(at, a, engine, step.on)
    end
  end
  if step.as ~= nil and step.keep == nil then
    if not require("testing.sheet.keep").is_name(step.as) then
      return at .. ".as: a name (letters, digits, '_', from a letter)"
    end
    if step.lua == nil or engine ~= "rpc" then
      return at .. ".as keeps what a lua step of an rpc target returns (elsewhere: a keep step)"
    end
  end
  return nil
end

---The test devices a browser sheet asks for (`media`): Chromium answers getUserMedia and getDisplayMedia with its own
---fake camera, microphone and screen, without a prompt.
M.MEDIA = { camera = true, microphone = true, screen = true }

---@param media any
---@return string|nil err
function M.check_media(media)
  if not vim.islist(media) or #media == 0 then
    return 'media: a list of "camera", "microphone", "screen"'
  end
  local seen = {}
  for i, m in ipairs(media) do
    if not M.MEDIA[m] then
      return ('media[%d]: "camera", "microphone" or "screen" (got %s)'):format(i, vim.inspect(m))
    end
    if seen[m] then
      return ("media[%d]: %s twice"):format(i, m)
    end
    seen[m] = true
  end
  return nil
end

---Check the shape of a sheet; fills the defaults.
---@param s any
---@return Testing.Sheet|nil sheet, string|nil err
function M.validate(s)
  if type(s) ~= "table" then
    return nil, "a sheet returns a table"
  end
  for k, v in pairs(s) do
    local want = SHEET_KEYS[k]
    if not want then
      return nil, "unknown field " .. tostring(k)
    end
    if type(v) ~= want then
      return nil, ("%s must be a %s"):format(k, want)
    end
  end
  if not s.id or not s.id:match(M.ID_PATTERN) then
    return nil, "id: letters, digits, '_', '-', '.'"
  end
  if not s.title or s.title == "" then
    return nil, "title is required"
  end
  if s.model ~= nil and not require("testing.sheet.model").word(s.model) then
    return nil, "model: one word like opus or sonnet"
  end
  -- only the form: what it means is the catalog's, and a sheet loads without it
  if s.feature ~= nil and not s.feature:match(M.ID_PATTERN) then
    return nil, "feature: letters, digits, '_', '-', '.' (an id of TESTS/sheets/features.lua)"
  end
  s.engine = s.engine or "rpc"
  if not M.ENGINES[s.engine] then
    return nil,
      "engine must be pty, rpc, browser, desktop, webview or manual, or multi (several targets)"
  end
  local multi = s.engine == "multi"
  if multi then
    local terr = M.check_targets(s.targets)
    if terr then
      return nil, terr
    end
  elseif s.targets ~= nil then
    return nil, 'targets belongs to a multi sheet (engine = "multi")'
  end
  -- what belongs to an rpc sheet belongs to a multi sheet with an rpc target too: each rpc target gets it
  local rpc = s.engine == "rpc"
  if multi then
    for _, t in pairs(s.targets) do
      rpc = rpc or t.engine == "rpc"
    end
  end
  -- the child editor of an rpc sheet is a pty sheet's too: what sets it up belongs to both
  local child = rpc or s.engine == "pty"
  if s.prompts ~= nil and ((s.prompts ~= "cancel" and s.prompts ~= "real") or not rpc) then
    return nil, 'prompts is "cancel" or "real", for an rpc sheet'
  end
  if s.ui ~= nil and ((s.ui ~= "after-start" and s.ui ~= "before-enter") or not rpc) then
    return nil, 'ui is "after-start" or "before-enter", for an rpc sheet'
  end
  if s.limits ~= nil then
    if not rpc then
      return nil, "limits belongs to an rpc sheet (or a multi sheet with an rpc target)"
    end
    for k, v in pairs(s.limits) do
      if not vim.tbl_contains(M.LIMIT_KEYS, k) then
        return nil,
          ("limits.%s: not a limit (one of %s)"):format(
            tostring(k),
            table.concat(M.LIMIT_KEYS, ", ")
          )
      end
      if not pos_int(v, M.MAX_MS) then
        return nil,
          ("limits.%s: milliseconds must be a whole number from 1 to %d"):format(k, M.MAX_MS)
      end
    end
  end
  -- `perf = "cli"`: the sheet drives a headless way (a CLI) in the editor, whose waiting is meant (`testing perf`)
  if s.perf ~= nil and s.perf ~= "cli" then
    return nil, 'perf is "cli" (the sheet measures a headless way, docs/PERF.md)'
  end
  s.steps = s.steps or {}
  if not is_list(s.steps) then
    return nil, "steps must be a list"
  end
  for i, step in ipairs(s.steps) do
    local err
    if multi then
      err = check_multi_step(step, i, s.targets)
    else
      err = check_step(step, i, s.engine)
    end
    if err then
      return nil, err
    end
  end
  local kerr = require("testing.sheet.keep").check(s.steps, function(step)
    local of = multi and s.targets[step.on] or s
    return of ~= nil and of.app ~= nil
  end)
  if kerr then
    return nil, kerr
  end
  if s.engine ~= "manual" and #s.steps == 0 then
    return nil,
      ("%s sheet needs steps"):format(s.engine == "rpc" and "an rpc" or ("a " .. s.engine))
  end
  -- a multi sheet: each target has its one size, the run has one (the first target's, which names it in a report)
  if multi then
    if s.sizes ~= nil then
      return nil, "a multi sheet has no sizes: each target has its size"
    end
    s.sizes = { vim.deepcopy(s.targets[M.target_names(s.targets)[1]].size) }
  end
  local allowed = M.ENGINE_ACTIONS[s.engine]
  for i, step in ipairs(s.steps) do
    for _, a in ipairs(M.ACTIONS) do
      if step[a] ~= nil and allowed and not allowed[a] then
        return nil, ("steps[%d]: %s is not a step of a %s sheet"):format(i, a, s.engine)
      end
    end
  end
  if s.engine == "manual" then
    for _, step in ipairs(s.steps) do
      if not step.ask then
        return nil, "a manual sheet has no steps but questions (manual = { ... } instead)"
      end
    end
  end
  if s.attach then
    local aerr = require("testing.sheet.attach").check(s)
    if aerr then
      return nil, aerr
    end
  end
  -- a browser sheet's size is the viewport in pixels (cols = width, rows = height)
  s.sizes = s.sizes
    or {
      M.PIXEL_ENGINES[s.engine] and { rows = 700, cols = 1000 } or { rows = 24, cols = 80 },
    }
  if not is_list(s.sizes) or #s.sizes == 0 then
    return nil, "sizes must be a non-empty list"
  end
  local max_size = (multi or M.PIXEL_ENGINES[s.engine]) and M.MAX_PIXELS or M.MAX_CELLS
  for i, size in ipairs(s.sizes) do
    if
      type(size) ~= "table"
      or not pos_int(size.rows, max_size)
      or not pos_int(size.cols, max_size)
    then
      return nil, ("sizes[%d] must be { rows = n, cols = n } with 1 <= n <= %d"):format(i, max_size)
    end
  end
  for _, f in ipairs({ "judge", "manual" }) do
    local err = check_strings(s[f], f)
    if err then
      return nil, err
    end
    s[f] = s[f] or {}
  end
  -- what nobody can answer now waits for a person like any other criterion: the same line in the task, the same inbox
  for _, step in ipairs(s.steps) do
    if step.ask and not vim.tbl_contains(s.judge, step.ask) then
      s.judge[#s.judge + 1] = step.ask
    end
  end
  if s.engine == "manual" and #s.manual == 0 and #s.steps == 0 then
    return nil, "a manual sheet lists its manual steps"
  end
  local rerr = check_requires(s.requires)
  if rerr then
    return nil, rerr
  end
  if s.requires and not child then
    return nil, "requires belongs to an rpc sheet (or a pty one)"
  end
  if (s.files ~= nil or s.setup ~= nil) and not child then
    return nil, "files and setup belong to an rpc sheet (or a pty one)"
  end
  local fserr = M.check_files(s.files) or M.check_setup(s.setup)
  if fserr then
    return nil, fserr
  end
  if s.args ~= nil then
    if not child then
      return nil, "args belongs to an rpc sheet (or a pty one)"
    end
    local aerr = M.check_args(s.args, "args")
    if aerr then
      return nil, aerr
    end
  end
  if s.native_host ~= nil then
    if s.extension == nil then
      return nil, "native_host belongs to a browser sheet with an extension"
    end
    local herr = require("testing.sheet.native_host").check(s.native_host)
    if herr then
      return nil, herr
    end
  end
  if s.extension ~= nil then
    if s.engine ~= "browser" then
      return nil, "extension belongs to a browser sheet"
    end
    local e = s.extension
    if e == "" or e:find("^[/\\]") or e:find("^%a:") or e:find("%.%.") or e:find("%c") then
      return nil, "extension: a folder relative to the project root (no '..', not absolute)"
    end
    -- Chromium splits `--load-extension` on commas: one folder would become two
    if e:find(",", 1, true) then
      return nil, "extension: no comma in the folder name (Chromium reads a list there)"
    end
  end
  if s.chromium ~= nil then
    if s.extension == nil then
      return nil, "chromium belongs to a browser sheet with an extension"
    end
    if not s.chromium:find("^%w[%w._-]*$") then
      return nil,
        "chromium: a name of sheets.browser.chromium in .testing.lua (letters, digits, '.', '_', '-'), not a path"
    end
  end
  if s.media ~= nil then
    if s.engine ~= "browser" then
      return nil, "media belongs to a browser sheet"
    end
    local merr = M.check_media(s.media)
    if merr then
      return nil, merr
    end
  end
  if s.touch ~= nil then
    if s.engine ~= "browser" then
      return nil, "touch belongs to a browser sheet"
    end
    if s.touch ~= true and s.touch ~= false then
      return nil, "touch: true or false"
    end
    if s.device ~= nil or s.extension ~= nil then
      return nil,
        "touch does not go with device (the phone has its own touch screen) or extension (a persistent context)"
    end
  end
  if s.device ~= nil then
    if s.device ~= "android" then
      return nil, 'device: "android" (Chrome on a phone over adb)'
    end
    if s.engine ~= "browser" then
      return nil, "device belongs to a browser sheet"
    end
    -- what needs this machine's Chromium: its switches, its profile, its window
    for _, k in ipairs({ "extension", "native_host", "media", "pick_dir", "clipboard" }) do
      if s[k] ~= nil then
        return nil,
          ("%s does not go with device (Chrome on the phone takes no switch of this machine)"):format(
            k
          )
      end
    end
  end
  if s.pick_dir ~= nil then
    if s.engine ~= "browser" then
      return nil, "pick_dir belongs to a browser sheet"
    end
    local d = s.pick_dir
    if d == "" or d:find("^[/\\]") or d:find("^%a:") or d:find("%.%.") or d:find("%c") then
      return nil, "pick_dir: a folder relative to the project root (no '..', not absolute)"
    end
  end
  if s.clipboard ~= nil and s.clipboard ~= "real" then
    return nil, 'clipboard: "real" (its steps write the clipboard of this machine)'
  end
  if s.fakes ~= nil then
    local ferr = M.check_fakes(s.fakes, rpc and "rpc" or s.engine)
    if ferr then
      return nil, ferr
    end
  end
  if s.tmux ~= nil then
    if s.engine ~= "pty" then
      return nil, "tmux belongs to a pty sheet"
    end
    for k, v in pairs(s.tmux) do
      if k ~= "allow_passthrough" then
        return nil, ("tmux: unknown field %s (allow_passthrough)"):format(tostring(k))
      end
      if type(v) ~= "boolean" then
        return nil, "tmux: allow_passthrough must be a boolean"
      end
    end
  end
  if s.config ~= nil then
    if s.config ~= "user" then
      return nil, 'config: "user" (the installed config of the user, read only)'
    end
    if not child then
      return nil, "config belongs to an rpc sheet (or a pty one)"
    end
    if s.minit then
      return nil, 'config = "user" runs the user\'s init: no minit'
    end
  end
  if multi and (s.app or s.extension) then
    return nil, "a multi sheet names an app per target, and has no extension"
  end
  if s.app then
    if not M.PIXEL_ENGINES[s.engine] and not M.CHILD_ENGINES[s.engine] then
      return nil, "app belongs to an rpc, pty, browser, desktop or webview sheet"
    end
    if not s.app:match("^[%w][%w_.%-]*$") then
      return nil, "app: letters, digits, '_', '-', '.'"
    end
  end
  if (s.engine == "desktop" or s.engine == "webview") and not s.app and not s.attach then
    return nil, ("a %s sheet names its app"):format(s.engine)
  end
  if s.live ~= nil then
    local lerr = require("testing.sheet.live").check(s.live, s.engine, s.steps, s.targets)
    if lerr then
      return nil, lerr
    end
  end
  return s, nil
end

---At most this many stand-ins per sheet (`fakes`).
M.MAX_FAKES = 8

---The longest a stand-in may run (`sleep_ms`).
M.MAX_FAKE_MS = 60000

---What a stand-in of `fakes` may answer, and why a value is wrong.
local FAKE_KEYS = {
  stdout = function(v)
    return (type(v) ~= "string" or v:find("%z")) and "a text without NUL" or nil
  end,
  stderr = function(v)
    return (type(v) ~= "string" or v:find("%z")) and "a text without NUL" or nil
  end,
  exit_code = function(v)
    return (type(v) ~= "number" or v ~= math.floor(v) or v < 0 or v > 255)
        and "a whole number from 0 to 255"
      or nil
  end,
  sleep_ms = function(v)
    return not pos_int(v, M.MAX_FAKE_MS)
        and ("milliseconds, a whole number from 1 to %d"):format(M.MAX_FAKE_MS)
      or nil
  end,
}

---Why `fakes` (programs the child finds as recording stand-ins, `testing.fake_programs`) is wrong, nil when it is right:
---names (`"xdg-open"`), and names with what the stand-in answers (`tmux = { stdout = "3.4" }`), mixed as wanted.
---@param fakes any
---@param engine string
---@return string|nil
function M.check_fakes(fakes, engine)
  if not M.CHILD_ENGINES[engine] then
    return "fakes belongs to an rpc sheet (or a pty one)"
  end
  local form = ("fakes: a list of 1 to %d program names, or name = { stdout, stderr, exit_code, sleep_ms }"):format(
    M.MAX_FAKES
  )
  if type(fakes) ~= "table" then
    return form
  end
  -- `pwsh = false` stands in for nothing: it keeps the real one beside a stand-in for `powershell`
  if fakes.pwsh == false or fakes["pwsh.exe"] == false then
    fakes = vim.tbl_extend("force", {}, fakes)
    for _, name in ipairs({ "pwsh", "pwsh.exe" }) do
      if fakes[name] == false then
        fakes[name] = nil
      end
    end
  end
  local names, answers, total = {}, {}, 0
  for k in pairs(fakes) do
    total = total + 1
    if type(k) == "string" then
      answers[#answers + 1] = k
    end
  end
  table.sort(answers)
  for i = 1, total - #answers do
    names[i] = { at = ("fakes[%d]"):format(i), name = fakes[i] }
    if fakes[i] == nil then
      return form
    end
  end
  for _, name in ipairs(answers) do
    names[#names + 1] =
      { at = ("fakes[%q]"):format(name), name = name, answer = fakes[name], mapped = true }
  end
  if total == 0 or total > M.MAX_FAKES then
    return form
  end
  local seen = {}
  for _, e in ipairs(names) do
    local name = e.name
    -- `.exe` only for what WSL calls through Windows interop (`powershell.exe`): there it is a name like any other
    local bare = type(name) == "string" and (name:match("^(.-)%.exe$") or name) or nil
    if not bare or not bare:match("^[%a][%w_%-]*$") or #name > 40 then
      return ("%s: a program name (letters, digits, '_', '-'; no path, no extension but .exe)"):format(
        e.at
      )
    end
    if seen[name] then
      return ("%s: %s twice"):format(e.at, name)
    end
    seen[name] = true
    if e.mapped then
      if type(e.answer) ~= "table" then
        return e.at .. ": a table with stdout, stderr, exit_code or sleep_ms"
      end
      for k, v in pairs(e.answer) do
        local check = FAKE_KEYS[k]
        if not check then
          return ("%s: unknown field %s (stdout, stderr, exit_code, sleep_ms)"):format(
            e.at,
            tostring(k)
          )
        end
        local why = check(v)
        if why then
          return ("%s.%s: %s"):format(e.at, k, why)
        end
      end
    end
  end
  return nil
end

---Why the measure fields of a step are wrong, nil when they are right (or the step is no measure and has none).
---@param step table
---@param action string
---@param at string
---@return string|nil
function M.check_measure(step, action, at)
  local any = step.name ~= nil
    or step.min ~= nil
    or step.max ~= nil
    or step.unit ~= nil
    or step.runs ~= nil
  if action == "control" then
    if step.name ~= nil or step.unit ~= nil or step.runs ~= nil then
      return at .. ": name, unit and runs belong to a measure step"
    end
  elseif action ~= "measure" then
    return any and (at .. ": name, min, max, unit and runs belong to a measure step") or nil
  end
  -- a control step takes min and max only (checked below)
  if action == "measure" then
    if vim.trim(step.measure) == "" then
      return at .. ".measure must not be empty"
    end
    if not step.name or not step.name:match("^[%w][%w_ .()%-]*$") or #step.name > 60 then
      return at .. ".name: what is measured, letters, digits, blanks and '_ . ( ) -', at most 60"
    end
    if step.unit ~= nil and (#step.unit > 16 or step.unit:find("%c")) then
      return at .. ".unit: at most 16 bytes"
    end
    if step.runs ~= nil and not pos_int(step.runs, M.MAX_RUNS) then
      return ("%s.runs: a whole number from 1 to %d"):format(at, M.MAX_RUNS)
    end
  end
  for _, k in ipairs({ "min", "max" }) do
    local v = step[k]
    if v ~= nil and (v ~= v or v == math.huge or v == -math.huge) then
      return ("%s.%s must be a finite number"):format(at, k)
    end
  end
  if step.min and step.max and step.min > step.max then
    return at .. ": min is above max"
  end
  return nil
end

---Whether a reading of a `measure` step is a number that can be measured (finite).
---@param v any
---@return boolean
function M.is_reading(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

---What a `measure` step measured from its readings, and why the step failed (its median broke `min` / `max`).
---@param step Testing.Sheet.Step
---@param values number[]
---@return Testing.Sheet.Measure measure, string|nil reason
function M.measure_of(step, values)
  local m = {
    name = step.name,
    value = M.median(values),
    values = values,
    unit = step.unit,
    min = step.min,
    max = step.max,
  }
  local text = M.measure_text(m)
  if step.max and m.value > step.max then
    return m, ("%s: above the max"):format(text)
  end
  if step.min and m.value < step.min then
    return m, ("%s: below the min"):format(text)
  end
  return m, nil
end

---The median of numbers (the mean of the middle two of an even count).
---@param values number[]
---@return number
function M.median(values)
  local v = vim.deepcopy(values)
  table.sort(v)
  local n = #v
  if n % 2 == 1 then
    return v[(n + 1) / 2]
  end
  return (v[n / 2] + v[n / 2 + 1]) / 2
end

---A number of a measure as it is read: at most 4 significant digits.
---@param v number
---@return string
local function num(v)
  return (("%.4g"):format(v))
end

---What a measure says, on one line: `gopath (VeryLazy) = 12.3 ms (median of 3: 11.9, 12.3, 14; max 20)`.
---@param m Testing.Sheet.Measure
---@return string
function M.measure_text(m)
  local unit = m.unit and (" " .. m.unit) or ""
  local parts = {}
  if #m.values > 1 then
    parts[#parts + 1] = ("median of %d: %s"):format(
      #m.values,
      table.concat(vim.tbl_map(num, m.values), ", ")
    )
  end
  if m.min then
    parts[#parts + 1] = "min " .. num(m.min)
  end
  if m.max then
    parts[#parts + 1] = "max " .. num(m.max)
  end
  return ("%s = %s%s%s"):format(
    m.name,
    num(m.value),
    unit,
    #parts > 0 and (" (" .. table.concat(parts, "; ") .. ")") or ""
  )
end

---Read a sheet file as data (empty environment) and validate it.
---@param path string
---@return Testing.Sheet|nil sheet, string|nil err
function M.load(path)
  if path:match("%.case%.json$") then
    -- a case of the editor (`testing-case/1`) is a sheet as data
    return require("testing.case").load_sheet(path)
  end
  local f = io.open(path, "rb")
  if not f then
    return nil, "cannot read " .. path
  end
  local text = f:read(M.MAX_BYTES + 1) or ""
  f:close()
  if #text > M.MAX_BYTES then
    return nil, ("%s is larger than %d bytes"):format(path, M.MAX_BYTES)
  end
  local s, err = M.load_text(text, path)
  if not s then
    return nil, err
  end
  s.path = path
  return s, nil
end

---Run the text of a data file (a sheet, the feature catalog) with an empty environment and under the instruction
---limit, and return what it returns; `name` stands for the file in messages, `what` names it in the message of a loop.
---@param text string
---@param name string
---@param what string
---@return any value, string|nil err
function M.load_data(text, name, what)
  if #text > M.MAX_BYTES then
    return nil, ("%s is larger than %d bytes"):format(name, M.MAX_BYTES)
  end
  local chunk, perr = load(text, "@" .. name, "t", {})
  if not chunk then
    return nil, tostring(perr)
  end
  -- data never needs a million instructions: a loop in a sheet (an AI's draft too) ends instead of hanging the reader
  local old_hook, old_mask, old_count = debug.gethook()
  debug.sethook(function()
    error(("%s: reading the %s takes too long (a loop?)"):format(name, what), 0)
  end, "", M.MAX_LOAD_INSTRUCTIONS)
  local ok, value = pcall(chunk)
  if old_hook then
    debug.sethook(old_hook, old_mask, old_count)
  else
    debug.sethook()
  end
  if not ok then
    return nil, tostring(value) -- already starts with `<path>:<line>:` (the chunk name)
  end
  return value, nil
end

---Read the text of a sheet as data (empty environment) and validate it; `name` stands for the file in messages.
---@param text string
---@param name string
---@return Testing.Sheet|nil sheet, string|nil err
function M.load_text(text, name)
  local value, derr = M.load_data(text, name, "sheet")
  if derr then
    return nil, derr
  end
  local path = name
  local s, err = M.validate(value)
  if not s then
    return nil, ("%s: %s"):format(path, err)
  end
  return s, nil
end

---The files below `dir` whose name matches `pattern`, sorted.
---@param dir string
---@param pattern string
---@return string[]
local function files_below(dir, pattern)
  local out = {}
  if vim.fn.isdirectory(dir) == 0 then
    return out
  end
  for name, kind in testing_paths.dir(dir, { depth = 4 }) do
    if (kind == "file" or kind == "link") and name:match(pattern) then
      out[#out + 1] = dir .. "/" .. name
    end
  end
  table.sort(out)
  return out
end

---The sheet files below `dir`, sorted (`*.sheet.lua`); for a `TESTS/sheets` folder also the cases of the editor next
---to it (`TESTS/cases/*.case.json`, `testing-case/1`), after the sheets.
---@param dir string
---@return string[]
function M.files(dir)
  dir = testing_paths.norm(dir)
  local out = files_below(dir, "%.sheet%.lua$")
  if vim.fs.basename(dir) == "sheets" then
    vim.list_extend(out, files_below(vim.fs.dirname(dir) .. "/cases", "%.case%.json$"))
  end
  return out
end

---The name of a sheet or case file without its folder and ending: `float` of `TESTS/sheets/float.sheet.lua`.
---@param path string
---@return string
function M.base_name(path)
  local base = vim.fs.basename(tostring(path))
  return (base:gsub("%.sheet%.lua$", ""):gsub("%.case%.json$", ""))
end

---The name of the spec case that runs a sheet; the report finds the last result by it.
---@param s Testing.Sheet|string
---@return string
function M.spec_name(s)
  return "sheet:" .. (type(s) == "table" and s.id or s)
end

---The value of an action as one text: a desktop `wait` asks about a name, a state and a value.
---@param v any
---@return string|number
function M.value_text(v)
  if type(v) ~= "table" then
    return v
  end
  if v[1] ~= nil then
    -- the stages of one element, the primary one first
    return table.concat(vim.tbl_map(M.value_text, v), " or ")
  end
  if v.require ~= nil and v.fn ~= nil then
    -- the function of a `call` step
    return ("%s.%s"):format(tostring(v.require), tostring(v.fn))
  end
  if v.from ~= nil and v.to ~= nil then
    -- a `drag` step: where from, where to
    return ("%s -> %s"):format(tostring(v.from), tostring(v.to))
  end
  if v.role ~= nil then
    -- a target in a page: by role and accessible name
    return v.name ~= nil and ("role=%s %q"):format(v.role, v.name) or ("role=%s"):format(v.role)
  end
  if v.text ~= nil and next(v, next(v)) == nil then
    -- a target in a page by its text (an `hl` step always names something to check besides it)
    return ("text %q"):format(v.text)
  end
  if v.name == nil and v.contains == nil and (v.text ~= nil or v.row ~= nil) then
    -- an `hl` step: the place, then what must hold, in a fixed order
    local parts = {
      v.text and ("%q"):format(v.text) or ("%d,%d"):format(v.row, v.col or 1),
    }
    if v.cols then
      parts[1] = parts[1] .. ("+%d"):format(v.cols)
    end
    for _, k in ipairs({ "group", "fg", "bg", "sp" }) do
      if v[k] ~= nil then
        parts[#parts + 1] = ("%s=%s"):format(k, v[k])
      end
    end
    for _, k in ipairs(require("testing.screen").HL_STYLES) do
      if v[k] ~= nil then
        parts[#parts + 1] = (v[k] and "" or "not ") .. k
      end
    end
    return table.concat(parts, " ")
  end
  local parts = { v.contains ~= nil and ("contains %q"):format(v.contains) or tostring(v.name) }
  if v.state ~= nil then
    parts[#parts + 1] = "state=" .. tostring(v.state)
  end
  if v.focus ~= nil then
    parts[#parts + 1] = "focus=" .. tostring(v.focus)
  end
  if v.value ~= nil then
    parts[#parts + 1] = "value=" .. tostring(v.value)
  end
  if v.text ~= nil then
    parts[#parts + 1] = ("text=%q"):format(v.text)
  end
  if v.window ~= nil then
    parts[#parts + 1] = ("in %q"):format(v.window)
  end
  return table.concat(parts, " ")
end

---The remark on a step that found its element only by a later stage of its target.
---@param step Testing.Sheet.Step
---@param n integer The number of the step.
---@param stage integer Which stage found it (2 and on).
---@return string
function M.fallback_note(step, n, stage)
  for _, a in ipairs(M.ACTIONS) do
    local stages = step[a]
    if type(stages) == "table" and stages[1] ~= nil then
      return ("WARNING: step %d, %s: found by fallback stage %d of %d (%s); update the primary locator (%s)"):format(
        n,
        a,
        stage,
        #stages,
        tostring(M.value_text(stages[stage] or "?")),
        tostring(M.value_text(stages[1]))
      )
    end
  end
  return ("WARNING: step %d: found by fallback stage %d; update the primary locator"):format(
    n,
    stage
  )
end

---@param step Testing.Sheet.Step
---@return string
local function describe(step)
  for _, a in ipairs(M.ACTIONS) do
    if step[a] ~= nil then
      -- one short line: a multi-line `wait`/`lua` would push the reason off the first line
      local value = tostring(M.value_text(step[a])):gsub("%s+", " ")
      -- cut by character, not byte: half a multi-byte character is invalid UTF-8 (JUnit XML)
      if vim.fn.strchars(value) > 60 then
        value = vim.fn.strcharpart(value, 0, 57) .. "..."
      end
      local what = ("%s %s"):format(a, value)
      local note = step.note and step.note:gsub("%s+", " ")
      return note and (note .. " (" .. what .. ")") or what
    end
  end
  return "?"
end

---Run a sheet: one child editor per size, the steps in order; the first failed step ends that size. The rpc engine
---is the loop over `testing.sheet.session`; the browser engine runs its plan in one go through the same step function
---of its runner (the suite has no use for a command channel that could hang).
---@param s Testing.Sheet
---@param opts? { root?: string, update?: boolean, ci?: boolean, spawn?: table }
---@return Testing.Sheet.Result
function M.run(s, opts)
  opts = opts or {}
  -- (a question has no answer here: the plan and the loop pass over it, `judge` keeps it)
  -- a browser sheet with the real clipboard goes step by step: the clipboard is read and set in this process; a live
  -- one too: its gate, its masks and its hosts are the driver's (`testing.sheet.driver_proc`)
  -- a sheet on a phone (`device`) too: its run ends with the connection, not with a browser of its own
  -- one with a `control` step too: the number and the secret of the app are read in this process, between two steps of
  -- the page
  -- one that keeps a value too: `${name}` is filled in here, once for every engine (`testing.sheet.keep`)
  if
    s.engine == "browser"
    and not s.live
    and not s.device
    and not require("testing.sheet.clipboard").uses(s)
    and not require("testing.sheet.control").uses(s)
    and not require("testing.sheet.keep").uses(s)
  then
    return require("testing.sheet.browser").run(s, opts)
  end
  local session = require("testing.sheet.session").open(s, opts)
  local ran, err = pcall(function()
    while session:peek() do
      session:step()
    end
  end)
  -- also when the time limit of the case raised out of a step: what the run took from the machine is given back
  session:close()
  if not ran then
    error(require("testing.sheet.clipboard").with_error(err, session.clipboard_error), 0)
  end
  return session:result()
end

---@param target string|Testing.Sheet
---@param opts? table
---@return Testing.Sheet|nil sheet, Testing.Sheet.Result|string result_or_err
local function load_and_run(target, opts)
  if type(target) ~= "string" then
    return target, M.run(target, opts)
  end
  local s, err = M.load(target)
  if not s then
    return nil, tostring(err)
  end
  return s, M.run(s, opts)
end

---Every failed step on the FIRST line: the state and the report keep only that line of a message.
---@param s Testing.Sheet
---@param res Testing.Sheet.Result
---@return string
local function failed_text(s, res)
  -- the first line of each failure (size, step, reason) on the first line; details such as a
  -- snapshot diff follow on the lines below
  local firsts, details = {}, {}
  for _, f in ipairs(res.failures) do
    local first, more = f:match("^([^\n]*)\n?(.*)$")
    firsts[#firsts + 1] = first
    if more and more ~= "" then
      details[#details + 1] = more
    end
  end
  local text = ("test sheet %s failed: %s"):format(s.id, table.concat(firsts, "; "))
  if #details > 0 then
    text = text .. "\n" .. table.concat(details, "\n")
  end
  return text
end
M._failed_text = failed_text -- for the spec
M._describe = describe -- for the spec

---The remarks of a result go into the notes of the case that runs it, or are printed where no such case is.
---@param s Testing.Sheet
---@param res Testing.Sheet.Result
local function say_notes(s, res)
  local policy = require("testing.policy")
  for _, note in ipairs(res.notes or {}) do
    local text = ("sheet %s: %s"):format(s.id, note)
    if not policy.note(text) then
      print(policy.NOTE .. text)
    end
  end
end

---Run a sheet and raise on a failure (busted style specs): `it(sheet.spec_name(s), function() sheet.check(path) end)`.
---@param target string|Testing.Sheet A path or a loaded sheet.
---@param opts? table As `run`.
---@return Testing.Sheet.Result
function M.check(target, opts)
  local s, res = load_and_run(target, opts)
  if not s then
    error("test sheet: " .. tostring(res), 2)
  end
  ---@cast res Testing.Sheet.Result
  say_notes(s, res)
  if not res.ok then
    error(failed_text(s, res), 2)
  end
  if res.status == "skip" then
    print("n/a  " .. tostring(res.skipped))
  end
  return res
end

---Run a sheet and hand the verdict to the harness: `ok_fn(ok, message)`.
---@param ok_fn fun(ok: boolean, msg?: string): any
---@param target string|Testing.Sheet
---@param opts? table As `run`.
---@return boolean ok, Testing.Sheet.Result|string result
function M.expect(ok_fn, target, opts)
  local s, res = load_and_run(target, opts)
  if not s then
    ok_fn(false, "test sheet: " .. tostring(res))
    return false, res
  end
  ---@cast res Testing.Sheet.Result
  say_notes(s, res)
  if res.status == "skip" then
    print("n/a  " .. tostring(res.skipped))
  end
  local msg = res.ok and ("test sheet %s: %s"):format(s.id, res.status) or failed_text(s, res)
  ok_fn(res.ok, msg)
  return res.ok, res
end

return M
