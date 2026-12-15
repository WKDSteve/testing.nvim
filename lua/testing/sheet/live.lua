---@module 'testing.sheet.live'
-- @cache-env CI
---@brief Live sheets: a sheet with real keys and network, run only on purpose (`testing sheets run --live`).
---@description
--- A sheet is no live check by default: its child editor gets no secret (the allowlisted environment of
--- `testing.child.env`) and no sheet reaches a real service. Some live checks only make sense against one (the
--- `stop_reason` of a real model, a translation service). A sheet that says so names what it needs:
---
---   live = {
---     env = { "ANTHROPIC_API_KEY" },          -- the variables it gets, nothing else of the environment
---     hosts = { "api.anthropic.com" },        -- the only hosts it may reach
---     cost = "about 0.01 USD: one short request per model",
---   }
---
--- A sheet that needs the network alone (a page fetched from a public host) names no variable: `env = {}`, or `env`
--- left out. `hosts` is always named.
---
--- * It runs only with `testing sheets run --live`: never in the suite, never in `sheets step`, never where `CI` is
---   set (also with `--live`). Without `--live`, or without one of its variables, it is a reported skip.
--- * Its child gets the named variables, and a guard (`testing.guard.process_net`, mode error) that lets the network
---   reach the named hosts only; `curl` is let through when every URL of its arguments names one of them. Anything
---   else it starts or reaches is blocked and fails the step. A safety net, not a sandbox: what a started program does
---   on its own is not seen.
--- * The values never leave the run: every failure line, every screen of a step and every snapshot compare sees them
---   masked (`<NAME>` padded to the length of the value), so they reach no task block, no note and no snapshot file.
---   A live sheet takes no `shot` (a picture cannot be masked).
--- * `cost` is said before the sheet runs.
---
--- In a browser, webview or multi sheet `live` is the same field, said once for the whole sheet (in a multi sheet it
--- holds for every target):
---
--- * The gate and the masks are the same: only with `--live`, every failure line and reason masked, and no picture of a
---   failed step is kept (`evidence`).
--- * The page reaches the named hosts and this machine (`localhost`, `127.0.0.1`, `[::1]`: the app of the sheet) only.
---   In a browser a request to any other host is aborted, and the next step fails naming the host. In a webview
---   (WebView2, Windows) every other host does not resolve (`--host-resolver-rules`), so the page sees the request
---   fail; elsewhere a webview cannot be limited this way and the sheet is a reported skip.
--- * The app of the sheet runs as it always does: it inherits the environment of the run (so it has the named
---   variables) and its own requests are not watched. The guard of an rpc target is the one above.

local M = {}

---The most variables and hosts a live sheet names.
M.MAX = 10
---The most bytes of `cost`.
M.MAX_COST = 300
---A value shorter than this is not masked: it would mask ordinary text (and is no key).
M.MIN_SECRET = 6
---The HTTP clients the guard lets through to the named hosts.
M.HTTP_CLIENTS = { "curl" }
---Programs `programs` may not name: each runs whatever it is told, so naming it would let anything through.
M.NOT_PROGRAMS = {
  "sh",
  "bash",
  "zsh",
  "fish",
  "dash",
  "cmd",
  "powershell",
  "pwsh",
  "wsl",
  "nvim",
  "vim",
  "python",
  "python3",
  "py",
  "node",
  "deno",
  "bun",
  "lua",
  "luajit",
  "perl",
  "ruby",
  "env",
  "xargs",
  "sudo",
  "start",
  "explorer",
  "rundll32",
  "wscript",
  "cscript",
  "mshta",
}

---@class Testing.Sheet.Live
---@field env? string[] nil or empty: the sheet needs no key, only the network
---@field hosts string[]
---@field programs? string[] Programs it may start (`gh`, `git`), their URLs only to `hosts`.
---@field cost string

---@param v any
---@param pattern string
---@param what string
---@param min integer the fewest names
---@return string|nil
local function names(v, pattern, what, min)
  if type(v) ~= "table" or not vim.islist(v) or #v < min or #v > M.MAX then
    return ("a list of %d to %d %s"):format(min, M.MAX, what)
  end
  for _, x in ipairs(v) do
    if type(x) ~= "string" or not x:match(pattern) or #x > 200 then
      return ("%s: %s"):format(what, vim.inspect(x))
    end
  end
  return nil
