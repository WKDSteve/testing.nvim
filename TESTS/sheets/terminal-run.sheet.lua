-- TESTS/sheets/terminal-run.sheet.lua -- `:Testing terminal` with the real terminal.nvim: the last run is repeated as the
-- job of a terminal of this editor (the backend `native`, never a tmux or WezTerm of the machine), its own output with
-- the verdict stands in the terminal, and the terminal stays open when the run has ended.
-- terminal.nvim comes from TERMINAL_NVIM_DIR, .deps/ or beside this repository; without it the sheet is a reported skip
-- (no `feature`: a skip on CI too). That the command says so without terminal.nvim is the last step.
return {
  id = "testing.terminal-run",
  title = ":Testing terminal repeats the last run in a terminal.nvim terminal",
  task = "testing.nvim/testblatt-bindings-checkliste",
  engine = "rpc",
  sizes = { { rows = 30, cols = 120 } },
  requires = {
    {
      lua = [[(function()
        local found = require("testing.deps").resolve("terminal.nvim", vim.fn.getcwd())
        if not (found and found.dir) then
          return false
        end
        vim.opt.rtp:append(found.dir)
        return true
      end)()]],
      reason = "terminal.nvim is not beside this repository",
    },
  },
  steps = {
    {
      note = "a fixture project with two specs; terminal.nvim with its native backend",
      lua = [==[
        local root = vim.fs.normalize(vim.fn.tempname()) .. "-terminal-sheet"
        vim.fn.mkdir(root .. "/TESTS", "p")
        for _, name in ipairs({ "one", "two" }) do
          vim.fn.writefile({
            "return function(H)",
            "  H.ok(true, 'fine')",
            "end",
          }, ("%s/TESTS/%s_spec.lua"):format(root, name))
        end
        vim.env.TESTING_TRUST = "1"
        vim.env.TMUX, vim.env.TMUX_PANE, vim.env.WEZTERM_PANE = nil, nil, nil
        vim.cmd.cd(vim.fn.fnameescape(root))
        _G.notes = {}
        vim.notify = function(msg)
          table.insert(_G.notes, tostring(msg))
        end
        function _G.said(s)
          return table.concat(_G.notes, "\n"):find(s, 1, true) ~= nil
        end
        ---The text of every terminal buffer of this editor, one per terminal.
        function _G.terminals()
          local out = {}
          for _, b in ipairs(vim.api.nvim_list_bufs()) do
            if vim.bo[b].buftype == "terminal" then
              out[#out + 1] = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
            end
          end
          return out
        end
        require("terminal").setup({ backend = "native" })
        vim.cmd.edit("TESTS/one_spec.lua")
      ]==],
    },
    { keys = ":Testing file<CR>", note = "run the one file" },
    { wait = [[_G.said("all green: 1 passed")]], timeout = 120000, note = "it is green" },
    { expect = [[#_G.terminals() == 0]], note = "no terminal so far" },
    { keys = ":Testing terminal<CR>", note = ":Testing terminal" },
    {
      wait = [[(_G.terminals()[1] or ""):find("1 pass", 1, true) ~= nil]],
      timeout = 120000,
      note = "the last run, one file, not the project's two, ends in the terminal with its verdict",
    },
    { steady = 500, timeout = 10000 },
    {
      expect = [[#_G.terminals() == 1 and _G.said("testing run in a terminal")]],
      note = "the terminal stays open",
    },
    {
      lua = [[_G.notes = {}
        package.loaded.terminal = nil
        package.preload.terminal = function() error("not here") end
        vim.cmd.stopinsert()]],
      note = "without terminal.nvim",
    },
    { lua = [[vim.cmd("Testing terminal")]], note = ":Testing terminal" },
    { wait = [[_G.said("terminal.nvim is not installed")]], timeout = 5000, note = "it says so" },
  },
}
