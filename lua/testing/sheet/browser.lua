-- @cache-env TESTING_* PLAYWRIGHT_BROWSERS_PATH LOCALAPPDATA HOME
---@module 'testing.sheet.browser'
---@brief Engine "browser" of a test sheet: a page in a real browser (Playwright), steps as data.
---@description
--- The steps (`open`, `press`, `click`, `drag`, `wait`, `expect`, `shot`) are written to a plan file and run by
--- `browser_runner.mjs` with node and `playwright-core`; `wait` and `expect` are JavaScript expressions in the
--- page (`document.activeElement.id === 'a'`). The runner prints one JSON line `{ failures, shots }`; exit 77
--- is a prerequisite that is missing (node, `playwright-core`, chromium): the sheet is a reported skip
--- (`status = "skip"`), never a green run. `playwright-core` is looked up in `$TESTING_PLAYWRIGHT_DIR`, then
--- `<root>`, then `<root>/../mdview.nvim`, in a linked worktree then its main checkout and `mdview.nvim` beside that
--- (`M.playwright_candidates`; the folder whose `node_modules` holds `playwright-core`).
---
--- `driver` is the same runner one step at a time, for `testing.sheet.session`: a process that takes one JSON line per
--- command on stdin and answers one line on stdout (`testing-sheet-driver/1`, schema under `schemas/`).

local testing_paths = require("testing.paths")
local M = {}

