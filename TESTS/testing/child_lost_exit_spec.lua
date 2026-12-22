-- TESTS/testing/child_lost_exit_spec.lua -- a spec that runs in the runner's editor closes every process handle it finds
-- (`uv.walk`), the one of a child editor included: libuv never reports the end of that child, and the run waited for it
-- until the file deadline (nvim-config's sheets_spec.lua: done after 280 s, a timeout after 1800 s). The runner now asks
-- the process itself, and says which spec did it.
--
-- Real children (`testing.run.isolated`), POSIX and Windows.

---@diagnostic disable: need-check-nil

return function(H)
  local ok = H.ok
  local function eq(a, b, msg)
    return ok(
      vim.deep_equal(a, b),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(b), vim.inspect(a))
    )
  end
  local S = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/child_support.lua")
  local isolated = require("testing.run.isolated")
  local child = require("testing.child")
  local windows = vim.fn.has("win32") == 1

  -- The runner starts the child of `z_` at once and then runs `a_` in this editor: it closes the handle while the child
  -- still waits for the word `go`, which it gives after that.
  local CLOSER = [==[
return function(H)
  local closed = 0
  vim.wait(20000, function() return vim.uv.fs_stat("up.txt") ~= nil end, 10)
  vim.uv.walk(function(h)
    if h:get_type() == "process" and not h:is_closing() then
      h:close()
      closed = closed + 1
    end
  end)
  local f = assert(io.open("go.txt", "wb"))
  f:close()
  H.ok(closed >= 1, "it closed the handle of the child")
end
]==]
  local WAIT = [==[
local f = assert(io.open("up.txt", "wb"))
f:close()
vim.wait(20000, function() return vim.uv.fs_stat("go.txt") ~= nil end, 10)
]==]

  ---@param name string
  ---@param text string
  ---@param dialect string
  ---@return table report
  ---@return number ms
  ---@return table<string, table> by_file The first case of each file.
  local function run(name, text, dialect)
    local root = S.new_root()
    S.write(root .. "/TESTS/a_closer_spec.lua", CLOSER)
    S.write(root .. "/TESTS/" .. name, text)
    local entries =
      { S.entry(root, "TESTS/a_closer_spec.lua", "a"), S.entry(root, "TESTS/" .. name, dialect) }
    local cwd = vim.fn.getcwd()
    vim.cmd.cd({ args = { vim.fn.fnameescape(root) }, mods = { silent = true } })
    local t = vim.uv.hrtime()
    local good, rep = pcall(S.run, root, entries, {
      options = S.options({ isolated = "auto" }),
      timeouts = { file_ms = 60000 },
    })
    local ms = (vim.uv.hrtime() - t) / 1e6
    vim.cmd.cd({ args = { vim.fn.fnameescape(cwd) }, mods = { silent = true } })
    assert(good, rep)
    local by_file = {}
    for _, c in ipairs(rep.result.cases) do
      by_file[c.file] = by_file[c.file] or c
    end
    return rep, ms, by_file
  end

  -- 1. the child ends well: its own cases, long before the deadline
  local _
  local rep, ms, by = run(
    "z_child_spec.lua",
    WAIT .. 'describe("child", function() it("ends", function() assert.is_true(true) end) end)\n',
    "busted"
  )
  eq(by["TESTS/a_closer_spec.lua"].status, "pass", "the closer really closed a handle")
  eq(#rep.result.cases, 2, "ended: no timeout or crash case beside the file's own")
  eq(by["TESTS/z_child_spec.lua"].status, "pass", "ended: judged by its own result")
  ok(ms < 45000, ("ended: not at the file deadline of 60 s (%d ms)"):format(ms))
  local said = table.concat(rep.notes, "\n")
  ok(
    said:find(
      "TESTS/a_closer_spec.lua closed the process handle of the child editor of TESTS/z_child_spec.lua",
      1,
      true
    ) ~= nil,
    "ended: a note names both files: " .. said
  )
  eq(
    vim.tbl_contains(by["TESTS/z_child_spec.lua"].notes or {}, isolated.EXIT_UNKNOWN),
    windows,
    "ended: the case says that the exit code is unknown where it is (Windows; waitpid knows it on POSIX)"
  )

  -- 2. the child dies: a crash, never a pass because the exit code is missing
  _, ms, by = run(
    "z_dies_spec.lua",
    WAIT .. 'vim.uv.kill(vim.uv.os_getpid(), "sigkill")\nvim.wait(9000)\n',
    "busted"
  )
  eq(by["TESTS/z_dies_spec.lua"].status, "crash", "died: a crash")
  ok(ms < 45000, ("died: not at the file deadline (%d ms)"):format(ms))

  -- 3. a script is judged by its exit code: unknown is no pass
  _, ms, by = run("z_script_spec.lua", WAIT .. 'print("ok")\nos.exit(0)\n', "script")
  eq(
    by["TESTS/z_script_spec.lua"].status,
    windows and "error" or "pass",
    "script: an unknown exit code is an error, a known one its verdict"
  )
  ok(ms < 45000, ("script: not at the file deadline (%d ms)"):format(ms))

  -- the verdict without a process: an unknown exit needs the `done` record
  do
    local function classify(done)
      return isolated.classify({
        rel = "TESTS/x_spec.lua",
        kind = "cases",
        frag = { cases = {}, progress = {}, done = done, bad_lines = 0, missing = false },
        exit_unknown = true,
        out = "",
        stdout = "",
        err = "",
        wall_ms = 1,
        grace_ms = 1,
        describe_exit = child.describe_exit({ lost = true }),
      })
    end
    eq(classify({ k = "done" }), {}, "classify: finished, exit unknown: nothing added")
    local dead = classify(nil)
    eq(#dead, 1, "classify: not finished, exit unknown: one case")
    eq(dead[1].status, "crash", "classify: ... a crash")
    ok(
      dead[1].error.message:find("exit code unknown", 1, true) ~= nil,
      "classify: ... that does not invent an exit code: " .. dead[1].error.message
    )
  end

  S.cleanup()
end
