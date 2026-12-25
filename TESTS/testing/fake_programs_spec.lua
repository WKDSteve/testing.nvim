-- TESTS/testing/fake_programs_spec.lua -- testing.fake_programs: stand-ins for `open`, `osascript`, `trash`, `xdg-open` that
-- record argv, cwd and (POSIX, opt-in) stdin, and the platform switch that lets a spec run "as macOS".

return function(H)
  local eq = H.eq
  local ok = H.ok
  local fp = require("testing.fake_programs")
  local platform = require("testing.platform")

  ---Run a stand-in by the path the editor's search gives (`exepath`, PATHEXT on Windows); the bare name is checked
  ---below as well.
  local function run(fake, name, args, opts)
    return fake:with_path(function()
      local exe = vim.fn.exepath(name)
      eq(exe ~= "", true, name .. ": found on the PATH while with_path runs")
      local argv = { exe }
      vim.list_extend(argv, args)
      return vim.system(argv, opts or { text = true }):wait(10000)
    end)
  end

  local fake = fp.new({ "open", osascript = { stdout = "picked", exit_code = 3 } })
  eq(vim.fn.isdirectory(fake.dir), 1, "new: the folder exists")
  eq(fake.names, { "open", "osascript" }, "new: both programs, sorted")
  eq(
    fake:path("X"):sub(-2),
    (platform.is_windows() and ";X" or ":X"),
    "path: the stand-ins come first"
  )

  local before = vim.env.PATH
  local r = run(fake, "open", { "-R", "/tmp/a b.txt" })
  eq(r.code, 0, "open: exit 0 by default")
  eq(vim.env.PATH, before, "with_path: the PATH is back")

  local o = run(fake, "osascript", { "-e", "tell app" })
  eq(o.code, 3, "osascript: the given exit code")
  eq((o.stdout or ""):match("picked") ~= nil, true, "osascript: the given stdout")

  local calls = fake:calls()
  eq(#calls, 2, "calls: both recorded, in order")
  eq(calls[1].program, "open", "calls: the first is open")
  eq(calls[1].argv, { "-R", "/tmp/a b.txt" }, "calls: argv without the program, a blank kept")
  eq(calls[2].argv, { "-e", "tell app" }, "calls: the second argv")
  eq(#fake:calls("osascript"), 1, "calls: filter by program")
  eq(fake:calls("open")[1].cwd ~= "", true, "calls: the working directory is recorded")

  -- the bare name, as a feature calls it (`vim.system({ "open", ... })`): found on every system, the `.cmd` on
  -- Windows too
  fake:reset()
  local bare = fake:with_path(function()
    return vim.system({ "open", "bare" }, { text = true }):wait(10000)
  end)
  eq(bare.code, 0, "bare name: the stand-in runs")
  eq(#fake:calls("open") == 1 and fake:calls("open")[1].argv, { "bare" }, "bare name: recorded")
  fake:reset()

  -- every argument as the program got it: cmd splits `%1` at `=`, `,` and `;`, and an empty one ended the list
  local hard = {
    "--start=1",
    "--window-size=1280,900",
    "a;b",
    "",
    "x y",
    'q"uote',
    "C:\\dir\\",
    "back\\slash",
    "after",
  }
  r = run(fake, "open", hard)
  eq(r.code, 0, "hard arguments: the stand-in runs")
  eq(
    #fake:calls("open") == 1 and fake:calls("open")[1].argv,
    hard,
    "hard arguments: recorded one by one, an empty one included"
  )
  run(fake, "open", { "" })
  eq(fake:calls("open")[2] and fake:calls("open")[2].argv, { "" }, "an empty argument alone")
  run(fake, "open", {})
  eq(fake:calls("open")[3] and fake:calls("open")[3].argv, {}, "no argument at all")

  -- calls at the same time: each record arrives whole (the `.cmd` stand-in wrote line by line, and a second call
  -- lost its lines to the lock or mixed them into the other's record)
  for round = 1, 3 do
    fake:reset()
    local jobs = {}
    fake:with_path(function()
      local exe = vim.fn.exepath("open")
      for i = 1, 8 do
        jobs[i] = vim.system({ exe, "n" .. i, "--k=" .. round }, { text = true })
      end
    end)
    for _, j in ipairs(jobs) do
      j:wait(20000)
    end
    local seen = {}
    for _, c in ipairs(fake:calls("open")) do
      seen[#seen + 1] = table.concat(c.argv, " ")
    end
    table.sort(seen)
    local want = {}
    for i = 1, 8 do
      want[i] = ("n%d --k=%d"):format(i, round)
    end
    table.sort(want)
    eq(seen, want, "8 calls at once, round " .. round .. ": 8 whole records")
  end
  fake:reset()

  -- the Windows command line rules, on every system
  for _, case in ipairs({
    { "", {} },
    { "  a  b\t c ", { "a", "b", "c" } },
    { '--start=1 "" "x y"', { "--start=1", "", "x y" } },
    { '"q\\"uote"', { 'q"uote' } },
    { '"a""b"', { 'a"b' } },
    { 'C:\\dir\\ "C:\\dir\\\\"', { "C:\\dir\\", "C:\\dir\\" } },
    { 'a\\\\\\"b', { 'a\\"b' } },
    { 'x"y z"w', { "xy zw" } },
  }) do
    eq(fp.split_cmdline(case[1]), case[2], "split_cmdline: " .. case[1])
  end

  -- what cmd.exe makes of the line before a `.cmd` stand-in runs, checked at the text of that line on every system
  for _, case in ipairs({
    { { "-s", "u?p=1&h=2" }, "-s u?p=1&h=2" },
    { { "two words", "", 'q"uote' }, [["two words" "" "q\"uote"]] },
    { { "C:\\dir\\", "C:\\a b\\" }, [[C:\dir\ "C:\a b\\"]] },
    { { [[a\"b]] }, [["a\\\"b"]] },
  }) do
    eq(fp.cmd_line(case[1]), case[2], "cmd_line: " .. case[2])
    eq(fp.split_cmdline(case[2]), case[1], "cmd_line: read back: " .. case[2])
  end
  local saved_name = vim.env.TF_SET
  vim.env.TF_SET = "x"
  for _, case in ipairs({
    { "u?p=1&h=2", "`&`" },
    { "a|b", "`|`" },
    { "a<b", "`<`" },
    { "a>b", "`>`" },
    { "HEAD^", "`^`" },
    { 'say "a & b"', "`&`" }, -- the quote inside the argument ends the quotes for cmd
    { "%TF_SET%", "%TF_SET%" },
    { "in quotes %TF_SET%", "%TF_SET%" },
    { "100% %TF_SET%", "%TF_SET%" },
    { "%TF_SET:x=y%", "%TF_SET%" },
    { "line\nbreak", "line break" },
  }) do
    local why = fp.cmd_problem({ "first", case[1] })
    ok(why ~= nil and why:find(case[2], 1, true) ~= nil, "cmd_problem: " .. vim.inspect(case[1]))
  end
  for _, arg in ipairs({
    "u?p=1",
    "a & b",
    "a | <b> ^",
    "100%",
    "a%20b%20c",
    "%TF_NOT_SET%",
    "wow!",
    'q"uote',
    "",
  }) do
    eq(fp.cmd_problem({ arg }), nil, "cmd_problem: fine as it is: " .. vim.inspect(arg))
  end
  vim.env.TF_SET = saved_name

  -- `with_path` refuses such a start where the stand-ins are `.cmd` files (`true`: here too), whoever starts it
  fake:reset()
  local starts = {
    system = function(exe, a)
      vim.system({ exe, a }):wait(10000)
    end,
    spawn_swallowed = function(exe, a)
      pcall(vim.system, { exe, a })
    end,
    fn_system = function(exe, a)
      vim.fn.system({ exe, a })
    end,
    jobstart = function(exe, a)
      vim.fn.jobwait({ vim.fn.jobstart({ exe, a }) }, 10000)
    end,
  }
  local before_spawn, before_fn = vim.uv.spawn, vim.fn.system
  for how, start in pairs(starts) do
    for _, bare_name in ipairs({ true, false }) do
      local done, err = pcall(fake.with_path, fake, function()
        start(bare_name and "open" or vim.fn.exepath("open"), "u?p=1&h=2")
      end, true)
      ok(
        not done and tostring(err):find("stand-in for `open`", 1, true) ~= nil,
        ("with_path: %s (%s) with a `&` is refused: %s"):format(
          how,
          bare_name and "name" or "path",
          tostring(err)
        )
      )
    end
  end
  eq(#fake:calls(), 0, "with_path: ... and does not run")
  eq(vim.env.PATH, before, "with_path: the PATH is back after a refusal")
  ok(
    vim.uv.spawn == before_spawn and vim.fn.system == before_fn,
    "with_path: the starts are the editor's own again"
  )
  fake:with_path(function()
    starts.system("open", "u?p=1")
    starts.fn_system("open", "a & b")
    starts.system(vim.v.progpath, "--version&")
  end, true)
  eq(#fake:calls("open"), 2, "with_path: a safe call runs, another program is not looked at")

  -- what a `.cmd` prints: the quotes escaped too (a `^` between two quotes was printed), a `%` doubled
  local script = fp._cmd_script("x", { stdout = 'say "a&b" 50% of 100%' })
  ok(
    script:find('echo say ^"a^&b^" 50%% of 100%%\r\n', 1, true) ~= nil,
    "cmd script: the answer is escaped for echo: " .. script
  )
  local loud = fp.new({ osascript = { stdout = 'say "a&b" 50% of 100% <x> | ^' } })
  local said = run(loud, "osascript", {}).stdout or ""
  eq(vim.trim(said), 'say "a&b" 50% of 100% <x> | ^', "stdout: printed as given")
  loud:close()

  fake:reset()
  eq(#fake:calls(), 0, "reset: forgotten")

  if not platform.is_windows() then
    local f2 = fp.new({ trash = { stdin = true } })
    local t = run(f2, "trash", {}, { text = true, stdin = "one\ntwo\n" })
    eq(t.code, 0, "trash: stdin recorded run exits 0")
    eq(f2:calls()[1].stdin, "one\ntwo", "stdin: recorded when asked for")
    f2:close()

    -- a stand-in killed while it held the lock (a cancelled `docker run`, a wiped terminal buffer) left
    -- `calls.log.lock` behind, and every later call waited about 25 s before it wrote its record
    local f3 = fp.new({ "open" })
    local lock = f3.dir .. "/calls.log.lock"
    local function timed(label)
      local t0 = vim.uv.hrtime()
      local res = run(f3, "open", { "kill", label })
      return res, (vim.uv.hrtime() - t0) / 1e6
    end
    local gone = vim.system({ "sh", "-c", "echo $$" }, { text = true }):wait().stdout:gsub("%s", "")
    vim.fn.mkdir(lock, "p")
    vim.fn.writefile({ gone }, lock .. "/pid")
    local first, ms = timed("dead-holder")
    eq(first.code, 0, "stale lock, holder gone: exits 0")
    eq(
      ms < 2000,
      true,
      ("stale lock, holder gone: written in %d ms, not after the 20 s give-up"):format(ms)
    )
    eq(
      f3:calls()[1].argv,
      { "kill", "dead-holder" },
      "stale lock, holder gone: the record is there"
    )
    eq(vim.uv.fs_stat(lock), nil, "stale lock, holder gone: the lock is released afterwards")

    vim.fn.mkdir(lock, "p")
    ms = select(2, timed("no-pid"))
    -- far below the 20 s give-up: a takeover that does not happen ends in about 20 s; the margin is for a loaded runner
    eq(ms < 10000, true, ("stale lock without a pid: written in %d ms"):format(ms))
    eq(#f3:calls(), 2, "stale lock without a pid: the record is there")
    eq(vim.uv.fs_stat(lock), nil, "stale lock without a pid: released afterwards")

    -- a holder that is alive is waited for: the stand-in writes only once it is gone
    local holder = vim.system({ "sh", "-c", "sleep 1" })
    vim.fn.mkdir(lock, "p")
    vim.fn.writefile({ tostring(holder.pid) }, lock .. "/pid")
    ms = select(2, timed("live-holder"))
    eq(ms > 700, true, ("live holder: waited for it (%d ms)"):format(ms))
    eq(ms < 5000, true, ("live holder: taken over once it ended (%d ms)"):format(ms))
    eq(#f3:calls(), 3, "live holder: the record is there")
    holder:wait()
    f3:close()

    -- a lock taken over while its holder still wrote (a waiter took it for left over) is the other's now: the old
    -- holder must not release it. The log is a FIFO, so the holder blocks with the lock until the spec reads it.
    local f4 = fp.new({ "open" })
    local log4, lock4 = f4.dir .. "/calls.log", f4.dir .. "/calls.log.lock"
    os.remove(log4)
    vim.system({ "sh", "-c", 'mkfifo "$1"', "sh", log4 }):wait()
    local writer
    f4:with_path(function()
      writer = vim.system({ vim.fn.exepath("open"), "blocked" })
    end)
    ok(
      vim.wait(5000, function()
        return vim.uv.fs_stat(lock4 .. "/pid") ~= nil
      end, 20),
      "taken over: the stand-in holds the lock"
    )
    local other = vim.system({ "sh", "-c", "sleep 5" })
    vim.fn.writefile({ tostring(other.pid) }, lock4 .. "/pid")
    local reader = vim.system({ "sh", "-c", 'cat "$1" > /dev/null', "sh", log4 })
    writer:wait(10000)
    reader:wait(10000)
    eq(
      vim.fn.readfile(lock4 .. "/pid")[1],
      tostring(other.pid),
      "taken over: the old holder leaves the new holder's lock alone"
    )
    other:kill(9)
    other:wait()
    vim.fn.delete(lock4, "rf")
    f4:close()
  end

  -- the system switch
  fake:as("macos", function()
    eq(platform.is_macos(), true, "as macos: macOS")
    eq(platform.is_windows(), false, "as macos: not Windows")
    -- the stand-ins follow the host, not the faked system: on Windows a `:` PATH or an `sh` stand-in finds nothing
    fake:reset()
    eq(run(fake, "open", { "-R", "x" }).code, 0, "as macos: a stand-in still runs")
    eq(fake:calls("open")[1].argv, { "-R", "x" }, "as macos: ... and is recorded")
  end)
  fake:as("linux", function()
    eq(platform.is_macos(), false, "as linux: not macOS")
    eq(platform.is_windows(), false, "as linux: not Windows")
    local inner = fp.new({ "xdg-open" })
    eq(run(inner, "xdg-open", { "a.txt" }).code, 0, "as linux: a fake made inside runs on the host")
    eq(inner:calls()[1].argv, { "a.txt" }, "as linux: ... and is recorded")
    inner:close()
  end)
  local body_ok = pcall(fake.as, fake, "macos", function()
    error("boom")
  end)
  eq(body_ok, false, "as: an error of the body goes on")
  eq(platform.is_windows(), vim.fn.has("win32") == 1, "as: the real answer is back after an error")
  eq(
    select(2, pcall(fake.as, fake, "beos", function() end)):match("windows, macos or linux") ~= nil,
    true,
    "as: a wrong system is refused"
  )

  local dir = fake.dir
  fake:close()
  eq(vim.fn.isdirectory(dir), 0, "close: the folder is gone")

  -- testing.fake_redirect: a start of a stand-in goes straight to it, so no part of an argument is run (on Windows
  -- cmd.exe ran `marker=1` of `x&marker=1` as a command) and a call of `<name>.exe` or a bare `uv.spawn` reaches it
  local redirect = require("testing.fake_redirect")
  local rf = fp.new({ "tfopener", "tfmarker", tfanswer = { stdout = "picked", exit_code = 3 } })
  local tricky =
    { "x&tfmarker=1", "a|b", "<c>", "^d", "%PATH%", "2", "e=f,g;h", 'q"uote', "", "two words" }
  if platform.is_windows() then
    -- (a POSIX stand-in writes one argument per line, a line break does not survive there)
    tricky[#tricky + 1] = "line\nbreak"
  end
  local orig_system = vim.system
  eq(redirect.install({ dir = rf.dir }), true, "redirect: installs for a folder of stand-ins")
  local res = vim.system(vim.list_extend({ "tfopener" }, tricky), { text = true }):wait(20000)
  eq(res.code, 0, "redirect: vim.system ran the stand-in")
  eq(
    rf:calls("tfopener")[1] and rf:calls("tfopener")[1].argv,
    tricky,
    "redirect: every argument as given"
  )
  eq(#rf:calls("tfmarker"), 0, "redirect: no part of an argument ran as a command")

  -- calls at the same time through the redirect: each record whole (the recorder takes the lock folder too)
  rf:reset()
  local par = {}
  for i = 1, 8 do
    par[i] = vim.system({ "tfopener", "p" .. i, "--q" }, { text = true })
  end
  for _, j in ipairs(par) do
    j:wait(30000)
  end
  local pseen = vim.tbl_map(function(c)
    return table.concat(c.argv, " ")
  end, rf:calls("tfopener"))
  table.sort(pseen)
  eq(
    pseen,
    { "p1 --q", "p2 --q", "p3 --q", "p4 --q", "p5 --q", "p6 --q", "p7 --q", "p8 --q" },
    "redirect: 8 calls at once, 8 whole records"
  )
  eq(
    vim.uv.fs_stat(rf.dir .. "/calls.log.lock"),
    nil,
    "redirect: the lock folder is gone afterwards"
  )

  rf:reset()
  eq(vim.system({ "tfopener.exe", "u" }):wait(20000).code, 0, "redirect: <name>.exe")
  eq(
    rf:calls("tfopener")[1] and rf:calls("tfopener")[1].argv,
    { "u" },
    "redirect: <name>.exe reaches the stand-in"
  )

  rf:reset()
  local done = false
  local spawn_opts = { args = { "s&t" } }
  local handle = vim.uv.spawn("tfopener", spawn_opts, function()
    done = true
  end)
  eq(handle ~= nil, true, "redirect: a bare uv.spawn finds the stand-in")
  vim.wait(20000, function()
    return done
  end, 20)
  if handle then
    handle:close()
  end
  eq(
    rf:calls("tfopener")[1] and rf:calls("tfopener")[1].argv,
    { "s&t" },
    "redirect: uv.spawn recorded"
  )

  rf:reset()
  local out = vim.fn.system({ "tfanswer", "k" })
  eq({ vim.v.shell_error, out }, { 3, "picked" }, "redirect: the stand-in's stdout and exit code")
  -- a command string: io.popen goes to cmd.exe on Windows whatever 'shell' says
  rf:reset()
  local ph = assert(io.popen("tfopener plain words"))
  local _ = ph:read("*a") -- drained, the record is what counts
  ph:close()
  eq(
    rf:calls("tfopener")[1] and rf:calls("tfopener")[1].argv,
    { "plain", "words" },
    "redirect: a command string to io.popen, its first word"
  )
  -- ... and a string to vim.fn.system goes to 'shell': quoted for that shell
  rf:reset()
  local saved_shell = {
    shell = vim.o.shell,
    shellcmdflag = vim.o.shellcmdflag,
    shellxquote = vim.o.shellxquote,
    shellquote = vim.o.shellquote,
  }
  if platform.is_windows() then
    vim.o.shell, vim.o.shellcmdflag, vim.o.shellxquote, vim.o.shellquote =
      "cmd.exe", "/s /c", '"', ""
  else
    vim.o.shell, vim.o.shellcmdflag, vim.o.shellxquote, vim.o.shellquote = "sh", "-c", "", ""
  end
  vim.fn.system("tfopener 'one' two")
  for k, v in pairs(saved_shell) do
    vim.o[k] = v
  end
  eq(
    rf:calls("tfopener")[1] and rf:calls("tfopener")[1].argv,
    platform.is_windows() and { "'one'", "two" } or { "one", "two" },
    "redirect: a command string to vim.fn.system"
  )
  eq(
    redirect.shell_kind("C:/Program Files/PowerShell/7/pwsh.exe"),
    "pwsh",
    "shell_kind: pwsh by path"
  )
  eq(redirect.shell_kind("powershell -NoLogo"), "pwsh", "shell_kind: with arguments")
  eq(redirect.shell_kind("CMD.EXE"), "cmd", "shell_kind: cmd")
  eq(redirect.shell_kind("/bin/bash"), "sh", "shell_kind: anything else")
  eq(
    redirect.line("tfopener a", "pwsh"):sub(1, 2),
    "& ",
    "redirect: PowerShell runs the quoted path through its call operator"
  )
  eq(
    redirect.argv({ "git", "status" }),
    { "git", "status" },
    "redirect: another program is left as it is"
  )
  eq(
    redirect.argv({ vim.fn.getcwd() .. "/tfopener", "x" })[1],
    vim.fn.getcwd() .. "/tfopener",
    "redirect: a path outside the folder of the stand-ins is left as it is"
  )

  -- a program of Windows by its full path (`lib.nvim` starts `%SystemRoot%\System32\rundll32.exe`): the stand-in too, on
  -- every way to start. SystemRoot and the folder of a WSL drive are made up here: `tfopener` is in none of them
  local saved_env = { SystemRoot = vim.env.SystemRoot, windir = vim.env.windir }
  vim.env.SystemRoot, vim.env.windir = "C:\\Windows", "D:/WinNT/"
  local full = {
    "C:\\Windows\\System32\\tfopener.exe",
    "C:\\Windows\\System32\\tfopener",
    "c:/WINDOWS/system32/TFOPENER.EXE",
    "C:\\Windows/tfopener.exe",
    "d:\\winnt\\tfopener.exe",
    "/mnt/c/Windows/System32/tfopener.exe",
    "/mnt/d/WINDOWS/TfOpener.Exe",
  }
  for _, path in ipairs(full) do
    eq(redirect.match(path), "tfopener", "redirect: " .. path)
  end
  for _, path in ipairs({
    "C:\\WindowsApps\\tfopener.exe",
    "C:\\Windows\\..\\Tools\\tfopener.exe",
    "C:\\Tools\\tfopener.exe",
    "E:\\Windows\\tfopener.exe",
    "/mnt/c/Tools/tfopener.exe",
    "/mnt/data/Windows/tfopener.exe",
    "/usr/bin/tfopener",
    "C:\\Windows\\System32\\other.exe",
  }) do
    eq(redirect.match(path), nil, "redirect: left alone: " .. path)
  end
  for _, path in ipairs({ full[1], full[6] }) do
    ---@type table<string, fun()>
    local ways = {
      ["vim.system"] = function()
        vim.system({ path, "u" }):wait(20000)
      end,
      ["uv.spawn"] = function()
        local over = false
        local h ---@type uv.uv_process_t?
        ---@diagnostic disable-next-line: missing-fields
        h = vim.uv.spawn(path, { args = { "u" } }, function()
          over = true
          if h then
            h:close()
          end
        end)
        vim.wait(20000, function()
          return over or not h
        end, 20)
      end,
      ["vim.fn.system"] = function()
        vim.fn.system({ path, "u" })
      end,
      ["vim.fn.systemlist"] = function()
        vim.fn.systemlist({ path, "u" })
      end,
      ["vim.fn.jobstart"] = function()
        vim.fn.jobwait({ vim.fn.jobstart({ path, "u" }) }, 20000)
      end,
      ["io.popen"] = function()
        local p = assert(io.popen('"' .. path .. '" u'))
        local _ = p:read("*a")
        p:close()
      end,
      ["os.execute"] = function()
        local _ = os.execute('"' .. path .. '" u')
      end,
    }
    for way, start in pairs(ways) do
      rf:reset()
      pcall(start)
      eq(
        rf:calls("tfopener")[1] and rf:calls("tfopener")[1].argv,
        { "u" },
        ("redirect: %s of %s reaches the stand-in"):format(way, path)
      )
    end
  end
  vim.env.SystemRoot, vim.env.windir = saved_env.SystemRoot, saved_env.windir

  redirect.uninstall()
  eq(vim.system == orig_system, true, "redirect: uninstall puts vim.system back")
  eq(redirect.match("tfopener"), nil, "redirect: nothing matches after uninstall")
  eq(
    select(1, redirect.install({ dir = rf.dir .. "/none" })),
    false,
    "redirect: a folder without specs.json"
  )
  rf:close()

  -- a name in the list stands for the program with and without `.exe`, whichever of the two is called. The first case is
  -- the one of open.nvim's `open.office-open`: `rundll32.exe` in the list, and the sheet's own fixture had taken the
  -- folder and the ending off the call
  local office = { "explorer", "open", "xdg-open", "explorer.exe", "rundll32.exe" }
  local ef = fp.new(office)
  redirect.install({ dir = ef.dir })
  local asked = { "rundll32", "url.dll,FileProtocolHandler", "C:\\tmp\\report.docx" }
  eq(
    redirect.argv(asked)[1] ~= asked[1],
    true,
    "redirect: `rundll32` with `rundll32.exe` in the list does not go to the real one"
  )
  eq(redirect.match("rundll32"), "rundll32.exe", "redirect: rundll32.exe stands for rundll32")
  eq(
    redirect.match("/mnt/c/Windows/System32/rundll32"),
    "rundll32.exe",
    "redirect: ... in its folder"
  )
  eq(redirect.match("RunDll32.EXE"), "rundll32.exe", "redirect: ... in any case")
  eq(redirect.match("explorer"), "explorer", "redirect: with both in the list each is itself")
  eq(
    redirect.match("explorer.exe"),
    "explorer.exe",
    "redirect: with both in the list each is itself (.exe)"
  )
  eq(redirect.match("open.exe"), "open", "redirect: a plain name stands for .exe")
  eq(redirect.match("notepad"), nil, "redirect: what is not in the list")
  redirect.uninstall()
  ef:close()

  -- the guard: an opener of the system that is no stand-in does not start, on every way to start. What starts for real
  -- is replaced below the redirect for these checks, so nothing opens on any system, also when the guard is broken
  local gf = fp.new({ "tfopener", "xdg-open" })
  local reached = {}
  local below = {
    { vim, "system" },
    { vim.uv, "spawn" },
    { vim.fn, "system" },
    { vim.fn, "systemlist" },
    { vim.fn, "jobstart" },
    { vim.fn, "termopen" },
    { io, "popen" },
    { os, "execute" },
  }
  for _, b in ipairs(below) do
    b[3] = b[1][b[2]]
    b[1][b[2]] = function(cmd, opts)
      if type(cmd) == "string" and type(opts) == "table" and opts.args then
        cmd = vim.list_extend({ cmd }, opts.args)
      end
      reached[#reached + 1] = type(cmd) == "table" and table.concat(cmd, " ") or cmd
      return nil
    end
  end
  ---Start `cmd` (a list) on every way there is, each time through the guard.
  ---@return integer starts how many got through
  ---@return string[] errors what the caller was told
  local function start_all(cmd)
    reached = {}
    local errors = {}
    local line = table.concat(cmd, " ")
    for _, start in ipairs({
      function()
        vim.system(cmd)
      end,
      function()
        local spawned, err = vim.uv.spawn(cmd[1], { args = vim.list_slice(cmd, 2) })
        if not spawned and err then
          error(err, 0)
        end
      end,
      function()
        vim.fn.system(cmd)
      end,
      function()
        vim.fn.system(line)
      end,
      function()
        vim.fn.systemlist(cmd)
      end,
      function()
        vim.fn.jobstart(cmd)
      end,
      function()
        vim.fn.termopen(cmd)
      end,
      function()
        io.popen(line)
      end,
      function()
        os.execute(line)
      end,
    }) do
      local went, err = pcall(start)
      if not went then
        errors[#errors + 1] = tostring(err)
      end
    end
    return #reached, errors
  end
  local WAYS = 9
  local guarded, gerr = pcall(function()
    redirect.install({ dir = gf.dir, guard = true })
    for shown, cmds in pairs({
      explorer = {
        { "explorer", "x" },
        { "Explorer.EXE", "x" },
        { "/mnt/c/Windows/explorer.exe", "x" },
      },
      rundll32 = { { "rundll32.exe", "url.dll,FileProtocolHandler", "x" } },
      open = { { "open", "x" }, { "/usr/bin/open", "x" } },
      wslview = { { "wslview", "x" }, { "/usr/bin/wslview", "x" } },
      ["powershell with Start-Process"] = {
        { "powershell", "-NoProfile", "-Command", "Start-Process", "x" },
        { "PowerShell.exe", "-Command", "start-process -FilePath x" },
        {
          "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe",
          "-c",
          "Start-Process x",
        },
      },
      ["pwsh with Start-Process"] = { { "pwsh", "-c", "&{Start-Process x}" } },
      ["cmd /c start"] = {
        { "cmd", "/c", "start", "", "x" },
        { "cmd.exe", "/d", "/s", "/C", "START", "x" },
        { "cmd", "/c", "cd x && start y" },
        { "cmd", "/c", '"start x"' },
      },
    }) do
      for _, cmd in ipairs(cmds) do
        local n, errors = start_all(cmd)
        local what = "guard: " .. table.concat(cmd, " ")
        eq(n, 0, what .. " is not started")
        eq(#errors, WAYS, what .. ": the caller is told on every way")
        ok(
          (errors[1] or ""):find("the start of " .. shown .. " was prevented", 1, true) ~= nil
            and (errors[1] or ""):find("to fakes", 1, true) ~= nil,
          what .. ": the message names it and `fakes` (got " .. tostring(errors[1]) .. ")"
        )
      end
    end
    ok(#redirect.prevented(gf.dir) > 0, "guard: noted in the folder of the stand-ins")
    os.remove(gf.dir .. "/prevented.log")
    for _, cmd in ipairs({
      { "xdg-open", "x" }, -- a stand-in
      { "tfopener", "open" }, -- an argument, not the program
      { "git", "open", "explorer" },
      { "/some/project/open", "x" },
      { "cmd", "/c", "dir" },
      { "cmd", "/c", "echo", '"a & start b"' },
      { "cmd", "/c", "startup.bat" },
      { "cmd", "/k" },
      { "powershell", "-NoProfile", "-Command", "Get-Process" },
      { "pwsh", "-c", "Restart-Process-Tool" },
      { "explorer-tool", "x" },
    }) do
      local n, errors = start_all(cmd)
      eq({ n, errors }, { WAYS, {} }, "guard: starts as before: " .. table.concat(cmd, " "))
    end
    eq(redirect.prevented(gf.dir), {}, "guard: nothing noted for them")

    -- on Windows a command string goes to cmd.exe, where `start x` alone is enough
    local is_windows = platform.is_windows
    ---@diagnostic disable-next-line: duplicate-set-field
    platform.is_windows = function()
      return true
    end
    package.loaded["testing.fake_redirect"] = nil
    local loaded, on_windows = pcall(require, "testing.fake_redirect")
    platform.is_windows = is_windows
    package.loaded["testing.fake_redirect"] = redirect
    assert(loaded, on_windows)
    redirect.uninstall()
    on_windows.install({ dir = gf.dir, guard = true })
    reached = {}
    local went = pcall(io.popen, "start x")
    local went_on = pcall(io.popen, "dir start")
    local saved = vim.o.shell
    vim.o.shell = "pwsh"
    local pwsh = pcall(vim.fn.system, "Start-Process x")
    vim.o.shell = saved
    on_windows.uninstall()
    eq(pwsh, false, "guard: `Start-Process x` to a PowerShell in 'shell'")
    eq({ went, went_on, reached }, { false, true, { "dir start" } }, "guard: `start x` to cmd.exe")

    -- without `guard` (a spec that installs the redirect itself) nothing is prevented
    redirect.install({ dir = gf.dir })
    eq((start_all({ "explorer", "x" })), WAYS, "guard: only where it is asked for")
  end)
  redirect.uninstall()
  for _, b in ipairs(below) do
    b[1][b[2]] = b[3]
  end
  gf:close()
  ok(guarded, "guard: the checks ran (" .. tostring(gerr) .. ")")
end