---The checkout a linked worktree belongs to, from the files git writes (`testing.git_worktree.main_checkout`: lexical,
---so a temp folder behind a link keeps the spelling of the worktree's `.git`); nil in a main checkout or outside git.
M.main_checkout = require("testing.git_worktree").main_checkout

---The folders `playwright_dir` looks in, in order: `$TESTING_PLAYWRIGHT_DIR`, `<root>`, `<root>/../mdview.nvim`; in a
---linked worktree (an app's `D:\ClaudeWorktrees\...`) also its main checkout and `mdview.nvim` beside that. Each folder
---once.
---@param root string
---@return string[]
function M.playwright_candidates(root)
  local uv = vim.uv or vim.loop
  local out, seen = {}, {}
  local function add(dir)
    if dir and dir ~= "" then
      dir = testing_paths.norm(dir)
      local key = require("testing.platform").is_case_insensitive() and dir:lower() or dir
      if not seen[key] then
        seen[key] = true
        out[#out + 1] = dir
      end
    end
  end
  add(uv.os_getenv("TESTING_PLAYWRIGHT_DIR"))
  add(root)
  add(vim.fs.dirname(root) .. "/mdview.nvim")
  local main = M.main_checkout(root)
  if main then
    add(main)
    add(vim.fs.dirname(main) .. "/mdview.nvim")
  end
  return out
end

---The directory whose `node_modules` holds playwright-core; without one nil and the folders it looked in.
---@param root string
---@return string|nil dir, string[] looked
function M.playwright_dir(root)
  local uv = vim.uv or vim.loop
  local looked = M.playwright_candidates(root)
  for _, dir in ipairs(looked) do
    -- the look beside the checkout is optional: in a check in WSL2 it is no read of a repository nobody declared
    local undeclared = require("testing.ci.wsl").is_undeclared(dir)
    if not undeclared and uv.fs_stat(dir .. "/node_modules/playwright-core/package.json") then
      return dir, looked
    end
  end
  return nil, looked
end

---The least the runner gets for a whole plan, and what it gets beyond the limits of its steps (the start of the browser).
M.PLAN_MS = 120000
M.PLAN_MARGIN_MS = 60000
---The runner's own limit of a step that has none (`click`, `hover`, ...), and Playwright's of an `open`.
M.STEP_MS = 5000
M.OPEN_MS = 30000

---How long one step may take in the runner: its `timeout` (a `measure` per reading, `runs` times), else the runner's
---limit of such a step.
---@param step Testing.Sheet.Step
---@return integer
function M.step_ms(step)
  local wait = require("testing.sheet").DEFAULT_WAIT_MS
  if step.measure then
    return (step.runs or 1) * (step.timeout or wait)
  elseif step.wait then
    return step.timeout or wait
  elseif step.open then
    return step.timeout or M.OPEN_MS
  end
  return step.timeout or M.STEP_MS
end

---How long the runner may take for the whole plan: the limits of its steps for every size, and the margin; never less
---than `PLAN_MS`, so a sheet of short steps keeps the limit it always had.
---@param steps Testing.Sheet.Step[]
---@param sizes? table[]
---@return integer
function M.plan_ms(steps, sizes)
  local per = 0
  for _, step in ipairs(steps) do
    per = per + M.step_ms(step)
  end
  return math.max(M.PLAN_MS, per * math.max(1, #(sizes or {})) + M.PLAN_MARGIN_MS)
end

---@return string
local function runner_path()
  local here = debug.getinfo(1, "S").source:sub(2)
  return vim.fs.dirname(testing_paths.norm(here)) .. "/browser_runner.mjs"
end

---What the engine needs: node and the folder of playwright-core; nil and the reason of the skip without them.
---@param root string
---@param opts Testing.Sheet.BrowserOpts
---@return string|nil node, string pw_dir_or_reason
local function prerequisites(root, opts)
  local node = opts.node
  if not node then
    for _, row in ipairs(require("testing.tier3").tools()) do
      if row.name == "node" then
        node = row.path
      end
    end
  end
  if not node then
    return nil, "node is not installed (a browser sheet runs with Playwright)"
  end
  local pw, looked = opts.playwright_dir, nil
  if not pw then
    pw, looked = M.playwright_dir(root)
  end
  if not pw then
    return nil,
      ("playwright-core is not installed (looked in %s; npm install in the project, or $TESTING_PLAYWRIGHT_DIR)"):format(
        table.concat(looked or {}, ", ")
      )
  end
  return node, pw
end

---The browser a sheet runs in: the project's `channel`, except for a sheet with an extension, which always runs in
---Playwright's Chromium (branded Chrome refuses `--load-extension`; a project that runs its other sheets in Chrome would
---otherwise skip it everywhere).
---@param s Testing.Sheet
---@param opts Testing.Sheet.BrowserOpts
---@return string|nil
function M.channel_for(s, opts)
  if s.extension then
    return nil
  end
  return opts.channel
end

---The program of the Chromium an extension sheet names (`chromium`). Its path stands in the project's `.testing.lua`
---(`sheets.browser.chromium`), never in the sheet: a sheet is data and names no program of the machine.
---@param root string
---@param s Testing.Sheet
---@param opts Testing.Sheet.BrowserOpts
---@return string|nil path nil: the sheet names none, or it is not there (`why`).
---@return string|nil why The reason of the skip: a sheet never runs in another browser than the one it names.
function M.chromium_path(root, s, opts)
  if not s.chromium then
    return nil
  end
  local named = type(opts.chromium) == "table" and opts.chromium[s.chromium] or nil
  if type(named) ~= "string" or named == "" then
    return nil,
      ('the Chromium "%s" has no path here (sheets.browser.chromium of .testing.lua)'):format(
        s.chromium
      )
  end
  local path = vim.fs.normalize(named, { expand_env = true })
  if not (path:find("^/") or path:find("^%a:/")) then
    path = testing_paths.norm(root .. "/" .. path)
  end
  local st = vim.uv.fs_stat(path)
  if not st or st.type ~= "file" then
    return nil, ('the Chromium "%s" is not installed (%s)'):format(s.chromium, path)
  end
  return path
end

---The absolute folder of the sheet's unpacked extension (`extension`, relative to the project root), nil without one.
---@param root string
---@param s Testing.Sheet
---@return string|nil
function M.extension_dir(root, s)
  if not s.extension then
    return nil
  end
  local dir = testing_paths.norm(root .. "/" .. s.extension)
  return require("testing.platform").is_windows() and (dir:gsub("/", "\\")) or dir
end

---The absolute fixture folder that window.showDirectoryPicker answers with (`pick_dir`, relative to the project root):
---the runner copies it to a throwaway folder per size and the page reads and writes that copy. nil without one.
---@param root string
---@param s Testing.Sheet
---@return string|nil
function M.pick_dir(root, s)
  if not s.pick_dir then
    return nil
  end
  local dir = testing_paths.norm(root .. "/" .. s.pick_dir)
  return require("testing.platform").is_windows() and (dir:gsub("/", "\\")) or dir
end

---The language of every browser a sheet or a scan starts when nothing says another: not the machine's, so that the names
---a scan finds are the names a run finds, here and in the CI.
M.DEFAULT_LOCALE = "en-US"

---The language of the browser: the caller's or the project's `sheets.browser.locale`, else `M.DEFAULT_LOCALE`.
---@param opts { locale?: string }
---@return string
function M.locale_for(opts)
  local l = opts.locale
  return (type(l) == "string" and vim.trim(l) ~= "") and vim.trim(l) or M.DEFAULT_LOCALE
end

---@class Testing.Sheet.BrowserOpts
---@field root? string
---@field out_dir? string Where `shot` steps write (default `<root>/TESTS/sheets/out`).
---@field node? string
---@field playwright_dir? string
---@field run? fun(argv: string[], limit?: integer): { code: integer, stdout: string, stderr: string } Injectable runner for specs.
---@field channel? string An installed browser instead of Playwright's Chromium (`chrome`, `msedge`).
---@field chromium? table<string, string> Chromium programs by name, for the `chromium` of an extension sheet (`sheets.browser.chromium`).
---@field locale? string The language of the browser (`sheets.browser.locale`, default `M.DEFAULT_LOCALE`), the same for a scan and a run.
---@field headed? boolean A visible window (a stepped run only; the suite stays headless).
---@field driver_argv? string[] Another driver process that speaks `testing-sheet-driver/1` (specs).
---@field driver_margin_ms? integer How long a driver may take beyond a step's own timeout (default 60 s).
---@field driver_stop_ms? integer How long a driver may take to end after its stdin closed (default 6 s).
---@field native_host_opts? { run?: Testing.Sheet.RegRun, windows?: boolean } How the native messaging host is registered (`testing.sheet.native_host`, specs).

---`sheets.browser` of the project's `.testing.lua` under what the caller gave: which playwright-core, which browser.
---@param root string
---@param opts Testing.Sheet.BrowserOpts
---@return Testing.Sheet.BrowserOpts
local function with_config(root, opts)
  -- without the file nothing has to be loaded; a file that does not load says so where an app needs it
  if not vim.uv.fs_stat(root .. "/.testing.lua") then
    return opts
  end
  local sheets = require("testing.sheet.app").config(root)
  local cfg = type(sheets.browser) == "table" and sheets.browser or {}
  local out = vim.tbl_extend("force", {}, opts)
  if out.playwright_dir == nil and type(cfg.playwright_dir) == "string" then
    out.playwright_dir = root .. "/" .. cfg.playwright_dir
  end
  if out.channel == nil and type(cfg.channel) == "string" then
    out.channel = cfg.channel
  end
  if out.chromium == nil and type(cfg.chromium) == "table" then
    out.chromium = cfg.chromium
  end
  if out.locale == nil and type(cfg.locale) == "string" then
    out.locale = cfg.locale
  end
  return out
end

---What the runner says of the steps that ran (`{ size, n, ms, after_ms?, after_n?, values? }`, measured in node next
---to the page): their durations, what the `measure` steps measured, and per size the failure line of a `measure`
---whose median broke its bound (the runner ended that size there).
---@param rows any The `steps` of the runner's answer.
---@param steps Testing.Sheet.Step[] The steps of the plan (`app` variables filled in).
---@return Testing.Sheet.Timing[] timings, Testing.Sheet.Measure[] measures, table<string, string> broken
function M.timings_of(rows, steps)
  local sheet = require("testing.sheet")
  local timings, measures, broken = {}, {}, {}
  for _, t in ipairs(type(rows) == "table" and rows or {}) do
    local step = type(t) == "table" and type(t.n) == "number" and steps[t.n] or nil
    if step and type(t.size) == "string" and type(t.ms) == "number" then
      local what = sheet._describe(step)
      timings[#timings + 1] = {
        size = t.size,
        n = t.n,
        step = what,
        ms = t.ms,
        after_ms = tonumber(t.after_ms),
        after_n = tonumber(t.after_n),
      }
      if step.measure and type(t.values) == "table" and #t.values > 0 then
        local m, why = sheet.measure_of(step, t.values)
        m.size, m.n = t.size, t.n
        measures[#measures + 1] = m
        if why then
          broken[t.size] = ("%s step %d, %s: %s"):format(t.size, t.n, what, why)
        end
      end
    end
  end
  return timings, measures, broken
end

---@param s Testing.Sheet
---@param opts? Testing.Sheet.BrowserOpts
---@return Testing.Sheet.Result
function M.run(s, opts)
  opts = opts or {}
  local result = { ok = true, status = "pass", failures = {}, snapshots = {} }
  local root = testing_paths.root(opts.root or vim.fn.getcwd()):gsub("/+$", "")

  local function skip(why)
    result.status, result.skipped = "skip", why
    return result
  end

  opts = with_config(root, opts)
  local node, pw = prerequisites(root, opts)
  if not node then
    return skip(pw)
  end
  local chromium, missing = M.chromium_path(root, s, opts)
  if missing then
    return skip(missing)
  end

  local steps, app = s.steps, nil
  if s.app then
    local started, aerr, app_skip = require("testing.sheet.app").start(s.app, root)
    if app_skip then
      return skip(app_skip)
    end
    if not started then
      result.ok, result.status = false, "fail"
      result.failures[1] = ("the app %s did not start: %s"):format(s.app, tostring(aerr))
      return result
    end
    app = started
    steps = {}
    for n, step in ipairs(s.steps) do
      local expanded, eerr = require("testing.sheet.app").expand_step(step, app.vars)
      if not expanded then
        app.stop()
        result.ok, result.status = false, "fail"
        result.failures[1] = ("step %d: %s"):format(n, tostring(eerr))
        return result
      end
      steps[n] = expanded
    end
  end

  -- the extension's native messaging host for this run only (`testing.sheet.native_host`)
  local host
  if s.native_host then
    local herr
    local nh = require("testing.sheet.native_host")
    host, herr = nh.prepare(root, s.native_host, opts.native_host_opts)
    if host then
      local prepared = host
      host, herr = nh.with_env(host, s.native_host, app and app.vars)
      if not host then
        nh.cleanup(prepared, opts.native_host_opts)
      end
    end
    if not host then
      if app then
        app.stop()
      end
      result.ok, result.status = false, "fail"
      result.failures[1] = tostring(herr)
      return result
    end
  end

  local plan_path = vim.fn.tempname() .. ".plan.json"
  local f = assert(io.open(plan_path, "wb"))
  f:write(vim.json.encode({
    id = s.id,
    root = root,
    out_dir = opts.out_dir or (root .. "/TESTS/sheets/out"),
    playwright_dir = pw,
    channel = M.channel_for(s, opts),
    locale = M.locale_for(opts),
    extension = M.extension_dir(root, s),
    chromium = chromium,
    native_host = host,
    media = s.media,
    touch = s.touch == true or nil,
    pick_dir = M.pick_dir(root, s),
    sizes = s.sizes,
    steps = steps,
  }))
  f:close()

  local argv = { node, runner_path(), plan_path }
  local limit = M.plan_ms(steps, s.sizes)
  -- whatever happens to the runner, the app of the sheet must not stay behind
  local ran, res = pcall(function()
    if opts.run then
      return opts.run(argv, limit)
    end
    local done = vim.system(argv, { text = true }):wait(limit)
    return { code = done.code, stdout = done.stdout or "", stderr = done.stderr or "" }
  end)
  os.remove(plan_path)
  if host then
    require("testing.sheet.native_host").cleanup(host, opts.native_host_opts)
  end
  if app then
    app.stop()
  end
  if not ran then
    result.ok, result.status = false, "fail"
    result.failures[1] = ("the browser runner did not start: %s"):format(tostring(res))
    return result
  end

  if res.code == 77 then
    return skip(res.stdout:match("SKIP: ([^\n]*)") or "a browser prerequisite is missing")
  end
  local ok, decoded = pcall(vim.json.decode, res.stdout:match("({[^\n]*})%s*$") or "")
  if not ok or type(decoded) ~= "table" then
    local why = vim.trim(res.stderr ~= "" and res.stderr or res.stdout):sub(1, 300)
    result.ok, result.status = false, "fail"
    if res.code == 124 and why == "" then
      -- `wait` ended it: the plan took longer than the limits of its steps
      why = ("the plan ran past its limit of %d ms (the timeouts of its steps, for every size)"):format(
        limit
      )
    end
    result.failures[1] = ("the browser runner failed (exit %s): %s"):format(tostring(res.code), why)
    return result
  end
  result.browser = type(decoded.browser) == "string" and decoded.browser or nil
  -- a step that got through on a later stage of its target is green, and says so (once per step, not per size)
  for _, row in ipairs(type(decoded.steps) == "table" and decoded.steps or {}) do
    local step = type(row) == "table" and steps[row.n] or nil
    if step and type(row.fallback) == "number" then
      local note = require("testing.sheet").fallback_note(step, row.n, row.fallback)
      result.notes = result.notes or {}
      if not vim.tbl_contains(result.notes, note) then
        result.notes[#result.notes + 1] = note
      end
    end
  end
  local timings, measures, broken = M.timings_of(decoded.steps, steps)
  if #timings > 0 then
    result.timings = timings
  end
  if #measures > 0 then
    result.measures = measures
  end
  -- the runner's lines and the broken bounds in the order of the sizes, a line of no known size (the extension's host)
  -- first; every line is kept, in the runner's order within its size
  local order, lines = {}, {}
  for k, size in ipairs(s.sizes or {}) do
    order[("%dx%d"):format(size.cols, size.rows)] = k
  end
  for k, line in ipairs(decoded.failures or {}) do
    local tag = tostring(line):match("^(%d+x%d+) step ")
    lines[#lines + 1] = { at = tag and order[tag] or 0, seq = k, text = line }
  end
  for tag, line in pairs(broken) do
    lines[#lines + 1] = { at = order[tag] or math.huge, seq = 0, text = line }
  end
  table.sort(lines, function(a, b)
    if a.at ~= b.at then
      return a.at < b.at
    end
    return a.seq < b.seq
  end)
  for _, l in ipairs(lines) do
    result.failures[#result.failures + 1] = l.text
  end
  vim.list_extend(result.snapshots, decoded.shots or {})
  if #result.failures > 0 then
    result.ok, result.status = false, "fail"
  end
  return result
end

---How long a scan may take: the page, its wait, and a check per element (hundreds of them).
M.SCAN_MS = 300000

---`testing sheets scan` with this engine (`testing.sheet.scan`): `o.open` (a URL, or a file below `root`) in a headless
---browser, its accessibility tree as the runner reads it (`--scan`).
---@param root string
---@param o { open: string, size: { cols: integer, rows: integer }, wait_ms?: integer, max_elements?: integer, channel?: string, locale?: string, node?: string, playwright_dir?: string, run?: fun(argv: string[], limit?: integer): { code: integer, stdout: string, stderr: string } }
---@return table|nil data `{ url, title, elements, problems }`
---@return string|nil err Why the scan failed (the page did not load, the runner broke).
---@return string|nil skip Why it could not run here (no node, no playwright-core, no browser).
function M.scan(root, o)
  local opts = with_config(root, o --[[@as Testing.Sheet.BrowserOpts]])
  local node, pw = prerequisites(root, opts)
  if not node then
    return nil, nil, pw
  end
  local plan_path = vim.fn.tempname() .. ".scan.json"
  local f = assert(io.open(plan_path, "wb"))
  f:write(vim.json.encode({
    root = root,
    open = o.open,
    size = o.size,
    wait_ms = o.wait_ms,
    max_elements = o.max_elements,
    playwright_dir = pw,
    channel = opts.channel,
    locale = M.locale_for(opts),
  }))
  f:close()
  local argv = { node, runner_path(), "--scan", plan_path }
  local ran, res = pcall(function()
    if o.run then
      return o.run(argv, M.SCAN_MS)
    end
    local done = vim.system(argv, { text = true }):wait(M.SCAN_MS)
    return { code = done.code, stdout = done.stdout or "", stderr = done.stderr or "" }
  end)
  os.remove(plan_path)
  if not ran then
    return nil, ("the browser runner did not start: %s"):format(tostring(res))
  end
  if res.code == 77 then
    return nil, nil, res.stdout:match("SKIP: ([^\n]*)") or "a browser prerequisite is missing"
  end
  local ok, decoded = pcall(vim.json.decode, res.stdout:match("({[^\n]*})%s*$") or "")
  if not ok or type(decoded) ~= "table" then
    local why = vim.trim(res.stderr ~= "" and res.stderr or res.stdout):sub(1, 300)
    return nil, ("the browser runner failed (exit %s): %s"):format(tostring(res.code), why)
  end
  if decoded.error then
    return nil, tostring(decoded.error)
  end
  return decoded
end

---The ports of this machine an app of the sheet answers on, from its link (`ready.as`, a `http://127.0.0.1:<port>/...`
---or `localhost`): on a phone (`device`) each is made reachable at the same port (`adb reverse`).
---@param app Testing.Sheet.App|nil
---@return integer[]
function M.app_ports(app)
  local ports, seen = {}, {}
  for _, v in pairs(app and app.vars or {}) do
    local port = type(v) == "string"
      and (v:match("^https?://127%.0%.0%.1:(%d+)") or v:match("^https?://localhost:(%d+)"))
    if port and not seen[port] then
      seen[port] = true
      ports[#ports + 1] = tonumber(port)
    end
  end
  table.sort(ports)
  return ports
end

---@param s Testing.Sheet
---@param opts Testing.Sheet.BrowserOpts
---@param ctx Testing.Sheet.DriverContext
---@return table driver See `testing.sheet.driver_rpc`.
function M.driver(s, opts, ctx)
  opts = with_config(ctx.root, opts)
  local pw, host, chromium
  return require("testing.sheet.driver_proc").new(s, opts, ctx, {
    label = "browser driver",
    prepare = function()
      local node, dir = prerequisites(ctx.root, opts)
      if not node then
        return nil, dir
      end
      pw = dir
      local missing
      chromium, missing = M.chromium_path(ctx.root, s, opts)
      if missing then
        return nil, missing
      end
      if s.native_host and not host then
        local herr
        host, herr = require("testing.sheet.native_host").prepare(
          ctx.root,
          s.native_host,
          opts.native_host_opts
        )
        if not host then
          return nil, nil, herr
        end
      end
      return { node, runner_path(), "--driver" }, nil
    end,
    options = function(app)
      local with_env = host
      if host then
        local filled, eerr =
          require("testing.sheet.native_host").with_env(host, s.native_host, app and app.vars)
        -- an env that cannot be filled in leaves the host without it, and says so where the run ends up
        with_env = filled or vim.tbl_extend("force", host, { env_error = eerr })
      end
      return {
        -- headless Chromium keeps a clipboard of its own: only a window writes and reads the machine's
        headed = opts.headed == true
          or (s.clipboard == "real" and require("testing.sheet.clipboard").uses(s)),
        playwright_dir = pw,
        channel = M.channel_for(s, opts),
        locale = M.locale_for(opts),
        extension = M.extension_dir(ctx.root, s),
        chromium = chromium,
        native_host = with_env,
        media = s.media,
        touch = s.touch == true or nil,
        pick_dir = M.pick_dir(ctx.root, s),
        device = s.device,
        reverse_ports = s.device and M.app_ports(app) or nil,
      }
    end,
    cleanup = function()
      if host then
        require("testing.sheet.native_host").cleanup(host, opts.native_host_opts)
        host = nil
      end
    end,
  })
end

return M
