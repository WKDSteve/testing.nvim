-- TESTS/testing/jitprof_spec.lua -- `--profile-jit`: LuaJIT's sampling profiler around each case
-- (`testing.run.jitprof`): the session API, the case hook of `testing.core.assert`, the IR check of a
-- child's `case.jit`, the text of `--profile`, the flag, and one real run in a child editor.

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
  local jitprof = require("testing.run.jitprof")
  local result = require("testing.core.result")
  local assert_mod = require("testing.core.assert")

  if not pcall(require, "jit.profile") then
    print("n/a  this editor has no LuaJIT (jit.profile)")
    return
  end

  ---Spend about `ms` milliseconds of Lua time (a loop, never a wait: the profiler samples the VM).
  local function burn(ms)
    local stop = vim.uv.hrtime() + ms * 1e6
    local x = 0
    while vim.uv.hrtime() < stop do
      for i = 1, 1000 do
        x = x + math.sin(i)
      end
    end
    return x
  end
  local function burn_line()
    return debug.getinfo(burn, "S").linedefined
  end

  local saved_env = vim.env[jitprof.ENV]
  local function set_env(v)
    vim.env[jitprof.ENV] = v
  end

  -- enabled(): only a non-empty value other than "0"
  set_env(nil)
  eq(jitprof.enabled(), false, "unset: off")
  set_env("0")
  eq(jitprof.enabled(), false, "0: off")
  set_env("1")
  eq(jitprof.enabled(), true, "1: on")
  set_env(nil)

  -- a session: samples, the hottest line is the loop of `burn`, the VM states add up
  do
    local sess = assert(jitprof.start())
    burn(150)
    local j = assert(jitprof.stop(sess))
    ok(j.samples > 0, "samples were taken: " .. vim.inspect(j))
    eq(j.interval_ms, jitprof.INTERVAL_MS, "the interval is recorded")
    ok(#j.top >= 1 and #j.top <= jitprof.MAX_TOP, "at most MAX_TOP lines: " .. vim.inspect(j.top))
    local first = j.top[1]
    has(first.at, "jitprof_spec.lua:", "the hottest line is in this spec")
    local line = tonumber(first.at:match(":(%d+)$"))
    ok(
      line ~= nil and line > burn_line() and line < burn_line() + 10,
      ("the hottest line is inside burn() (defined at %d): %s"):format(burn_line(), first.at)
    )
    ok(not first.at:find("\\", 1, true), "forward slashes only: " .. first.at)
    local vm = 0
    for _, n in pairs(j.vm) do
      vm = vm + n
    end
    eq(vm, j.samples, "the VM states add up to the samples")
    eq(jitprof.check(j), nil, "the summary passes its own check")
    eq(jitprof.stop(sess), nil, "stopping twice gives nothing")
  end

  -- a new session takes the profiler over: the older one ends without a summary, the new one samples.
  -- The real engine's first tick can come late (on Windows the sampler is a thread that has to start and
  -- sleep; 27 ms were measured on an idle machine, more on a busy hosted runner), so the case burns until
  -- the new session has a sample, up to a cap, instead of a fixed 30 ms.
  do
    local old = assert(jitprof.start())
    local new = assert(jitprof.start())
    eq(jitprof.stop(old), nil, "the session that was taken over has no summary")
    local deadline = vim.uv.hrtime() + 2000 * 1e6
    repeat
      burn(10)
    until new.total > 0 or vim.uv.hrtime() > deadline
    local j = jitprof.stop(new)
    ok(j ~= nil and j.samples > 0, "the new session sampled: " .. vim.inspect(j))
  end

  -- the takeover never stops the new session's sampler: the engine sees start, stop (the old session),
  -- start (the new one), and stopping the old session again calls nothing; only stop(new) stops it
  do
    local calls, cb = {}, nil
    local fake = {
      start = function(_, f)
        calls[#calls + 1] = "start"
        cb = f
      end,
      stop = function()
        calls[#calls + 1] = "stop"
      end,
      dumpstack = function()
        return "x.lua:1"
      end,
    }
    local old = assert(jitprof.start(fake))
    local new = assert(jitprof.start(fake))
    eq(
      calls,
      { "start", "stop", "start" },
      "the takeover stops the old sampler before the new one starts"
    )
    eq(jitprof.stop(old), nil, "the session that was taken over has no summary")
    eq(
      calls,
      { "start", "stop", "start" },
      "stopping the taken-over session leaves the engine alone"
    )
    assert(cb)(nil, 2, "I")
    local j = jitprof.stop(new)
    eq(calls, { "start", "stop", "start", "stop" }, "stop(new) stops the engine")
    eq(j and j.samples, 2, "the new session kept its samples")
  end

  -- an engine that refuses (a seam): start gives nil, stop(nil) gives nil
  do
    local s = jitprof.start({
      start = function()
        error("no profiler here")
      end,
      stop = function() end,
      dumpstack = function()
        return "?"
      end,
    })
    eq(s, nil, "an engine whose start raises: no session, no crash")
    eq(jitprof.stop(nil), nil, "stop(nil) is nil")
  end
  -- check(): the parent does not trust a child's `case.jit`
  do
    local good =
      { samples = 3, interval_ms = 1, top = { { at = "a.lua:1", samples = 3 } }, vm = { N = 3 } }
    eq(jitprof.check(good), nil, "a good summary")
    ok(jitprof.check("x") ~= nil, "not a table")
    ok(jitprof.check(vim.tbl_extend("force", good, { samples = -1 })) ~= nil, "negative samples")
    ok(jitprof.check(vim.tbl_extend("force", good, { samples = 1.5 })) ~= nil, "fractional samples")
    local many = {}
    for i = 1, jitprof.MAX_TOP + 1 do
      many[i] = { at = "a.lua:" .. i, samples = 1 }
    end
    ok(jitprof.check(vim.tbl_extend("force", good, { top = many })) ~= nil, "too many lines")
    ok(
      jitprof.check(vim.tbl_extend("force", good, { top = { { at = 1, samples = 1 } } })) ~= nil,
      "at not a string"
    )
    ok(
      jitprof.check(vim.tbl_extend("force", good, { vm = { N = "x" } })) ~= nil,
      "vm count not a number"
    )
    ok(
      jitprof.check(vim.tbl_extend("force", good, { vm = { [1] = 2 } })) ~= nil,
      "vm key not a string"
    )
  end

  -- the case hook: with the variable, every case of a NEW context carries `jit`; without it, none
  do
    set_env("1")
    local a = assert_mod.new()
    -- the sampler may take none in one short burst (a loaded runner): burn longer until it did
    local done
    for round = 1, 6 do
      done = a.run_case({ file = "TESTS/x_spec.lua", name = "hot" }, function()
        burn(80 * round * round)
      end)
      if done.jit and done.jit.samples > 0 then
        break
      end
    end
    set_env(nil)
    ok(done.jit ~= nil and done.jit.samples > 0, "the case carries jit: " .. vim.inspect(done.jit))
    has(
      done.jit and done.jit.top[1] and done.jit.top[1].at or "",
      "jitprof_spec.lua:",
      "its hottest line is here"
    )
    local a2 = assert_mod.new()
    local plain = a2.run_case({ file = "TESTS/x_spec.lua", name = "plain" }, function()
      burn(5)
    end)
    eq(plain.jit, nil, "without the variable a case has no jit")

    -- the IR validator: a good jit passes, a bad one is a problem of the case
    local res =
      result.new({ root = "<REPO>", project_key = "p@1", nvim = "0.12.0", os = "x", jobs = 1 })
    result.add_case(res, done)
    result.finalize(res)
    local problems = select(2, result.validate(res))
    ok(
      problems == nil or #problems == 0,
      "a case with jit is a valid IR: " .. vim.inspect(problems)
    )
    local raw = done --[[@as table]]
    raw.jit = { samples = "many" } -- what a hostile child could send
    local ok2, problems2 = result.validate(res)
    ok(ok2 == false or (problems2 ~= nil and #problems2 > 0), "a bad jit is refused")
    has(table.concat(problems2 or {}, "\n"), ".jit.samples", "and named")
  end

  -- the text of --profile: the hottest lines under a slowest case, and the note for a case without samples
  do
    local profile = require("testing.run.profile")
    local lines = profile.lines({
      version = 1,
      phases = {},
      files = {},
      cases = {
        {
          id = "TESTS/x_spec.lua::hot",
          ms = 120,
          status = "pass",
          jit = {
            samples = 4,
            interval_ms = 1,
            top = { { at = "lua/m.lua:7", samples = 3 } },
            vm = { N = 4 },
          },
        },
        {
          id = "TESTS/x_spec.lua::waits",
          ms = 100,
          status = "pass",
          jit = { samples = 0, interval_ms = 1, top = {}, vm = {} },
        },
      },
      histogram = { edges_ms = {}, counts = {} },
    })
    local text = table.concat(lines, "\n")
    has(text, "jit  75%  lua/m.lua:7", "the share and the line")
    has(text, "jit: no samples", "a case without samples says so")
  end

  -- the flag: --profile-jit implies --profile and --no-cache, and is dropped from a repeat command
  do
    local args_mod = require("testing.args")
    local a = assert(args_mod.parse({ "root", "--profile-jit" }))
    eq(a.profile_jit, true, "--profile-jit")
    eq(a.profile, true, "implies --profile")
    eq(a.no_cache, true, "implies --no-cache (a cached case has no samples)")
    eq(assert(args_mod.parse({ "root" })).profile_jit, false, "off by default")
    eq(args_mod.REPEAT_DROP.profile_jit, true, "a repeat command leaves it out")
    local refused = select(2, args_mod.parse({ "root", "--profile-jit", "--watch" }))
    has(refused, "--profile", "with --watch it is refused like --profile")
  end

  -- end to end in a real child editor: the variable reaches the child, the case comes back with jit,
  -- and the text names the hot line of the fixture spec
  do
    local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
    local S = dofile(dir .. "/child_support.lua")
    local root = S.new_root()
    S.write(
      root .. "/.testing.lua",
      'return { dialect = "a", minit = false, timeouts = { file_ms = 30000 } }\n'
    )
    S.write(
      root .. "/TESTS/hot_spec.lua",
      table.concat({
        "return function(H)",
        "  local stop = vim.uv.hrtime() + 200 * 1e6",
        "  local x = 0",
        "  while vim.uv.hrtime() < stop do",
        "    for i = 1, 1000 do x = x + math.sin(i) end",
        "  end",
        "  H.ok(x == x, 'burnt')",
        "end",
        "",
      }, "\n")
    )
    local out, err = {}, {}
    local json = root .. "/out.json"
    local code = require("testing.cli").main(
      { root, "--isolated", "file", "--profile-jit", "--json", json },
      {
        out = function(s)
          out[#out + 1] = s
        end,
        err = function(s)
          err[#err + 1] = s
        end,
        state_dir = root .. "/state",
        color = false,
      }
    )
    set_env(saved_env)
    local e = table.concat(err, "\n")
    eq(code, 0, "the run is green: " .. table.concat(out, "\n") .. e)
    has(e, "slowest cases:", "the profile is printed")
    has(e, "TESTS/hot_spec.lua:5", "with the hot line of the spec, measured in the child")
    local doc = vim.json.decode(assert(S.slurp(json)))
    local c = doc.cases and doc.cases[1]
    ok(
      c ~= nil and c.jit ~= nil and c.jit.samples > 0,
      "the IR case carries jit: " .. vim.inspect(c and c.jit)
    )
    S.cleanup()
  end
  set_env(saved_env)
end
