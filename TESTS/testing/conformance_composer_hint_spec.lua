-- TESTS/testing/conformance_composer_hint_spec.lua -- the `hint` of a composer route (lib.nvim: a route that drops
-- surplus words silently) reaches K5 as an info finding of rule DROP-01 and changes no status and no verdict. The
-- real child editor gets `composer.check_all` replaced, so the case does not depend on the lib.nvim version; a
-- second case uses a real route and expects whatever that lib.nvim says.

return function(H)
  local ok = H.ok
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/conformance/support.lua")
  local conformance = require("testing.conformance")

  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end

  ---The findings of K5 as `<level> <rule> <message>`.
  local function findings(report)
    return vim.tbl_map(function(f)
      return ("%s %s %s"):format(f.level, f.rule, f.message)
    end, S.check(report, "K5").findings)
  end

  S.run(function()
    -- ── K5 alone, over given session data ────────────────────────────────────────────────────────────
    local repo = S.new_repo()
    local function k5(composer)
      return conformance.run(repo, {
        only = { "K5" },
        probe = function(name)
          if name ~= "main" then
            return nil, "not faked: " .. name
          end
          return {
            plugin = "goodp",
            load = { ok = true, has_setup = true },
            facts1 = { keymaps = {}, commands = {}, globals = {}, leader = "\\" },
            audit = { lib = true, composer = vim.deepcopy(composer) },
            plugin_files = {},
          },
            nil
        end,
      })
    end

    local report = k5({
      { verb = "Fx", path = "delete", ok = true, hint = "says 'delete': dropped" },
      { verb = "FxSave", path = "", ok = true, hint = "says 'save': dropped" },
      { verb = "Fx", path = "show", ok = true },
    })
    eq(findings(report), {
      "info DROP-01 :Fx delete: says 'delete': dropped",
      "info DROP-01 :FxSave: says 'save': dropped",
    }, "a passing route with a hint is an info")
    eq(S.check(report, "K5").status, "pass", "an info does not change the status")
    eq(report.verdict, "pass", "nor the verdict")
    eq(report.summary.findings.info, 2, "both are counted as info")

    report = k5({ { verb = "Fx", path = "delete", ok = false, err = "gone", hint = "takes !" } })
    eq(findings(report), {
      "info DROP-01 :Fx delete: takes !",
      "error REL-22 :Fx delete fails its pre-flight check: gone",
    }, "a failing route keeps its error and has the hint too")
    eq(S.check(report, "K5").status, "fail", "the error decides")

    -- ── the child editor hands the hint over ─────────────────────────────────────────────────────────
    local stub = S.new_repo()
    S.write(
      stub .. "/plugin/stub.lua",
      table.concat({
        'local composer = require("lib.nvim.bindings.usercmd.composer")',
        "composer.check_all = function()",
        '  return { Stubbed = { { path = { "set", "delete" }, ok = true, hint = "stub hint" } } }',
        "end",
        "",
      }, "\n")
    )
    report = conformance.run(stub, { only = { "K5" } })
    eq(
      findings(report),
      { "info DROP-01 :Stubbed set delete: stub hint" },
      "probe: hint taken over"
    )
    eq(report.verdict, "pass", "probe: the verdict stays")

    -- ── a real route, with the lib.nvim of this run ──────────────────────────────────────────────────
    local real = S.new_repo()
    S.write(
      real .. "/plugin/verb.lua",
      table.concat({
        'require("lib.nvim.bindings.usercmd.composer").verb("GoodpDrop", {',
        '  routes = { { path = { "delete" }, args = { { name = "a" } }, run = function() end } },',
        "})",
        "",
      }, "\n")
    )
    report = conformance.run(real, { only = { "K5" } })
    -- an older lib.nvim knows no hint: no finding then
    local lib_hints = require("lib.nvim.bindings.usercmd.composer").hints ~= nil
    local hinted = S.finding(report, "K5", ":GoodpDrop delete: ")
    eq(hinted ~= nil, lib_hints, "real route: " .. S.messages(report, "K5"))
    eq(S.check(report, "K5").status, "pass", "real route: the status stays")
  end)
end
