-- TESTS/testing/ci_collect_tree_spec.lua -- `collect` (the `--version` probes of a run, `testing ci verify`, `lint`)
-- ends a process that did not answer in time with its whole tree, not the direct child alone. A scoop shim starts
-- the real program suspended and resumes it only after putting it into a job of its own: ended alone in between, it
-- left `stylua.exe --version` suspended for good, holding the pipes of the `git push` whose pre-push hook ran it.
-- Here a stand-in wrapper starts a detached child that nothing else would end, and does not answer. Windows only
-- (`taskkill /T`; elsewhere the probe is the program itself).
-- @cache-allow spawn
-- (it starts child editors)
return function(H)
  local ok = H.ok
  if vim.fn.has("win32") == 0 then
    print("n/a  the shim that leaves its child suspended exists on Windows only")
    return
  end
  local collect = require("testing.ci").internal.collect
  local nvim = { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l" }

  local function write(path, lines)
    local f = assert(io.open(path, "wb"))
    f:write(table.concat(lines, "\n"))
    f:close()
  end
  local function alive(pid)
    return pid ~= nil and vim.uv.kill(pid, 0) == 0
  end

  -- an answer in time is still the first trimmed line of stdout
  local quick = vim.system({ vim.v.progpath, "--version" }, { text = true })
  local line = collect(quick, 30000)
  ok(
    type(line) == "string" and line:find("^NVIM") ~= nil,
    "a probe that answers is collected: " .. tostring(line)
  )

  local base = vim.fs.normalize(vim.fn.tempname())
  local sleeper, wrapper, pidfile =
    base .. "_sleeper.lua", base .. "_wrapper.lua", base .. "_child.pid"
  write(sleeper, { "vim.uv.sleep(60000)" })
  local argv = vim.deepcopy(nvim)
  argv[#argv + 1] = sleeper
  write(wrapper, {
    -- detached: not in the wrapper's own job, so only a tree kill reaches it (as the shim's suspended child)
    ("local child = vim.system(%s, { detach = true })"):format(vim.inspect(argv)),
    ("local f = assert(io.open(%q, 'wb'))"):format(pidfile),
    "f:write(tostring(child.pid))",
    -- the file exists but stays empty until close: the wait below must not read it too early (it once did, on a
    -- loaded Windows runner); the pause makes that window certain instead of rare
    "vim.uv.sleep(200)",
    "f:close()",
    "vim.uv.sleep(60000)",
  })
  local wargv = vim.deepcopy(nvim)
  wargv[#wargv + 1] = wrapper
  local probe = vim.system(wargv, { text = true })
  -- the child is there before the probe is given up. Wait for a readable pid, not for the file: the wrapper's
  -- io.open creates it empty and the number lands only at f:close(), so under load the file exists while empty.
  local function read_pid()
    local f = io.open(pidfile, "rb")
    if not f then
      return nil
    end
    local pid = tonumber(f:read("*a"))
    f:close()
    return pid
  end
  local pid
  vim.wait(20000, function()
    pid = read_pid()
    return pid ~= nil
  end, 20)
  ok(alive(pid), "the wrapper's child runs before the probe is given up: " .. tostring(pid))

  local t0 = vim.uv.hrtime()
  local got = collect(probe, 1500)
  local ms = (vim.uv.hrtime() - t0) / 1e6
  ok(got == nil, "a probe that does not answer in time is no version: " .. tostring(got))
  ok(ms < 15000, ("collect gives up in time (%d ms)"):format(ms))
  vim.wait(3000, function()
    return not alive(pid)
  end, 50)
  local left = alive(pid)
  if left then
    vim.uv.kill(pid, 9)
  end
  ok(
    not left,
    "the wrapper's child ended with it (no suspended leftover holding the caller's pipes)"
  )
  pcall(vim.uv.kill, probe.pid, 9)
  for _, p in ipairs({ sleeper, wrapper, pidfile }) do
    os.remove(p)
  end
end
