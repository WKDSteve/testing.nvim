---@module 'testing.sheet.catalog'
---@brief The steps of a sheet as data: each action, the engines it runs in, its fields with type, bounds and a short
---description. `testing.sheet` takes its list of actions and the actions of each engine from here, so the catalog
---and what loading a sheet accepts cannot drift apart; `testing call steps` prints it as `testing-sheet-steps/1`, from
---which an editor builds its controls instead of copying them.
---@description
--- Field types (`M.TYPES`): `string`, `name` (letters, digits, `_`, `-`: a part of a file name), `keys` (Neovim's
--- `nvim_input` notation in an rpc sheet, a key chord such as `Control+k` in a page), `selector` (CSS), `element` (an
--- accessible name in a desktop sheet), `lua` (an expression or a chunk in the child editor), `js` (an expression in
--- the page), `want` (a desktop `wait`/`expect`: an accessible name, or `{ name|contains, state, focus, value, text,
--- window }`),
--- `call_target` (a function of the project: `{ require = module, fn = name }`), `json` and `json_list` (JSON values),
--- `var` (the name of a kept value), `ms` (whole milliseconds), `integer`, `number`, `boolean`, `enum` (one of
--- `values`), `true` (only `true`), `selector_or_false`, `table` (a structure of its own, described in `summary`).

local M = {}

M.SCHEMA = "testing-sheet-steps/1"

---The longest wait, timeout or settle of a step (ms): an endless one is a mistake, not a check.
M.MAX_MS = 10 * 60 * 1000
---The most runs of a `measure` step.
M.MAX_RUNS = 20
---The highest exit code of an `exit` step (Windows: 32 bits, `0xC0000005` is an access violation).
M.MAX_EXIT = 4294967295
---The longest `pause` step (ms): a fixed wait is for one poll or debounce, not a way to sit a run out.
M.MAX_PAUSE_MS = 60 * 1000
---The most icons a `tray` step counts.
M.MAX_ICONS = 20

M.ENGINES = { "rpc", "pty", "browser", "webview", "desktop" }

---@type table<string, { lua: string, summary: string }>
M.TYPES = {
  string = { lua = "string", summary = "a text" },
  name = { lua = "string", summary = "letters, digits, '_' and '-' (a part of a file name)" },
  var = {
    lua = "string",
    summary = "a name for ${name}: letters, digits and '_', from a letter, at most 30",
  },
  keys = {
    lua = "string",
    summary = "keys: nvim_input notation (rpc), Vim notation as terminal bytes (pty), a chord such as Control+k (page, desktop)",
  },
  selector = { lua = "string", summary = "a CSS selector" },
  selector_list = {
    lua = "table",
    summary = "a list of CSS selectors of iframes, the outermost first",
  },
  target = {
    lua = "string|table",
    summary = "a CSS selector, { role = r, name = n } (the accessible name) or { text = t }",
  },
  js_or_target = {
    lua = "string|table",
    summary = "a JavaScript expression, or a target ({ role, name } or { text }) that must be visible",
  },
  element = { lua = "string", summary = "the accessible name of an element (desktop)" },
  route = {
    lua = "string",
    summary = "a route of the app's control interface, from / (/api/pult/state)",
  },
  lua = { lua = "string", summary = "Lua in the child editor" },
  js = { lua = "string", summary = "a JavaScript expression in the page" },
  want = {
    lua = "string|table",
    summary = "an accessible name, or { name|contains, state, focus, value, text, window }",
  },
  ms = { lua = "number", summary = "whole milliseconds" },
  integer = { lua = "number", summary = "a whole number" },
  number = { lua = "number", summary = "a finite number" },
  boolean = { lua = "boolean", summary = "true or false" },
  enum = { lua = "string", summary = "one of the values" },
  ["true"] = { lua = "boolean", summary = "only true" },
  selector_or_false = { lua = "string|boolean", summary = "a CSS selector, or false" },
  table = { lua = "table", summary = "a structure, see the field" },
  call_target = {
    lua = "table",
    summary = 'a function: { require = "mylib.math", fn = "add" } (fn may be a dotted path)',
  },
  json = { lua = "string|number|boolean|table", summary = "a JSON value" },
  json_list = { lua = "table", summary = "a JSON array (no null)" },
}

