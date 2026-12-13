-- TESTS/testing/ci_memory_spec.lua -- `testing ci commit` and memory (testing.ci.memory): below the threshold of free
-- physical or virtual memory a check does not start and ends INFRA with the numbers and what helps; a run that died of
-- memory anyway (`not enough memory`, `E41` from its child editors) names that as its cause, before the raw lines.
-- The memory of the machine is a stand-in (`memory.query`) throughout.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields, duplicate-set-field

return function(H)
  local S = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/ci_commit_support.lua"
  ).new(H, "ci-memory")
  local eq, has, call = S.eq, S.has, S.call
  local memory = require("testing.ci.memory")
  local commit = require("testing.ci.commit")
  local MB = 1024 * 1024
  local plenty = memory.query

  local function with_memory(m)
    memory.query = function()
      return m
    end
  end

  -- the check itself: what is short, with the numbers
  do
    with_memory({ physical = 512 * MB, physical_total = 16000 * MB, virtual = 8000 * MB })
    local why = memory.problem()
    has(
      why,
      "not enough memory: only 512 MB physical memory free of 16000 MB",
      "physical: the numbers"
    )
    has(
      why,
      ("needs %d MB"):format(memory.MIN_FREE_PHYSICAL / MB),
      "physical: ... and the threshold"
    )
    has(why, "--profile=fast", "physical: ... and what helps")
    with_memory({ physical = 8000 * MB, virtual = 300 * MB, virtual_total = 18000 * MB })
    has(
      memory.problem(),
      "300 MB virtual memory free of 18000 MB",
      "virtual (Windows: the commit limit) too"
    )
    with_memory({ physical = memory.MIN_FREE_PHYSICAL, virtual = memory.MIN_FREE_VIRTUAL })
    eq(memory.problem(), nil, "enough of both: no problem")
    with_memory({ physical = memory.MIN_FREE_PHYSICAL })
    eq(
      memory.problem(),
      nil,
      "a system that cannot tell the virtual memory: only the physical counts"
    )
    memory.query = function()
      error("no answer")
    end
    eq(memory.problem(), nil, "a query that fails: no problem (the check runs)")
  end

  -- the real query answers on this system
  do
    package.loaded["testing.ci.memory"] = nil
    local real = require("testing.ci.memory")
    local m = real.query()
    H.ok(
      type(m.physical) == "number" and m.physical > 0,
      "the real query: physical memory " .. tostring(m.physical)
    )
    if vim.fn.has("win32") == 1 then
      H.ok(
        type(m.virtual) == "number" and m.virtual > 0 and m.virtual_total >= m.virtual,
        "the real query on Windows: the commit limit too " .. vim.inspect(m)
      )
    end
    package.loaded["testing.ci.memory"] = memory
  end

  -- the signs of a run that ran out of memory
  do
    with_memory({ physical = 2100 * MB, virtual = 1900 * MB })
    local cause =
      memory.cause({ "E484: Can't open file x/state", "vim.schedule callback: not enough memory" })
    has(
      cause,
      'the run ran out of memory ("not enough memory" in its output)',
      "not enough memory: the cause"
    )
    has(cause, "free now: 2100 MB physical, 1900 MB virtual", "... with what is free now")
    has(memory.cause({ "E41: Out of memory!" }), '("E41" in its output)', "E41: the cause")
    eq(memory.cause({ "E484: Can't open file", "boom" }), nil, "other errors: no cause named")
  end

  -- only a run that did not finish: a red spec that speaks of memory is a finding, not the cause
  do
    local r = {
      verdict = "regression",
      problems = {},
      new = { { step = "suite", name = "ci_memory_spec: not enough memory: only 400 MB" } },
      memory_tail = "E41: Out of memory!",
    }
    commit.name_memory_cause(r)
    eq({ r.problems, r.memory_tail }, { {}, nil }, "a regression: no cause named, the tail dropped")
    r = {
      verdict = "infra",
      problems = { "suite: ended (exit 1)" },
      memory_tail = "E41: Out of memory!",
    }
    commit.name_memory_cause(r)
    has(r.problems[1], "the run ran out of memory", "an infra: the cause first")
    eq({ r.problems[2], r.memory_tail }, { "suite: ended (exit 1)", nil }, "... then its problem")
    commit.name_memory_cause(r)
    eq(#r.problems, 2, "... and named once only")
  end

  local root, c1 = S.project("proj", { ["gate.txt"] = "green\n" })

  -- short of memory: the commit is not checked, INFRA with the numbers (exit 3)
  do
    with_memory({ physical = 400 * MB, physical_total = 15800 * MB, virtual = 9000 * MB })
    local ran = false
    local saved = commit.run_ci
    commit.run_ci = function(...)
      ran = true
      return saved(...)
    end
    local r = call(root, c1, "--agent")
    commit.run_ci = saved
    eq(r.code, 3, "short of memory: exit 3")
    has(
      r.first,
      "ci commit "
        .. c1:sub(1, 7)
        .. " INFRA not enough memory: only 400 MB physical memory free of 15800 MB",
      "... INFRA, the numbers first"
    )
    eq(ran, false, "... and nothing ran")
  end

  -- a run that died of memory all the same: the cause first, then what it said
  do
    memory.query = plenty
    local saved = commit.run_ci
    commit.run_ci = function()
      return 3,
        nil,
        "E484: Can't open file C:/t/testing-child-1/state\nvim.schedule callback: not enough memory\nE41: Out of memory!"
    end
    local r = call(root, c1, "--agent", "--force")
    eq(r.code, 3, "died of memory: exit 3")
    has(
      r.first,
      'INFRA the run ran out of memory ("not enough memory" in its output)',
      "... the cause in the headline"
    )
    has(r.out, "note  E484: Can't open file", "... the raw lines after it")
    -- the raw lines only on stderr behind a problem of the run: still read for the cause
    commit.run_ci = function()
      return 3, { problems = { "suite: a child editor ended (exit 1)" } }, "E41: Out of memory!"
    end
    r = call(root, c1, "--agent", "--force")
    has(
      r.first,
      'INFRA the run ran out of memory ("E41" in its output)',
      "stderr only: the cause all the same"
    )
    has(r.out, "note  suite: a child editor ended (exit 1)", "... and the problem of the run")
    -- an infra of another kind names no memory
    commit.run_ci = function()
      return 3, nil, "git: not a repository"
    end
    r = call(root, c1, "--agent", "--force")
    has(r.first, "INFRA git: not a repository", "another infra: as it was")
    eq(r.out:find("out of memory", 1, true), nil, "... no memory named")
    commit.run_ci = saved
  end

  memory.query = plenty
  S.cleanup()
end
