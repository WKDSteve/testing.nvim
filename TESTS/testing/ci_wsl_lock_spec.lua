-- TESTS/testing/ci_wsl_lock_spec.lua -- the mirror lock of `ci commit --wsl` (testing.ci.wsl.lock_lines/run_line),
-- run for real in bash: a child of the run does not inherit the lock's fd, a stopped orphan the run left behind is
-- ended when the run ends and does not keep the lock, an orphan of an earlier run is ended before the next run starts,
-- and a run that waits too long names the holder. On 2026-11-22 one stopped, orphaned sheet child (a detached
-- `nvim --embed`) held the lock for an hour while every `--wsl` check of every session waited.
-- Each case has a mirror of its own below a temporary HOME: never the real ~/.cache/testing-wsl/.lock.

---@diagnostic disable: need-check-nil

return function(H)
  local ok = H.ok
  if require("testing.platform").is_windows() then
    print("n/a  the mirror lock runs in bash in WSL (flock, /proc); checked on Linux")
    return
  end
  for _, tool in ipairs({ "bash", "flock", "setsid", "ps", "awk" }) do
    if vim.fn.executable(tool) ~= 1 then
      print("n/a  no " .. tool .. " on this machine")
      return
    end
  end
  if not vim.uv.fs_stat("/proc/self/fd") then
    print("n/a  no /proc on this machine")
    return
  end

  local wsl = require("testing.ci.wsl")

  local function write(path, text)
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function read(path)
    local f = io.open(path, "rb")
    if not f then
      return nil
    end
    local t = f:read("*a")
    f:close()
    return t
  end
  ---A process that is gone (or a zombie): nothing it held is held any more.
  local function gone(pid)
    local stat = read("/proc/" .. pid .. "/stat")
    return stat == nil or stat:match("^%d+ %b() (%a)") == "Z"
  end
  local leftovers = {}
  ---The pid a helper wrote to `path` (waits for it); remembered to be ended at the end of the file whatever happens.
  local function pid_in(path)
    local pid
    vim.wait(5000, function()
      pid = tonumber(vim.trim(read(path) or ""))
      return pid ~= nil
    end, 20)
    if pid then
      leftovers[#leftovers + 1] = pid
    end
    return pid
  end
  ---A fresh HOME with its own mirror folder (`$HOME/m`).
  local function home()
    local dir = vim.fs.normalize(vim.fn.tempname()) .. "-wsl-lock"
    vim.fn.mkdir(dir .. "/m", "p")
    return dir
  end
  ---The lock part of the WSL script around `cmd`, as `wsl.script` puts it together.
  local function fragment(cmd)
    local lines = { "set -u", 'M="$HOME/m"', 'mkdir -p "$M"' }
    vim.list_extend(lines, wsl.lock_lines())
    lines[#lines + 1] = wsl.run_line(cmd)
    return table.concat(lines, "\n") .. "\n"
  end
  local function start(dir, cmd, on_stderr)
    return vim.system({ "bash", "-s" }, {
      text = true,
      stdin = fragment(cmd),
      env = { HOME = dir },
      stderr = on_stderr,
    })
  end
  local function run(dir, cmd)
    return start(dir, cmd):wait(20000)
  end
  local function lock_free(dir)
    return vim.system({ "flock", "-n", dir .. "/m/.lock", "true" }):wait(5000).code == 0
  end

  -- a command of the run does not inherit the lock's fd (the shell alone holds it)
  do
    local dir = home()
    write(dir .. "/a.sh", ('ls -l /proc/$$/fd > "%s/fds" 2>&1\n'):format(dir))
    local res = run(dir, ('sh "%s/a.sh"'):format(dir))
    ok(res.code == 0, "fd: the run ends well (" .. tostring(res.stderr) .. ")")
    local fds = read(dir .. "/fds")
    ok(fds ~= nil and fds ~= "", "fd: the command listed its descriptors")
    ok(
      fds ~= nil and fds ~= "" and not fds:find("/m/.lock", 1, true),
      "fd: the command of the run has no fd on the lock: " .. tostring(fds)
    )
  end

  -- a detached grandchild that stops itself and outlives the run (the orphaned sheet child): ended with the run,
  -- and the lock is free
  do
    local dir = home()
    write(
      dir .. "/gc.sh",
      ('echo $$ > "%s/gc.tmp"; mv "%s/gc.tmp" "%s/gc.pid"\nkill -STOP $$\nsleep 30\n'):format(
        dir,
        dir,
        dir
      )
    )
    write(
      dir .. "/b.sh",
      ('setsid sh "%s/gc.sh" </dev/null >/dev/null 2>&1 &\nwhile [ ! -s "%s/gc.pid" ]; do sleep 0.05; done\n'):format(
        dir,
        dir
      )
    )
    local res = run(dir, ('sh "%s/b.sh"'):format(dir))
    ok(res.code == 0, "orphan: the run ends well (" .. tostring(res.stderr) .. ")")
    local pid = pid_in(dir .. "/gc.pid")
    ok(pid ~= nil, "orphan: the grandchild started")
    if pid then
      ok(
        vim.wait(3000, function()
          return gone(pid)
        end, 20),
        "orphan: the stopped grandchild is ended with the run"
      )
    end
    ok(lock_free(dir), "orphan: the lock is free after the run")
  end

  -- an orphan of an earlier run (its shell was killed before the exit trap) is ended before the next run checks out
  do
    local dir = home()
    write(
      dir .. "/o.sh",
      ('echo $$ > "%s/o.tmp"; mv "%s/o.tmp" "%s/o.pid"\nkill -STOP $$\nsleep 30\n'):format(
        dir,
        dir,
        dir
      )
    )
    vim
      .system({ "bash", "-c", ('setsid sh "%s/o.sh" </dev/null >/dev/null 2>&1 &'):format(dir) }, {
        env = { TESTING_WSL_RUN = dir .. "/m" },
      })
      :wait(5000)
    local pid = pid_in(dir .. "/o.pid")
    ok(pid ~= nil and not gone(pid), "earlier orphan: it is there and stopped")
    write(
      dir .. "/c.sh",
      ('p=$(cat "%s/o.pid"); i=0\n'):format(dir)
        .. "while [ $i -lt 40 ]; do s=$(awk '{print $3}' /proc/$p/stat 2>/dev/null)\n"
        .. '  case "$s" in ""|Z) break;; esac; sleep 0.05; i=$((i+1)); done\n'
        .. ('case "$s" in ""|Z) echo gone;; *) echo "alive $s";; esac > "%s/seen"\n'):format(dir)
    )
    local res = run(dir, ('sh "%s/c.sh"'):format(dir))
    ok(res.code == 0, "earlier orphan: the run ends well (" .. tostring(res.stderr) .. ")")
    H.eq(
      vim.trim(read(dir .. "/seen") or ""),
      "gone",
      "earlier orphan: ended before the run's command started"
    )
  end

  -- a process that carries the marker of ANOTHER mirror is left alone (a nested run, a second user of the machine)
  do
    local dir, other = home(), home()
    write(
      dir .. "/x.sh",
      ('echo $$ > "%s/x.tmp"; mv "%s/x.tmp" "%s/x.pid"\nsleep 30\n'):format(dir, dir, dir)
    )
    vim
      .system({ "bash", "-c", ('setsid sh "%s/x.sh" </dev/null >/dev/null 2>&1 &'):format(dir) }, {
        env = { TESTING_WSL_RUN = other .. "/m" },
      })
      :wait(5000)
    local pid = pid_in(dir .. "/x.pid")
    local res = run(dir, "true")
    ok(res.code == 0, "other mirror: the run ends well")
    ok(pid ~= nil and not gone(pid), "other mirror: its process is not ended")
  end

  -- without flock there is no lock, and another check of the mirror may be running: nothing is swept
  do
    local dir = home()
    local bin = dir .. "/bin"
    vim.fn.mkdir(bin, "p")
    for _, tool in ipairs({ "mkdir", "grep", "env", "sh", "true" }) do
      vim.uv.fs_symlink(vim.fn.exepath(tool), bin .. "/" .. tool)
    end
    write(
      dir .. "/y.sh",
      ('echo $$ > "%s/y.tmp"; mv "%s/y.tmp" "%s/y.pid"\nsleep 30\n'):format(dir, dir, dir)
    )
    vim
      .system({
        "bash",
        "-c",
        ('setsid sh "%s/y.sh" </dev/null >/dev/null 2>&1 &'):format(dir),
      }, {
        env = { TESTING_WSL_RUN = dir .. "/m" },
      })
      :wait(5000)
    local pid = pid_in(dir .. "/y.pid")
    local res = vim
      .system({ vim.fn.exepath("bash"), "-s" }, {
        text = true,
        stdin = fragment("true"),
        env = { HOME = dir, PATH = bin },
      })
      :wait(20000)
    ok(res.code == 0, "no flock: the run ends well (" .. tostring(res.stderr) .. ")")
    ok(
      pid ~= nil and not gone(pid),
      "no flock: a process with the mirror's marker is left alone (it may be another check's)"
    )
  end

  -- the note of a check that was killed while it waited is removed by the next one that gets the lock (its pid could be
  -- the holder's later, which would then be counted as waiting instead of named); a living one stays
  do
    local dir = home()
    write(dir .. "/m/.wait.999999999", "")
    write(dir .. "/m/.wait.1", "")
    local res = run(dir, "true")
    ok(res.code == 0, "stale wait note: the run ends well")
    ok(
      vim.uv.fs_stat(dir .. "/m/.wait.999999999") == nil,
      "stale wait note: the note of a pid that is gone is removed"
    )
    ok(
      vim.uv.fs_stat(dir .. "/m/.wait.1") ~= nil,
      "stale wait note: the note of a living pid stays"
    )
  end

  -- the exit code of the run's command is the script's
  do
    local res = run(home(), "sh -c 'exit 7'")
    H.eq(res.code, 7, "exit code: the command's, through the exit trap")
  end

  -- waiting names the holder, again after LOCK_WAIT_S, then the run goes on once the lock is free. The holder is taken
  -- as on 2026-11-22: the flock program locks fd 9 and ends (so /proc/locks names no living pid), and what holds it
  -- is a process that inherited the fd; a second waiting check is counted, not named.
  do
    local dir = home()
    local holder = vim.system({
      "bash",
      "-c",
      'exec 9>"$0"; flock 9; exec sleep 31.7',
      dir .. "/m/.lock",
    }, { stdout = false, stderr = false })
    vim.wait(2000, function()
      return not lock_free(dir)
    end, 20)
    local saved = wsl.LOCK_WAIT_S
    wsl.LOCK_WAIT_S = 1
    local err = {}
    local ok_start, job = pcall(start, dir, "true", function(_, data)
      err[#err + 1] = data
    end)
    local ok_second, second = pcall(start, dir, "true")
    wsl.LOCK_WAIT_S = saved
    ok(ok_start and ok_second, "holder: the runs start")
    local said = vim.wait(10000, function()
      -- the line of the start, and the one after LOCK_WAIT_S
      return table.concat(err):find("lock[^\n]*\n.*1 other check%(s%) waiting") ~= nil
    end, 50)
    local text = table.concat(err)
    ok(said, "holder: a run that waits says so, and counts the other waiting check: " .. text)
    ok(
      text:find("held by: +" .. holder.pid .. " ") ~= nil,
      "holder: the pid of the process that holds the lock: " .. text
    )
    H.has(text, "sleep 31.7", "holder: its command line")
    ok(
      not text:find("held by:[^\n]*bash %-s"),
      "holder: a waiting check is not named as the holder: " .. text
    )
    holder:kill(9)
    local res = ok_start and job:wait(10000) or {}
    ok(res.code == 0, "holder: the run goes on once the lock is free")
    local res2 = ok_second and second:wait(10000) or {}
    ok(res2.code == 0, "holder: and so does the second one")
    -- and says how long it waited (the metrics line takes it: `lock_wait_ms`)
    local waited = wsl.lock_wait_ms(table.concat(err))
    ok(
      waited ~= nil and waited >= 1000,
      "holder: the run says how long it waited for the lock: "
        .. tostring(waited)
        .. " | "
        .. table.concat(err):gsub("\n", " | ")
    )
  end

  -- the mirror behind a link (a home on another disk): /proc names the lock file with the link resolved
  do
    local dir = home()
    assert(vim.uv.fs_rename(dir .. "/m", dir .. "/elsewhere"))
    assert(vim.uv.fs_symlink(dir .. "/elsewhere", dir .. "/m"))
    local holder = vim.system({
      "bash",
      "-c",
      'exec 9>"$0"; flock 9; exec sleep 31.8',
      dir .. "/m/.lock",
    }, { stdout = false, stderr = false })
    vim.wait(2000, function()
      return not lock_free(dir)
    end, 20)
    local err = {}
    local job = start(dir, "true", function(_, data)
      err[#err + 1] = data
    end)
    vim.wait(10000, function()
      return table.concat(err):find("held by:[^\n]*\n") ~= nil
    end, 20)
    local text = table.concat(err)
    holder:kill(9)
    ok(
      text:find("held by: +" .. holder.pid .. " ") ~= nil,
      "holder: named through a link, too: " .. text
    )
    ok(job:wait(10000).code == 0, "holder: ... and the run goes on")
  end

  -- a check that has to wait says at once what holds the lock and what else waits, by the names the checks gave
  -- themselves; the notes are gone with them
  do
    local dir = home()
    local function check(label, cmd, on_stderr, fork)
      local lines = { "set -u", 'M="$HOME/m"', 'mkdir -p "$M"' }
      vim.list_extend(lines, wsl.lock_lines(label))
      -- a child of the shell with the lock file open, as every `$(...)` of it is for a moment
      lines[#lines + 1] = fork and "sleep 30 & fork=$!" or nil
      lines[#lines + 1] = wsl.run_line(cmd)
      lines[#lines + 1] = fork and 'kill "$fork"' or nil
      return vim.system({ "bash", "-s" }, {
        text = true,
        stdin = table.concat(lines, "\n") .. "\n",
        env = { HOME = dir },
        stderr = on_stderr,
      })
    end
    local function notes(kind)
      return vim.fn.glob(dir .. "/m/" .. kind .. ".*", true, true)
    end
    local gate = dir .. "/go"
    local held = check(
      "lib.nvim@aaaaaaaa full",
      ("sh -c 'while [ ! -e \"%s\" ]; do sleep 0.05; done'"):format(gate),
      nil,
      true
    )
    ok(
      vim.wait(5000, function()
        return #notes(".hold") == 1 and not lock_free(dir)
      end, 20),
      "names: the first check holds the lock"
    )
    local first = check("ui.nvim@bbbbbbbb quick", "true")
    ok(
      vim.wait(5000, function()
        return #notes(".wait") == 1
      end, 20),
      "names: a second one waits"
    )
    local err, t0 = {}, vim.uv.hrtime()
    local late = check("tasks.nvim@cccccccc quick", "true", function(_, data)
      err[#err + 1] = data
    end)
    vim.wait(20000, function()
      return table.concat(err):find("waiting for the mirror lock[^\n]*\n") ~= nil
    end, 20)
    local text = table.concat(err)
    ok(
      (vim.uv.hrtime() - t0) / 1e9 < wsl.LOCK_WAIT_S / 2,
      "names: said at once, not after LOCK_WAIT_S"
    )
    ok(
      text:find("held by: %d+ lib%.nvim@aaaaaaaa full for %d+ s %(1 other") ~= nil,
      "names: the holder and since when: " .. text
    )
    ok(
      text:find("%(1 other check%(s%) waiting: ui%.nvim@bbbbbbbb quick for %d+ s%)") ~= nil,
      "names: the other waiting check: " .. text
    )
    write(gate, "")
    for _, job in ipairs({ held, first, late }) do
      local res = job:wait(20000)
      ok(res.code == 0, "names: the run ends well (" .. tostring(res.stderr) .. ")")
    end
    H.eq(notes(".hold"), {}, "names: no note of a holder is left")
    H.eq(notes(".wait"), {}, "names: no note of a waiting check is left")
  end

  -- the wait is measured on a monotonic clock: a wall clock set back while the check waits (the hosted ubuntu leg,
  -- 2026-12-07: 664, 690 and 980 ms for a wait that `flock -w 1` had already timed out once) does not shorten it.
  -- A `date` on the PATH that goes back stands in for that wall clock.
  do
    local dir = home()
    local fake = dir .. "/bin"
    vim.fn.mkdir(fake, "p")
    write(
      fake .. "/date",
      '#!/bin/sh\nif [ -e "$0.n" ]; then echo 1999999999000; else : > "$0.n"; echo 2000000000000; fi\n'
    )
    vim.uv.fs_chmod(fake .. "/date", tonumber("755", 8))
    local holder = vim.system({ "flock", dir .. "/m/.lock", "sleep", "0.6" })
    vim.wait(2000, function()
      return not lock_free(dir)
    end, 20)
    local res = vim
      .system({ "bash", "-s" }, {
        text = true,
        stdin = fragment("true"),
        env = { HOME = dir, PATH = fake .. ":" .. vim.env.PATH },
      })
      :wait(20000)
    holder:wait(5000)
    local waited = wsl.lock_wait_ms(res.stderr)
    ok(res.code == 0, "monotonic: the run ends well (" .. tostring(res.stderr) .. ")")
    ok(
      waited ~= nil and waited >= 300 and waited < 10000,
      "monotonic: a wall clock set back does not shorten the wait: "
        .. tostring(waited)
        .. " | "
        .. tostring(res.stderr)
    )
  end

  for _, pid in ipairs(leftovers) do
    pcall(vim.uv.kill, pid, "sigcont")
    pcall(vim.uv.kill, pid, "sigkill")
  end
end
