-- TESTS/testing/dialect_check_words_spec.lua -- the check words every fixed shim (a, b, c) offers alike, with the
-- meaning the fleet's own harnesses give them: falsy, contains (plain), excludes (plain; a haystack that is no
-- string holds), match (a Lua pattern), eq_list (same length, elements `==`, shallow). They are the kernel's own
-- checks, so a failed one is recorded at the spec's line and the spec goes on.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local assert_mod = require("testing.core.assert")

  ---Run `body(shim)` in a case of its own; the failed checks by message, the passed ones counted.
  ---@param name string
  ---@param body fun(shim: table)
  ---@return table<string, string> failed msg -> the expected/actual text
  ---@return integer passed
  local function run(name, body)
    local a = assert_mod.new()
    a.begin_case({ file = "x", name = name })
    body(require("testing.dialect.harness_" .. name:sub(1, 1)).new(a))
    local case = a.end_case()
    local failed, passed = {}, 0
    for _, e in ipairs(case.assertions) do
      if e.ok then
        passed = passed + 1
      else
        failed[e.msg] = tostring(e.expected) .. " | " .. tostring(e.actual)
      end
    end
    return failed, passed
  end

  for _, d in ipairs({ "a", "b", "c" }) do
    local failed, passed = run(d, function(S)
      S.falsy(nil, "falsy holds")
      S.falsy(1, "falsy fails")
      S.contains("abc", "b", "contains holds")
      S.contains("abc", "%a", "contains is plain")
      S.excludes("abc", "z", "excludes holds")
      S.excludes("abc", "b", "excludes fails")
      S.excludes(nil, "b", "excludes holds for a haystack that is no string")
      S.excludes("a.c", ".", "excludes is plain")
      S.match("abc", "^a%a", "match holds")
      S.match("abc", "^b", "match fails")
      S.eq_list({ 1, "x" }, { 1, "x" }, "eq_list holds")
      S.eq_list({ 1 }, { 1, 2 }, "eq_list length")
      S.eq_list({ 1, 3 }, { 1, 2 }, "eq_list element")
      S.eq_list({ {} }, { {} }, "eq_list is shallow")
      S.eq_list("x", {}, "eq_list needs a list")
    end)
    eq(passed, 6, d .. ": the checks that hold")
    local names = vim.tbl_keys(failed)
    table.sort(names)
    eq(names, {
      "contains is plain",
      "eq_list element",
      "eq_list is shallow",
      "eq_list length",
      "eq_list needs a list",
      "excludes fails",
      "excludes is plain",
      "falsy fails",
      "match fails",
    }, d .. ": the checks that fail, recorded, and the spec went on")
    has(failed["eq_list length"] or "", "2 element(s)", d .. ": the length in the message")
    has(failed["eq_list element"] or "", "[2] = 2", d .. ": the index in the message")
  end

  -- the shims hand out the kernel's own checks: a failed one is recorded at the spec's line
  local a = assert_mod.new()
  a.begin_case({ file = "x", name = "line" })
  local S = require("testing.dialect.harness_b").new(a)
  local line = debug.getinfo(1, "l").currentline + 1
  S.excludes("abc", "a", "at the spec's line")
  local case = a.end_case()
  eq(case.assertions[1] and case.assertions[1].line, line)
  ok(
    case.assertions[1]
      and vim.fs.normalize(case.assertions[1].file):find("dialect_check_words_spec", 1, true),
    "the spec's file"
  )
end
