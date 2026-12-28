---@module 'testing.sheet.keep'
---@brief Values a step keeps under a name (`keep`, and `as` on a `lua` step of a multi sheet) and `${name}` in the texts
---of the steps after it.
---@description
--- One implementation for every engine and for the test cases: the session fills the texts in before a driver sees the
--- step, so no driver knows about names. A value is a text (a number is written as one); `${name}` puts it in as it is,
--- also inside an expression.
---
--- The dollars in front of `{name}`: one takes the value, two write `${name}` itself, and in a longer run each pair is
--- one dollar (`$$${price}` is a dollar and the value). They only mean something in a sheet that keeps a value; in any
--- other sheet every text is what it says.

local M = {}

---The most bytes of a kept value: it goes into the texts of steps, a whole page is a mistake.
M.MAX_BYTES = 8 * 1024
---The most letters of a name.
M.MAX_NAME = 30
M.NAME = "^[%a][%w_]*$"

---`${name}` with the dollars in front of it.
local PLACEHOLDER = "(%$+){([%a][%w_]*)}"

---Fields of a step that are no texts of the target: a report shows them as they are.
local OWN = { note = true, as = true, on = true, model = true }

---@param name any
---@return boolean
function M.is_name(name)
  return type(name) == "string" and #name <= M.MAX_NAME and name:match(M.NAME) ~= nil
end

---`${name}` filled in, in every text of a value. A name nothing kept stays as it is (the `${link}` of an app).
---@param v any
---@param vars table<string, string>
---@return any
function M.expand(v, vars)
  if type(v) == "string" then
    return (
      v:gsub(PLACEHOLDER, function(dollars, name)
        local before = ("$"):rep(math.floor(#dollars / 2))
        if #dollars % 2 == 0 then
          return before .. "{" .. name .. "}"
        elseif vars[name] == nil then
          return nil
        end
        return before .. vars[name]
      end)
    )
  elseif type(v) == "table" then
    -- the metatable too: `vim.empty_dict()` is an object, not a list
    local out = setmetatable({}, getmetatable(v))
    for k, x in pairs(v) do
      out[k] = M.expand(x, vars)
    end
    return out
  end
  return v
end

---The step a target runs: the texts filled in, the fields of the report left alone.
---@param step table
---@param vars table<string, string>
---@return table
function M.expand_step(step, vars)
  local out = {}
  for k, v in pairs(step) do
    out[k] = OWN[k] and v or M.expand(v, vars)
  end
  return out
end

---Call `fn(name, at)` for each `${name}` of a value, tables in the order of their keys.
---@param v any
---@param at string
---@param fn fun(name: string, at: string)
local function each(v, at, fn)
  if type(v) == "string" then
    for dollars, name in v:gmatch(PLACEHOLDER) do
      if #dollars % 2 == 1 then
        fn(name, at)
      end
    end
  elseif type(v) == "table" then
    local keys = vim.tbl_keys(v)
    table.sort(keys, function(a, b)
      if type(a) == type(b) then
        return a < b
      end
      return type(a) == "number"
    end)
    for _, k in ipairs(keys) do
      each(v[k], type(k) == "number" and ("%s[%d]"):format(at, k) or (at .. "." .. k), fn)
    end
  end
end

---The kept values a step names with `${name}`, as `name=value` in the order of their names: what the failure line of a
---step appends, since the line shows the step as the sheet wrote it.
---@param step any
---@param vars table<string, string>
---@return string[]
function M.used(step, vars)
  local seen = {}
  each(step, "", function(name)
    seen[name] = vars[name] ~= nil or nil
  end)
  local names = vim.tbl_keys(seen)
  table.sort(names)
  return vim.tbl_map(function(name)
    return ("%s=%s"):format(name, tostring(vars[name]))
  end, names)
end

---Does a step of the sheet keep a value?
---@param s { steps?: table[] }
---@return boolean
function M.uses(s)
  for _, step in ipairs(s.steps or {}) do
    if type(step) == "table" and step.as ~= nil then
      return true
    end
  end
  return false
end

---The first `${name}` no step before it kept, by step and field. A sheet that keeps nothing has no names. The address of
---an `open` may name a value of the sheet's app (`${link}`), which only the running app knows.
---@param steps table[] Each checked on its own before.
---@param has_app fun(step: table): boolean Has the target of this step an app?
---@return string|nil err
function M.check(steps, has_app)
  if not M.uses({ steps = steps }) then
    return nil
  end
  local kept, order = {}, {}
  for i, step in ipairs(steps) do
    local texts = {}
    for k, v in pairs(step) do
      if not OWN[k] then
        texts[k] = v
      end
    end
    local err
    each(texts, ("steps[%d]"):format(i), function(name, at)
      if err or kept[name] or (step.open ~= nil and has_app(step)) then
        return
      end
      err = ("%s: no step before keeps ${%s} (%s); $${%s} is the text itself"):format(
        at,
        name,
        #order > 0 and ("kept so far: " .. table.concat(order, ", ")) or "nothing is kept yet",
        name
      )
    end)
    if err then
      return err
    end
    if step.as and not kept[step.as] then
      kept[step.as] = true
      order[#order + 1] = step.as
    end
  end
  return nil
end

---A value as it is kept: a text or a number, or nil and why not.
---@param v any
---@param what string What gave it, for the message (`the chunk returned`).
---@return string|nil value, string|nil err
function M.value(v, what)
  if v == vim.NIL then
    v = nil
  end
  if type(v) ~= "string" and type(v) ~= "number" then
    return nil, ("%s %s, not a text or a number"):format(what, type(v))
  end
  -- (LuaJIT writes a whole number from 1e14 on as `1e+14`)
  local text = type(v) == "number"
      and v == math.floor(v)
      and math.abs(v) < 2 ^ 53
      and ("%d"):format(v)
    or tostring(v)
  if #text > M.MAX_BYTES then
    return nil, ("%s %d bytes, at most %d are kept"):format(what, #text, M.MAX_BYTES)
  end
  return text, nil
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
  return M.value(ok and type(doc) == "table" and doc.v or nil, "the chunk returned")
end

---Run a step with the values kept so far, and keep the one it names.
---@param step table As a target sees it, with `as` (without `on`).
---@param vars table<string, string> Changed when the step keeps a value.
---@param run fun(step: table): table|nil The step function of the driver.
---@return table out
function M.run(step, vars, run)
  local used = M.used(step, vars)
  local bare = M.expand_step(step, vars)
  bare.as = nil
  local file
  if step.as and step.lua then
    file = vim.fn.tempname() .. "-as.json"
    bare.lua = M.keeping(bare.lua, file)
  end
  local out = run(bare) or {}
  if step.as and not out.reason and not out.raised and not out.skip then
    local v, err
    if file then
      v, err = M.read_kept(file)
    else
      v, err = M.value(out.kept, "the step gave")
    end
    if v then
      vars[step.as] = v
    else
      out.reason = ("as %s: %s"):format(step.as, err)
    end
  end
  if file then
    os.remove(file)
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

---A driver of one target whose steps keep values: every size starts without any.
---@param driver table See `testing.sheet.driver_rpc`.
---@return table
function M.driver(driver)
  ---@type table<string, string>
  local vars = {}
  return setmetatable({
    open_size = function(size)
      vars = {}
      return driver.open_size(size)
    end,
    run = function(step, n)
      return M.run(step, vars, function(bare)
        return driver.run(bare, n)
      end)
    end,
  }, { __index = driver })
end

return M
