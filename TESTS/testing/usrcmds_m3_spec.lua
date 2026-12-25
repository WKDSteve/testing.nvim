-- TESTS/testing/usrcmds_m3_spec.lua -- `:Testing nearest|failed|watch`: the target under the cursor (both
-- position backends, dynamic and pending names, a file without describe/it), the argv each command
-- hands to the child, and the editor watch (a change runs once after quiet, a change during a run
-- runs once more afterwards, stop ends it).
---@diagnostic disable: duplicate-set-field, missing-fields

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end

  local nearest = require("testing.bindings.nearest")
  local usrcmds = require("testing.bindings.usrcmds")
  local child = require("testing.bindings.child")
  local watch = require("testing.bindings.watch")

  -- ---------------------------------------------------------------- nearest: the target

  local TEXT = table.concat({
    "local n = 1", -- 1
    "describe('outer', function()", -- 2
    "  it('first', function()", -- 3
    "    assert.is_true(true)", -- 4
    "  end)", -- 5
    '  describe("inner", function()', -- 6
    "    it('deep one', function()", -- 7
    "      local x = 1", -- 8
    "    end)", -- 9
    "    it('deep ' .. n, function()", -- 10
    "    end)", -- 11
    "    pending('later')", -- 12
    "  end)", -- 13
    "end)", -- 14
  }, "\n")

  for _, backend in ipairs({ "treesitter", "regex" }) do
    local o = { backend = backend }
    local t = nearest.target(TEXT, 4, o)
    eq(t.filter, "::outer::first", backend .. ": inside an it, that case")
    eq(t.line, 3, backend .. ": at its line")
    t = nearest.target(TEXT, 8, o)
    eq(t.filter, "::outer::inner::deep one", backend .. ": a nested case carries its describes")
    t = nearest.target(TEXT, 6, o)
    eq(t.filter, "::outer::inner::", backend .. ": on a describe, its cases (trailing ::)")
    t = nearest.target(TEXT, 10, o)
    eq(t.filter, "::outer::inner::", backend .. ": a dynamic name falls back to its describe")
    ok(t.label:find("no literal name", 1, true), backend .. ": and says why: " .. t.label)
    t = nearest.target(TEXT, 12, o)
    eq(t.filter, "::outer::inner::", backend .. ": a pending case falls back to its describe")
    ok(t.label:find("pending", 1, true), backend .. ": and says why: " .. t.label)
    t = nearest.target(TEXT, 1, o)
    eq(t.filter, nil, backend .. ": above every position, the whole file")
  end
  -- an `xdescribe` is a skipped group, not a pending case: it falls back to its describe and says so
  local XTEXT = table.concat({
    "describe('outer', function()", -- 1
    "  xdescribe('off', function()", -- 2
    "    it('one', function() end)", -- 3
    "  end)", -- 4
    "end)", -- 5
  }, "\n")
  for _, backend in ipairs({ "treesitter", "regex" }) do
    local t = nearest.target(XTEXT, 2, { backend = backend })
    eq(t.filter, "::outer::", backend .. ": an xdescribe falls back to its describe")
    ok(
      t.label:find("the group under the cursor is skipped (xdescribe)", 1, true),
      backend .. ": and names a skipped group, not a case: " .. t.label
    )
  end
  -- only tree-sitter knows where a call ends: after the inner describe the cursor is in `outer` again
  eq(
    nearest.target(TEXT .. "\n", 14, { backend = "treesitter" }).filter,
    "::outer::",
    "tree-sitter: the closing line of outer is outer"
  )

  eq(
    nearest.target("return function(H)\n  H.ok(true, 'x')\nend\n", 2).filter,
    nil,
    "a file of one case (dialect A) runs as a whole"
  )
  eq(
    nearest.target("describe('a' .. x, function()\n  it('b', function() end)\nend)\n", 2).filter,
    nil,
    "a case below a dynamic describe has no literal path: the whole file"
  )
  eq(
    nearest.filter_of({ kind = "it", name = "x", dynamic = false, line = 1, path = { "<dynamic>" } }),
    nil,
    "filter_of refuses a dynamic describe on the path"
  )

  -- ---------------------------------------------------------------- the child flags

  local argv = child.build_argv("run", { root = "/p", flags = { lf = true, ff = true } })
  ok(vim.tbl_contains(argv, "--lf"), "lf becomes --lf: " .. vim.inspect(argv))
  ok(vim.tbl_contains(argv, "--ff"), "ff becomes --ff")
  argv = child.build_argv("run", { root = "/p", flags = {} })
  ok(not vim.tbl_contains(argv, "--lf"), "no --lf without the flag")

  -- ---------------------------------------------------------------- the commands (through the seam)

  ok(usrcmds.register(), ":Testing registers")
  local comp = vim.fn.getcompletion("Testing ", "cmdline")
  for _, sub in ipairs({ "nearest", "failed", "watch" }) do
    ok(vim.tbl_contains(comp, sub), sub .. " is a subcommand: " .. vim.inspect(comp))
  end
  eq(vim.fn.getcompletion("Testing watch ", "cmdline"), { "stop" }, "watch offers stop")

  local tmp = vim.fs.normalize(vim.fn.tempname())
  local root = tmp .. "/proj"
  vim.fn.mkdir(root .. "/TESTS", "p")
  vim.fn.mkdir(root .. "/lua", "p")
  local spec = root .. "/TESTS/a_spec.lua"
  -- the temp dir can be a symlink (macOS: /tmp is /private/tmp), and the buffer name may be resolved
  local function real(path)
    return vim.fs.normalize(vim.uv.fs_realpath(path) or path)
  end
  vim.fn.writefile(vim.split(TEXT, "\n"), spec)

  local real_start = usrcmds.start_child
  local real_notify = vim.notify
  local started = {}
  usrcmds.start_child = function(sub, opts)
    started[#started + 1] = { sub = sub, opts = opts }
    return true
  end
  vim.notify = function() end
  local ok_run, err = pcall(function()
    vim.cmd.edit(vim.fn.fnameescape(spec))
    vim.api.nvim_win_set_cursor(0, { 8, 0 })
    vim.cmd("Testing nearest")
    eq(#started, 1, ":Testing nearest starts one run")
    eq(real(started[1].opts.root), real(root), "in the project of the buffer")
    eq(started[1].opts.flags.file, { "TESTS/a_spec.lua" }, "of the spec file")
    eq(started[1].opts.flags.filter, { "::outer::inner::deep one" }, "filtered to the case")
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.cmd("Testing nearest")
    eq(started[2].opts.flags.filter, nil, "above every case: no filter")

    vim.cmd("Testing failed")
    eq(started[3].opts.flags.lf, true, ":Testing failed runs with --lf")
    eq(real(started[3].opts.root), real(root), "in the project of the buffer")
    vim.cmd("bwipeout!")
  end)
  usrcmds.start_child = real_start
  vim.notify = real_notify
  if not ok_run then
    error(err, 0)
  end

  -- ---------------------------------------------------------------- the editor watch

  local real_child, real_show, real_ms = watch.start_child, watch.show, watch.DEBOUNCE_MS
  local runs, finish = {}, {}
  watch.start_child = function(sub, opts, on_done)
    runs[#runs + 1] = { sub = sub, opts = opts }
    finish[#finish + 1] = on_done
    return true
  end
  local shown = {}
  watch.show = function(verdict)
    shown[#shown + 1] = verdict
  end
  watch.DEBOUNCE_MS = 20
  local ok_watch, werr = pcall(function()
    local started_now = watch.start(root)
    ok(started_now, "the watch starts")
    eq(watch.state(root).running, false, "and is idle")
    ok(not watch.start(root), "a second start is refused")
    eq(watch.roots(), { root }, "the root is listed")

    watch.changed(root)
    watch.changed(root)
    ok(
      vim.wait(2000, function()
        return #runs == 1
      end),
      "two quick changes make one run"
    )
    eq(runs[1].opts.flags, { changed = true, ff = true }, "of what the changes reach, failed first")
    eq(watch.state(root).running, true, "the state says it runs")

    watch.changed(root)
    vim.wait(200, function()
      return #runs > 1
    end)
    eq(#runs, 1, "a change during a run does not start a second one")
    eq(watch.state(root).pending, true, "it waits as pending")
    finish[1]({ level = "error", message = "1 failed", items = { {} } })
    eq(#runs, 2, "the pending run starts when the first one ends")
    eq(shown[1].message, "1 failed", "the verdict was shown")
    eq(watch.state(root).last_failed, 1, "the state keeps the count of the last run")
    finish[2]({ level = "info", message = "all green", items = {} })
    eq(watch.state(root).last_level, "info", "and its level")

    -- a written buffer below the root counts as a change
    local file = root .. "/lua/x.lua"
    vim.cmd.edit(vim.fn.fnameescape(file))
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "return 1" })
    vim.cmd("silent write")
    ok(
      vim.wait(2000, function()
        return #runs == 3
      end),
      ":write below the root runs"
    )
    finish[3]({ level = "info", message = "all green", items = {} })
    vim.cmd("bwipeout!")

    ok(watch.stop(root), "stop ends it")
    eq(watch.state(root), nil, "no state any more")
    ok(not watch.stop(root), "a second stop says it did not watch")
    local has_group, cmds =
      pcall(vim.api.nvim_get_autocmds, { event = "BufWritePost", group = "testing.watch:" .. root })
    ok(not has_group or #cmds == 0, "and removes its autocmd")
    local on = watch.toggle(root)
    ok(on, "toggle starts")
    ok(not watch.toggle(root), "toggle stops")
  end)
  -- a root spelled through a link: Neovim resolves the folder in the name of the written buffer (it is opened by its real
  -- name here, for the systems that do not). The file lies in a folder no watcher looks at.
  local ok_link, lerr = pcall(function()
    watch.stop_all()
    local target, link = vim.fs.normalize(tmp) .. "/linked-to", vim.fs.normalize(tmp) .. "/link"
    vim.fn.mkdir(target .. "/other", "p")
    if not vim.uv.fs_symlink(target, link, { dir = true, junction = true }) then
      print("n/a  a watched root behind a link: this system lets this user make none")
      return
    end
    ok(watch.start(link), "a root behind a link is watched")
    for _, case in ipairs({ { target .. "/other/a.txt", 1 }, { tmp .. "/outside.txt", 0 } }) do
      runs = {}
      vim.cmd("silent edit " .. vim.fn.fnameescape(case[1]))
      vim.cmd("silent write")
      vim.wait(case[2] == 1 and 2000 or 200, function()
        return #runs >= 1
      end, 5)
      eq(#runs, case[2], "runs after a write of " .. vim.fs.basename(case[1]))
      vim.cmd("silent bwipeout!")
    end
    vim.uv.fs_unlink(link)
  end)
  ok(ok_link, "a watched root behind a link: " .. tostring(lerr))
  watch.stop_all()
  watch.start_child, watch.show, watch.DEBOUNCE_MS = real_child, real_show, real_ms
  vim.fn.delete(tmp, "rf")
  if not ok_watch then
    error(werr, 0)
  end
end
