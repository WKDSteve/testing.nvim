-- TESTS/testing/go_start_spec.lua -- the light `ci` commands start `gh` without Go's asynchronous preemption on
-- Windows (testing.go_start): only there, only for them, and a GODEBUG of the user is kept.

return function(H)
  local ok = H.ok
  local function eq(a, b, msg)
    return ok(
      vim.deep_equal(a, b),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(b), vim.inspect(a))
    )
  end
  local go_start = require("testing.go_start")

  for _, sub in ipairs({ "land", "remote", "hook", "release", "trust", "runner-guard" }) do
    eq(go_start.decide({ "ci", sub }, nil, true), "asyncpreemptoff=1", "windows: ci " .. sub)
  end
  eq(go_start.decide({ "ci", "land" }, nil, false), nil, "not outside Windows")
  -- a suite keeps the environment its user gave it
  for _, args in ipairs({
    {},
    { "ci" },
    { "ci", "commit", "HEAD" },
    { "ci", "--snapshot" },
    { "stats" },
  }) do
    eq(go_start.decide(args, nil, true), nil, "left alone: " .. table.concat(args, " "))
  end

  eq(go_start.decide({ "ci", "land" }, "", true), "asyncpreemptoff=1", "an empty GODEBUG")
  eq(
    go_start.decide({ "ci", "land" }, "gctrace=1", true),
    "gctrace=1,asyncpreemptoff=1",
    "another setting stays"
  )
  eq(
    go_start.decide({ "ci", "land" }, "gctrace=1,asyncpreemptoff=0", true),
    nil,
    "the user's own value decides"
  )

  local put = {}
  local function set(name, value)
    put[#put + 1] = { name, value }
  end
  local function lookup(name)
    return name == "GODEBUG" and "gctrace=1" or nil
  end
  eq(go_start.apply({ "ci", "land" }, lookup, set, true), true, "apply sets it")
  eq(put, { { "GODEBUG", "gctrace=1,asyncpreemptoff=1" } }, "what apply sets")
  eq(go_start.apply({ "ci", "commit" }, lookup, set, true), false, "apply leaves a run alone")
  eq(#put, 1, "nothing set for a run")

  -- the entry arms it: without that line every `gh` starts as before
  local here = vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))
  local entry = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(here))) .. "/scripts/testing.lua"
  local text = require("lib.nvim.fs.read")(entry) or ""
  ok(text:find('require("testing.go_start").apply', 1, true) ~= nil, "scripts/testing.lua arms it")
end