end

---The engines a sheet with `live` may have (a multi sheet: every target).
M.ENGINES = { rpc = true, browser = true, webview = true }
---What a page may always reach: the machine it runs on (the app of the sheet).
M.LOOPBACK = { "localhost", "127.0.0.1", "[::1]", "::1" }

---Why `live` is not a live block, nil when it is.
---@param live any
---@param engine string|nil
---@param steps table|nil
---@param targets? table<string, { engine: string }> The targets of a multi sheet.
---@return string|nil err
function M.check(live, engine, steps, targets)
  if type(live) ~= "table" then
    return "live must be a table { env, hosts, cost }"
  end
  for k in pairs(live) do
    if k ~= "env" and k ~= "hosts" and k ~= "cost" and k ~= "programs" then
      return "live: unknown field " .. tostring(k)
    end
  end
  -- no variable at all is a sheet that needs the network alone
  local eerr =
    names(live.env == nil and {} or live.env, "^[%a_][%w_]*$", "environment variable names", 0)
  if eerr then
    return "live.env: " .. eerr
  end
  local herr = names(live.hosts, "^[%w][%w.-]*$", "host names", 1)
  if herr then
    return "live.hosts: " .. herr
  end
  if live.programs ~= nil then
    local perr = names(live.programs, "^[%w][%w._-]*$", "program names", 1)
    if perr then
      return "live.programs: " .. perr
    end
    for _, p in ipairs(live.programs) do
      local base = p:lower():gsub("%.exe$", "")
      if vim.tbl_contains(M.NOT_PROGRAMS, base) then
        return ("live.programs: %s runs whatever it is told (a shell, an interpreter): name the program it would start"):format(
          p
        )
      end
    end
  end
  for _, name in ipairs(live.env or {}) do
    if require("testing.child.env").is_denied(name) then
      return "live.env: " .. name .. " points at the editor that runs the tests"
    end
  end
  if type(live.cost) ~= "string" or vim.trim(live.cost) == "" or #live.cost > M.MAX_COST then
    return ("live.cost: what a run costs, a text of 1 to %d bytes"):format(M.MAX_COST)
  end
  if engine == "multi" then
    for name, t in pairs(targets or {}) do
      if type(t) == "table" and not M.ENGINES[t.engine] then
        return ("live: the target %s is a %s target; live belongs to rpc, browser and webview"):format(
          name,
          tostring(t.engine)
        )
      end
    end
  elseif not M.ENGINES[engine] then
    return "live belongs to an rpc, browser, webview or multi sheet"
  end
  for i, step in ipairs(steps or {}) do
    if step.shot then
      return ("steps[%d]: a live sheet takes no shot (a picture cannot be masked)"):format(i)
    end
  end
  return nil
end