---@class Testing.Sheet.Catalog.Field
---@field name string
---@field type string A key of `M.TYPES`.
---@field required? boolean
---@field min? number
---@field max? number
---@field values? string[] An `enum`'s values.
---@field by_engine? table<string, string> Another type in these engines (`wait`: `js` in a page).
---@field summary string

---@class Testing.Sheet.Catalog.Step
---@field action string The field that names the step's action.
---@field engines string[]
---@field summary string
---@field fields Testing.Sheet.Catalog.Field[] The action's own field first, then the others; `note` belongs to every step.

local function ms(name, summary, required)
  return {
    name = name,
    type = "ms",
    required = required,
    min = 1,
    max = M.MAX_MS,
    summary = summary,
  }
end
local TIMEOUT = ms("timeout", "how long it may take")
-- of the steps that take a target in a page
local FRAMES = {
  name = "frames",
  type = "selector_list",
  summary = "browser, webview: the iframes from the top document to the element, for this step alone",
}

---Every action, in the order a sheet's error names them.
---@type Testing.Sheet.Catalog.Step[]
M.STEPS = {
  {
    action = "keys",
    engines = { "rpc", "pty" },
    summary = "type keys (mappings apply); waits until the typeahead is empty",
    fields = {
      { name = "keys", type = "keys", required = true, summary = "the keys, nvim_input notation" },
      ms("timeout", "the RPC limit of keys that run a command"),
      {
        name = "ignore_errmsg",
        type = "boolean",
        summary = "an error message of the keys is no failure",
      },
    },
  },
  {
    action = "input",
    engines = { "rpc" },
    summary = "queue keys through nvim_input and go on at once (into insert mode, to answer a prompt)",
    fields = {
      { name = "input", type = "keys", required = true, summary = "the keys, nvim_input notation" },
    },
  },
  {
    action = "lua",
    engines = { "rpc", "pty" },
    summary = "run Lua in the child editor",
    fields = {
      { name = "lua", type = "lua", required = true, summary = "a Lua chunk" },
      ms("timeout", "the RPC limit of the chunk"),
    },
  },
  {
    action = "call",
    engines = { "rpc" },
    summary = "call a function of the project in the child editor and check what it returns",
    fields = {
      { name = "call", type = "call_target", required = true, summary = "the function" },
      { name = "args", type = "json_list", summary = "its arguments, in order" },
      {
        name = "returns",
        type = "json",
        summary = "what its first result must be (matcher error: a part of the message)",
      },
      {
        name = "matcher",
        type = "enum",
        values = { "deep_eq", "eq", "error", "type" },
        summary = "how it is compared (default deep_eq; eq is ==; type: returns names a Lua type)",
      },
      {
        name = "save",
        type = "string",
        summary = "keep the first result as a global of this name for later steps",
      },
      ms("timeout", "the RPC limit of the call"),
    },
  },
  {
    action = "settle",
    engines = { "rpc", "pty" },
    summary = "wait until the child is quiet (no handle, no scheduled callback), at most this long",
    fields = { ms("settle", "the most to wait", true) },
  },
  {
    action = "steady",
    engines = { "rpc", "pty" },
    summary = "wait until the screen stayed unchanged this long",
    fields = { ms("steady", "how long the screen must not change", true), TIMEOUT },
  },
  {
    action = "wait",
    engines = { "rpc", "pty", "browser", "webview", "desktop" },
    summary = "wait until a condition holds",
    fields = {
      {
        name = "wait",
        type = "lua",
        required = true,
        by_engine = { browser = "js_or_target", webview = "js_or_target", desktop = "want" },
        summary = "the condition",
      },
      ms("timeout", "how long to wait (one poll may take as long)"),
      FRAMES,
    },
  },
  {
    action = "expect",
    engines = { "rpc", "pty", "browser", "webview", "desktop" },
    summary = "check a condition now",
    fields = {
      {
        name = "expect",
        type = "lua",
        required = true,
        by_engine = { browser = "js", webview = "js", desktop = "want" },
        summary = "the condition",
      },
      ms("timeout", "rpc: the RPC limit of the call"),
    },
  },
  {
    action = "screen",
    engines = { "rpc", "pty" },
    summary = "compare the screen with its stored snapshot",
    fields = {
      { name = "screen", type = "name", required = true, summary = "the snapshot's name" },
      {
        name = "masks",
        type = "table",
        summary = "parts of the screen left out (patterns or { row, col, cols })",
      },
      {
        name = "cursor",
        type = "boolean",
        summary = "the cursor position belongs to the snapshot",
      },
      { name = "mode", type = "boolean", summary = "the mode belongs to the snapshot" },
      {
        name = "groups",
        type = "boolean",
        summary = "the highlight groups belong to the snapshot",
      },
    },
  },
  {
    action = "open",
    engines = { "browser" },
    summary = "open a page",
    fields = {
      {
        name = "open",
        type = "string",
        required = true,
        summary = "a URL or a file below the root",
      },
    },
  },
  {
    action = "press",
    engines = { "browser", "webview", "desktop" },
    summary = "press a key chord",
    fields = {
      { name = "press", type = "keys", required = true, summary = "the chord, e.g. Control+k" },
    },
  },
  {
    action = "click",
    engines = { "browser", "webview", "desktop" },
    summary = "click an element",
    fields = {
      {
        name = "click",
        type = "target",
        required = true,
        by_engine = { desktop = "element" },
        summary = "the element",
      },
      FRAMES,
    },
  },
  {
    action = "tap",
    engines = { "browser" },
    summary = "tap an element with a finger (needs `touch = true` in the sheet)",
    fields = { { name = "tap", type = "target", required = true, summary = "the element" }, FRAMES },
  },
  {
    action = "hover",
    engines = { "browser", "webview" },
    summary = "move the pointer over an element (a later shot shows :hover)",
    fields = {
      { name = "hover", type = "target", required = true, summary = "the element" },
      FRAMES,
    },
  },
  {
    action = "drag",
    engines = { "browser" },
    summary = "drag one element onto another",
    fields = {
      {
        name = "drag",
        type = "table",
        required = true,
        summary = "{ from = selector, to = selector }",
      },
    },
  },
  {
    action = "focus",
    engines = { "browser", "webview" },
    summary = "give an element the keyboard focus",
    fields = {
      { name = "focus", type = "target", required = true, summary = "the element" },
      FRAMES,
    },
  },
  {
    action = "fill",
    engines = { "browser", "webview", "desktop" },
    summary = "clear a field and enter a text",
    fields = {
      {
        name = "fill",
        type = "target",
        required = true,
        by_engine = { desktop = "element" },
        summary = "the field",
      },
      { name = "value", type = "string", required = true, summary = "the text" },
      FRAMES,
    },
  },
  {
    action = "blur",
    engines = { "browser", "webview" },
    summary = "take the keyboard focus from whatever has it",
    fields = { { name = "blur", type = "true", required = true, summary = "true" } },
  },
  {
    action = "frame",
    engines = { "browser", "webview" },
    summary = "act in an iframe from now on (false: the window again)",
    fields = {
      {
        name = "frame",
        type = "selector_or_false",
        required = true,
        summary = "the iframe, or false",
      },
    },
  },
  {
    action = "scheme",
    engines = { "browser" },
    summary = "the page's prefers-color-scheme from now on",
    fields = {
      {
        name = "scheme",
        type = "enum",
        required = true,
        values = { "light", "dark" },
        summary = "the scheme",
      },
    },
  },
  {
    action = "shot",
    engines = { "rpc", "browser", "webview", "desktop" },
    summary = "take a screenshot",
    fields = {
      { name = "shot", type = "name", required = true, summary = "a part of the file name" },
    },
  },
  {
    action = "toggle",
    engines = { "desktop" },
    summary = "toggle a check box or switch",
    fields = { { name = "toggle", type = "element", required = true, summary = "the element" } },
  },
  {
    action = "set",
    engines = { "desktop" },
    summary = "set a slider or a number field",
    fields = {
      { name = "set", type = "element", required = true, summary = "the element" },
      { name = "value", type = "number", required = true, summary = "the value" },
    },
  },
  {
    action = "window",
    engines = { "rpc", "desktop" },
    summary = "wait until a window of another program comes up with this in its title (one open before the run does not count)",
    fields = {
      { name = "window", type = "string", required = true, summary = "a part of its title" },
      {
        name = "process",
        type = "table",
        required = true,
        summary = 'the programs it may belong to, by process name ({ "PDFelement", "msedge" })',
      },
      {
        name = "state",
        type = "enum",
        values = { "visible", "front", "minimized" },
        summary = "how it must be (default visible)",
      },
      ms("timeout", "how long to wait (default 15000)"),
    },
  },
  {
    action = "close",
    engines = { "rpc", "desktop" },
    summary = "close the one window of another program (never a kill; outside a desktop sheet only one that came up in the run)",
    fields = {
      { name = "close", type = "string", required = true, summary = "a part of its title" },
      ms("timeout", "how long to wait for the window"),
    },
  },
  {
    action = "tray",
    engines = { "desktop" },
    summary = "the icon of the app in the notification area: how many there are, a click on it, or an entry of its menu",
    fields = {
      { name = "tray", type = "string", required = true, summary = "a part of its tooltip" },
      {
        name = "count",
        type = "integer",
        min = 0,
        max = M.MAX_ICONS,
        summary = "how many such icons there must be (default 1; 0: none)",
      },
      { name = "activate", type = "true", summary = "true: what a click on the icon does" },
      { name = "item", type = "string", summary = "the entry of the icon's menu to choose" },
      ms("timeout", "how long the icons may take to be there (default 2000)"),
    },
  },
  {
    action = "notice",
    engines = { "desktop" },
    summary = "wait until a notification of the app is on the screen",
    fields = {
      {
        name = "notice",
        type = "string",
        required = true,
        summary = "the sender as the notification names it",
      },
      { name = "title", type = "string", summary = "a part of its title" },
      { name = "text", type = "string", summary = "a part of its text" },
      ms("timeout", "how long to wait (default 5000)"),
    },
  },
  {
    action = "exit",
    engines = { "desktop" },
    summary = "wait until the app has ended by itself with this exit code",
    fields = {
      {
        name = "exit",
        type = "integer",
        required = true,
        min = 0,
        max = M.MAX_EXIT,
        summary = "the exit code (0: success)",
      },
      ms("timeout", "how long it may take to end (default 5000)"),
    },
  },
  {
    action = "pause",
    engines = { "desktop" },
    summary = "wait a fixed time: for what must not change while the app polls or draws again",
    fields = {
      {
        name = "pause",
        type = "ms",
        required = true,
        min = 1,
        max = M.MAX_PAUSE_MS,
        summary = "how long (ms)",
      },
    },
  },
  {
    action = "procs",
    engines = { "webview", "desktop" },
    summary = "no shell and no console window of the app up to here",
    fields = {
      { name = "procs", type = "enum", required = true, values = { "clean" }, summary = "clean" },
    },
  },
  {
    action = "control",
    engines = { "browser", "webview", "desktop" },
    summary = "a number the app says through its control interface (sheets.apps control), checked",
    fields = {
      {
        name = "control",
        type = "route",
        required = true,
        summary = "a route of the app from / (/api/pult/state)",
      },
      {
        name = "at",
        type = "string",
        required = true,
        summary = "where the number is: keys and list positions (from 1) joined by . (inputs.1.peak_db)",
      },
      { name = "min", type = "number", summary = "the least it may be" },
      { name = "max", type = "number", summary = "the most it may be" },
      ms("timeout", "how long it may take to hold (read again and again)"),
    },
  },
  {
    action = "copy",
    engines = { "rpc", "pty", "browser", "webview", "desktop" },
    summary = 'put something on the real clipboard, as another program copies it (the sheet says clipboard = "real"; what it held comes back after the run)',
    fields = {
      {
        name = "copy",
        type = "string",
        required = true,
        summary = 'the plain text ("" for none)',
      },
      {
        name = "html",
        type = "string",
        summary = "the HTML besides, a fragment (the header of the format is made here)",
      },
      { name = "image", type = "string", summary = "a PNG besides, a path below the project root" },
    },
  },
  {
    action = "clipboard",
    engines = { "rpc", "pty", "browser", "webview", "desktop" },
    summary = 'read a format of the real clipboard and check it (the sheet says clipboard = "real")',
    fields = {
      {
        name = "clipboard",
        type = "enum",
        required = true,
        values = { "text", "html", "image" },
        summary = "the format",
      },
      {
        name = "match",
        type = "string",
        summary = "a Lua pattern the text, the HTML fragment or the image's <width>x<height> holds (default: the format is there)",
      },
      ms("timeout", "how long it may take to hold (read again and again)"),
    },
  },
  {
    action = "ask",
    engines = { "rpc", "pty", "browser", "webview", "desktop" },
    summary = "a question to a person (a judge criterion when nobody steps)",
    fields = { { name = "ask", type = "string", required = true, summary = "the question" } },
  },
  {
    action = "see",
    engines = { "pty" },
    summary = "wait until the terminal shows a text (plain, anywhere on the screen)",
    fields = {
      { name = "see", type = "string", required = true, summary = "the text" },
      ms("timeout", "how long to wait"),
    },
  },
  {
    action = "cell",
    engines = { "pty" },
    summary = "wait until the text at a cell of the terminal starts with this (a wide character takes two cells)",
    fields = {
      { name = "cell", type = "string", required = true, summary = "the text from that cell on" },
      { name = "row", type = "integer", required = true, min = 1, summary = "the row, from 1" },
      { name = "col", type = "integer", required = true, min = 1, summary = "the cell, from 1" },
      ms("timeout", "how long to wait"),
    },
  },
  {
    action = "send",
    engines = { "pty" },
    summary = "write raw bytes into the terminal (a terminal protocol's keys: CSI u, modifyOtherKeys)",
    fields = {
      {
        name = "send",
        type = "string",
        required = true,
        summary = "the bytes: \\e, \\xHH, \\r, \\n, \\t, \\a, \\\\ for what is no printable character",
      },
      ms("timeout", "how long the child may take to read them"),
      {
        name = "ignore_errmsg",
        type = "boolean",
        summary = "an error message they leave does not fail the step",
      },
    },
  },
  {
    action = "stream",
    engines = { "pty" },
    summary = "wait for a byte sequence in what the program wrote since the last keys or send (an image, an OSC)",
    fields = {
      {
        name = "stream",
        type = "string",
        required = true,
        summary = "the bytes, in the notation of send",
      },
      {
        name = "absent",
        type = "boolean",
        summary = "the sequence does not come within timeout",
      },
      {
        name = "row",
        type = "integer",
        min = 1,
        summary = "the row of the cell it belongs to (the cursor move around it)",
      },
      {
        name = "col",
        type = "integer",
        min = 1,
        summary = "the col of the cell it belongs to",
      },
      ms("timeout", "how long to wait"),
    },
  },
  {
    action = "restart",
    engines = { "rpc" },
    summary = "quit the child and start it again in the same sandbox",
    fields = {
      { name = "restart", type = "true", required = true, summary = "true" },
      { name = "args", type = "table", summary = "its command line (+cmd, -c, --cmd, files)" },
    },
  },
  {
    action = "rebaseline",
    engines = { "rpc", "pty" },
    summary = "take the handles active now as the quiet of settle",
    fields = { { name = "rebaseline", type = "true", required = true, summary = "true" } },
  },
  {
    action = "hl",
    engines = { "rpc" },
    summary = "check the highlight of a place on the screen",
    fields = {
      {
        name = "hl",
        type = "table",
        required = true,
        summary = "{ text | row, col[, cols], group, fg, bg, sp, bold, italic, ... }",
      },
    },
  },
  {
    action = "prompt",
    engines = { "rpc", "pty" },
    summary = "wait until the child shows this prompt",
    fields = {
      {
        name = "prompt",
        type = "enum",
        required = true,
        values = { "hit-enter", "more", "confirm" },
        summary = "the prompt",
      },
      TIMEOUT,
    },
  },
  {
    action = "measure",
    engines = { "rpc", "pty", "browser" },
    summary = "measure a number",
    fields = {
      {
        name = "measure",
        type = "lua",
        required = true,
        by_engine = { browser = "js" },
        summary = "an expression that gives a number",
      },
      {
        name = "name",
        type = "string",
        required = true,
        summary = "what is measured (at most 60)",
      },
      { name = "min", type = "number", summary = "the least it may be" },
      { name = "max", type = "number", summary = "the most it may be" },
      { name = "unit", type = "string", summary = "its unit (at most 16 bytes)" },
      {
        name = "runs",
        type = "integer",
        min = 1,
        max = M.MAX_RUNS,
        summary = "how often, the median counts",
      },
      ms("timeout", "the limit of one reading"),
    },
  },
  {
    action = "keep",
    engines = { "rpc", "browser", "webview" },
    summary = "read a value and keep it under a name: ${name} in the texts of the steps after it",
    fields = {
      {
        name = "keep",
        type = "lua",
        required = true,
        by_engine = { browser = "js_or_target", webview = "js_or_target" },
        summary = "what is read, a text or a number (of a target: its text, of a field its value)",
      },
      { name = "as", type = "var", required = true, summary = "the name of the value" },
      ms("timeout", "a target: how long to wait for it; rpc: the RPC limit of the call"),
      FRAMES,
    },
  },
}

