-- TESTS/sheets/debug-missing.sheet.lua -- `:Testing debug` on a machine without its two helpers: it names the one that
-- is missing, first nvim-dap, then osv, starts no run and leaves the editor in the spec. The debugged run itself is
-- `testing.debug-attach` (with the real nvim-dap and osv).
return {
  id = "testing.debug-missing",
  feature = "testing.run",
  title = ":Testing debug says what is missing: nvim-dap, or osv",
  task = "testing.nvim/handlauf-testing-debug-haelt-mit-dap-nvim-im-echten-editor",
  engine = "rpc",
  sizes = { { rows = 24, cols = 100 } },
  files = {
    ["TESTS/x_spec.lua"] = { "return function(H)", "  H.ok(true, 'fine')", "end" },
  },
  steps = {
    {
      note = "the spec open; neither nvim-dap nor osv is there",
      lua = [==[
        _G.said = {}
        vim.notify = function(msg, level)
          _G.said[#_G.said + 1] = { tostring(msg), level }
        end
        ---Whether the only message so far is an error that holds `s` (plain).
        function _G.only(s)
          return #_G.said == 1 and _G.said[1][2] == vim.log.levels.ERROR and _G.said[1][1]:find(s, 1, true) ~= nil
        end
        _G.started = 0
        local debug = require("testing.bindings.debug")
        local system = debug.system
        debug.system = function(...)
          _G.started = _G.started + 1
          return system(...)
        end
        vim.env.TESTING_TRUST_ROOTS = vim.g.testing_files
        vim.cmd.edit(vim.fn.fnameescape(vim.fs.normalize(vim.g.testing_files .. "/TESTS/x_spec.lua")))
        assert(not pcall(require, "dap") and not pcall(require, "osv"), "a real nvim-dap or osv is on the runtimepath")
      ]==],
    },
    { keys = ":Testing debug<CR>", note = "without nvim-dap" },
    {
      wait = [[_G.only("needs nvim-dap (dap.nvim): it is not installed")]],
      timeout = 10000,
      note = "named",
    },
    {
      lua = [[_G.said = {}
        package.preload.dap = function() return { run = function() error("no attach expected") end } end]],
      note = "nvim-dap is there now, osv is not",
    },
    { keys = ":Testing debug<CR>", note = "without osv" },
    {
      wait = [[_G.only("needs osv (one-small-step-for-vimkind) on the runtimepath: it is not installed")]],
      timeout = 10000,
      note = "named",
    },
    { expect = [[_G.started == 0]], note = "no run was started" },
    {
      expect = [[vim.api.nvim_buf_get_name(0):find("x_spec.lua", 1, true) ~= nil]],
      note = "still in the spec",
    },
  },
}
