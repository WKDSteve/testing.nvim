-- TESTS/testing/ci_sheets_preset_spec.lua -- the preset `sheets` of the `ci` section: `testing sheets run` in the
-- `testing ci` process, on the pipeline's root unless `args` names roots of its own. A green sheet makes the step
-- green, a red one red; `args` selects (`--sheet <id>`, `--list <file>` is a run, `--dry-run` is not).

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local cli = require("testing.cli")
  local presets = require("testing.ci.presets")
  local schema = require("testing.ci.schema")

  local p = assert(presets.get("sheets"))
  eq({ p.inprocess, p.args }, { "sheets", { "--all" } }, "the preset runs every sheet by default")
  local step =
    presets.step("sheets", p, { args = { "--sheet", "p.green", "--strict" }, timeout_ms = 1 })
  eq(step.argv, { "--sheet", "p.green", "--strict" }, "args replaces the default")

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-ci-sheets"
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  -- sheets of a child editor (`rpc`): a value set, then checked
  local GREEN = 'return { id = "p.green", title = "G", engine = "rpc", steps = { { lua = "vim.g.v = 1" }, '
    .. '{ expect = "vim.g.v == 1", note = "set" } } }\n'
  local RED = 'return { id = "p.red", title = "R", engine = "rpc", steps = { { lua = "vim.g.v = 1" }, '
    .. '{ expect = "vim.g.v == 2", note = "wrong on purpose" } } }\n'
  ---A repository with these sheets and a `ci` section of one step.
  local function project(root, sheets, ci_step)
    vim.fn.delete(root, "rf")
    for name, text in pairs(sheets) do
      write(root .. "/TESTS/sheets/" .. name .. ".sheet.lua", text)
    end
    write(root .. "/TESTS/minimal_init.lua", "vim.o.swapfile = false\n")
    write(
      root .. "/.testing.lua",
      "return { plugin = 'p', ci = { profiles = { browser = { 'sheets' } }, "
        .. "default = 'browser', steps = { sheets = "
        .. ci_step
        .. " } } }\n"
    )
  end
  local function run(root)
    local out = {}
    local function sink(s)
      out[#out + 1] = s
    end
    local code = cli.main({ "ci", "--root=" .. root, "--json=" .. root .. "/ci.json" }, {
      out = sink,
      err = sink,
      state_dir = root .. "/state",
      cache_dir = root .. "/cache",
      color = false,
    })
    local f = io.open(root .. "/ci.json", "rb")
    local d = f and vim.json.decode(f:read("*a")) or {}
    if f then
      f:close()
    end
    local s = (d.steps or {})[1] or {}
    return code, s, table.concat(out, "\n")
  end

  local root = base .. "/app"
  project(root, { green = GREEN }, "{ preset = 'sheets' }")
  local code, s, out = run(root)
  eq(
    { code, s.name, s.state },
    { 0, "sheets", "green" },
    "a green sheet: the step is green: " .. out
  )

  project(root, { green = GREEN, red = RED }, "{ preset = 'sheets' }")
  code, s, out = run(root)
  eq({ code, s.state }, { 1, "red" }, "a red sheet makes the step red: " .. out)

  project(
    root,
    { green = GREEN, red = RED },
    "{ preset = 'sheets', args = { '--sheet', 'p.green' } }"
  )
  code, s, out = run(root)
  eq({ code, s.state }, { 0, "green" }, "args selects the green one: " .. out)

  -- roots of its own: the pipeline's root (red here) is not added
  local other = base .. "/other"
  write(other .. "/TESTS/sheets/green.sheet.lua", GREEN)
  write(other .. "/TESTS/minimal_init.lua", "vim.o.swapfile = false\n")
  write(other .. "/.testing.lua", "return { plugin = 'q' }\n")
  project(
    root,
    { red = RED },
    ("{ preset = 'sheets', args = { '--all', '--root', %q } }"):format(other)
  )
  code, s, out = run(root)
  eq({ code, s.state }, { 0, "green" }, "a step with --root runs only its roots: " .. out)

  -- the schema: `--list <file>` runs sheets, `--dry-run` does not
  local function problems(args)
    local _, errs = schema.resolve({
      profiles = { b = { "s" } },
      steps = { s = { preset = "sheets", args = args } },
    })
    return table.concat(errs or {}, "\n")
  end
  eq(problems({ "--list", "x.list.json" }), "", "--list is a run of the sheets it lists")
  ok(problems({ "--dry-run" }):find("runs no sheets", 1, true) ~= nil, "--dry-run is refused")
  ok(
    problems({ "--help" }):find("runs no sheets", 1, true) ~= nil,
    "--help is refused: " .. problems({ "--help" })
  )

  vim.fn.delete(base, "rf")
end
