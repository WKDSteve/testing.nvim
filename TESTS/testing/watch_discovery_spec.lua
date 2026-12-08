-- TESTS/testing/watch_discovery_spec.lua -- the discovery a watcher keeps between its cycles
-- (`testing.run.watch.discovery_memo`): a cycle without an added or removed file does not discover every spec
-- again, a changed spec is looked at alone, and what makes the whole discovery stale (a new or deleted file,
-- `.testing.lua`, a harness, `TESTS/run.lua`, a dialect that changed) runs it again. Then the same through
-- `testing --watch`: an edit re-runs without a whole discovery, a new spec file is found and run.

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local watch = require("testing.run.watch")
  local real = require("testing.discover")

  ---@param path string
  ---@param text string
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  ---`testing.discover` that counts its whole discoveries and its single ones.
  local function counting()
    local n = { whole = 0, single = 0 }
    return n,
      setmetatable({
        discover = function(root, opts)
          -- the single form never looks below lua/
          if opts and opts.scan_lua_dir == false then
            n.single = n.single + 1
          else
            n.whole = n.whole + 1
          end
          return real.discover(root, opts)
        end,
      }, { __index = real })
  end

  local A = "return function(H)\n  H.ok(true, 'a')\nend\n"
  local B = "return function(H)\n  H.ok(true, 'b')\nend\n"
  local BUSTED = "describe('x', function()\n  it('y', function() end)\nend)\n"

  -- the memory itself
  do
    local root = vim.fs.normalize(vim.fn.tempname())
    write(root .. "/TESTS/a_spec.lua", A)
    write(root .. "/TESTS/b_spec.lua", B)
    write(root .. "/lua/m.lua", "return {}\n")
    local opts = { roots = { "TESTS" }, dialect = "auto", spec_pattern = { "_spec%.lua$" } }
    local n, fake = counting()
    local memo = watch.discovery_memo(fake)
    local function rels(res)
      local out = {}
      for _, f in ipairs(memo.order(res)) do
        out[#out + 1] = f.rel
      end
      return out
    end

    local first = memo.discover(root, opts)
    eq(rels(first), { "TESTS/a_spec.lua", "TESTS/b_spec.lua" }, "the first call discovers")
    eq(n.whole, 1, "with one whole discovery")

    memo:note({ "lua/m.lua" }, false)
    memo.discover(root, opts)
    eq(n.whole, 1, "a changed module: the discovery comes from memory")
    eq(n.single, 0, "and no spec is looked at again")
    eq(memo.stats.reused, 1, "the answer counts as reused")

    first.files[1].dialect = "mangled"
    eq(
      memo.discover(root, opts).files[1].dialect,
      "a",
      "the caller gets a copy, the memory stays as discovered"
    )

    -- a known spec changed, its dialect did not: looked at alone
    write(root .. "/TESTS/a_spec.lua", A .. "-- edited\n")
    memo:note({ "TESTS/a_spec.lua" }, false)
    local res = memo.discover(root, opts)
    eq(n.whole, 1, "an edited spec does not discover every spec again")
    eq(n.single, 1, "it is discovered alone")
    eq(
      rels(res),
      { "TESTS/a_spec.lua", "TESTS/b_spec.lua" },
      "both specs are still there, in order"
    )
    eq(res.files[1].dialect, "a", "with its dialect")

    -- a known spec whose dialect changed: the whole discovery (findings and order may depend on it)
    write(root .. "/TESTS/a_spec.lua", BUSTED)
    memo:note({ "TESTS/a_spec.lua" }, false)
    res = memo.discover(root, opts)
    eq(n.whole, 2, "a changed dialect discovers everything again")
    eq(res.files[1].dialect, "busted", "and sees the new dialect")

    -- a new spec file: the snapshot diff says a path was added
    write(root .. "/TESTS/c_spec.lua", B)
    memo:note({ "TESTS/c_spec.lua" }, true)
    res = memo.discover(root, opts)
    eq(n.whole, 3, "an added file discovers everything again")
    eq(
      rels(res),
      { "TESTS/a_spec.lua", "TESTS/b_spec.lua", "TESTS/c_spec.lua" },
      "and finds the new spec"
    )

    -- a removed one
    vim.fn.delete(root .. "/TESTS/c_spec.lua")
    memo:note({ "TESTS/c_spec.lua" }, true)
    eq(#memo.discover(root, opts).files, 2, "a removed spec is gone")
    eq(n.whole, 4, "after a whole discovery")

    -- the files the whole discovery depends on
    for i, rel in ipairs({ ".testing.lua", "TESTS/harness.lua", "TESTS/run.lua" }) do
      memo:note({ rel }, false)
      memo.discover(root, opts)
      eq(n.whole, 4 + i, rel .. " changed: everything is discovered again")
    end
    -- a changed file named like a spec that the discovery does not know (below lua/: a finding of its own)
    memo:note({ "lua/x_spec.lua" }, false)
    memo.discover(root, opts)
    eq(n.whole, 8, "an unknown spec-named file discovers everything again")
    -- other options than the remembered ones: never the remembered answer
    memo.discover(root, { roots = { "TESTS" }, dialect = "a", spec_pattern = { "_spec%.lua$" } })
    eq(n.whole, 9, "other options: a whole discovery")
    vim.fn.delete(root, "rf")
  end

  -- through `testing --watch`: an edit re-runs without a whole discovery, a new spec is found
  do
    local cli = require("testing.cli")
    local result_mod = require("testing.core.result")
    local real_inproc = require("testing.run.inproc")
    local root = vim.fs.normalize(vim.fn.tempname())
    local state = vim.fs.normalize(vim.fn.tempname())
    write(root .. "/TESTS/a_spec.lua", A)
    write(root .. "/TESTS/b_spec.lua", B)
    write(root .. "/lua/m.lua", "return {}\n")
    ---@type string[][]
    local ran = {}
    local driver = setmetatable({
      run = function(opts)
        local files = {}
        local res = result_mod.new({ root = root })
        for _, f in ipairs(opts.files) do
          files[#files + 1] = f.rel
          local c = result_mod.new_case({ file = f.rel, name = vim.fs.basename(f.rel) })
          c.assertions[1] = { ok = true, kind = "eq", msg = "x" }
          result_mod.add_case(res, result_mod.finish_case(c))
        end
        ran[#ran + 1] = files
        result_mod.finalize(res)
        return {
          result = res,
          failed = 0,
          failed_files = 0,
          total = #res.cases,
          files_run = #opts.files,
          files_unrun = 0,
          files_unselected = 0,
          skipped = 0,
          stopped = false,
          wall_ms = 1,
          exit_code = 0,
        }
      end,
    }, { __index = real_inproc })
    local n, fake = counting()
    local out = {}
    local function text()
      return table.concat(out, "\n")
    end
    local stage, waits = 0, 0
    local whole_at = {}
    local seams = {
      poll_ms = 15,
      wait = function(ms, cond)
        waits = waits + 1
        local t = text()
        if stage == 0 and t:find("run 1 finished", 1, true) then
          stage = 1
          whole_at[1] = n.whole
          write(root .. "/TESTS/a_spec.lua", A .. "-- edited\n")
        elseif stage == 1 and t:find("run 2 finished", 1, true) then
          stage = 2
          whole_at[2] = n.whole
          write(root .. "/TESTS/c_spec.lua", B)
        elseif stage == 2 and t:find("run 3 finished", 1, true) then
          stage = 3
          whole_at[3] = n.whole
          return nil, -2
        end
        if waits > 4000 then
          return nil, -2
        end
        return vim.wait(ms, cond, 5)
      end,
    }
    local code = cli.main({
      root,
      "--watch",
      "--watch-poll",
      "--watch-debounce",
      "20",
      "--no-timings",
    }, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function() end,
      state_dir = state,
      color = false,
      inproc = driver,
      discover = fake,
      watch = seams,
    })
    eq(stage, 3, "the script went through every stage (" .. text():sub(-400) .. ")")
    eq(code, 0, "green")
    eq(whole_at[1], 1, "the first run discovers once")
    eq(ran[2], { "TESTS/a_spec.lua" }, "the edited spec runs")
    eq(whole_at[2], 1, "an edited spec re-runs WITHOUT a whole discovery")
    eq(ran[3], { "TESTS/c_spec.lua" }, "a new spec file is found and runs")
    eq(whole_at[3], 2, "after one whole discovery")
    vim.fn.delete(root, "rf")
    vim.fn.delete(state, "rf")
  end

  -- `M.reload_config`: a new `.testing.lua` replaces what a run reads; what the start read once stays, and is named
  do
    local old = vim.deepcopy(require("testing.config.DEFAULTS").project)
    old.roots = { "TESTS" }
    old.deps = { "lib.nvim" }
    local function load_of(raw)
      return function()
        local cfg = vim.tbl_extend("force", vim.deepcopy(old), raw)
        return { config = cfg, problems = { "x is unknown" } }
      end
    end
    local new, lines = watch.reload_config("/r", old, {
      load = load_of({
        spec_pattern = { "_check%.lua$" },
        roots = { "SPEC" },
        deps = { "other.nvim" },
      }),
    })
    eq(new and new.spec_pattern, { "_check%.lua$" }, "reload: the new spec pattern is used")
    eq(new and new.roots, { "TESTS" }, "reload: the watched roots stay as the start read them")
    eq(new and new.deps, { "lib.nvim" }, "reload: so do the dependencies")
    local said = table.concat(lines, "\n")
    ok(said:find("config: x is unknown", 1, true) ~= nil, "reload: a problem is said: " .. said)
    ok(said:find("reloaded", 1, true) ~= nil, "reload: the reload is said")
    ok(said:find("roots, deps changed too", 1, true) ~= nil, "reload: the kept keys: " .. said)
    new, lines = watch.reload_config("/r", old, {
      load = function()
        return { config = {}, problems = {}, error = "x.lua raised: boom" }
      end,
    })
    eq(new, nil, "reload: a file that does not load keeps the old configuration")
    ok(table.concat(lines, "\n"):find("boom", 1, true) ~= nil, "reload: and says why")
    new, lines = watch.reload_config("/r", old, {
      load = function()
        error("load blew up")
      end,
    })
    eq(new, nil, "reload: a load that raises keeps the old configuration")
    -- which `--config` is the project's own `.testing.lua`: any spelling of it, never another file
    local proot = vim.fs.normalize(vim.fn.tempname())
    write(proot .. "/.testing.lua", "return {}\n")
    write(proot .. "/other.lua", "return {}\n")
    ok(watch.reads_own_config(proot, nil), "own config: no --config")
    ok(watch.reads_own_config(proot, proot .. "/.testing.lua"), "own config: its own path")
    ok(
      watch.reads_own_config(proot, proot .. "/x/../.testing.lua"),
      "own config: a spelling with .."
    )
    ok(not watch.reads_own_config(proot, proot .. "/other.lua"), "own config: another file is not")
    if require("lib.nvim.cross.platform.case_blind")() then
      ok(
        watch.reads_own_config(proot, proot:upper() .. "/.TESTING.LUA"),
        "own config: another case on a case-blind file system"
      )
    else
      print("n/a  own config in another case: this file system tells case apart")
    end
    vim.fn.delete(proot, "rf")
    ok(table.concat(lines, "\n"):find("load blew up", 1, true) ~= nil, "reload: and says why")
  end

  -- through `testing --watch`: a changed `.testing.lua` is used by the next run, a broken one does not stop the watcher
  do
    local cli = require("testing.cli")
    local result_mod = require("testing.core.result")
    local real_inproc = require("testing.run.inproc")
    local root = vim.fs.normalize(vim.fn.tempname())
    local state = vim.fs.normalize(vim.fn.tempname())
    local CONFIG = 'return { roots = { "TESTS" }, spec_pattern = { "%s" } }\n'
    write(root .. "/.testing.lua", CONFIG:format("_spec%.lua$"))
    write(root .. "/TESTS/a_spec.lua", A)
    write(root .. "/TESTS/x_check.lua", B)
    ---@type string[][]
    local ran = {}
    local driver = setmetatable({
      run = function(opts)
        local files = {}
        local res = result_mod.new({ root = root })
        for _, f in ipairs(opts.files) do
          files[#files + 1] = f.rel
          local c = result_mod.new_case({ file = f.rel, name = vim.fs.basename(f.rel) })
          c.assertions[1] = { ok = true, kind = "eq", msg = "x" }
          result_mod.add_case(res, result_mod.finish_case(c))
        end
        table.sort(files)
        ran[#ran + 1] = files
        result_mod.finalize(res)
        return {
          result = res,
          failed = 0,
          failed_files = 0,
          total = #res.cases,
          files_run = #opts.files,
          files_unrun = 0,
          files_unselected = 0,
          skipped = 0,
          stopped = false,
          wall_ms = 1,
          exit_code = 0,
        }
      end,
    }, { __index = real_inproc })
    local out = {}
    local function text()
      return table.concat(out, "\n")
    end
    local stage, waits = 0, 0
    local seams = {
      poll_ms = 15,
      wait = function(ms, cond)
        waits = waits + 1
        local t = text()
        if stage == 0 and t:find("run 1 finished", 1, true) then
          stage = 1
          write(root .. "/.testing.lua", CONFIG:format("_check%.lua$"))
        elseif stage == 1 and t:find("run 2 finished", 1, true) then
          stage = 2
          write(root .. "/.testing.lua", "return {\n")
          write(root .. "/TESTS/x_check.lua", B .. "-- edited\n")
        elseif stage == 2 and t:find("run 3 finished", 1, true) then
          stage = 3
          return nil, -2
        end
        if waits > 4000 then
          return nil, -2
        end
        return vim.wait(ms, cond, 5)
      end,
    }
    local code = cli.main({
      root,
      "--watch",
      "--watch-poll",
      "--watch-debounce",
      "20",
      "--no-timings",
    }, {
      out = function(line)
        out[#out + 1] = line
      end,
      err = function(line)
        out[#out + 1] = "err: " .. line
      end,
      state_dir = state,
      color = false,
      inproc = driver,
      watch = seams,
    })
    eq(stage, 3, "config: the script went through every stage (" .. text():sub(-600) .. ")")
    eq(code, 0, "config: green")
    eq(ran[1], { "TESTS/a_spec.lua" }, "config: the first run uses the start's spec pattern")
    eq(ran[2], { "TESTS/x_check.lua" }, "config: the next run after the change uses the new one")
    ok(text():find("reloaded", 1, true) ~= nil, "config: the reload is said")
    ok(
      text():find("is not used", 1, true) ~= nil,
      "config: a broken .testing.lua is named (" .. text():sub(-600) .. ")"
    )
    eq(ran[3], { "TESTS/x_check.lua" }, "config: the watcher goes on with the configuration it had")
    vim.fn.delete(root, "rf")
    vim.fn.delete(state, "rf")
  end
end
