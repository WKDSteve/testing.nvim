-- TESTS/testing/sheet_windows_process_spec.lua -- one PowerShell process answers for all window steps of a sheet
-- (testing.sheet.powershell `serve`, windows.ps1): the looks share it, a call without an answer kills it and the next
-- one starts anew, and it ends with the sheet: at its close, after a failure, and when the run is killed hard. Only
-- looks at the windows of the machine, opens and closes none.
-- @cache-allow time processes
---@diagnostic disable: need-check-nil, missing-fields

return function(H)
  local eq, ok = H.eq, H.ok
  local windows = require("testing.sheet.windows")
  local powershell = require("testing.sheet.powershell")

  -- the session ends what the backend started, whatever became of the sheet
  local session = require("testing.sheet.session")
  local sheet = require("testing.sheet")
  local s = assert(sheet.validate({
    id = "win.p",
    title = "windows",
    steps = { { window = "x", process = { "p" }, timeout = 1 } },
  }))
  for _, case in ipairs({
    { "no list", nil, "broken" },
    { "a list", {}, nil },
  }) do
    local stopped = 0
    local run = session.open(s, {
      root = vim.uv.cwd(),
      getenv = function() end,
      windows_backend = {
        list = function()
          return case[2], case[3]
        end,
        close = function() end,
        stop = function()
          stopped = stopped + 1
        end,
      },
    })
    run:close()
    run:close()
    eq(stopped, 1, case[1] .. ": the end of the sheet is the end of the backend, once")
  end

  if powershell.missing() then
    print("n/a  the process of windows.ps1: " .. powershell.missing())
    return
  end

  local function alive(pid)
    return vim.uv.kill(pid, 0) == 0
  end
  local function gone(pid)
    return vim.wait(20000, function()
      return not alive(pid)
    end, 50)
  end

  local server = powershell.serve("windows")
  local code, text = server:ask("list", "look")
  eq(code, 0, "a look: " .. text:sub(1, 300))
  local pid = server.obj.pid
  ok(alive(pid), "the process stays")
  code, text = server:ask("list", "look")
  eq({ code, server.obj.pid }, { 0, pid }, "the second look asks the same process")
  eq(#windows.parse(text) > 0, text ~= "", "its lines are windows")
  eq((server:ask("close 999999999999", "close")), 3, "no such window")
  local none, why = server:ask("rm -r", "nonsense")
  eq(none, nil, "an unknown command is an error")
  ok(why:find("nonsense: unknown command", 1, true), "... with its reason: " .. why)
  eq(server.obj.pid, pid, "... and the process stays")

  none, why = server:ask("list", "look", 0)
  eq(none, nil, "no answer in time")
  ok(why:find("look: no answer of powershell.exe in 0 ms", 1, true), "... is said: " .. why)
  ok(gone(pid), "... and the process is killed")
  code = server:ask("list", "look")
  eq(code, 0, "the next question starts another one")
  local second = server.obj.pid
  ok(second ~= pid, "... a new process")
  local obj = server.obj
  server:stop()
  server:stop()
  ok(gone(second), "it ends with the sheet")
  local last = obj:wait(1000)
  eq({ last.code, last.signal }, { 0, 0 }, "... by itself, because its stdin ended")

  -- a run that is killed closes nothing itself
  local file = vim.fs.normalize(vim.fn.tempname()) .. "-pid"
  local script = file .. ".lua"
  local f = assert(io.open(script, "wb"))
  f:write(
    ([[
vim.opt.rtp:prepend(%q)
vim.opt.rtp:prepend(%q)
local server = require("testing.sheet.powershell").serve("windows")
local code, text = server:ask("list", "look")
local f = assert(io.open(%q, "wb"))
f:write(code and tostring(server.obj.pid) or ("error " .. text))
f:close()
vim.wait(60000)
]]):format(
      require("testing.export").PLUGIN_ROOT,
      vim.fs.dirname(
        vim.fs.dirname(vim.fs.dirname(vim.api.nvim_get_runtime_file("lua/lib/nvim", false)[1]))
      ),
      file
    )
  )
  f:close()
  local run =
    vim.system({ vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", script })
  local said
  vim.wait(40000, function()
    local h = io.open(file, "rb")
    said = h and h:read("*a") or ""
    if h then
      h:close()
    end
    return said ~= ""
  end, 50)
  local child = tonumber(said)
  ok(child, "the other run has a process: " .. tostring(said))
  ok(alive(child), "... which lives")
  run:kill("sigkill")
  run:wait(10000)
  ok(gone(child), "a run that is killed takes its process along")
  os.remove(file)
  os.remove(script)
end
