---@module 'testing.sheet.scan'
---@brief `testing sheets scan`: the accessibility tree of a page as a document, each element with the target a step takes.
---@description
--- ```
--- testing sheets scan (--app <id> [--open <url>] | --open <url|file>) [--engine browser|desktop|webview]
---                     [--size <cols>x<rows>] [--wait-ms <n>] [--max <n>] [--root <dir>] [--out <file>]
--- testing sheets scan --windows [--out <file>]
--- testing sheets scan --window <id> [--pick-ms <n>] [--wait-ms <n>] [--max <n>] [--out <file>]
--- ```
---
--- It starts the app of `sheets.apps` in `.testing.lua` as a test sheet does (`--app`; its page is `--open`, which may
--- name `${link}`, else the app's `${link}`), or opens a URL or a file below the root, reads the accessibility tree
--- (the browser engine: Playwright's aria snapshot) and writes `testing-scan/1` (`schemas/testing-scan/1/`): per
--- element its role, accessible name, text, test id (`data-testid`), its parent and depth, and the target a step of
--- the engine takes (`{ role, name }`, a CSS selector of the test id, `{ text }`), with `unique` when that target finds
--- exactly this element and the number of matches when it does not. `suggested` is a name for the target in a module
--- (unique within the document). The testing-desktop editor makes a module from it.
---
--- The engines `desktop` and `webview` take an app (`--app`, no `--open`) and ask their driver (`testing-sheet-driver/1`
--- command `scan`, after `open` as a sheet of that engine does): `desktop` is `sheet-driver` of appkit, UI Automation on
--- Windows; an element's role is its control type in English (`button`, `checkbox`, `text`), its test id the
--- AutomationId, and its target the whole name a desktop step takes (`click = "Save"`), unique when exactly this
--- element below the window has it; `url` is the window's title. `webview` reads the page in the app's WebView2 through
--- `webview_runner.mjs`, roles and names as a webview step finds them (`{ role, name }`, `[data-testid=...]`,
--- `{ text }`).
---
--- `--windows` lists the windows of the running programs (`testing-windows/1`), `--window` reads one of them in place of
--- an app the scan starts, and `--pick-ms` lets the person point at an element of it (`testing.sheet.scan_window`).
---
--- Without `--engine`, `--open` alone is a page (browser) and `--app` takes the engine of the app (`M.engine_of`: the
--- one its sheets take, else `desktop` for an app with a `window`, else `browser`), as the hub of testing-desktop asks.
---
--- Without `--out` the document is one line on stdout. Exit `0` written, `1` the scan failed (the app did not start,
--- the page did not load, the window did not show), `2` bad usage or an untrusted project, `3` a skip: what the engine
--- needs is missing (node, playwright-core, a browser; sheet-driver; msedgedriver), the reason on stderr. It runs the
--- project's `.testing.lua` under the trust gate.

local testing_paths = require("testing.paths")
local M = {}

M.SCHEMA = "testing-scan/1"
M.USAGE = table.concat({
  "usage: testing sheets scan (--app <id> [--open <url>] | --open <url|file>) [--engine browser|desktop|webview]",
  "                           [--size <cols>x<rows>] [--wait-ms <n>] [--max <n>] [--root <dir>] [--out <file>]",
  "       testing sheets scan --windows [--out <file>]",
  "       testing sheets scan --window <id> [--pick-ms <n>] [--wait-ms <n>] [--max <n>] [--out <file>]",
  "  the accessibility tree of the page (or the app's window) as testing-scan/1, each element with the target a step",
  "  takes; desktop and webview take --app only; without --engine an app scans in the engine of its sheets",
  "  --windows lists the windows of the running programs, --window reads one, --pick-ms lets you point in it",
  "  exit 0 written, 1 the scan failed, 2 bad usage, 3 skip (what the engine needs is missing)",
}, "\n")

M.DEFAULT_SIZE = { cols = 1280, rows = 800 }

---The engines whose driver process reads the tree (`testing-sheet-driver/1` command `scan`).
M.DRIVER_ENGINES = { desktop = true, webview = true }

---Letters outside ASCII that a name writes out (UTF-8), so a word stays whole: "Größe" is `groesse`, not `gr_e`.
local LATIN = {
  ["ä"] = "ae",
  ["ö"] = "oe",
  ["ü"] = "ue",
  ["Ä"] = "ae",
  ["Ö"] = "oe",
  ["Ü"] = "ue",
  ["ß"] = "ss",
  ["à"] = "a",
  ["á"] = "a",
  ["â"] = "a",
  ["ã"] = "a",
  ["å"] = "a",
  ["À"] = "a",
  ["Á"] = "a",
  ["Â"] = "a",
  ["è"] = "e",
  ["é"] = "e",
  ["ê"] = "e",
  ["ë"] = "e",
  ["È"] = "e",
  ["É"] = "e",
  ["Ê"] = "e",
  ["ì"] = "i",
  ["í"] = "i",
  ["î"] = "i",
  ["ï"] = "i",
  ["Í"] = "i",
  ["Î"] = "i",
  ["ò"] = "o",
  ["ó"] = "o",
  ["ô"] = "o",
  ["õ"] = "o",
  ["ø"] = "o",
  ["Ó"] = "o",
  ["Ô"] = "o",
  ["ù"] = "u",
  ["ú"] = "u",
  ["û"] = "u",
  ["Ú"] = "u",
  ["Û"] = "u",
  ["ç"] = "c",
  ["Ç"] = "c",
  ["ñ"] = "n",
  ["Ñ"] = "n",
  ["ý"] = "y",
  ["ÿ"] = "y",
}

---The longest name, in characters.
M.SLUG_MAX = 40
---How many words of a name or text a suggestion keeps: enough to tell the elements apart, short enough to read.
M.SLUG_WORDS = 4

---A name for a target in a module: lower case letters, digits and `_`, at most `M.SLUG_MAX` characters, cut at a
---word, never inside one (a single word longer than that is the one exception). `words` keeps at most that many words.
---@param s string
---@param words? integer
---@return string
function M.slug(s, words)
  local text = tostring(s):gsub("[\195\197][\128-\191]", function(ch)
    return LATIN[ch]
  end)
  local out = {}
  local len = 0
  -- not %w: in a locale such as Windows-1252 it takes bytes above 127 too
  for word in text:lower():gmatch("[a-z0-9]+") do
    if words and #out >= words then
      break
    end
    local add = #word + (#out > 0 and 1 or 0)
    if len + add > M.SLUG_MAX then
      if #out == 0 then
        out[1] = word:sub(1, M.SLUG_MAX)
      end
      break
    end
    out[#out + 1] = word
    len = len + add
  end
  return table.concat(out, "_")
end

---Give each element a `suggested` name, unique within the document: from its test id, its name, its text, else its role.
---A test id of digits alone is a number and no name: a WinForms control without a `Name` has its window handle there,
---another one in every run.
---@param elements table[]
function M.suggest(elements)
  local seen = {}
  for _, e in ipairs(elements) do
    local base = ""
    -- not ipairs: a missing test id (nil) would end the loop before the name
    local froms = { e.testid, e.name, e.text, e.role }
    if type(e.testid) == "string" and e.testid:match("^%d+$") then
      froms[1] = nil
    end
    for k = 1, 4 do
      local from = froms[k]
      if type(from) == "string" and from ~= "" then
        -- a test id is a name already: all its words; a name or a text may be a sentence
        base = M.slug(from, k > 1 and M.SLUG_WORDS or nil)
        if base ~= "" then
          break
        end
      end
    end
    if base == "" then
      base = "element"
    end
    local name, n = base, 1
    while seen[name] do
      n = n + 1
      name = ("%s_%d"):format(base, n)
    end
    seen[name] = true
    e.suggested = name
  end
end

---@param argv string[]
---@return table|nil o, string|nil problem
function M.parse(argv)
  ---@type table<string, any>
  local o = { size = vim.deepcopy(M.DEFAULT_SIZE), root = "." }
  local keys = {
    ["--app"] = "app",
    ["--open"] = "open",
    ["--engine"] = "engine",
    ["--size"] = "size",
    ["--wait-ms"] = "wait_ms",
    ["--max"] = "max",
    ["--window"] = "window",
    ["--pick-ms"] = "pick_ms",
    ["--root"] = "root",
    ["--out"] = "out",
  }
  local takes = {}
  for name in pairs(keys) do
    takes[name] = "once"
  end
  local dropped = require("testing.optspec").dropped(argv, takes)
  if dropped then
    return nil, dropped
  end
  local i = 1
  while i <= #argv do
    local a = argv[i]
    local k, v = a:match("^(%-%-[%w-]+)=(.*)$")
    if not k then
      k, v = a, argv[i + 1]
      i = i + 1
    end
    local key = keys[k]
    if a == "-h" or a == "--help" then
      o.help = true
    elseif a == "--windows" then
      -- no value: the argument after it is the next one
      o.windows = true
      i = i - 1
    elseif not key then
      return nil, "unknown argument " .. a
    elseif v == nil or v == "" then
      return nil, k .. " needs a value"
    elseif key == "size" then
      local c, r = v:match("^(%d+)x(%d+)$")
      if not c or tonumber(c) < 1 or tonumber(r) < 1 then
        return nil, "--size: <cols>x<rows>, such as 1280x800"
      end
      o.size = { cols = tonumber(c), rows = tonumber(r) }
      o.sized = true
    elseif key == "window" then
      if not require("testing.sheet.scan_window").split(v) then
        return nil, "--window: an id of `testing sheets scan --windows`"
      end
      o.window = v
    elseif key == "wait_ms" or key == "max" or key == "pick_ms" then
      local n = tonumber(v)
      if not n or n < (key == "wait_ms" and 0 or 1) or n ~= math.floor(n) then
        return nil, k .. ": a whole number"
      end
      if key == "pick_ms" and n > require("testing.sheet.scan_window").PICK_MAX then
        return nil, "--pick-ms: at most " .. require("testing.sheet.scan_window").PICK_MAX
      end
      o[key] = n
    else
      o[key] = v
    end
    i = i + 1
  end
  if o.windows or o.window then
    if o.app or o.open or o.engine or o.sized or (o.windows and o.window) then
      return nil, "--windows and --window stand alone: no --app, --open, --engine or --size"
    end
    if o.windows and (o.pick_ms or o.max or o.wait_ms) then
      return nil, "--windows only lists: no --pick-ms, --max or --wait-ms"
    end
    o.engine = "desktop"
  elseif o.pick_ms and not o.help then
    return nil, "--pick-ms: points in a running window, --window <id>"
  elseif not o.help then
    if not o.app and not o.open then
      return nil, "--app or --open: what to scan"
    end
    -- a page is scanned in a browser; the engine of an app follows from the app (`M.engine_of`, in `main`)
    if not o.engine and not o.app then
      o.engine = "browser"
    end
    if o.engine and o.engine ~= "browser" and not M.DRIVER_ENGINES[o.engine] then
      return nil, ("--engine %s: browser, desktop or webview"):format(o.engine)
    end
    if M.DRIVER_ENGINES[o.engine] and (o.open or not o.app) then
      return nil, ("--engine %s scans the window of an app: --app <id>, no --open"):format(o.engine)
    end
  end
  return o, nil
end

---The engines a scan knows.
M.ENGINES = { browser = true, desktop = true, webview = true }

---The engine of an app for `--app` without `--engine`: the one its sheets take (the sheets below `TESTS/sheets` that
---name it, as `testing sheets run` finds them), else `desktop` for an app with a `window` in `sheets.apps`, else
---`browser`. The hub of testing-desktop asks for a scan by the app alone.
---@param name string
---@param root string
---@return string|nil engine, string|nil problem
function M.engine_of(name, root)
  local sheet = require("testing.sheet")
  local seen, engines = {}, {}
  for _, path in ipairs(sheet.files(root .. "/TESTS/sheets")) do
    local s = sheet.load(path)
    if s and s.app == name and M.ENGINES[s.engine] and not seen[s.engine] then
      seen[s.engine] = true
      engines[#engines + 1] = s.engine
    end
  end
  if #engines == 1 then
    return engines[1], nil
  end
  if #engines > 1 then
    table.sort(engines)
    return nil,
      ("the sheets of the app %s take the engines %s: name one with --engine"):format(
        name,
        table.concat(engines, " and ")
      )
  end
  local apps = require("testing.sheet.app").config(root).apps
  local spec = type(apps) == "table" and apps[name] or nil
  if type(spec) == "table" and spec.window ~= nil then
    return "desktop", nil
  end
  return "browser", nil
end

---@class Testing.Sheet.ScanDeps Stand-ins for specs.
---@field trust_check? function As `testing.trust.check`.
---@field scan? function As `testing.sheet.browser.scan`.
---@field start? function As `testing.sheet.app.start`.
---@field driver? function As `testing.sheet.desktop.driver` / `testing.sheet.webview.driver`.
---@field driver_opts? table The `opts` of that driver (`driver_argv`, `tools`, ...).
---@field now? fun(): integer
---@field getenv? fun(name: string): string|nil The environment that names the machine.

---The tree through the driver of `desktop` or `webview`: it starts the app (`open` as a sheet of the engine does), then
---`scan`. As `testing.sheet.browser.scan`: data, or nil and the failure, or nil, nil and the reason of a skip.
---@param o table
---@param root string
---@param deps Testing.Sheet.ScanDeps
---@return table|nil data, string|nil failure, string|nil skip
local function driver_scan(o, root, deps)
  local s =
    { id = "scan", title = "scan", engine = o.engine, app = o.app, steps = {}, sizes = { o.size } }
  local ctx = {
    root = root,
    cancelled = function()
      return false
    end,
  }
  local make = deps.driver or require("testing.sheet." .. o.engine).driver
  local opts = vim.tbl_extend("force", { root = root }, deps.driver_opts or {})
  local drv = make(s, opts, ctx)
  local ok, data, failure, skip = pcall(function()
    local res = drv.open_size(o.size)
    if res then
      return nil, res.failure, res.skip
    end
    if o.wait_ms and o.wait_ms > 0 then
      vim.wait(o.wait_ms)
    end
    local answer, why = drv.ask({ cmd = "scan", max = o.max or 500 })
    if not answer then
      return nil, why
    end
    if answer.skip then
      return nil, nil, tostring(answer.skip)
    end
    if not answer.ok then
      local said = tostring(answer.error or answer.reason)
      if said:find("unknown command", 1, true) then
        -- a driver from before the command (an older sheet-driver on the PATH)
        said = said .. " (this driver cannot scan yet: build sheet-driver of a newer appkit)"
      end
      return nil, said
    end
    return answer
  end)
  drv.close()
  if not ok then
    return nil, tostring(data)
  end
  return data, failure, skip
end

---Writes a document: one line on stdout, or the file of `--out` and `said` on stderr.
---@param doc table
---@param o table
---@param sv { out: fun(s: string), err: fun(s: string) }
---@param said string
---@return integer exit_code
local function deliver(doc, o, sv, said)
  local text = vim.json.encode(doc)
  if not o.out then
    sv.out(text)
    return 0
  end
  local path = testing_paths.root(o.out)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f, ferr = io.open(path, "wb")
  if not f then
    sv.err(("testing sheets scan: %s cannot be written: %s"):format(o.out, tostring(ferr)))
    return 1
  end
  f:write(text, "\n")
  f:close()
  sv.err(("testing sheets scan: %s to %s"):format(said, path))
  return 0
end

---`testing sheets scan ...`.
---@param argv string[] The arguments after `scan`.
---@param sv { out: fun(s: string), err: fun(s: string) }
---@param deps? Testing.Sheet.ScanDeps
---@return integer
function M.main(argv, sv, deps)
  deps = deps or {}
  local o, problem = M.parse(argv)
  if not o then
    sv.err("testing sheets scan: " .. tostring(problem))
    sv.err(M.USAGE)
    return 2
  end
  if o.help then
    sv.out(M.USAGE)
    return 0
  end
  local root = testing_paths.root(o.root):gsub("/$", "")
  if vim.fn.isdirectory(root) ~= 1 then
    sv.err(("testing sheets scan: --root %s is not a directory"):format(o.root))
    return 2
  end
  local scan_window = require("testing.sheet.scan_window")
  local running = o.windows or o.window ~= nil
  if running then
    local refusal = scan_window.refused(deps.getenv)
    if refusal then
      sv.err("testing sheets scan: " .. refusal)
      return 2
    end
  end
  -- the project's .testing.lua (its apps, its browser) runs only under the trust gate; a running window needs none of it
  if not running and vim.uv.fs_stat(root .. "/.testing.lua") then
    local refusal = (deps.trust_check or require("testing.trust").check)(root)
    if refusal then
      sv.err("testing sheets scan: " .. refusal)
      return 2
    end
  end

  if not o.engine then
    local engine, eproblem = M.engine_of(o.app, root)
    if not engine then
      sv.err("testing sheets scan: " .. tostring(eproblem))
      return 2
    end
    o.engine = engine
  end

  local app_mod = require("testing.sheet.app")
  local app, open = nil, o.open
  if o.app and not M.DRIVER_ENGINES[o.engine] then
    local started, aerr, skip = (deps.start or app_mod.start)(o.app, root)
    if not started then
      if skip then
        sv.err(("testing sheets scan: skip: %s"):format(tostring(skip)))
        return 3
      end
      sv.err(("testing sheets scan: the app %s did not start: %s"):format(o.app, tostring(aerr)))
      return 1
    end
    app = started
    local vars = app.vars or {}
    open = open and app_mod.expand(open, vars) or vars.link
    if not open then
      app.stop()
      sv.err(
        ('testing sheets scan: the app %s gives no ${link} (ready.as = "link"): name the page with --open'):format(
          o.app
        )
      )
      return 2
    end
  end

  local ok, data, err, skip
  if o.windows then
    ok, data, err, skip = true, scan_window.list(root, deps)
  elseif o.window then
    ok, data, err, skip = true, scan_window.read(o, root, deps)
  elseif M.DRIVER_ENGINES[o.engine] then
    ok, data, err, skip = true, driver_scan(o, root, deps)
  else
    ok, data, err, skip = pcall(deps.scan or require("testing.sheet.browser").scan, root, {
      open = open,
      size = o.size,
      wait_ms = o.wait_ms,
      max_elements = o.max,
    })
  end
  if app then
    app.stop()
  end
  if not ok then
    sv.err("testing sheets scan: " .. tostring(data))
    return 1
  end
  if skip then
    sv.err("testing sheets scan: skip: " .. tostring(skip))
    return 3
  end
  if not data then
    sv.err("testing sheets scan: " .. tostring(err))
    return 1
  end

  if o.windows then
    return deliver(data, o, sv, ("%d window(s)"):format(#data.windows))
  end

  local elements = type(data.elements) == "table" and data.elements or {}
  M.suggest(elements)
  local doc = {
    schema = M.SCHEMA,
    engine = o.engine,
    app = o.app or vim.NIL,
    -- a window has no address: its title stands for it
    url = type(data.url) == "string" and data.url
      or open
      or (type(data.title) == "string" and data.title or ""),
    title = type(data.title) == "string" and data.title or vim.NIL,
    -- the language the browser read the page in (the engine `browser`); the targets' names are in it
    locale = type(data.locale) == "string" and data.locale or vim.NIL,
    -- a running window keeps its size
    size = o.window and type(data.size) == "table" and data.size or o.size,
    scanned_at = os.date("!%Y-%m-%dT%H:%M:%SZ", deps.now and deps.now() or os.time()),
    elements = elements,
    problems = type(data.problems) == "table" and data.problems or {},
  }
  if o.pick_ms then
    doc.picked = tonumber(data.picked) or vim.NIL
    doc.pick_end = data.pick_end
  end
  for _, e in ipairs(elements) do
    for _, k in ipairs({ "parent", "name", "text", "testid", "target" }) do
      if e[k] == nil then
        e[k] = vim.NIL
      end
    end
  end
  return deliver(doc, o, sv, ("%d element(s)"):format(#elements))
end

return M
