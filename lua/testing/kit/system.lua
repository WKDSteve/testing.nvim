---@module 'testing.kit.system'
---@brief B4: `vim.system` answered from a script until the case ends (docs/KIT.md).
---The stand-in keeps the contract of `vim.system`: `wait()` gives `{ code, signal, stdout, stderr }`, a stream that is
---off or has its own handler is `nil` there, a handler gets `(err, data)` and `data = nil` at the end, `text = true`
---turns `\r\n` into `\n`, `write` needs `stdin = true`, and `on_exit` runs later (on the main loop).

---@class Testing.Kit.SystemLine
---@field match? string[] The argv starts with these (no `match`: every argv).
---@field code? integer Default 0.
---@field signal? integer Default 0.
---@field stdout? string
---@field stderr? string
---@field error? string `vim.system` itself raises this (a program that cannot start).

---@class Testing.Kit.SystemCall
---@field argv string[]
---@field opts table
---@field stdin string[] What was written to stdin, in pieces (`opts.stdin` first).
---@field line? integer The line of the script that answered.

---@param argv string[]
---@param match string[]|nil
---@return boolean
local function starts_with(argv, match)
  if match == nil then
    return true
  end
  for i, want in ipairs(match) do
    if argv[i] ~= want then
      return false
    end
  end
  return true
end

---@param script Testing.Kit.SystemLine[]
---@return Testing.Kit.SystemCall[] calls
return function(script)
  local kit = require("testing.kit")
  if type(script) ~= "table" then
    error("testing.kit: system(script) takes a list of { match = {...}, code, stdout, stderr }", 2)
  end
  for i, line in ipairs(script) do
    if type(line) ~= "table" or (line.match ~= nil and type(line.match) ~= "table") then
      error(("testing.kit: system: line %d is { match = { argv prefix }, ... }"):format(i), 2)
    end
  end
  if not kit.active() then
    error(
      "testing.kit: system needs a case of the runner or a kit.scope(fn) around it, to put vim.system back",
      2
    )
  end
  ---@type Testing.Kit.SystemCall[]
  local calls = {}
  local pid = 70000

  local function fake(cmd, opts, on_exit)
    if type(cmd) ~= "table" then
      error("testing.kit: system: the stand-in of vim.system takes argv as a list", 2)
    end
    opts = opts or {}
    local argv = vim.deepcopy(cmd)
    local call = { argv = argv, opts = opts, stdin = {} }
    calls[#calls + 1] = call
    local line, at
    for i, l in ipairs(script) do
      if starts_with(argv, l.match) then
        line, at = l, i
        break
      end
    end
    if not line then
      error(("testing.kit: system: no line of the script matches %s"):format(vim.inspect(argv)), 2)
    end
    call.line = at
    if line.error then
      error(line.error, 2)
    end
    if type(opts.stdin) == "string" then
      call.stdin[1] = opts.stdin
    elseif type(opts.stdin) == "table" then
      for _, s in ipairs(opts.stdin) do
        call.stdin[#call.stdin + 1] = s .. "\n"
      end
    end

    ---@param which "stdout"|"stderr"
    ---@return string|nil
    local function output(which)
      local data = line[which] or ""
      if opts.text then
        data = data:gsub("\r\n", "\n")
      end
      local sink = opts[which]
      if type(sink) == "function" then
        vim.schedule(function()
          if data ~= "" then
            sink(nil, data)
          end
          sink(nil, nil)
        end)
        return nil
      end
      if sink == false then
        return nil
      end
      return data
    end

    local result = {
      code = line.code or 0,
      signal = line.signal or 0,
      stdout = output("stdout"),
      stderr = output("stderr"),
    }
    pid = pid + 1
    local closing = false
    local obj = { pid = pid }
    function obj:wait(_)
      closing = true
      return result
    end
    function obj:kill(_)
      closing = true
    end
    function obj:is_closing()
      return closing
    end
    function obj:write(data)
      if opts.stdin ~= true then
        error("stdin has not been opened on this object", 2)
      end
      if type(data) == "table" then
        for _, s in ipairs(data) do
          call.stdin[#call.stdin + 1] = s .. "\n"
        end
      elseif type(data) == "string" then
        call.stdin[#call.stdin + 1] = data
      end
    end
    if on_exit then
      vim.schedule(function()
        closing = true
        on_exit(result)
      end)
    end
    return obj
  end

  kit.patch(vim, "system", fake)
  return calls
end
