-- TESTS/sheets/menu-live.sheet.lua -- the rows of testing.nvim in ui.nvim's real context menu: `setup()` registers
-- `testing.integrations.menu`, and the menu ui.nvim composes for a spec buffer has the fly-out "Testing" with "Run
-- the test here", "Test this file" and "Show the last result"; the last one opens the hover float of `:Testing hover`
-- (nothing ran yet: "not run yet"). A source file of the project has no such fly-out, nor a spec buffer after
-- `setup({ integrations = { ui_menu = false } })`. That the rows run `:Testing nearest` and `:Testing file` is
-- menu_spec's; a real run from them is what those commands' own sheets show.
-- ui.nvim comes from .deps/ (CI: ci.workflow.checkouts in .testing.lua) or beside this repository; without it the
-- sheet is a reported skip (n/a) on a developer's machine and red on CI.
return {
  id = "testing.menu-live",
  feature = "testing.menu",
  title = "ui.nvim's context menu has the testing rows in a spec buffer, and only there",
  task = "testing.nvim/kontextmenue-beitrag-fuer-testing-nvim",
  engine = "rpc",
  sizes = { { rows = 24, cols = 100 } },
  requires = {
    {
      lua = [[(function()
        local found = require("testing.deps").resolve("ui.nvim", vim.fn.getcwd())
        if not (found and found.dir) then
          return false
        end
        vim.opt.rtp:append(found.dir)
        return true
      end)()]],
      reason = "ui.nvim is not beside this repository",
    },
  },
  steps = {
    {
      note = "a fixture project with a spec file and a source file; ui.nvim's menu on, testing.nvim set up",
      lua = [==[
        local root = vim.fs.normalize(vim.fn.tempname()) .. "-menu-sheet"
        vim.fn.mkdir(root .. "/TESTS", "p")
        vim.fn.mkdir(root .. "/lua", "p")
        vim.fn.writefile({ "local x = 1", "return {}" }, root .. "/lua/x.lua")
        vim.fn.writefile({ 'it("works", function() end)' }, root .. "/TESTS/demo_spec.lua")
        vim.env.TESTING_TRUST = "1"
        vim.cmd.cd(vim.fn.fnameescape(root))
        vim.notify = function() end
        require("ui.menu").setup({})
        require("testing").setup({})
        ---The rows of the fly-out "Testing" in the menu ui.nvim composes for the current buffer, or nil.
        function _G.testing_rows()
          for _, item in ipairs(require("ui.menu").items(0, false)) do
            if item.name == "Testing" and type(item.items) == "table" then
              return vim.tbl_map(function(it)
                return it.name
              end, item.items), item.items
            end
          end
          return nil
        end
        function _G.floats()
          local n = 0
          for _, w in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_get_config(w).relative ~= "" then
              n = n + 1
            end
          end
          return n
        end
      ]==],
    },
    { keys = ":edit TESTS/demo_spec.lua<CR>", note = "the spec file" },
    {
      expect = [[vim.deep_equal(_G.testing_rows(), { "Run the test here", "Test this file", "Show the last result" })]],
      note = "the fly-out Testing with its three rows",
    },
    {
      lua = [[local _, items = _G.testing_rows(); items[3].cmd()]],
      note = "Show the last result, as the menu runs it",
    },
    {
      wait = [[_G.floats() > 0]],
      timeout = 5000,
      note = "the hover float of :Testing hover is open",
    },
    {
      lua = [[for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(w).relative ~= "" then vim.api.nvim_win_close(w, true) end
      end]],
    },
    { keys = ":edit lua/x.lua<CR>", note = "a source file of the project" },
    { expect = [[_G.testing_rows() == nil]], note = "no fly-out Testing there" },
    { keys = ":edit TESTS/demo_spec.lua<CR>", note = "back in the spec" },
    {
      lua = [[require("testing").setup({ integrations = { ui_menu = false } })]],
      note = "switched off",
    },
    {
      expect = [[_G.testing_rows() == nil]],
      note = "ui_menu = false: no fly-out in the spec buffer either",
    },
  },
}
