-- TESTS/sheets/init-and-cache.sheet.lua -- `:Testing init` and `:Testing cache clear` in a real (child) editor, two
-- points of the bindings runtime checklist that write or delete: init makes the setup of a bare plugin and leaves a file
-- that is there alone (its question has "Keep" first, Enter keeps); a cached run fills the project's cache, `clear`
-- empties it, and the next run works. The other subcommands are `testing.commands`.
return {
  id = "testing.init-and-cache",
  feature = "testing.init",
  title = ":Testing init writes the setup and keeps what is there; :Testing cache clear empties the cache",
  task = "testing.nvim/testblatt-bindings-checkliste",
  engine = "rpc",
  prompts = "real",
  sizes = { { rows = 30, cols = 120 } },
  steps = {
    {
      note = "a plugin without any setup and with one spec; its own scripts/test.sh is there already",
      lua = [==[
        local root = vim.fs.normalize(vim.fn.tempname()) .. "-init-sheet/demo.nvim"
        for _, dir in ipairs({ "TESTS", "lua/demo", "scripts" }) do
          vim.fn.mkdir(root .. "/" .. dir, "p")
        end
        vim.fn.writefile({ "return { answer = 42 }" }, root .. "/lua/demo/init.lua")
        vim.fn.writefile({
          "return function(H)",
          "  H.ok(require('demo').answer == 42, 'the answer')",
          "end",
        }, root .. "/TESTS/demo_spec.lua")
        vim.fn.writefile({ "#!/bin/sh", "echo mine" }, root .. "/scripts/test.sh")
        vim.env.TESTING_TRUST = "1"
        vim.cmd.cd(vim.fn.fnameescape(root))
        _G.root = root
        _G.notes = {}
        vim.notify = function(msg)
          table.insert(_G.notes, tostring(msg))
        end
        ---Whether a message since the last call that answered yes matches `pat`.
        function _G.said(pat)
          for i, m in ipairs(_G.notes) do
            if m:find(pat) then
              _G.notes = vim.list_slice(_G.notes, i + 1)
              return true
            end
          end
          return false
        end
        function _G.exists(rel)
          return vim.uv.fs_stat(_G.root .. "/" .. rel) ~= nil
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
    { input = ":Testing init<CR>", note = ":Testing init" },
    {
      wait = [[_G.said("created: .*%.testing%.lua") and _G.exists(".testing.lua") and _G.exists("TESTS/minimal_init.lua")]],
      timeout = 30000,
      note = "the setup is written and named",
    },
    {
      wait = [[_G.on_screen("Replace these existing files") and _G.on_screen("scripts/test.sh")]],
      timeout = 10000,
      note = "it asks for the file that was there",
    },
    { input = "<CR>", note = "Enter" },
    {
      wait = [[not _G.on_screen("Replace these existing files")]],
      timeout = 10000,
      note = "the question is closed",
    },
    {
      expect = [[vim.deep_equal(vim.fn.readfile(_G.root .. "/scripts/test.sh"), { "#!/bin/sh", "echo mine" })]],
      note = "Enter kept the file as it was",
    },
    { keys = ":Testing run --cached<CR>", note = "a run with the new setup, into the cache" },
    { wait = [[_G.said("all green: %d+ passed")]], timeout = 120000, note = "it is green" },
    { keys = ":Testing cache clear<CR>", note = ":Testing cache clear" },
    {
      wait = [[_G.said("result cache of .* cleared: [1-9]%d* entr")]],
      timeout = 10000,
      note = "it says how many entries went: the run had left some",
    },
    { keys = ":Testing cache clear<CR>", note = "once more" },
    { wait = [[_G.said("cleared: 0 entries removed")]], timeout = 10000, note = "nothing is left" },
    { keys = ":Testing run --cached<CR>", note = "run again" },
    {
      wait = [[_G.said("all green: %d+ passed")]],
      timeout = 120000,
      note = "green without the cache",
    },
  },
}
