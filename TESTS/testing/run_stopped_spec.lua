-- TESTS/testing/run_stopped_spec.lua -- a run that is stopped (SIGTERM, as Ctrl-C does) takes the child editor of the file
-- along: it went on up to the limit of its file, with everything it had started.
-- @spawn
-- @cache-allow time processes

return function(H)
  local ok = H.ok
  if require("testing.platform").is_windows() then
    print("n/a  Windows has no SIGTERM a process could answer")
    return
  end
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/child_support.lua")
  local lib = vim.api.nvim_get_runtime_file("lua/lib/nvim/json/init.lua", false)[1]
  local root = S.new_root()
  local note = root .. "/child.pid"
  S.write(root .. "/.testing.lua", 'return { isolated = "file" }\n')
  S.write(
    root .. "/TESTS/long_spec.lua",
    ([==[return function(H)
  local f = assert(io.open(%q, "w"))
  f:write(tostring(vim.uv.os_getpid()))
  f:close()
  vim.wait(30000)
  H.ok(true, "x")
end]==]):format(note)
  )
  local run = vim.system({
    vim.v.progpath,
    "-n",
    "-i",
    "NONE",
    "--headless",
    "-u",
    "NONE",
    "-l",
    S.repo .. "/scripts/testing.lua",
    "run",
    root,
    "--no-cache",
    "--file",
    "TESTS/long_spec.lua",
  }, {
    text = true,
    env = {
      LIB_NVIM_DIR = lib and vim.fs.normalize(lib):gsub("/lua/lib/nvim/json/init%.lua$", "") or nil,
      XDG_STATE_HOME = root .. "/state",
      -- the project is this spec's own
      TESTING_TRUST = "1",
    },
  })
  local pid
  vim.wait(60000, function()
    pid = tonumber(S.slurp(note) or "")
    return pid ~= nil
  end, 50)
  ok(pid ~= nil and S.alive(pid), "the child editor runs the file")
  run:kill("sigterm")
  local res = run:wait(30000)
  ok(res.code == 3, "the stopped run says so: exit " .. tostring(res.code))
  if pid then
    local gone = vim.wait(5000, function()
      return not S.alive(pid)
    end, 50)
    ok(gone, "the child editor went with it")
    if not gone then
      pcall(vim.uv.kill, pid, "sigkill")
    end
  end
  S.cleanup()
end
