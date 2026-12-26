-- TESTS/testing/ci_unchecked_step_spec.lua -- a step that broke off before it looked at anything (a lock file, no
-- network, an unreadable database) is no verdict, and a step compared as a whole shows what it said.

---@diagnostic disable: need-check-nil, missing-fields, param-type-mismatch

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end

  local unchecked = require("testing.ci.unchecked")
  for _, line in ipairs({
    "Unable to create 'C:/x/advisory-dbs/db/.git/index.lock': File exists.",
    "2026-12-26 [ERROR] failed to acquire advisory database lock",
    "error: failed to fetch advisory database",
    "fatal: unable to access 'https://x/': Could not resolve host: x",
  }) do
    eq(unchecked.why({ "checking", "  " .. line .. "  " }), line, "a step that did not check")
  end
  -- cargo warns and tries again: what the step says after it is its result
  eq(
    unchecked.why({ "warning: spurious network error (2 tries remaining)", "error: test failed" }),
    nil,
    "a retried fetch"
  )
  eq(unchecked.why({ "error[A001]: 1 vulnerability found", "advisories FAILED" }), nil, "a finding")

  -- a step compared as a whole takes its last lines along, into the items and into the report
  local baseline = require("testing.ci.baseline")
  local head = {
    steps = { { name = "deny", state = "red", errors = { "1", "2", "3", "4", "5", "6", "seven" } } },
  }
  local cls = baseline.classify(head, vim.deepcopy(head))
  eq(cls.known[1].tail, { "3", "4", "5", "6", "seven" }, "the last lines of the whole step")
  local commit = require("testing.ci.commit")
  local lines = commit.lines({
    sha = ("a"):rep(40),
    verdict = "known-red",
    exit = 0,
    exact = true,
    new = {},
    known = { { step = "deny", text = "red", whole = true, tail = cls.known[1].tail } },
    fixed = {},
  }, false)
  ok(
    table.concat(lines, "\n"):find("| seven", 1, true) ~= nil,
    "the report shows them: " .. table.concat(lines, "\n")
  )

  -- the step of a real run: `infra` with the line that says why, and exit 3
  local nvim = vim.v.progpath
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-unchecked"
  local state_dir = root .. "-state"
  vim.fn.mkdir(root .. "/lua/proj", "p")
  vim.fn.writefile({ "return {}" }, root .. "/lua/proj/mod.lua")
  vim.fn.writefile({
    "io.stderr:write('error: failed to acquire advisory database lock\\n')",
    "os.exit(1)",
  }, root .. "/deny.lua")
  vim.fn.writefile({
    ("return { plugin = 'proj', minit = false, guards = { fs = 'off' }, ci = { profiles = { full = { 'deny' } }, steps = { deny = { run = { %q, '--headless', '-u', 'NONE', '-l', 'deny.lua' } } } } }"):format(
      nvim
    ),
  }, root .. "/.testing.lua")
  local out = {}
  local function say(s)
    out[#out + 1] = s
  end
  local code = require("testing.cli").main(
    { "ci", "--root=" .. root, "--state-dir=" .. state_dir },
    { out = say, err = say }
  )
  local path = require("testing.state").dir(root, { state_dir = state_dir }) .. "/ci.json"
  local text = require("lib.nvim.fs.read")(path)
  if not text then
    ok(false, "no ci.json: " .. code .. " " .. table.concat(out, "\n"):sub(-1500))
    return
  end
  local doc = vim.json.decode(text)
  eq(code, 3, "a step that could not check: exit 3 (" .. table.concat(out, "\n"):sub(-800) .. ")")
  eq(doc.steps[1].state, "infra", "... infra, not red")
  ok(
    tostring(doc.steps[1].reason):find("could not check", 1, true) ~= nil,
    "... with the reason: " .. tostring(doc.steps[1].reason)
  )
  vim.fn.delete(root, "rf")
  vim.fn.delete(state_dir, "rf")
end
