-- TESTS/testing/kit_notifications_spec.lua -- `kit.notifications()` (B3): the messages of `vim.notify` in a list until
-- the case (or the kit.scope) ends, also when it raised; `has`, `texts`, `clear`; the list stays a plain list.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/child_support.lua")
  local assert_mod = require("testing.core.assert")
  local kit = require("testing.kit")
  local WARN, INFO = vim.log.levels.WARN, vim.log.levels.INFO

  local notify = vim.notify

  -- ── the list ──
  kit.scope(function()
    local got = kit.notifications()
    ok(vim.notify ~= notify, "vim.notify is replaced")
    vim.notify("width must be a number", WARN)
    vim.notify("saved 3 files", INFO, { title = "x" })
    vim.notify("plain")
    eq(#got, 3)
    eq(got[2], { msg = "saved 3 files", level = INFO, opts = { title = "x" } }, "msg, level, opts")
    eq(got[3].level, nil, "no level given: nil")
    ok(got:has("must be a number"), "has: a plain part of the text")
    ok(got:has("must be a number", WARN), "has: at the level")
    ok(got:has("must be a number", "warn"), "has: a level by name")
    ok(not got:has("must be a number", INFO), "has: not at another level")
    ok(not got:has("(%d+)"), "has: plain, not a pattern")
    eq(got:texts(), { "width must be a number", "saved 3 files", "plain" })
    eq(got, {
      { msg = "width must be a number", level = WARN },
      { msg = "saved 3 files", level = INFO, opts = { title = "x" } },
      { msg = "plain" },
    }, "a plain list to compare (the methods are not entries)")
    got:clear()
    eq(#got, 0, "clear")
    vim.notify("after clear")
    eq(got:texts(), { "after clear" }, "the same list goes on")
    ok(not pcall(got.has, got, "x", "LOUD"), "an unknown level name is an error")

    -- a capture inside a capture: the inner one gets the messages until its scope ends
    local inner_seen
    kit.scope(function()
      local inner = kit.notifications()
      vim.notify("inner")
      inner_seen = inner:texts()
    end)
    vim.notify("outer again")
    eq(inner_seen, { "inner" })
    eq(got:texts(), { "after clear", "outer again" }, "the outer one again after the inner scope")
  end)
  ok(vim.notify == notify, "the scope ended: vim.notify is back")

  -- ── also after an error, and on the case of the runner ──
  ok(not pcall(kit.scope, function()
    kit.notifications()
    error("the case raises")
  end))
  ok(vim.notify == notify, "back after an error")

  local a = assert_mod.new({ kit = true })
  a.begin_case({ file = "x", name = "notifications" })
  local in_case = kit.notifications()
  vim.notify("in the case")
  a.end_case()
  ok(vim.notify == notify, "the case ended: vim.notify is back")
  eq(in_case:texts(), { "in the case" }, "the list keeps what it got")

  -- ── through the runner: a case that raises does not leave the capture behind ──
  local root = S.new_root()
  local spec = table.concat({
    'local kit = require("testing.kit")',
    "local real = vim.notify",
    'describe("notifications", function()',
    '  it("raises while capturing", function()',
    "    kit.notifications()",
    '    error("boom")',
    "  end)",
    '  it("sees vim.notify back", function()',
    "    assert.are.equal(real, vim.notify)",
    "  end)",
    "end)",
  }, "\n")
  local files = S.project(root, { ["TESTS/n_spec.lua"] = spec }, { "TESTS/n_spec.lua" }, "busted")
  local report = require("testing.run.inproc").run({ root = root, files = files })
  local statuses = {}
  for _, c in ipairs(report.result.cases) do
    statuses[#statuses + 1] = c.name .. ":" .. c.status
  end
  eq(statuses, { "raises while capturing:error", "sees vim.notify back:pass" })

  -- ── without a runner and without a scope: refused, vim.notify untouched ──
  local script = root .. "/standalone.lua"
  S.write(
    script,
    table.concat({
      ("local repo = %q"):format(S.repo),
      'package.path = repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;" .. package.path',
      'local kit = require("testing.kit")',
      "local real = vim.notify",
      "local ok1, e1 = pcall(kit.notifications)",
      "io.write(tostring(ok1), '|', tostring(e1):find('notifications needs a case', 1, true) and 'said' or tostring(e1),",
      "  '|', tostring(vim.notify == real), '\\n')",
    }, "\n")
  )
  local res = vim
    .system(
      { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", script },
      { text = true }
    )
    :wait()
  has(((res.stdout or "") .. (res.stderr or "")):gsub("\r", ""), "false|said|true\n")

  S.cleanup()
end
