-- TESTS/testing/ci_commit_held_pipe_spec.lua -- the child run of `ci commit` gives its result soon after the child is
-- gone, although a process the child started still holds its output open (`vim.system():wait()` alone waits for the
-- pipes: a dead run held the slot of heavy runs for minutes, 2026-12-26).

---@diagnostic disable: need-check-nil

return function(H)
  local ok = H.ok
  local commit = require("testing.ci.commit")
  local snapshot = require("testing.ci.snapshot")
  local uv = vim.uv

  local dir = vim.fs.normalize(vim.fn.tempname()) .. "-held"
  vim.fn.mkdir(dir .. "/state", "p")
  local function put(name, text)
    local fh = assert(io.open(dir .. "/" .. name, "wb"))
    fh:write(text)
    fh:close()
    return dir .. "/" .. name
  end
  -- the grandchild inherits the output of the child and outlives it
  put("holder.lua", "vim.uv.sleep(20000)\n")
  local child = put(
    "child.lua",
    ([[
local mode, pidfile = arg[1], arg[2]
local _, pid = vim.uv.spawn(vim.v.progpath, {
  args = { "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", %q },
  stdio = { nil, 1, 2 },
  detached = true,
  hide = true,
})
local fh = assert(io.open(pidfile, "wb"))
fh:write(tostring(pid))
fh:close()
io.stdout:write("child says hello\n")
io.stdout:flush()
if mode == "hang" then
  vim.uv.sleep(60000)
end
os.exit(1)
]]):format(dir .. "/holder.lua")
  )

  local real_system, real_timeout, real_grace =
    snapshot.system, commit.TIMEOUT_MS, commit.PIPE_GRACE_MS
  local pids = {}

  ---@param mode string
  ---@param deadline integer
  local function run(mode, deadline)
    local pidfile = dir .. "/" .. mode .. ".pid"
    snapshot.system = function(_, opts)
      return vim.system({
        vim.v.progpath,
        "-n",
        "-i",
        "NONE",
        "--headless",
        "-u",
        "NONE",
        "-l",
        child,
        mode,
        pidfile,
      }, opts)
    end
    commit.TIMEOUT_MS = deadline
    commit.PIPE_GRACE_MS = 500
    local t0 = uv.hrtime()
    local code, _, _, stdout, why = commit.run_ci(
      { root = dir, sha = "0000000", dir = dir, tree = dir, state = dir .. "/state" },
      dir,
      {},
      {}
    )
    local ms = (uv.hrtime() - t0) / 1e6
    local fh = io.open(pidfile, "rb")
    if fh then
      pids[#pids + 1] = tonumber(fh:read("*a"))
      fh:close()
    end
    return code, stdout, why, ms
  end

  local okr, err = pcall(function()
    -- a child that outlives the TERM of its deadline is killed (Windows ends it at once, so a stand-in shows it)
    do
      local killed, state = {}, {}
      local function handle_of()
        local closing = false
        return {
          is_closing = function()
            return closing
          end,
          close = function()
            closing = true
          end,
        }
      end
      state.handle, state.stdout, state.stderr = handle_of(), handle_of(), handle_of()
      local obj = {
        _state = state,
        kill = function(_, signal)
          killed[#killed + 1] = signal
          state.handle:close()
          state.result = { code = 124, signal = signal, stdout = "kept" }
        end,
      }
      commit.PIPE_GRACE_MS = 50
      local res = commit.finish(obj, 50)
      ok(killed[1] == 9, "a child still alive past its deadline is killed")
      ok(res ~= nil and res.stdout == "kept", "... and its result is taken")
    end

    -- the child ends by itself, the deadline is far away
    local code, stdout, why, ms = run("exit", 60000)
    ok(ms < 10000, ("the result comes soon after the child is gone, took %d ms"):format(ms))
    ok(stdout and stdout:find("child says hello", 1, true) ~= nil, "what the child wrote is kept")
    ok(code == 1, "the exit code of the child, got " .. tostring(code))
    ok(why ~= nil, "no document: a reason is named")

    -- the child runs into the deadline
    code, stdout, why, ms = run("hang", 3000)
    ok(ms < 5500, ("ended at the deadline, not at twice the deadline: %d ms"):format(ms))
    ok(stdout and stdout:find("child says hello", 1, true) ~= nil, "kept at the deadline too")
    ok(code == commit.EXIT_INFRA, "INFRA, got " .. tostring(code))
    ok(
      why ~= nil and why:find("deadline", 1, true) ~= nil,
      "the reason names the deadline: " .. tostring(why)
    )
  end)

  snapshot.system, commit.TIMEOUT_MS, commit.PIPE_GRACE_MS = real_system, real_timeout, real_grace
  for _, pid in ipairs(pids) do
    pcall(uv.kill, pid, "sigkill") -- only the grandchildren this spec started
  end
  vim.fn.delete(dir, "rf")
  assert(okr, err)
end
