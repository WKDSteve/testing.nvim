-- TESTS/testing/ci_commit_timeout_spec.lua -- the deadline of one `ci commit` run per profile (`ci.commit_timeouts`):
-- the default stays 60 minutes, a profile can name its own, a wrong entry is a problem of the pipeline.

---@diagnostic disable: need-check-nil, missing-fields

return function(H)
  local ok = H.ok
  local function eq(a, b, msg)
    return ok(
      vim.deep_equal(a, b),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(b), vim.inspect(a))
    )
  end

  local schema = require("testing.ci.schema")
  local commit = require("testing.ci.commit")
  local MIN = 60 * 1000

  local function section(extra)
    return vim.tbl_extend("force", {
      profiles = { fast = { "stylua" }, browser = { "fast", "suite" } },
      default = "fast",
    }, extra or {})
  end

  -- the default is untouched: nothing set, 60 minutes
  eq(commit.TIMEOUT_MS, 60 * MIN, "default deadline stays 60 min")
  local plain = schema.resolve(section())
  ok(plain and plain.commit_timeouts_ms == nil, "no setting: no table")

  -- a setting
  local set, problems = schema.resolve(section({ commit_timeouts = { browser = "90m" } }))
  ok(set ~= nil, "a setting resolves: " .. vim.inspect(problems))
  eq(set.commit_timeouts_ms, { browser = 90 * MIN }, "the setting is read in ms")
  -- it changes no verdict, so not the hash
  eq(set.digest_input, plain.digest_input, "the deadline is not part of the pipeline hash")

  -- wrong entries
  local bad, why = schema.resolve(section({ commit_timeouts = { nope = "90m" } }))
  ok(bad == nil and why[1]:find("not a profile", 1, true), "an unknown profile is a problem")
  bad, why = schema.resolve(section({ commit_timeouts = { browser = "soon" } }))
  ok(bad == nil and why[1]:find("commit_timeouts.browser", 1, true), "a bad duration is a problem")
  bad, why = schema.resolve(section({ commit_timeouts = "90m" }))
  ok(bad == nil and why[1]:find("expected a table", 1, true), "a non-table is a problem")

  -- the deadline a run gets, read from the pipeline of a tree
  local tree = vim.fs.normalize(vim.fn.tempname()) .. "-commit-timeout"
  vim.fn.mkdir(tree, "p")
  local function write_config(ci)
    local f = assert(io.open(tree .. "/.testing.lua", "wb"))
    f:write("return { ci = " .. vim.inspect(ci) .. " }\n")
    f:close()
  end
  write_config(section({ commit_timeouts = { browser = "90m" } }))
  eq(
    commit.timeout_ms(tree, { "--profile=browser" }),
    90 * MIN,
    "the profile with a setting gets it"
  )
  eq(commit.timeout_ms(tree, { "--profile=fast" }), 60 * MIN, "another profile keeps the default")
  eq(commit.timeout_ms(tree, {}), 60 * MIN, "the default profile has none: the default deadline")
  write_config(section({ default = "browser", commit_timeouts = { browser = "75m" } }))
  eq(
    commit.timeout_ms(tree, {}),
    75 * MIN,
    "without --profile the pipeline's default profile counts"
  )
  write_config(section())
  eq(commit.timeout_ms(tree, { "--profile=browser" }), 60 * MIN, "no setting: the default deadline")

  -- the message names the deadline the run had
  local msg = commit.ended_why({ code = commit.EXIT_TIMEOUT }, false, "x.json", 90 * MIN)
  ok(
    msg and msg:find("ended after 90 min", 1, true),
    "the timeout message names 90 min: " .. tostring(msg)
  )
  msg = commit.ended_why({ code = commit.EXIT_TIMEOUT }, false, "x.json")
  ok(msg and msg:find("ended after 60 min", 1, true), "without a setting it names 60 min")

  vim.fn.delete(tree, "rf")
end
