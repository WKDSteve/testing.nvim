-- TESTS/testing/run_done_event_spec.lua -- `User TestingRunDone`: what it says after a run, a debugged run and a
-- pipeline started from the editor, that it comes after the caller went on, that a report subcommand sends none, and
-- that the statusline component reads the result again.
---@diagnostic disable: duplicate-set-field, missing-fields

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end

  local announce = require("testing.bindings.announce")
  local child = require("testing.bindings.child")
  local debug_run = require("testing.bindings.debug")
  local editor = require("testing.ci.editor")
  local sl = require("testing.statusline")
  local root = vim.fs.normalize(vim.fn.tempname())
  vim.fn.mkdir(root, "p")

  -- ---------------------------------------------------------------- the verdict words

  eq(announce.of_run({ code = 0 }), "green", "exit 0")
  eq(announce.of_run({ code = 1 }), "red", "exit 1")
  eq(announce.of_run({ code = 2 }), "none", "a usage error is no verdict")
  eq(announce.of_run({ code = 0, signal = 9 }), "none", "a killed run is no verdict")
  eq(announce.of_run({}), "none", "no exit code")
  eq(announce.of_ci({ schema = "testing-ci/1", verdict = "green-partial" }), "partial", "partial")
  eq(announce.of_ci({ schema = "testing-ci/1", verdict = "infra" }), "none", "another verdict")
  eq(announce.of_ci({ schema = "other/1", verdict = "green" }), "none", "another document")
  eq(announce.of_ci(nil), "none", "no document")

  -- ---------------------------------------------------------------- the runs

  local group = vim.api.nvim_create_augroup("TestingRunDoneSpec", { clear = true })
  local got, order = {}, {}
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "TestingRunDone",
    callback = function(ev)
      got[#got + 1] = ev.data
      order[#order + 1] = "event"
    end,
  })
  local function heard(n)
    vim.wait(5000, function()
      return #got >= n
    end, 5)
    return #got
  end
  ---Everything that was scheduled has run.
  local function settle()
    for _ = 1, 3 do
      local through = false
      vim.schedule(function()
        through = true
      end)
      vim.wait(2000, function()
        return through
      end, 5)
    end
  end
  local real = {
    notify = vim.notify,
    system = editor.system,
    progress = editor.progress,
    dsystem = debug_run.system,
    dap = debug_run.dap,
    osv = debug_run.osv_dir,
    load = sl.load,
    mtime = sl.mtime,
    watch = sl.watch,
  }
  vim.notify = function() end

  local passed, err = pcall(function()
    local function ends(res)
      return function(_, _, on_exit)
        on_exit(res)
        return {}
      end
    end
    local function run(sub, res)
      return child.start(sub, { root = root .. "/", system = ends(res) }, function()
        order[#order + 1] = "caller"
      end)
    end

    -- the component has an old result in its cache
    local mtime = "1.0"
    local cases = { { id = "a::1", status = "fail", file = "TESTS/a_spec.lua" } }
    sl.reset()
    sl.watch = function() end
    sl.mtime = function()
      return mtime
    end
    sl.load = function()
      local st = require("testing.state").new(root)
      st.cases = cases
      return st
    end
    ok(sl.statusline(root):find("✗ 1", 1, true) ~= nil, "the old result is red")
    mtime = "2.0"
    cases = { { id = "a::1", status = "pass", file = "TESTS/a_spec.lua" } }
    ok(sl.statusline(root):find("✗ 1", 1, true) ~= nil, "and answers from the cache")

    ok(run("run", { code = 0 }), "a run starts")
    eq(heard(1), 1, "one event")
    eq(order, { "caller", "event" }, "the caller has its verdict first")
    ok(type(got[1].ms) == "number" and got[1].ms >= 0, "a duration")
    got[1].ms = nil
    eq(got[1], { root = root, kind = "run", verdict = "green" }, "the data, nothing else")
    ok(
      sl.statusline(root):find("✓ 1", 1, true) ~= nil,
      "the component shows the new result at once"
    )

    run("run", { code = 1 })
    eq(heard(2), 2, "a red run")
    eq(got[2].verdict, "red", "says so")

    run("list", { code = 0, stdout = "" })
    settle()
    eq(#got, 2, "a list is no run")

    -- a debugged run
    debug_run.dap = function()
      return { adapters = {}, run = function() end }
    end
    debug_run.osv_dir = function()
      return root
    end
    debug_run.system = ends({ code = 1 })
    ok(debug_run.start({ root = root }, "x", function() end), "a debugged run starts")
    eq(heard(3), 3, "its event")
    eq({ got[3].kind, got[3].verdict }, { "run", "red" }, "its data")

    -- the pipeline: the event comes when the component has the new document and its tree
    editor.progress = function()
      return { update = function() end, finish = function() end, cancel = function() end }
    end
    local git_done = nil ---@type fun()|nil
    editor.system = function(argv, _, on_exit)
      if argv[1] == "git" then
        git_done = function()
          on_exit({ code = 0, stdout = "abc\n" })
        end
        return {}
      end
      for _, a in ipairs(argv) do
        local path = a:match("^%-%-json=(.*)$")
        if path then
          vim.fn.writefile(
            { vim.json.encode({ schema = "testing-ci/1", verdict = "green-partial", steps = {} }) },
            path
          )
        end
      end
      on_exit({ code = 0, stdout = "", stderr = "" })
      return {}
    end
    ok(editor.run({ root = root, profile = "fast" }), "a pipeline starts")
    vim.wait(5000, function()
      return git_done ~= nil
    end, 5)
    settle()
    eq(#got, 3, "not before the tree is known")
    assert(git_done, "git was asked for the tree")()
    eq(heard(4), 4, "then the event")
    eq({ got[4].root, got[4].kind, got[4].verdict }, { root, "ci", "partial" }, "its data")
  end)

  vim.notify = real.notify
  editor.system, editor.progress = real.system, real.progress
  debug_run.system, debug_run.dap, debug_run.osv_dir = real.dsystem, real.dap, real.osv
  sl.load, sl.mtime, sl.watch = real.load, real.mtime, real.watch
  sl.reset()
  editor.state = {}
  vim.api.nvim_del_augroup_by_id(group)
  vim.fn.delete(root, "rf")
  ok(passed, tostring(err))
end