---@class Testing.Sheet.Catalog.Word
---@field name string
---@field args { name: string, type: string, optional?: boolean }[]
---@field returns string `boolean`, `string`, `integer` or `true` (an error when it does not hold).
---@field summary string

---The check words of the child editor (`testing.sheet.words`), for the `lua`, `wait` and `expect` steps of an rpc
---sheet: `setup = { module = "testing.sheet.words" }` makes them globals. The form "word + values" of a dropdown.
---@type Testing.Sheet.Catalog.Word[]
M.WORDS = {
  {
    name = "noted",
    args = { { name = "part", type = "string" } },
    returns = "boolean",
    summary = "a message so far (vim.notify, :messages) holds part",
  },
  { name = "forget", args = {}, returns = "true", summary = "forget the messages so far" },
  {
    name = "text",
    args = { { name = "buf", type = "integer", optional = true } },
    returns = "string",
    summary = "the lines of a buffer (default the current one), joined by a newline",
  },
  {
    name = "line",
    args = { { name = "n", type = "integer", optional = true } },
    returns = "string",
    summary = "line n of the current buffer (default the cursor's line)",
  },
  {
    name = "on_screen",
    args = { { name = "part", type = "string" } },
    returns = "boolean",
    summary = "the screen shows part (within one row)",
  },
  {
    name = "floats",
    args = {},
    returns = "integer",
    summary = "how many floating windows the tab has",
  },
  {
    name = "float_text",
    args = {},
    returns = "string",
    summary = "the text of the first floating window",
  },
  {
    name = "fresh",
    args = { { name = "lines", type = "string", optional = true } },
    returns = "true",
    summary = "a new scratch buffer with these lines (any number), the cursor on the first",
  },
  {
    name = "has",
    args = { { name = "text", type = "string" }, { name = "part", type = "string" } },
    returns = "true",
    summary = "text holds part, else an error that shows the text",
  },
  {
    name = "eq",
    args = { { name = "got", type = "any" }, { name = "want", type = "any" } },
    returns = "true",
    summary = "got equals want (deep), else an error that says what came",
  },
}

