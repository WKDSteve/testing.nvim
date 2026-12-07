---@module 'testing.sheet.scan'
---@brief `testing sheets scan`: the accessibility tree of a page as a document, each element with the target a step takes.
---@description
--- ```
--- testing sheets scan (--app <id> [--open <url>] | --open <url|file>) [--engine browser] [--size <cols>x<rows>]
---                     [--wait-ms <n>] [--max <n>] [--root <dir>] [--out <file>]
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
--- Without `--out` the document is one line on stdout. Exit `0` written, `1` the scan failed (the app did not start,
--- the page did not load), `2` bad usage or an untrusted project, `3` a skip: what the engine needs is missing (node,
--- playwright-core, a browser), the reason on stderr. The engine `desktop` (UI Automation through `sheet-driver`) and
--- `webview` are not there yet (exit `2`). It runs the project's `.testing.lua` under the trust gate.

local M = {}

M.SCHEMA = "testing-scan/1"
M.USAGE = table.concat({
  "usage: testing sheets scan (--app <id> [--open <url>] | --open <url|file>) [--engine browser]",
  "                           [--size <cols>x<rows>] [--wait-ms <n>] [--max <n>] [--root <dir>] [--out <file>]",
  "  the accessibility tree of the page as testing-scan/1, each element with the target a step takes",
  "  exit 0 written, 1 the scan failed, 2 bad usage, 3 skip (node, playwright-core or a browser missing)",
}, "\n")

M.DEFAULT_SIZE = { cols = 1280, rows = 800 }

---A name for a target in a module: lower case letters, digits and `_`, at most 40 characters.
---@param s string
---@return string
function M.slug(s)
  local out = tostring(s):lower():gsub("[^%w]+", "_"):gsub("^_+", ""):gsub("_+$", "")
  out = out:sub(1, 40):gsub("_+$", "")
  return out
end

---Give each element a `suggested` name, unique within the document: from its test id, its name, its text, else its role.
---@param elements table[]
function M.suggest(elements)
  local seen = {}
  for _, e in ipairs(elements) do
    local base = ""
    -- not ipairs: a missing test id (nil) would end the loop before the name
    local froms = { e.testid, e.name, e.text, e.role }
    for k = 1, 4 do
      local from = froms[k]
      if type(from) == "string" and from ~= "" then
        base = M.slug(from)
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
  local o = { engine = "browser", size = vim.deepcopy(M.DEFAULT_SIZE), root = "." }
  local keys = {
    ["--app"] = "app",
    ["--open"] = "open",
    ["--engine"] = "engine",
    ["--size"] = "size",
    ["--wait-ms"] = "wait_ms",
    ["--max"] = "max",
    ["--root"] = "root",
    ["--out"] = "out",
  }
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
    elseif key == "wait_ms" or key == "max" then
      local n = tonumber(v)
      if not n or n < (key == "max" and 1 or 0) or n ~= math.floor(n) then
        return nil, k .. ": a whole number"
      end
      o[key] = n
    else
      o[key] = v
    end
    i = i + 1
  end
  if not o.help then
    if not o.app and not o.open then
      return nil, "--app or --open: what to scan"
    end
    if o.engine ~= "browser" then
      return nil,
        ("--engine %s: not yet; scan knows the browser engine (desktop needs a tree command of sheet-driver)"):format(
          o.engine
        )
    end
  end
  return o, nil
end

---@class Testing.Sheet.ScanDeps Stand-ins for specs.
---@field trust_check? function As `testing.trust.check`.
---@field scan? function As `testing.sheet.browser.scan`.
---@field start? function As `testing.sheet.app.start`.
---@field now? fun(): integer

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
  local root = vim.fs.normalize(vim.fn.fnamemodify(o.root, ":p")):gsub("/$", "")
  if vim.fn.isdirectory(root) ~= 1 then
    sv.err(("testing sheets scan: --root %s is not a directory"):format(o.root))
    return 2
  end
  -- the project's .testing.lua (its apps, its browser) runs only under the trust gate
  if vim.uv.fs_stat(root .. "/.testing.lua") then
    local refusal = (deps.trust_check or require("testing.trust").check)(root)
    if refusal then
      sv.err("testing sheets scan: " .. refusal)
      return 2
    end
  end

  local app_mod = require("testing.sheet.app")
  local app, open = nil, o.open
  if o.app then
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

  local ok, data, err, skip = pcall(deps.scan or require("testing.sheet.browser").scan, root, {
    open = open,
    size = o.size,
    wait_ms = o.wait_ms,
    max_elements = o.max,
  })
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

  local elements = type(data.elements) == "table" and data.elements or {}
  M.suggest(elements)
  local doc = {
    schema = M.SCHEMA,
    engine = o.engine,
    app = o.app or vim.NIL,
    url = type(data.url) == "string" and data.url or open,
    title = type(data.title) == "string" and data.title or vim.NIL,
    size = o.size,
    scanned_at = os.date("!%Y-%m-%dT%H:%M:%SZ", deps.now and deps.now() or os.time()),
    elements = elements,
    problems = type(data.problems) == "table" and data.problems or {},
  }
  for _, e in ipairs(elements) do
    for _, k in ipairs({ "parent", "name", "text", "testid", "target" }) do
      if e[k] == nil then
        e[k] = vim.NIL
      end
    end
  end
  local text = vim.json.encode(doc)
  if o.out then
    local path = vim.fs.normalize(vim.fn.fnamemodify(o.out, ":p"))
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f, ferr = io.open(path, "wb")
    if not f then
      sv.err(("testing sheets scan: %s cannot be written: %s"):format(o.out, tostring(ferr)))
      return 1
    end
    f:write(text, "\n")
    f:close()
    sv.err(("testing sheets scan: %d element(s) to %s"):format(#elements, path))
  else
    sv.out(text)
  end
  return 0
end

return M
