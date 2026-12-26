-- TESTS/testing/ci_before_land_spec.lua -- `testing ci commit <sha> --before-land`, the quick steps `testing ci land`
-- asks before it pushes: which steps they are, a new finding is a regression and an old one is not, the suite never
-- runs, a checked tree is not checked again, a missing tool holds nothing, a step ended at its time limit is no green.
-- What `land` makes of the result is in ci_land_spec.lua.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields, duplicate-set-field

return function(H)
  local S = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/ci_commit_support.lua"
  ).new(H, "ci-before-land")
  local ok, eq, has, call = H.ok, S.eq, S.has, S.call
  local commit = require("testing.ci.commit")
  local before_land = require("testing.ci.before_land")
  local schema = require("testing.ci.schema")

  -- which steps
  do
    local pipeline = assert(schema.resolve({
      profiles = {
        fast = { "stylua", "gate" },
        full = { "suite", "fast", "luals", "luacheck", "conformance", "live", "map" },
        extra = { "workflow-in-sync", "surface" },
      },
      steps = {
        gate = { run = { "nvim" } },
        live = { run = { "nvim" } },
        map = { run = { "nvim" }, before_land = true },
        spare = { run = { "nvim" }, before_land = true },
      },
    }))
    eq(
      before_land.select(pipeline),
      { "stylua", "gate", "luacheck", "conformance", "workflow-in-sync", "map", "spare" },
      "steps: fast, the presets, the marked ones last; no suite, no LuaLS, no unmarked step"
    )
    local own = assert(schema.resolve({
      profiles = { full = { "luals", "suite" } },
      steps = { luals = { run = { "nvim" }, before_land = true } },
    }))
    eq(before_land.select(own), { "luals" }, "steps: a LuaLS step of the repository's own")
    eq(before_land.select(own, { no_luals = true }), {}, "steps: ... not with --no-luals")
    local suite_first =
      assert(schema.resolve({ profiles = { fast = { "suite" }, full = { "fast" } } }))
    eq(before_land.select(suite_first), {}, "steps: never the suite, also not from fast")
    local none, problems = schema.resolve({
      profiles = { full = { "suite" } },
      steps = { suite = { preset = "suite", before_land = true } },
    })
    eq(none, nil, "schema: the suite cannot be marked")
    has(table.concat(problems, "\n"), "before_land", "schema: ... the problem names the key")
    none = schema.resolve({
      profiles = { full = { "a" } },
      steps = { a = { run = { "nvim" }, before_land = "yes" } },
    })
    eq(none, nil, "schema: true or false")
  end

  -- the arguments
  do
    eq(commit.parse({ "HEAD", "--before-land" }).before_land, true, "args: --before-land")
    for _, other in ipairs({ "--quick", "--wsl", "--profile=fast", "--on=pool" }) do
      local none, why = commit.parse({ "HEAD", "--before-land", other })
      eq(none, nil, "args: not with " .. other)
      has(why, "--before-land", "args: ... says why")
    end
  end

  -- real runs: gate is in fast, the suite is red all the time and must never matter
  local cfg =
    S.CFG:gsub("full = { 'suite', 'gate' }", "fast = { 'gate' }, full = { 'suite', 'fast' }")
  ok(cfg ~= S.CFG, "fixture: the pipeline has a profile fast")
  local root = S.project("proj", {
    [".testing.lua"] = cfg,
    ["gate.txt"] = "fine",
    ["TESTS/a_spec.lua"] = S.BOOM,
  })
  local runs, real = {}, commit.run_ci
  -- the first run is a real one; after it a stand-in reads the gate of the snapshot, as the step does (each real run
  -- starts two editors, and a full machine takes minutes for a dozen of them)
  local went_real = false
  local lowered = false
  local function fake(snap, r, extra, suite_args, o)
    runs[#runs + 1] = table.concat(extra, " ")
    lowered = lowered or not (o and o.normal_priority)
    if not went_real then
      went_real = true
      return real(snap, r, extra, suite_args, o)
    end
    local red = table.concat(vim.fn.readfile(snap.tree .. "/gate.txt")) == "red"
    local name = extra[1]:match("^%-%-step=(.+)$")
    local steps = { { name = name, state = red and "red" or "green", findings = {} } }
    return red and 1 or 0, { steps = steps }, ""
  end
  commit.run_ci = fake
  local function check(...)
    runs = {}
    return call(root, "HEAD", "--before-land", "--agent", ...)
  end

  S.commit(root, { ["lua/x.lua"] = "return 1\n" }, "green")
  local r = check()
  eq(r.code, 0, "green: exit 0 (" .. r.out .. r.err .. ")")
  has(r.first, "CLEAN before-land 1 steps", "green: the verdict names the kind of check")
  eq(runs, { "--step=gate" }, "green: only the quick step ran, no suite, no base")
  r = check()
  eq({ r.code, runs }, { 0, {} }, "same tree: nothing runs again")
  has(r.first, "1 of them kept", "same tree: says so")
  r = check("--force")
  eq({ r.code, #runs }, { 0, 1 }, "--force: runs again")
  eq(S.worktrees(root), 1, "no snapshot is left behind")

  -- it is no verdict on the commit: neither the hook nor a later `ci commit` may take it for one
  local recalled = call(root, "HEAD", "--recall")
  ok(not recalled.out:find("CLEAN", 1, true), "recall: no verdict kept (" .. recalled.out .. ")")

  S.commit(root, { ["gate.txt"] = "red" }, "breaks the gate")
  r = check()
  eq(r.code, 1, "new: exit 1")
  has(r.first, "REGRESSION before-land 1 new", "new: a regression")
  has(r.out, "gate", "new: the step is named")
  eq(runs, { "--step=gate", "--step=gate" }, "new: compared with the base")
  r = check()
  eq({ r.code, #runs }, { 1, 2 }, "new: a red tree is not remembered as checked")

  S.commit(root, { ["lua/x.lua"] = "return 2\n" }, "red before it")
  r = check()
  eq(r.code, 0, "old: what the base has red already holds nothing")
  has(r.first, "KNOWN-RED before-land 0 new, 1 known", "old: counted")
  r = check()
  eq({ r.code, runs }, { 0, {} }, "old: this tree is kept against this base too")

  ok(not lowered, "priority: the quick steps keep the normal one, at the commit and at the base")

  -- documentation can leave a generated file behind
  S.commit(root, { ["gate.txt"] = "fine" }, "green again")
  S.commit(root, { ["README.md"] = "text\n" }, "docs")
  r = check()
  eq({ r.code, runs }, { 0, { "--step=gate" } }, "documentation only: the quick steps run")

  -- a tool that is missing here holds nothing and is named; the other steps run
  S.commit(root, {
    [".testing.lua"] = cfg:gsub("fast = { 'gate' }", "fast = { 'gate', 'absent' }"):gsub(
      "steps = { ",
      "steps = { absent = { run = { 'no-such-tool-here' } }, "
    ),
  }, "a step with a tool this machine lacks")
  r = check()
  eq({ r.code, runs }, { 0, { "--step=gate" } }, "missing tool: the others run")
  has(r.first, "1 not checked here", "missing tool: counted")

  -- a step the base does not have is new as a whole
  S.commit(root, {
    ["gate.txt"] = "red",
    [".testing.lua"] = cfg
      :gsub("fast = { 'gate' }", "fast = { 'other' }")
      :gsub("gate = { run", "other = { run"),
  }, "a new step, red at once")
  r = check()
  eq(r.code, 1, "new step: red is new")
  eq(runs, { "--step=other" }, "new step: nothing to ask the base")

  -- the base ended at its time limit: nothing to compare with, so no result and nothing called new
  S.commit(root, { ["lua/x.lua"] = "return 30\n" }, "slow base")
  local asked = 0
  commit.run_ci = function()
    asked = asked + 1
    if asked == 1 then
      return 1, { steps = { { name = "other", state = "red", findings = {} } } }, ""
    end
    local slow = { name = "other", state = "red", reason = "timed out after 5 ms", findings = {} }
    return 1, { steps = { slow } }, ""
  end
  r = check()
  eq(r.code, 3, "base at its time limit: exit 3 (" .. r.out .. r.err .. ")")
  has(r.first, "INFRA", "base at its time limit: no result")
  -- and the same with a base that could not run the step: held, not handed to the hosted CI
  S.commit(root, { ["lua/x.lua"] = "return 34\n" }, "base cannot run")
  asked = 0
  commit.run_ci = function()
    asked = asked + 1
    local state = asked == 1 and "red" or "infra"
    return asked == 1 and 1 or 3,
      { steps = { { name = "other", state = state, findings = {} } } },
      ""
  end
  local doc34 = vim.fn.tempname() .. ".json"
  r = check("--json=" .. doc34)
  local held34 = vim.json.decode(table.concat(vim.fn.readfile(doc34), "\n")).commits[1]
  os.remove(doc34)
  eq({ r.code, held34.late }, { 3, true }, "base cannot run: holds (" .. r.out .. r.err .. ")")
  commit.run_ci = fake

  -- a step that could not run at the base: what is red there at the commit is not "known", also when the base
  -- has another red step
  S.commit(root, { ["lua/x.lua"] = "return 31\n" }, "broken base")
  local turn = 0
  commit.run_ci = function()
    turn = turn + 1
    local other = { name = "other", state = turn == 1 and "red" or "infra", findings = {} }
    local map = { name = "map", state = "red", findings = {} }
    return turn == 1 and 1 or 3, { steps = { other, map } }, ""
  end
  r = check()
  eq(r.code, 3, "broken at the base: no result (" .. r.out .. r.err .. ")")
  has(r.out .. r.err, "no verdict for other at the base", "broken at the base: named")

  -- what could not be compared is listed and holds a landing, the rest of the base ran or not
  turn = 0
  commit.run_ci = function()
    turn = turn + 1
    local finding = { file = "lua/x.lua", text = "unseen at the base" }
    local other = { name = "other", state = turn == 1 and "red" or "infra", findings = { finding } }
    local map = { name = "map", state = "red", findings = {} }
    return turn == 1 and 1 or 3, { steps = { other, map } }, ""
  end
  local doc_at = vim.fn.tempname() .. ".json"
  r = check("--force", "--json=" .. doc_at)
  local listed = vim.json.decode(table.concat(vim.fn.readfile(doc_at), "\n")).commits[1]
  os.remove(doc_at)
  eq(
    { r.code, listed.late, #listed.new, listed.new[1] and listed.new[1].text },
    { 3, true, 1, "unseen at the base" },
    "not compared: listed and holding (" .. r.out .. r.err .. ")"
  )

  -- a known red step beside one that could not run: nothing new, but not all of it ran
  S.commit(root, { ["lua/x.lua"] = "return 33\n" }, "known red beside infra")
  turn = 0
  commit.run_ci = function()
    turn = turn + 1
    local other = { name = "other", state = "red", findings = {} }
    local steps = { other }
    if turn == 1 then
      steps[2] = { name = "map", state = "infra", findings = {} }
    end
    return turn == 1 and 3 or 1, { steps = steps }, ""
  end
  r = check()
  eq(r.code, 3, "known red beside infra: no result (" .. r.out .. r.err .. ")")

  -- a step the base skips is no blind one: its red at the commit is new
  turn = 0
  S.commit(root, { ["lua/x.lua"] = "return 32\n" }, "skipped at the base")
  commit.run_ci = function()
    turn = turn + 1
    local other = { name = "other", state = turn == 1 and "red" or "skipped", findings = {} }
    return turn == 1 and 1 or 0, { steps = { other } }, ""
  end
  r = check()
  eq(r.code, 1, "skipped at the base: new (" .. r.out .. r.err .. ")")

  -- a skipped step ran as far as it has to, one that ended in an error did not
  for what, state in pairs({ skipped = 0, error = 3 }) do
    S.commit(root, { ["lua/x.lua"] = ("return %q\n"):format(what) }, what .. " beside green")
    commit.run_ci = function()
      local steps = {
        { name = "other", state = "green", findings = {} },
        { name = "map", state = what, findings = {} },
      }
      return state, { steps = steps }, ""
    end
    r = check()
    eq(r.code, state, what .. " beside green (" .. r.out .. r.err .. ")")
  end
  commit.run_ci = fake

  -- ended at its time limit: no result, nothing kept, never green
  S.commit(root, { ["lua/x.lua"] = "return 3\n" }, "slow machine")
  commit.run_ci = function()
    runs[#runs + 1] = "late"
    return 1,
      {
        steps = {
          { name = "other", state = "red", reason = "timed out after 600000 ms", findings = {} },
        },
      },
      ""
  end
  r = check()
  eq({ r.code, #runs }, { 3, 1 }, "time limit: exit 3, the base is not asked")
  has(r.first, "INFRA before-land other was ended at its time limit", "time limit: says so")
  r = check()
  eq({ r.code, #runs }, { 3, 1 }, "time limit: nothing was kept")

  -- a whole check that ran the steps counts: they do not run once more
  commit.run_ci = function(_, _, extra)
    runs[#runs + 1] = table.concat(extra, " ")
    return 0,
      {
        profile = "full",
        steps = { { name = "other", state = "green" }, { name = "suite", state = "green" } },
      },
      ""
  end
  eq(call(root, "HEAD").code, 0, "whole check: green")
  r = check()
  eq({ r.code, runs }, { 0, {} }, "whole check: its steps count for --before-land")

  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-keep"
  before_land.keep(tmp, "t", "b", {
    { name = "slow", state = "red", late = true },
    { name = "fine", state = "green" },
  })
  local held = before_land.kept(tmp, "t", "b")
  eq({ held.slow, held.fine ~= nil }, { nil, true }, "keep: a late step is left out")
  vim.fn.delete(tmp, "rf")

  -- a step ended at its time limit at the commit, red at the base, is no result of a whole check
  S.commit(root, { ["lua/x.lua"] = "return 4\n" }, "slow twice")
  local late_step =
    { name = "other", state = "red", reason = "timed out after 5 ms", findings = {} }
  local plain_red = { name = "other", state = "red", findings = {} }
  local ran = 0
  commit.run_ci = function(_, _, extra)
    runs[#runs + 1] = table.concat(extra, " ")
    ran = ran + 1
    local step = ran == 1 and late_step or plain_red
    return 1, { profile = "full", steps = { step, { name = "suite", state = "green" } } }, ""
  end
  eq(call(root, "HEAD").code, 3, "whole check: at its time limit, no result")
  commit.run_ci = function(_, _, extra)
    runs[#runs + 1] = table.concat(extra, " ")
    return 1, { steps = { late_step } }, ""
  end
  r = check()
  eq(
    { r.code, runs },
    { 3, { "--step=other" } },
    "a step that timed out is not kept, it runs again"
  )

  -- a step that could not run does not hide a new red step beside it
  S.commit(root, { ["lua/x.lua"] = "return 5\n" }, "one broken, one red")
  local n = 0
  commit.run_ci = function()
    n = n + 1
    if n > 1 then
      return 0, { steps = { { name = "other", state = "green", findings = {} } } }, ""
    end
    local steps = {
      { name = "other", state = "red", findings = {} },
      { name = "map", state = "infra", reason = "could not start", findings = {} },
    }
    return 3, { steps = steps }, ""
  end
  r = check()
  eq(r.code, 1, "broken beside red: the new finding holds (" .. r.out .. r.err .. ")")
  has(r.first, "REGRESSION before-land 1 new", "broken beside red: a regression")
  n = 0
  commit.run_ci = function()
    return 3, { steps = { { name = "map", state = "infra", findings = {} } } }, ""
  end
  r = check("--force")
  eq(r.code, 3, "only broken: no result")
  S.commit(root, { ["lua/x.lua"] = "return 6\n" }, "broken beside green")
  commit.run_ci = function()
    local steps = {
      { name = "other", state = "green", findings = {} },
      { name = "map", state = "infra", findings = {} },
    }
    return 3, { steps = steps }, ""
  end
  r = check()
  eq(r.code, 3, "broken beside green: no result, never clean")
  commit.run_ci = function()
    return 0, { steps = { { name = "other", state = "green", findings = {} } } }, ""
  end
  eq(check().code, 0, "all of it ran: green")

  -- LuaLS last, and only when the quick steps hold nothing
  local land = require("testing.ci.land")
  local saved = {
    step = land.deps.luals_step,
    base = land.deps.luals_base,
    kept = land.deps.luals_kept,
    lint = land.luals_lint,
  }
  local linted, answer =
    0, { 1, "  lua/x.lua:1:1: [Warning] Undefined global `z`. (undefined-global)" }
  land.deps.luals_step = function()
    return "luals"
  end
  land.deps.luals_base = function()
    return 0, ""
  end
  land.deps.luals_kept = function()
    return nil
  end
  land.luals_lint = function()
    linted = linted + 1
    return answer[1], answer[2]
  end
  r = check()
  eq({ r.code, linted }, { 1, 1 }, "LuaLS: a new finding holds")
  has(r.out, "Undefined global", "LuaLS: ... and is shown")
  answer = { 124, "" }
  r = check()
  eq(r.code, 3, "LuaLS: ended at its time limit is no green")
  has(r.first, "LuaLS was ended at its time limit", "LuaLS: ... says so")
  commit.run_ci = function()
    return 1, { steps = { { name = "later", state = "red", findings = {} } } }, ""
  end
  linted = 0
  S.commit(root, {
    ["lua/x.lua"] = "return 4\n",
    [".testing.lua"] = cfg
      :gsub("fast = { 'gate' }", "fast = { 'later' }")
      :gsub("gate = { run", "later = { run"),
  }, "another new step")
  r = check()
  eq({ r.code, linted }, { 1, 0 }, "LuaLS: not started when a quick step holds")
  land.deps.luals_step, land.deps.luals_base = saved.step, saved.base
  land.deps.luals_kept, land.luals_lint = saved.kept, saved.lint

  commit.run_ci = real

  -- POSIX reports a killed LuaLS as exit code 0 plus the signal: that is no "clean"
  do
    local system = vim.system
    vim.system = function()
      return {
        wait = function()
          return { code = 0, signal = 9, stdout = "", stderr = "" }
        end,
      }
    end
    local called, code = pcall(land.luals_lint, root, root, "luals", "x.lua")
    vim.system = system
    eq({ called, code }, { true, 137 }, "LuaLS: killed is not clean")
  end
  S.cleanup()
end
