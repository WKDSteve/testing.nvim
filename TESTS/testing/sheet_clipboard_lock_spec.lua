-- TESTS/testing/sheet_clipboard_lock_spec.lua -- the real clipboard belongs to one run at a time (testing.sheet.clipboard):
-- a second process waits and names the holder, the person's content is what comes back, a lock of a killed run is taken
-- over; a sheet that is skipped for a missing prerequisite saves nothing; a limit that ends early says when and why.
-- A stand-in clipboard (a file) only: the machine's clipboard is never touched.
-- @cache-allow time processes

---@diagnostic disable: need-check-nil, missing-fields, param-type-mismatch

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      msg .. " (got " .. tostring(haystack):sub(1, 800) .. ")"
    )
  end

  local clipboard = require("testing.sheet.clipboard")
  local read = require("lib.nvim.fs.read")
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-clip-lock"
  local keep = tmp .. "/keep"
  local board = tmp .. "/board"
  vim.fn.mkdir(keep, "p")
  local function write(path, text)
    vim.fn.writefile({ text }, path)
  end
  local function content()
    return vim.trim(read(board) or "")
  end
  -- the stand-in of this process and of the child: the "clipboard" is the file `board`
  local backend = {
    save = function(dir)
      assert(vim.uv.fs_copyfile(board, dir .. "/saved"))
    end,
    restore = function(dir)
      assert(vim.uv.fs_copyfile(dir .. "/saved", board))
    end,
  }
  local function mine(wait_ms)
    return clipboard.new({ backend = backend, keep_in = keep, lock_wait_ms = wait_ms })
  end

  local root = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))
  local lib = vim.api.nvim_get_runtime_file("lua/lib/nvim/fs/create_exclusive", false)[1]
  lib = vim.fs.normalize(lib):gsub("/lua/lib/nvim/fs/create_exclusive.*$", "")
  local script = tmp .. "/child.lua"
  write(
    script,
    table.concat({
      "vim.opt.runtimepath:prepend(" .. vim.inspect(lib) .. ")",
      "vim.opt.runtimepath:prepend(" .. vim.inspect(root) .. ")",
      "local tmp = " .. vim.inspect(tmp),
      "local board = tmp .. '/board'",
      "local backend = {",
      "  save = function(dir) assert(vim.uv.fs_copyfile(board, dir .. '/saved')) end,",
      "  restore = function(dir) assert(vim.uv.fs_copyfile(dir .. '/saved', board)) end,",
      "}",
      "local c = require('testing.sheet.clipboard').new({ backend = backend, keep_in = tmp .. '/keep' })",
      "assert(not c:save())",
      "vim.fn.writefile({ 'what the other run copied' }, board)",
      "vim.fn.writefile({ 'x' }, tmp .. '/ready')",
      "vim.wait(30000, function() return vim.uv.fs_stat(tmp .. '/go') ~= nil end, 20)",
      "assert(not c:restore())",
    }, " ")
  )
  local function child()
    os.remove(tmp .. "/ready")
    os.remove(tmp .. "/go")
    local proc = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-l", script }, {})
    ok(
      vim.wait(15000, function()
        return vim.uv.fs_stat(tmp .. "/ready") ~= nil
      end, 20),
      "the other run holds the clipboard"
    )
    return proc
  end

  -- two runs: the second does not get it while the first holds it
  write(board, "the person")
  local other = child()
  local second = mine(300)
  local err = second:save()
  has(err, "holds it", "a second run does not get it")
  has(err, "pid " .. other.pid, "... and the holder is named")
  eq({ second.dir, second.lock }, {}, "... nothing was saved and nothing is held")
  -- given back: the second gets it, and saves the person's content, not the other run's
  write(tmp .. "/go", "x")
  local third = mine(20000)
  eq(third:save(), nil, "given back: the next run gets it")
  other:wait(15000)
  write(board, "what this run copied")
  eq(third:restore(), nil, "... and gives it back")
  eq(content(), "the person", "the person's content is back")
  eq(vim.uv.fs_stat(clipboard.lock_path(keep)), nil, "no lock is left")

  -- a run killed hard: its lock does not stop the next one
  local killed = child()
  killed:kill(9)
  killed:wait(15000)
  ok(vim.uv.fs_stat(clipboard.lock_path(keep)) ~= nil, "the killed run left its lock")
  write(board, "the person")
  local after = mine(3000)
  eq(after:save(), nil, "the lock of a dead run is taken over")
  eq(after:restore(), nil, "... and given back")

  -- a lock that cannot be read is someone who is just taking it, then nobody
  write(clipboard.lock_path(keep), "")
  has(mine(100):save(), "just taking it", "a fresh empty lock holds")
  local past = os.time() - 60
  vim.uv.fs_utime(clipboard.lock_path(keep), past, past)
  local late = mine(3000)
  eq(late:save(), nil, "an old empty lock does not")
  has(mine(100):save(), "another sheet of this editor", "the own process does not wait for itself")
  late:restore()

  -- a sheet that is skipped for a missing prerequisite saves nothing
  local asked = 0
  local driver = require("testing.sheet.driver_proc").new({ id = "a.b", steps = {} }, {}, {
    root = root,
    cancelled = function()
      return false
    end,
    prepare = function()
      asked = asked + 1
    end,
  }, {
    label = "helper",
    prepare = function()
      return nil, "playwright-core is not installed"
    end,
  })
  local answer = driver.open_size({ cols = 80, rows = 24 })
  eq(answer and answer.skip, "playwright-core is not installed", "the sheet is skipped")
  eq(asked, 0, "... and the clipboard was not asked to be saved")

  -- a limit that ends early names the time it really ended after, and why
  local timeout = require("testing.run.timeout")
  local now = 0
  local g = timeout.start({
    case_ms = 60000,
    clock = function()
      return now
    end,
  })
  local fine, why = timeout.run_guarded(g, function()
    timeout.reserve(8000, "kept for putting the clipboard back")
    now = 52000
    vim.wait(1)
  end)
  local message = tostring(why or fine)
  has(message, "case exceeded 52000 ms", "the limit that was")
  has(
    message,
    "8000 ms before its 60000 ms limit, kept for putting the clipboard back",
    "... and why"
  )

  vim.fn.delete(tmp, "rf")
end
