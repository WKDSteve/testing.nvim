-- TESTS/sheets/run-file-completion-pattern.sheet.lua -- `:Testing run --file=<Tab>` in a project whose specs are not
-- named `*_spec.lua` (its own `spec_pattern`, like filetree.nvim's TESTS/units.lua): before the first run the editor
-- cannot know them and offers nothing; after one `:Testing run` the offer is what that run discovered, readable at 80
-- columns, and what is taken is what runs. A project with the usual names is `testing.run-file-completion`.
return {
  id = "testing.run-file-completion-pattern",
  feature = "testing.run",
  title = ":Testing run --file=<Tab> offers the specs of an own spec_pattern after one run",
  task = "testing.nvim/abnahme-tests-view-and-file-completion",
  engine = "rpc",
  sizes = { { rows = 24, cols = 80 } },
  steps = {
    {
      note = "a fixture project with an own spec_pattern and two spec files; the editor sits in it",
      lua = [==[
        local root = vim.fs.normalize(vim.fn.tempname()) .. "-pattern-sheet"
        vim.fn.mkdir(root .. "/TESTS/parts", "p")
        for _, rel in ipairs({ "TESTS/units.lua", "TESTS/parts/smoke.lua" }) do
          vim.fn.writefile({ "return function(H)", "  H.ok(true, 'fine')", "end" }, root .. "/" .. rel)
        end
        vim.fn.writefile({ "return {}" }, root .. "/TESTS/helper.lua")
        vim.fn.writefile({
          'return { roots = { "TESTS" }, spec_pattern = { "units%.lua$", "smoke%.lua$" } }',
        }, root .. "/.testing.lua")
        vim.env.TESTING_TRUST = "1"
        vim.cmd.cd(vim.fn.fnameescape(root))
        vim.opt.shortmess:append("I")
        _G.notes = {}
        vim.notify = function(msg)
          table.insert(_G.notes, tostring(msg))
        end
        ---Whether a message since the last call that answered yes holds `s` (plain).
        function _G.said(s)
          for i, m in ipairs(_G.notes) do
            if m:find(s, 1, true) then
              _G.notes = vim.list_slice(_G.notes, i + 1)
              return true
            end
          end
          return false
        end
        function _G.on_screen(s)
          vim.cmd.redraw()
          for r = 1, vim.o.lines do
            local cells = {}
            for c = 1, vim.o.columns do
              cells[c] = vim.fn.screenstring(r, c)
            end
            if table.concat(cells):find(s, 1, true) then
              return true
            end
          end
          return false
        end
      ]==],
    },
    {
      expect = [[vim.deep_equal(vim.fn.getcompletion("Testing run --file=", "cmdline"), {})]],
      note = "nothing ran yet: no file is a spec by its name, none is offered",
    },
    { keys = ":Testing run<CR>", note = "one run" },
    { wait = [[_G.said("all green: 2 passed")]], timeout = 60000, note = "it found both specs" },
    { input = ":Testing run --file=<Tab>", note = "type the command up to the flag, then <Tab>" },
    { wait = [[vim.fn.mode() == "c" and vim.fn.wildmenumode() == 1]], note = "the offer is up" },
    {
      expect = [[(function()
        local got = vim.fn.getcompletion("Testing run --file=", "cmdline")
        table.sort(got)
        return vim.deep_equal(got, { "--file=TESTS/parts/smoke.lua", "--file=TESTS/units.lua" })
      end)()]],
      note = "the two files the run discovered, not helper.lua",
    },
    {
      expect = [[_G.on_screen("--file=TESTS/parts/smoke.lua ") and _G.on_screen("--file=TESTS/units.lua ")]],
      note = "both paths stand in full on a screen of 80 columns",
    },
    { input = "<C-e><C-u>Testing run --file=TESTS/un<Tab>", note = "a typed beginning" },
    {
      wait = [[vim.fn.getcmdline() == "Testing run --file=TESTS/units.lua"]],
      note = "completes the one file",
    },
    { input = "<CR>", note = "run it" },
    { wait = [[_G.said("all green: 1 passed")]], timeout = 60000, note = "only that file ran" },
  },
}
