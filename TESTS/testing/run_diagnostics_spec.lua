-- TESTS/testing/run_diagnostics_spec.lua -- a run from the editor: the red cases as diagnostics at the failing
-- assertion (files the run touched set anew, the others kept, `diagnostics = false` sets nothing), and
-- `testing.health.last_run(plugin)`: the stored result reported into a health section (none, red, green, stale,
-- unknown plugin), found by directory or by name on the runtimepath.
---@diagnostic disable: duplicate-set-field, missing-fields, need-check-nil, assign-type-mismatch

-- The clock only stamps the recorded run and words its age; no assertion depends on the time of day.
-- @cache-allow time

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
      msg .. " (got " .. tostring(haystack):sub(1, 300) .. ")"
    )
  end

  local child = require("testing.bindings.child")
  local diagnostics = require("testing.bindings.diagnostics")
  local health = require("testing.health")
  local state = require("testing.state")
  local result = require("testing.core.result")
  local config = require("testing.config")

  local tmp = vim.fs.normalize(vim.fn.tempname())
  local root = tmp .. "/myplug.nvim"
  local function write(rel, lines)
    local path = root .. "/" .. rel
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    vim.fn.writefile(lines, path)
    return path
  end
  local spec_a = write("TESTS/a_spec.lua", { "1", "2", "3", "4", "5", "6", "7", "8", "9", "10" })
  local spec_b = write("TESTS/b_spec.lua", { "1", "2", "3" })
  local helper = write("TESTS/helper.lua", { "1", "2", "3", "4", "5" })

  ---An IR as the child writes it; `cases`: { file, name, status, line, assert_file?, assert_line? }.
  local function ir(cases)
    local res = result.new({ root = root, id = "2026-12-06T00:00:00Z-0001" })
    for _, c in ipairs(cases) do
      local case = result.new_case({ file = c[1], name = c[2], line = c[4] })
      case.status = c[3]
      case.duration_ms = 1
      if c[3] == "fail" then
        case.assertions = {
          { ok = true, kind = "ok", line = 1 },
          {
            ok = false,
            kind = "eq",
            msg = "values differ",
            file = c.assert_file,
            line = c.assert_line,
          },
        }
      end
      result.add_case(res, case)
    end
    return result.finalize(res)
  end
  local function write_ir(res)
    local path = tmp .. "/ir.json"
    vim.fn.writefile({ vim.json.encode(res) }, path)
    return path
  end

  -- ---------------------------------------------------------------- the verdict names the files

  local red = ir({
    { "TESTS/a_spec.lua", "first", "pass", 2 },
    { "TESTS/a_spec.lua", "second", "fail", 5, assert_line = 7 },
    { "TESTS/b_spec.lua", "third", "fail", 2, assert_file = "TESTS/helper.lua", assert_line = 4 },
  })
  local verdict = child.interpret("run", { code = 1 }, { root = root, json = write_ir(red) })
  eq(#verdict.items, 2, "two red cases, two quickfix items")
  eq(
    vim.tbl_map(vim.fs.normalize, verdict.files),
    { spec_a, spec_b },
    "the verdict names every file a case ran in, once"
  )

  -- ---------------------------------------------------------------- diagnostics

  local by_file = diagnostics.collect(verdict)
  eq(by_file[spec_a][1].lnum, 6, "the failing assertion's line (7), zero-based")
  eq(by_file[spec_a][1].severity, vim.diagnostic.severity.ERROR, "as an error")
  eq(by_file[spec_a][1].source, "testing", "from testing")
  eq(by_file[spec_b], {}, "a file whose failure points elsewhere is cleared")
  eq(by_file[helper][1].lnum, 3, "the failure sits in the helper the assertion was written in")

  local ns = diagnostics.ns()
  eq(vim.fn.bufnr(spec_b), -1, "spec b has no buffer before")
  eq(diagnostics.apply(verdict), 2, "the two files with red cases are set")
  eq(vim.fn.bufnr(spec_b), -1, "a file without red cases gets no buffer just to clear it")
  local function diags(file)
    return vim.diagnostic.get(vim.fn.bufadd(file), { namespace = ns })
  end
  eq(#diags(spec_a), 1, "spec a has its diagnostic")
  eq(#diags(helper), 1, "the helper has its diagnostic")
  ok(diags(spec_a)[1].message:find("second", 1, true), "the message names the case")

  -- a later run of spec a alone, green: a loses its diagnostic, the helper keeps the one of the earlier run
  local green_a = ir({ { "TESTS/a_spec.lua", "second", "pass", 5 } })
  local v2 = child.interpret("run", { code = 0 }, { root = root, json = write_ir(green_a) })
  eq(v2.level, "info", "the green run is info")
  diagnostics.apply(v2)
  eq(#diags(spec_a), 0, "a green file loses its diagnostics")
  eq(#diags(helper), 1, "a file the run did not touch keeps them")

  -- a line past the end of a loaded buffer goes to its last line
  vim.cmd.edit(vim.fn.fnameescape(spec_b))
  diagnostics.apply({
    level = "error",
    message = "x",
    items = { { filename = spec_b, lnum = 99, text = "[fail] far" } },
  })
  eq(diags(spec_b)[1].lnum, 2, "clamped to the last line of the loaded buffer")
  vim.cmd("bwipeout!")

  diagnostics.clear()
  eq(#diags(helper), 0, "clear removes them all")

  config.setup({ diagnostics = false })
  eq(diagnostics.apply(verdict), 0, "diagnostics = false sets nothing")
  eq(#diags(spec_a), 0, "and nothing is there")
  config.setup({ diagnostics = "yes" })
  eq(config.get().diagnostics, true, "a non-boolean falls back to the default")
  config.setup({})

  -- show() is the path every run from the editor takes
  local real_notify = vim.notify
  vim.notify = function() end
  child.show(verdict, "testing run")
  vim.notify = real_notify
  eq(#diags(spec_a), 1, "child.show sets the diagnostics")
  vim.cmd("silent! cclose")
  vim.fn.setqflist({}, "r")
  diagnostics.clear()

  -- ---------------------------------------------------------------- last_run

  local function reporter()
    local lines = {}
    local function add(level)
      return function(msg, advice)
        lines[#lines + 1] = level .. ": " .. msg
        if advice then
          lines[#lines + 1] = "  advice: "
            .. table.concat(type(advice) == "table" and advice or { advice }, " | ")
        end
      end
    end
    return {
      start = add("start"),
      ok = add("ok"),
      info = add("info"),
      warn = add("warn"),
      error = add("error"),
    },
      lines
  end
  local sdir = tmp .. "/state"

  local rep, lines = reporter()
  local last = health.last_run(root, { state_dir = sdir, health = rep })
  eq(last and last.run, nil, "no run recorded: no run id")
  has(lines[1], "info: last test run: none recorded", "and an info, not a warning")

  local ran = { ["TESTS/a_spec.lua"] = true, ["TESTS/b_spec.lua"] = true }
  ok(
    state.record(
      root,
      red,
      { ran_files = ran, known_files = ran, time = 1000 },
      { state_dir = sdir }
    ),
    "recorded"
  )
  rep, lines = reporter()
  last = health.last_run(root, { state_dir = sdir, health = rep, now = 1000 + 7200 })
  eq(last.failed, 2, "two red cases")
  eq(last.cases, 3, "of three")
  has(
    lines[1],
    "warn: last test run (2 h ago): 2 of 3 cases failed",
    "red is a warning with its age"
  )
  has(lines[2], ":Testing failed " .. root, "with the command that runs them again")

  ok(
    state.record(
      root,
      ir({
        { "TESTS/a_spec.lua", "first", "pass", 2 },
        { "TESTS/b_spec.lua", "third", "pass", 2 },
      }),
      { ran_files = ran, known_files = ran, time = 2000 },
      { state_dir = sdir }
    ),
    "recorded green"
  )
  rep, lines = reporter()
  last = health.last_run(root, { state_dir = sdir, health = rep, now = 2000 })
  eq(last.failed, 0, "green")
  has(lines[1], "ok: last test run", "green is ok")
  eq(#lines, 1, "and nothing more while no spec changed")

  vim.fn.writefile({ "changed", "since" }, spec_b)
  rep, lines = reporter()
  health.last_run(root, { state_dir = sdir, health = rep, now = 2000 })
  has(lines[2], "info: 1 spec file(s) changed", "a changed spec is an info")

  -- by name on the runtimepath: the directory `myplug.nvim` answers to `myplug`
  vim.opt.runtimepath:append(root)
  eq(health.plugin_root("myplug"), root, "a name finds <name>.nvim on the runtimepath")
  eq(health.plugin_root("myplug.nvim"), root, "and the full name")
  vim.opt.runtimepath:remove(root)
  rep, lines = reporter()
  local none, why = health.last_run("no-such-plugin-xyz", { state_dir = sdir, health = rep })
  eq(none, nil, "an unknown plugin has no result")
  has(why, "neither a directory nor on the runtimepath", "and says why")
  has(lines[1], "info: last test run:", "as an info")

  vim.fn.delete(tmp, "rf")
end
