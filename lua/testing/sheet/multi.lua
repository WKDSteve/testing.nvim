---@module 'testing.sheet.multi'
---@brief The engine of a sheet with several targets: editor children and pages in one run, each step on one of them.
---@description
--- A sheet with `engine = "multi"` names its targets, each with an engine of its own, and every step says on which one
--- it runs (`on`). The driver here holds one driver per target (`testing.sheet.driver_rpc`, `testing.sheet.browser`,
--- ...), starts them in the order of their names with the first size of the run (each with its own `size`), hands each
--- step to the driver of its target and ends them all:
---
---   return {
---     id = "mdview.mirror", title = "...", engine = "multi",
---     targets = {
---       editor = { engine = "rpc", size = { rows = 30, cols = 120 } },
---       page = { engine = "browser", size = { rows = 700, cols = 1000 } },
---     },
---     steps = {
---       { on = "editor", lua = "return require('mdview').url()", as = "link" },
---       { on = "page", open = "${link}" },
---       { on = "page", wait = "document.querySelector('.mark') !== null" },
---     },
---   }
---
--- `as = name` keeps what a `lua` step of an rpc target returns (a text or a number): later steps of any target find it
--- as `${name}` in their texts. The rpc fields of the sheet (`minit`, `requires`, `fakes`, `args`, `files`, `setup`,
--- `config`, `prompts`, `ui`) hold for each rpc target; the first target that skips or fails to start ends the run.

local M = {}

---The rpc fields of a multi sheet that each rpc target takes.
local RPC_FIELDS =
  { "minit", "requires", "fakes", "args", "files", "setup", "config", "prompts", "ui", "limits" }

---A step as the driver of its target sees it: without `on` and `as`.
---@param step table
---@return table
function M.bare(step)
  local out = {}
  for k, v in pairs(step) do
    if k ~= "on" and k ~= "as" then
      out[k] = v
    end
  end
  return out
end