---The field every step may have.
---@type Testing.Sheet.Catalog.Field
M.NOTE = { name = "note", type = "string", summary = "what the step is for, shown in the report" }

---The model an AI step about this step should take, a hint (`testing.sheet.model`).
---@type Testing.Sheet.Catalog.Field
M.MODEL =
  { name = "model", type = "string", summary = "the model recommended for an AI step, a hint" }

---@return string[]
function M.actions()
  local out = {}
  for _, s in ipairs(M.STEPS) do
    out[#out + 1] = s.action
  end
  return out
end

---The actions of each engine.
---@return table<string, table<string, true>>
function M.engine_actions()
  local out = {}
  for _, e in ipairs(M.ENGINES) do
    out[e] = {}
  end
  for _, s in ipairs(M.STEPS) do
    for _, e in ipairs(s.engines) do
      out[e][s.action] = true
    end
  end
  return out
end

---The document `testing-sheet-steps/1`.
---@return table
function M.document()
  local steps = {}
  for _, s in ipairs(M.STEPS) do
    local fields = {}
    for _, f in ipairs(s.fields) do
      fields[#fields + 1] = vim.deepcopy(f)
    end
    fields[#fields + 1] = vim.deepcopy(M.MODEL)
    fields[#fields + 1] = vim.deepcopy(M.NOTE)
    for _, f in ipairs(fields) do
      f.required = f.required == true
      if f.by_engine then
        f.by_engine = vim.deepcopy(f.by_engine)
      end
    end
    steps[#steps + 1] = {
      action = s.action,
      engines = vim.deepcopy(s.engines),
      summary = s.summary,
      fields = fields,
    }
  end
  local types = {}
  for name, t in pairs(M.TYPES) do
    types[name] = { lua = t.lua, summary = t.summary }
  end
  local words = {}
  for _, w in ipairs(M.WORDS) do
    local args = {}
    for _, a in ipairs(w.args) do
      args[#args + 1] = { name = a.name, type = a.type, optional = a.optional == true }
    end
    words[#words + 1] = { name = w.name, args = args, returns = w.returns, summary = w.summary }
  end
  return {
    schema = M.SCHEMA,
    engines = vim.deepcopy(M.ENGINES),
    types = types,
    steps = steps,
    words = words,
  }
end

return M
