-- TESTS/sheets/tests-view-ci-live.sheet.lua -- `:Testing ci` for real, with the view `tests` open in the own tree of
-- filetree.nvim: the steps wait, run and end in the tree while the child goes, the findings of the red step stand below
-- it, <CR> on one opens its file at its line, and `r` on the red step runs that step alone, green this time. The steps
-- are small Neovim scripts of the fixture that wait for a file, so the sheet sees each state; each start is written to a
-- log, which proves what ran. The signs and the look of the tree are `testing.tests-view-pipeline` (played events).
-- filetree.nvim and ui.nvim come from .deps/ (CI: ci.workflow.checkouts in .testing.lua) or beside this repository;
-- without them the sheet is a reported skip (n/a) on a developer's machine and red on CI.

return {
  id = "testing.tests-view-ci-live",
  feature = "testing.tree",
  title = "The view tests follows a real :Testing ci; <CR> opens a finding, r runs only the red step again",
  task = "testing.nvim/abnahme-tests-view-and-file-completion",
  engine = "rpc",
  sizes = { { rows = 30, cols = 120 } },
  requires = {
    {
      lua = [[(function()
        for _, name in ipairs({ "ui.nvim", "filetree.nvim" }) do
          local found = require("testing.deps").resolve(name, vim.fn.getcwd())
          if not (found and found.dir) then
            return false
          end
          vim.opt.rtp:append(found.dir)
        end
        return true
      end)()]],
      reason = "filetree.nvim or ui.nvim is not beside this repository",
    },
  },
  steps = {
    {
      note = "a fixture project whose pipeline has the steps one (green), two (red until it is fixed) and three (never reached)",
      lua = [==[
        local root = vim.fs.normalize(vim.fn.tempname()) .. "-tree-ci"
        vim.fn.mkdir(root .. "/TESTS", "p")
        vim.fn.mkdir(root .. "/lua", "p")
        vim.fn.writefile({ "local x = 1", "local unused = 2", "return x" }, root .. "/lua/x.lua")
        vim.fn.writefile({ 'it("works", function() end)' }, root .. "/TESTS/demo_spec.lua")
        vim.fn.writefile({ "# demo" }, root .. "/README.md")
        -- a step: it logs its start, waits until the sheet lets it end, and `two` is red while the file `broken` is there
        vim.fn.writefile({
          "local name = arg[1]",
          "local log = assert(io.open('ran.log', 'a'))",
          "log:write(name .. '\\n')",
          "log:close()",
          "if not vim.wait(120000, function() return vim.uv.fs_stat('go-' .. name) ~= nil end, 20) then os.exit(3) end",
          "if name == 'two' and vim.uv.fs_stat('broken') then",
          -- the failed list of a test runner a step without an error format is read with (testing.ci.runners)
          "  io.stdout:write('  1 failed\\n    lua/x.lua:2:7 \u{203A} unused variable unused\\n')",
          "  os.exit(1)",
          "end",
        }, root .. "/step.lua")
        vim.fn.writefile({ "" }, root .. "/broken")
        local function step(name)
          local argv = { vim.v.progpath, "-n", "-i", "NONE", "-u", "NONE", "-l", "step.lua", name }
          return ("%s = { run = { %s } },"):format(
            name,
            table.concat(vim.tbl_map(function(a)
              return ("%q"):format(a)
            end, argv), ", ")
          )
        end
        vim.fn.writefile({
          "return { ci = { default = 'full', profiles = { full = { 'one', 'two', 'three' } }, steps = {",
          step("one"),
          step("two"),
          step("three"),
          "} } }",
        }, root .. "/.testing.lua")
        vim.env.TESTING_TRUST = "1"
        -- the pipeline would lower itself (see testing.ci-editor-live)
        vim.env.TESTING_PRIORITY = "normal"
        vim.cmd.cd(vim.fn.fnameescape(root))
        vim.cmd.edit("README.md")
        vim.opt.shortmess:append("I")
        vim.g.have_nerd_font = false
        _G.sheet_root = root
        _G.notes = {}
        vim.notify = function(msg)
          table.insert(_G.notes, tostring(msg))
        end
        ---Let the step `name` end.
        function _G.go(name)
          vim.fn.writefile({ "" }, _G.sheet_root .. "/go-" .. name)
        end
        ---The steps that were started so far, in order.
        function _G.ran()
          local path = _G.sheet_root .. "/ran.log"
          return vim.uv.fs_stat(path) and table.concat(vim.fn.readfile(path), " ") or ""
        end

        ---The rows of the tree window as the screen shows them: the signs and the columns at the right are drawn
        ---by the tree, they are not text of its buffer.
        function _G.tree_lines()
          vim.cmd.redraw()
          local win = _G.tree.get_winid()
          local pos, out = vim.fn.win_screenpos(win), {}
          for r = pos[1], pos[1] + vim.api.nvim_win_get_height(win) do
            local cells = {}
            for c = pos[2], pos[2] + vim.api.nvim_win_get_width(win) - 1 do
              cells[#cells + 1] = vim.fn.screenstring(r, c)
            end
            out[#out + 1] = table.concat(cells)
          end
          return out
        end
        ---The line of the tree that holds `text` (plain), or nil.
        function _G.line_of(text)
          for i, line in ipairs(_G.tree_lines()) do
            if line:find(text, 1, true) then
              return i, line
            end
          end
          return nil
        end
        ---Whether the line that holds `text` also holds `also` (plain): a step and its sign or its column.
        function _G.shows(text, also)
          local _, line = _G.line_of(text)
          return line ~= nil and line:find(also, 1, true) ~= nil
        end
        require("filetree").setup({ adapter = "native", deps_popup = false, native = { width = 60 } })
        _G.tree = require("filetree").adapter()
        assert(require("testing.integrations.tree").register({}))
      ]==],
    },
    { keys = ":Filetree source tests<CR>", note = "the tree, on the view tests" },
    {
      wait = [[_G.tree.is_open() and _G.line_of("demo_spec.lua") ~= nil and _G.line_of("Pipeline") == nil]],
      timeout = 10000,
      note = "the spec file is listed; no pipeline ran yet",
    },
    { keys = ":Testing ci<CR>", note = "start the pipeline" },
    {
      wait = [[_G.shows(" one", "●") and _G.shows(" two", "◌") and _G.shows(" three", "◌")]],
      timeout = 30000,
      note = "one runs, two and three wait",
    },
    { lua = [[_G.go("one")]] },
    {
      wait = [[_G.shows(" one", "✓") and _G.shows(" two", "●") and _G.shows(" three", "◌")]],
      timeout = 30000,
      note = "one is green, two runs, three waits",
    },
    { lua = [[_G.go("two")]] },
    {
      wait = [[_G.shows(" two", "✗") and _G.shows(" three", "○") and _G.line_of("unused variable unused") ~= nil]],
      timeout = 30000,
      note = "two is red and ends the run: three did not run, the finding stands below two",
    },
    { expect = [[_G.ran() == "one two"]], note = "each step ran once, three never" },
    {
      lua = [[vim.cmd("cclose")
        for _, w in ipairs(vim.api.nvim_list_wins()) do
          if vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "testing-ci" then vim.api.nvim_win_close(w, true) end
        end
        vim.api.nvim_set_current_win(_G.tree.get_winid())
        assert(vim.fn.search("unused variable unused", "w") > 0, "no finding in the tree")]],
      note = "into the tree, on the finding",
    },
    { keys = "<CR>", note = "<CR> on the finding" },
    {
      wait = [[vim.fs.normalize(vim.api.nvim_buf_get_name(0)):find("/lua/x.lua", 1, true) ~= nil and vim.fn.line(".") == 2]],
      timeout = 5000,
      note = "its file is open, the cursor on its line",
    },
    {
      lua = [[assert(vim.uv.fs_unlink(_G.sheet_root .. "/broken"))]],
      note = "the fault is fixed",
    },
    { keys = ":Filetree source tests<CR>", note = "the tree again: opening the file closed it" },
    {
      wait = [[_G.tree.is_open() and _G.shows(" two", "✗")]],
      timeout = 10000,
      note = "the view comes back with the last run",
    },
    {
      lua = [[vim.api.nvim_set_current_win(_G.tree.get_winid())
        assert(vim.fn.search(" two", "w") > 0, "no step two in the tree")]],
      note = "the cursor on the red step",
    },
    { keys = "r", note = "r: run this step again" },
    {
      wait = [[_G.shows(" two", "✓") and _G.line_of("unused variable unused") == nil and _G.shows("Pipeline", "✓")]],
      timeout = 60000,
      note = "it is green now, and the pipeline with it",
    },
    { expect = [[_G.ran() == "one two two"]], note = "only two ran again" },
  },
}