---The sheet of one target: its engine, its size, its app, its steps; for an rpc target the sheet's rpc fields.
---@param s Testing.Sheet
---@param name string
---@return Testing.Sheet
function M.target_sheet(s, name)
  local t = s.targets[name]
  local sub = {
    id = s.id .. "." .. name,
    title = s.title,
    task = s.task,
    engine = t.engine,
    sizes = { t.size },
    app = t.app,
    -- one `live` for the whole sheet: every target gets its gate, its masks and its hosts
    live = s.live,
    steps = {},
    judge = {},
    manual = {},
    path = s.path,
  }
  if t.engine == "rpc" then
    for _, k in ipairs(RPC_FIELDS) do
      sub[k] = s[k]
    end
  end
  for _, step in ipairs(s.steps) do
    if step.on == name then
      sub.steps[#sub.steps + 1] = M.bare(step)
    end
  end
  return sub
end

---`${name}` in every text of a step, for the names `as` kept; any other `${...}` stays for the target (the link of its
---app).
---@param v any
---@param vars table<string, string>
---@return any
function M.expand(v, vars)
  if type(v) == "string" then
    return (v:gsub("%${([%a][%w_]*)}", function(name)
      return vars[name]
    end))
  elseif type(v) == "table" then
    local out = {}
    for k, x in pairs(v) do
      out[k] = M.expand(x, vars)
    end
    return out
  end
  return v
end

---The kept values a step names with `${name}`, as `name=value` in the order of their names: what the failure line of a
---step appends, since the line shows the step as the sheet wrote it.
---@param v any
---@param vars table<string, string>
---@return string[]
function M.used(v, vars)
  local seen = {}
  local function walk(x)
    if type(x) == "string" then
      for name in x:gmatch("%${([%a][%w_]*)}") do
        if vars[name] ~= nil then
          seen[name] = true
        end
      end
    elseif type(x) == "table" then
      for _, y in pairs(x) do
        walk(y)
      end
    end
  end
  walk(v)
  local names = vim.tbl_keys(seen)
  table.sort(names)
  return vim.tbl_map(function(name)
    return ("%s=%s"):format(name, tostring(vars[name]))
  end, names)
end

---A `lua` chunk that also writes what it returns, as JSON, to a file of this process (`as`).
---@param chunk string
---@param file string
---@return string
function M.keeping(chunk, file)
  return ("local __kept = (function(...)\n%s\nend)(...)\n"):format(chunk)
    .. ("local __f = assert(io.open(%q, 'wb'))\n"):format(file)
    .. "__f:write(vim.json.encode({ v = __kept }))\n__f:close()"
end

---What the child kept for `as`, or nil and why not.
---@param file string
---@return string|nil value, string|nil err
function M.read_kept(file)
  local f = io.open(file, "rb")
  if not f then
    return nil, "the chunk wrote nothing"
  end
  local text = f:read("*a")
  f:close()
  os.remove(file)
  local ok, doc = pcall(vim.json.decode, text)
  local v = ok and type(doc) == "table" and doc.v or nil
  if type(v) ~= "string" and type(v) ~= "number" then
    return nil, ("the chunk returned %s, not a text or a number"):format(type(v))
  end
  return tostring(v), nil
end

---@param engine string
---@return fun(s: Testing.Sheet, opts: table, ctx: table): table
local function maker(engine)
  if engine == "rpc" then
    return require("testing.sheet.driver_rpc").new
  end
  return require("testing.sheet." .. engine).driver
end

---@param s Testing.Sheet A validated multi sheet.
---@param opts table As for `testing.sheet.session`; `drivers = { [name] = driver }` replaces the driver of a target
---(specs).
---@param ctx Testing.Sheet.DriverContext
---@return table driver See `testing.sheet.driver_rpc`.
function M.driver(s, opts, ctx)
  local sheet = require("testing.sheet")
  local names = sheet.target_names(s.targets)
  local subs, drivers = {}, {}
  for _, name in ipairs(names) do
    subs[name] = M.target_sheet(s, name)
    drivers[name] = (opts.drivers and opts.drivers[name])
      or maker(s.targets[name].engine)(subs[name], opts, ctx)
  end
  local opened = {}
  ---@type table<string, string>
  local vars = {}
  local last

  local D = {}

  ---A failure line of a live sheet with the values masked by every target (each knows the same variables).
  ---@param text any
  ---@return any
  function D.mask(text)
    for _, name in ipairs(names) do
      if drivers[name].mask then
        text = drivers[name].mask(text)
      end
    end
    return text
  end

  ---The order the targets open in: that of their names. A sheet with the clipboard or the windows of the machine opens
  ---those with `requires` first: they may skip it before anything is touched, and before the `setup` of another runs.
  local order = names
  if ctx.prepare then
    order = {}
    for _, first in ipairs({ true, false }) do
      for _, name in ipairs(names) do
        if (subs[name].requires ~= nil) == first then
          order[#order + 1] = name
        end
      end
    end
  end

  ---Every target with its own size; the first skip or failure is the run's.
  ---@return { failure?: string, skip?: string, unstarted?: boolean }|nil
  function D.open_size()
    vars = {}
    for _, name in ipairs(order) do
      -- a live sheet: the target asks itself, after its gate
      local why = ctx.prepare and not subs[name].requires and not s.live and ctx.prepare()
      if why then
        return { failure = why }
      end
      local answer = drivers[name].open_size(subs[name].sizes[1])
      if answer and (answer.skip or answer.failure) then
        if answer.failure then
          answer.failure = name .. ": " .. answer.failure
        end
        return answer
      end
      opened[#opened + 1] = name
    end
    return nil
  end

  ---@param step Testing.Sheet.Step
  ---@param n integer
  ---@return table
  function D.run(step, n)
    local d = drivers[step.on]
    if not d then
      return { reason = ("no target %s"):format(tostring(step.on)) }
    end
    last = step.on
    local used = M.used(M.bare(step), vars)
    local bare = M.expand(M.bare(step), vars)
    local kept
    if step.as then
      kept = vim.fn.tempname() .. "-as.json"
      bare.lua = M.keeping(bare.lua, kept)
    end
    local out = d.run(bare, n) or {}
    if kept then
      if not out.reason and not out.raised then
        local v, err = M.read_kept(kept)
        if v then
          vars[step.as] = v
        else
          out.reason = ("as %s: %s"):format(step.as, err)
        end
      end
      os.remove(kept)
    end
    -- the line names the step as the sheet wrote it, ${name} and all: the values the target saw go with it
    if #used > 0 then
      local with = " (with " .. table.concat(used, ", ") .. ")"
      if out.raised then
        out.raised = tostring(out.raised) .. with
      elseif out.reason then
        out.reason = out.reason .. with
      end
    end
    return out
  end

  ---The picture of the target of the step that ran last.
  function D.evidence(n, tag, dir)
    local d = last and drivers[last]
    if d and d.evidence then
      return d.evidence(n, tag, dir)
    end
    return nil
  end

  function D.prevented()
    local all = {}
    -- every driver, not only the open ones: asked after `close_size` too
    for _, name in ipairs(names) do
      local d = drivers[name]
      all[#all + 1] = d and d.prevented and d.prevented() or nil
    end
    return #all > 0 and table.concat(all, "; ") or nil
  end

  function D.close_size()
    for i = #opened, 1, -1 do
      pcall(drivers[opened[i]].close_size)
    end
    opened = {}
  end

  function D.close()
    D.close_size()
    for i = #names, 1, -1 do
      pcall(drivers[names[i]].close)
    end
  end

  return D
end

return M
