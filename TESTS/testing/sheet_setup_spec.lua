-- TESTS/testing/sheet_setup_spec.lua -- the `files` and `setup` of an rpc sheet: data an editor shows as a table instead
-- of a first `lua` step that sets the plugin up. Before step 1, in each size: the files in a fresh folder of the
-- child's sandbox (`vim.g.testing_files`), then `require(module).setup(opts)`. A mistake in them is a failure before
-- step 1; a sheet without them runs as before.
-- It starts child editors in the temp directory (a fixture project with one module).
-- @cache-allow spawn
return function(H)
  local eq, ok = H.eq, H.ok
  local sheet = require("testing.sheet")

  local function refused(tbl, needle, msg)
    local s, err = sheet.validate(tbl)
    ok(
      s == nil and tostring(err):find(needle, 1, true) ~= nil,
      msg .. " (got " .. tostring(err) .. ")"
    )
  end
  local function with(fields)
    local s = { id = "s", title = "T", steps = { { expect = "true" } } }
    for k, v in pairs(fields) do
      s[k] = v
    end
    return s
  end

  -- the shape, when the sheet loads
  ok(
    sheet.validate(with({ files = { ["a.txt"] = "x", ["d/"] = true, ["b/c.txt"] = { "1" } } })),
    "files load"
  )
  ok(
    sheet.validate(with({ setup = { module = "demo", opts = { n = 2, list = { "a" } } } })),
    "setup loads"
  )
  refused(with({ files = { ["../x"] = "x" } }), "files:", "a path out of the folder is refused")
  refused(with({ files = { ["a\\b"] = "x" } }), "/ only", "a backslash is refused")
  refused(with({ files = { ["/abs"] = "x" } }), "relative", "an absolute path is refused")
  refused(with({ files = { ["a.txt"] = 1 } }), "a string or a list of lines", "content is text")
  refused(with({ files = { ["d/"] = "x" } }), "takes true", "a folder takes true")
  refused(
    with({ setup = { module = "demo", extra = 1 } }),
    "unknown field extra",
    "setup: unknown field"
  )
  refused(with({ setup = { module = "1bad" } }), "setup.module", "setup: a module name")
  refused(
    with({ setup = { module = "demo", opts = { f = function() end } } }),
    "plain data",
    "setup: opts are data, no function"
  )
  refused(
    {
      id = "b",
      title = "T",
      engine = "browser",
      setup = { module = "demo" },
      steps = { { expect = "true" } },
    },
    "rpc sheet",
    "setup belongs to an rpc sheet"
  )

  -- a run: the module is set up and the files are there before the first step, in each size
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-sheet-setup"
  local function write(rel, text)
    local p = root .. "/" .. rel
    vim.fn.mkdir(vim.fs.dirname(p), "p")
    local f = assert(io.open(p, "wb"))
    f:write(text)
    f:close()
  end
  write("TESTS/minimal_init.lua", "vim.opt.rtp:prepend(vim.fn.getcwd())\n")
  write(
    "lua/demo/init.lua",
    "local M = {}\nfunction M.setup(opts)\n  vim.g.demo_opts = opts\n  vim.g.demo_calls = (vim.g.demo_calls or 0) + 1\nend\nreturn M\n"
  )
  local good = assert(sheet.validate({
    id = "set.up",
    title = "T",
    sizes = { { rows = 24, cols = 80 }, { rows = 12, cols = 40 } },
    setup = { module = "demo", opts = { n = 2 } },
    files = { ["a.txt"] = "hello", ["sub/b.txt"] = { "x", "y" }, ["empty/"] = true },
    steps = {
      {
        expect = "vim.g.demo_opts.n == 2 and vim.g.demo_calls == 1",
        note = "set up once, with the opts",
      },
      { expect = "vim.fn.readfile(vim.g.testing_files .. '/a.txt')[1] == 'hello'" },
      {
        expect = "table.concat(vim.fn.readfile(vim.g.testing_files .. '/sub/b.txt'), ',') == 'x,y'",
      },
      { expect = "vim.fn.isdirectory(vim.g.testing_files .. '/empty') == 1" },
      {
        expect = "not vim.startswith(vim.g.testing_files, vim.fn.getcwd():gsub('\\\\', '/'))",
        note = "not in the project",
      },
    },
  }))
  local res = sheet.run(good, { root = root, ci = false, update = false })
  eq(
    { res.status, res.failures },
    { "pass", {} },
    "files and setup are there before step 1, in both sizes"
  )

  local broken = vim.deepcopy(good)
  broken.setup = { module = "nope_not_there" }
  broken.sizes = { { rows = 24, cols = 80 } }
  local rb = sheet.run(broken, { root = root, ci = false, update = false })
  eq(rb.status, "fail", "a setup that raises fails the sheet")
  ok(
    (rb.failures[1] or ""):find("setup before step 1", 1, true) ~= nil,
    "... before step 1, and says so: " .. tostring(rb.failures[1])
  )

  local plain = assert(
    sheet.validate({
      id = "plain",
      title = "T",
      steps = { { expect = "vim.g.testing_files == nil" } },
    })
  )
  eq(
    sheet.run(plain, { root = root, ci = false, update = false }).status,
    "pass",
    "a sheet without them runs as before"
  )

  vim.fn.delete(root, "rf")
end
