-- TESTS/testing/planted_program_spec.lua -- PowerShell, taskkill and the helpers of the sheets are never a file of the
-- current folder: their argv goes through `testing.start_argv`, which hands it to `lib.nvim.cross.executable.argv` where
-- lib.nvim has that. Nothing is started: `vim.system` and `uv.spawn` are stand-ins.

return function(H)
  local ok, eq = H.ok, H.eq
  local LIB = "lib.nvim.cross.executable"
  local PREFIX = "X:/of-path/"
  local uv = vim.uv
  local child = require("testing.child")
  local start_argv = require("testing.start_argv")

  ---A lib.nvim whose `argv` puts a folder in front, which shows that a start went through it; without `has_argv` one
  ---from before `argv`.
  local function lib_with(real, has_argv)
    return setmetatable({}, {
      __index = function(_, key)
        if key ~= "argv" then
          return real[key]
        end
        return has_argv
            and function(argv)
              return vim.list_extend({ PREFIX .. argv[1] }, argv, 2)
            end
          or nil
      end,
    })
  end

  local function handle()
    return {
      pid = 100,
      ended = false,
      uv_handle = {
        is_closing = function()
          return false
        end,
      },
    }
  end

  ---@type table<string, { want: string[], start: fun(seen: string[]) }>
  local STARTS = {
    ["kill_tree"] = {
      want = { "powershell.exe", "taskkill" },
      start = function()
        child.kill_tree(handle())
      end,
    },
    ["kill_tree_async"] = {
      want = { "powershell.exe", "taskkill" },
      start = function(seen)
        child.kill_tree_async(handle())
        vim.wait(5000, function()
          return #seen >= 2
        end, 5)
      end,
    },
    ["helper of a sheet"] = {
      want = { "powershell.exe" },
      start = function()
        require("testing.sheet.helper_proc").start({ "powershell.exe", "-NoProfile" }, {})
      end,
    },
  }
  if require("testing.platform").is_windows() then
    STARTS["process tree of perf"] = {
      want = { "powershell" },
      start = function()
        require("testing.perf.tree").start({ root = 1 })
      end,
    }
  else
    print("n/a  the process tree of perf starts PowerShell on Windows only")
  end

  ---The programs a start hands to the system, in their order.
  ---@param case { want: string[], start: fun(seen: string[]) }
  ---@param has_argv boolean
  ---@return string[]
  local function programs(case, has_argv)
    local seen = {}
    local real_lib = require(LIB)
    local real = {
      system = vim.system,
      spawn = uv.spawn,
      process_kill = uv.process_kill,
      kill = uv.kill,
      windows = child.platform.windows,
      winproc = child.winproc,
    }
    package.loaded[LIB] = lib_with(real_lib, has_argv)
    child.platform.windows, child.winproc = true, false
    vim.system = function(argv, _, on_exit)
      seen[#seen + 1] = argv[1]
      local res = { code = 0, signal = 0, stdout = "100 1 5000\n", stderr = "" }
      if on_exit then
        on_exit(res)
      end
      return {
        pid = 1,
        wait = function()
          return res
        end,
      }
    end
    uv.spawn = function(program)
      seen[#seen + 1] = program
      return nil, "ENOENT: stand-in"
    end
    uv.process_kill = function() end
    uv.kill = function()
      return 0
    end
    local done, err = pcall(case.start, seen)
    vim.system, uv.spawn, uv.process_kill, uv.kill =
      real.system, real.spawn, real.process_kill, real.kill
    child.platform.windows, child.winproc = real.windows, real.winproc
    package.loaded[LIB] = real_lib
    ok(done, "the start does not raise: " .. tostring(err))
    return seen
  end

  for name, case in pairs(STARTS) do
    local want = vim.tbl_map(function(program)
      return PREFIX .. program
    end, case.want)
    eq(programs(case, true), want, name .. ": every program is the one lib.nvim answers")
    eq(programs(case, false), case.want, name .. ": as it is with an older lib.nvim")
  end

  -- the watch of a procs step looks its pwsh up with `exepath`, which finds one of the current folder first
  if require("testing.platform").is_windows() then
    local real_lib, real_exepath = require(LIB), vim.fn.exepath
    local env = { TESTING_PROC_WATCH = vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)) }
    for _, has_argv in ipairs({ true, false }) do
      package.loaded[LIB] = lib_with(real_lib, has_argv)
      ---@diagnostic disable-next-line: duplicate-set-field
      vim.fn.exepath = function()
        return "C:/project/pwsh.exe"
      end
      local found, cmd, why = pcall(require("testing.sheet.proc_watch").find, function(name)
        return env[name]
      end)
      vim.fn.exepath = real_exepath
      package.loaded[LIB] = real_lib
      ok(found and type(cmd) == "table", "the watch has a command line: " .. tostring(why or cmd))
      eq(
        type(cmd) == "table" and cmd[1],
        has_argv and PREFIX .. "pwsh" or "C:/project/pwsh.exe",
        has_argv and "its pwsh is the one lib.nvim answers" or "... and exepath's with an older one"
      )
    end
  end

  -- a name that only the current folder has
  local dir, cwd = vim.fn.tempname(), vim.fn.getcwd()
  vim.fn.mkdir(dir, "p")
  assert(io.open(dir .. "/planted-tool.exe", "w")):close()
  vim.api.nvim_set_current_dir(dir)
  local done, argv = pcall(start_argv, { "planted-tool", "x" })
  vim.api.nvim_set_current_dir(cwd)
  vim.fn.delete(dir, "rf")
  ok(done, "it answers: " .. tostring(argv))
  eq(argv[2], "x", "the arguments stay")
  ok(not argv[1]:find(vim.fs.basename(dir), 1, true), "not the file of the current folder")
  if vim.fn.has("win32") == 1 and require(LIB).argv then
    ok(
      argv[1] ~= "planted-tool",
      "the bare name, which Windows looks up there first, is not handed on"
    )
  else
    eq(argv[1], "planted-tool", "the name stays")
  end
end