---Why a live sheet does not run here, nil when it does: only with `--live` (`opts.live`), never with `CI`, and only
---with every variable it names.
---@param s Testing.Sheet
---@param opts { live?: boolean }
---@param getenv fun(name: string): string|nil
---@return string|nil why, "ci"|nil kind `"ci"` when the reason is CI itself (the sheet never runs there, on purpose).
function M.gate(s, opts, getenv)
  local live = s.live --[[@as Testing.Sheet.Live]]
  if (getenv("CI") or "") ~= "" then
    return "a live sheet (real keys and network) never runs on CI", "ci"
  end
  if not opts.live then
    return ("a live sheet (real keys and network, cost: %s): runs only with `testing sheets run --live`"):format(
      live.cost
    )
  end
  local missing = {}
  for _, name in ipairs(live.env or {}) do
    if (getenv(name) or "") == "" then
      missing[#missing + 1] = name
    end
  end
  if #missing > 0 then
    return ("%s not set: the live sheet is skipped"):format(table.concat(missing, ", "))
  end
  return nil
end

---The variables of the live sheet with their values (only those that are set).
---@param s Testing.Sheet
---@param getenv fun(name: string): string|nil
---@return table<string, string>
function M.values(s, getenv)
  local out = {}
  for _, name in ipairs(s.live.env or {}) do
    local v = getenv(name)
    if v and v ~= "" then
      out[name] = v
    end
  end
  return out
end

---What stands for a value: `<NAME>` padded with `*` to its length (a screen keeps its columns), only `*` for a
---value shorter than the name.
---@param name string
---@param value string
---@return string
function M.mask_of(name, value)
  local tag = "<" .. name .. ">"
  if #tag > #value then
    return ("*"):rep(#value)
  end
  return tag .. ("*"):rep(#value - #tag)
end

---A function that masks the values in a text: every whole value, and a piece of one (at least `MIN_SECRET` bytes)
---at the end or the start of the text, where a screen row cut it.
---@param values table<string, string>
---@return fun(text: any): any
function M.masker(values)
  local list = {}
  for name, v in pairs(values) do
    if #v >= M.MIN_SECRET then
      list[#list + 1] = { name = name, value = v, mask = M.mask_of(name, v) }
    end
  end
  -- the longest first: a value that contains another is masked whole
  table.sort(list, function(a, b)
    return #a.value > #b.value
  end)
  return function(text)
    if type(text) ~= "string" or #list == 0 then
      return text
    end
    for _, e in ipairs(list) do
      text = text:gsub(vim.pesc(e.value), (e.mask:gsub("%%", "%%%%")))
      for n = #e.value - 1, M.MIN_SECRET, -1 do
        local head, tail = e.value:sub(1, n), e.value:sub(-n)
        if text:sub(-n) == head then
          text = text:sub(1, -n - 1) .. ("*"):rep(n)
          break
        end
        if text:sub(1, n) == tail then
          text = ("*"):rep(n) .. text:sub(n + 1)
          break
        end
      end
    end
    return text
  end
end

---A screen of `child.screen()` with the values masked in its rows and text. A masked row keeps its length; its cells
---are masked with it where it is one byte per cell (a key is ASCII), else they are blanked.
---@param shot table
---@param mask fun(text: any): any
---@return table
function M.mask_screen(shot, mask)
  if type(shot) ~= "table" then
    return shot
  end
  for r, line in ipairs(shot.lines or {}) do
    local masked = mask(line)
    if masked ~= line then
      shot.lines[r] = masked
      local cells = shot.cells and shot.cells[r]
      if type(cells) == "table" then
        for c = 1, #cells do
          cells[c] = #masked == #cells and masked:sub(c, c) or " "
        end
      end
    end
  end
  shot.text = mask(shot.text)
  return shot
end

---The guard of a live child: every guard off but the network, which reaches the named hosts only.
---@param s Testing.Sheet
---@return table
function M.guard_config(s)
  local off = {}
  for _, name in ipairs(require("testing.guard.config").ORDER) do
    off[name] = "off"
  end
  off.process_net = {
    mode = "error",
    allow_exec = {},
    allow_hosts = vim.deepcopy(s.live.hosts),
    allow_http_exec = vim.deepcopy(M.HTTP_CLIENTS),
    allow_url_exec = vim.deepcopy(s.live.programs or {}),
  }
  return { guards = off }
end

---Whether a page may reach `host`: a named host or this machine. Names compare without case.
---@param hosts string[]
---@param host string
---@return boolean
function M.host_allowed(hosts, host)
  host = host:lower()
  for _, h in ipairs(M.LOOPBACK) do
    if host == h then
      return true
    end
  end
  for _, h in ipairs(hosts) do
    if host == h:lower() then
      return true
    end
  end
  return false
end

---The Chromium switch that lets a page resolve the named hosts and this machine only (WebView2 of a webview sheet).
---@param hosts string[]
---@return string
function M.resolver_rules(hosts)
  local rules = { "MAP * ~NOTFOUND" }
  for _, h in ipairs(vim.list_extend({ "localhost" }, vim.deepcopy(hosts))) do
    rules[#rules + 1] = "EXCLUDE " .. h
  end
  -- quoted: WebView2 splits the variable it reads its switches from like a command line
  return '--host-resolver-rules="' .. table.concat(rules, ", ") .. '"'
end

---What is said before a live sheet runs.
---@param s Testing.Sheet
---@return string
function M.notice(s)
  local env = s.live.env or {}
  local keys = #env > 0 and ("real keys (%s)"):format(table.concat(env, ", ")) or "no keys"
  local programs = s.live.programs and (", programs %s"):format(table.concat(s.live.programs, ", "))
    or ""
  return ("live sheet %s: %s and network (%s)%s; cost: %s"):format(
    s.id,
    keys,
    table.concat(s.live.hosts, ", "),
    programs,
    s.live.cost
  )
end

return M
