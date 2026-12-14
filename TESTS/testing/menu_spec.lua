-- TESTS/testing/menu_spec.lua -- `testing.integrations.menu`, the contribution to ui.nvim's context menu: in a spec
-- buffer three rows, each one of the existing commands (`:Testing nearest`, `file`, `hover`); nothing elsewhere, and
-- nothing where those commands refuse the file (`current_spec`: a project with its own `spec_pattern`, a sheet);
-- `integrations = { ui_menu = false }` keeps them out; `register()` hands the module to `ui.menu` once per session and
-- does nothing without ui.nvim. ui.nvim itself is a fake here: that it draws the fly-out is its own spec's business.

---@diagnostic disable: missing-fields, need-check-nil, assign-type-mismatch

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local menu = require("testing.integrations.menu")
  local config = require("testing.config")
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-menu"
  -- a project: `TESTS` makes `tmp` its root
  vim.fn.mkdir(tmp .. "/TESTS", "p")

  local function names(items)
    return vim.tbl_map(function(it)
      return it.name
    end, items)
  end

  ---A buffer named `name` (below the temp folder unless absolute), made current; returns it and a function that puts
  ---the old one back.
  local function open(name, buftype)
    local prev = vim.api.nvim_get_current_buf()
    local buf = vim.api.nvim_create_buf(true, false)
    local absolute = name:match("^%a:/") or name:sub(1, 1) == "/"
    vim.api.nvim_buf_set_name(buf, absolute and name or (tmp .. "/" .. name))
    if buftype then
      vim.bo[buf].buftype = buftype
    end
    vim.api.nvim_set_current_buf(buf)
    return buf,
      function()
        vim.api.nvim_set_current_buf(prev)
        vim.api.nvim_buf_delete(buf, { force = true })
      end
  end

  -- ── the rows ──────────────────────────────────────────────────────────
  do
    config.reset()
    local buf, close = open("TESTS/x_spec.lua")
    local items = menu.items(buf)
    eq(
      names(items),
      { "Run the test here", "Test this file", "Show the last result" },
      "three rows in a spec buffer"
    )
    eq(
      vim.tbl_map(function(it)
        return it.rtxt
      end, items),
      { ":Testing nearest", ":Testing file", ":Testing hover" },
      "each names its command"
    )
    -- each row runs its command and nothing else
    local ran = {}
    local real_cmd = vim.cmd
    vim.cmd = function(c)
      ran[#ran + 1] = c
    end
    local okc, err = pcall(function()
      for _, it in ipairs(items) do
        it.cmd()
      end
    end)
    vim.cmd = real_cmd
    ok(okc, "the rows run: " .. tostring(err))
    eq(ran, { "Testing nearest", "Testing file", "Testing hover" }, "the commands the rows run")
    local sub = menu.submenu()
    eq(sub and sub.name, "Testing", "the fly-out's default label")
    eq(sub and names(sub.items), names(items), "the fly-out holds the rows")
    eq(menu.submenu("  Tests").name, "  Tests", "the label ui.nvim passes")
    close()
  end

  -- ── no rows outside a spec buffer ─────────────────────────────────────
  do
    local buf, close = open("init.lua")
    eq(menu.items(buf), {}, "a Lua file that is no spec")
    eq(menu.submenu(), nil, "no fly-out there")
    close()
    -- where `:Testing file` refuses the file, the menu offers nothing either
    buf, close = open("TESTS/demo.sheet.lua")
    eq(menu.items(buf), {}, "a sheet (`:Testing file` takes *_spec.lua only)")
    close()
    vim.fn.writefile({ 'return { spec_pattern = { "_test%.lua$" } }' }, tmp .. "/.testing.lua")
    buf, close = open("TESTS/demo_test.lua")
    local usrcmds = require("testing.bindings.usrcmds")
    eq(
      select(3, usrcmds.current_spec()) ~= nil,
      true,
      "a project's own spec_pattern: :Testing file refuses it"
    )
    eq(menu.items(buf), {}, "and the menu offers nothing for it")
    close()
    -- once a run discovered it (`testing.discover.known`: the list of the last run), the command takes it and the
    -- menu follows: its rows are there
    local known = require("testing.discover.known")
    local real_of = known.of
    ---@diagnostic disable-next-line: duplicate-set-field
    known.of = function()
      return { "TESTS/demo_test.lua" }
    end
    buf, close = open("TESTS/demo_test.lua")
    local took = select(3, usrcmds.current_spec()) == nil
    local rows = #menu.items(buf)
    known.of = real_of
    close()
    eq(
      took,
      true,
      "a spec of the project's pattern the last run discovered: :Testing file takes it"
    )
    eq(rows, 3, "and the menu offers its rows")
    os.remove(tmp .. "/.testing.lua")
    local outside = vim.fs.normalize(vim.fn.tempname()) .. "-elsewhere"
    vim.fn.mkdir(outside, "p")
    buf, close = open(outside .. "/w_spec.lua")
    eq(menu.items(buf), {}, "a spec name outside any project below the cwd")
    close()
    vim.fn.delete(outside, "rf")
    buf, close = open("TESTS/y_spec.lua", "nofile")
    eq(menu.items(buf), {}, "a scratch buffer with a spec name")
    close()
    local scratch = vim.api.nvim_create_buf(false, true)
    eq(menu.items(scratch), {}, "a buffer without a name")
    vim.api.nvim_buf_delete(scratch, { force = true })
  end

  -- ── integrations.ui_menu ──────────────────────────────────────────────
  do
    ok(menu.enabled(), "on by default")
    eq(config.setup({ integrations = { ui_menu = false } }), {}, "ui_menu = false is accepted")
    ok(not menu.enabled(), "ui_menu = false: off")
    local _, close = open("TESTS/z_spec.lua")
    eq(menu.submenu(), nil, "off: no fly-out in a spec buffer either")
    close()
    local problems = config.setup({ integrations = { ui_menu = "no" } })
    eq(#problems, 1, "a value that is no boolean is reported")
    ok(menu.enabled(), "and the default stays")
    eq(#config.setup({ integrations = { other = true } }), 1, "an unknown key is reported")
    config.reset()
  end

  -- ── register ──────────────────────────────────────────────────────────
  do
    local saved_loaded, saved_preload = package.loaded["ui.menu"], package.preload["ui.menu"]
    -- without ui.nvim
    package.loaded["ui.menu"] = nil
    package.preload["ui.menu"] = function()
      error("module 'ui.menu' not found")
    end
    menu._reset()
    eq(menu.register(), false, "without ui.nvim nothing is registered")
    -- an older ui.nvim without register_contributor
    package.preload["ui.menu"] = nil
    package.loaded["ui.menu"] = {}
    eq(menu.register(), false, "an ui.menu that cannot register")
    -- with it
    local specs = {}
    package.loaded["ui.menu"] = {
      register_contributor = function(spec)
        specs[#specs + 1] = spec
      end,
    }
    eq(menu.register(), true, "registered")
    eq(menu.register(), false, "once per session")
    eq(
      specs,
      { { name = "testing", module = "testing.integrations.menu", ft = "lua" } },
      "the contributor"
    )
    -- setup() registers it
    menu._reset()
    specs = {}
    require("testing").setup({})
    eq(#specs, 1, "setup() registers the contributor")
    require("testing").setup({})
    eq(#specs, 1, "a second setup() adds no second one")
    config.reset()
    menu._reset()
    package.loaded["ui.menu"], package.preload["ui.menu"] = saved_loaded, saved_preload
  end

  vim.fn.delete(tmp, "rf")
end
