-- TESTS/sheets/debug-attach.sheet.lua -- `:Testing debug` in a real editor with the real nvim-dap and osv: a
-- breakpoint set with dap.nvim in a spec stops the debugged run there, the session names the line, and after
-- `continue` the run ends and the session closes, without a word about a broken connection. What it says on a machine
-- without the two is `testing.debug-missing`.
--
-- What debug_spec proves without dap.nvim (the runner waits, a DAP client of its own hits the breakpoint) is here the
-- editor's half: the child that `:Testing debug` starts, the attach on the port line, the breakpoints dap.nvim sends.
-- nvim-dap and osv (one-small-step-for-vimkind) come from the machine (TESTING_DAP_DIR / TESTING_OSV_DIR, or the lazy
-- directory of the user's Neovim); without them the sheet is a reported skip (no `feature`: a skip on CI too).
-- What stays for a person (the dap.nvim UI of the real config): testing.nvim/handlauf-testing-debug-haelt-mit-dap-nvim-im-echten-editor.

local FIND = [[(function()
  local function first(env, name)
    local candidates = {
      os.getenv(env),
      os.getenv("LOCALAPPDATA") and (os.getenv("LOCALAPPDATA") .. "/nvim-data/lazy/" .. name),
      os.getenv("HOME") and (os.getenv("HOME") .. "/.local/share/nvim/lazy/" .. name),
    }
    for _, dir in pairs(candidates) do
      if dir and vim.uv.fs_stat(dir .. "/lua") then
        return vim.fs.normalize(dir)
      end
    end
  end
  local dap, osv = first("TESTING_DAP_DIR", "nvim-dap"), first("TESTING_OSV_DIR", "one-small-step-for-vimkind")
  if not (dap and osv) then
    return false
  end
  vim.opt.rtp:append(dap)
  vim.opt.rtp:append(osv)
  return pcall(require, "dap") and pcall(require, "osv")
end)()]]

local SESSION = [[require("dap").session()]]

return {
  id = "testing.debug-attach",
  title = ":Testing debug stops at a breakpoint dap.nvim set in a spec",
  task = "testing.nvim/handlauf-testing-debug-haelt-mit-dap-nvim-im-echten-editor",
  engine = "rpc",
  sizes = { { rows = 24, cols = 100 } },
  requires = {
    {
      lua = FIND,
      reason = "nvim-dap and osv (one-small-step-for-vimkind) are not installed here (TESTING_DAP_DIR, TESTING_OSV_DIR)",
    },
  },
  files = {
    ["TESTS/x_spec.lua"] = {
      "return function(H)",
      "  local a = 1",
      "  local b = a + 1",
      "  H.ok(b == 2, 'two')",
      "end",
    },
  },
  steps = {
    {
      note = "the spec open, a breakpoint on line 3 through dap.nvim",
      lua = [[
        -- what the plugin says goes to a list, not to the command line (no hit-enter prompt); a warning or an error
        -- ends the wait below and is raised by the step after it
        _G.said, _G.bad = {}, {}
        vim.notify = function(msg, level)
          _G.said[#_G.said + 1] = tostring(msg)
          if (level or 0) >= vim.log.levels.WARN then
            _G.bad[#_G.bad + 1] = tostring(msg)
          end
        end
        -- the project of the sheet is a fresh folder of its sandbox: trusted for the runner that :Testing starts
        vim.env.TESTING_TRUST_ROOTS = vim.g.testing_files
        -- osv starts a helper editor on a socket below the runtime directory: the sandbox's nested one is longer than
        -- a Unix socket path may be (108 bytes), so the debugged run gets a short one
        if vim.fn.has("win32") == 0 then
          vim.env.TMPDIR, vim.env.XDG_RUNTIME_DIR = "/tmp", "/tmp"
        end
        vim.cmd.edit(vim.fn.fnameescape(vim.fs.normalize(vim.g.testing_files .. "/TESTS/x_spec.lua")))
        vim.api.nvim_win_set_cursor(0, { 3, 0 })
        require("dap").set_breakpoint()
        -- the debugged side says goodbye before it goes: without that word its connection just breaks, which Windows
        -- reports as ECONNRESET and Linux not at all
        _G.goodbye = 0
        require("dap").listeners.after.event_terminated["testing-sheet"] = function()
          _G.goodbye = _G.goodbye + 1
        end
      ]],
    },
    {
      keys = ":Testing debug<CR>",
      note = "the debugged run starts and dap.nvim attaches on its port",
    },
    {
      wait = "#_G.bad > 0 or ("
        .. SESSION
        .. " ~= nil and "
        .. SESSION
        .. ".stopped_thread_id ~= nil)",
      timeout = 60000,
      note = "the run stops (or the plugin complains)",
    },
    {
      lua = [[if #_G.bad > 0 then error((table.concat(_G.said, " | "):gsub("\n", " / ")), 0) end]],
      note = "nothing went wrong on the way",
    },
    {
      wait = SESSION .. ".current_frame ~= nil",
      timeout = 10000,
      note = "dap.nvim has the frame",
    },
    {
      expect = SESSION .. ".current_frame.line == 3",
      note = "on the line of the breakpoint",
    },
    {
      expect = [[vim.fs.normalize(]]
        .. SESSION
        .. [[.current_frame.source.path):find("x_spec.lua", 1, true) ~= nil]],
      note = "in the spec",
    },
    { lua = [[require("dap").continue()]], note = "go on" },
    {
      wait = SESSION .. " == nil",
      timeout = 60000,
      note = "the run ends, the session closes",
    },
    {
      wait = [[table.concat(_G.said, "\n"):find("all green: 1 passed", 1, true) ~= nil]],
      timeout = 60000,
      note = "its verdict is told like that of any run",
    },
    { expect = "_G.goodbye >= 1", note = "the run told the debugger that it is over" },
    { steady = 500, timeout = 10000 },
    {
      expect = [[(function()
        local all = table.concat(_G.said, " | ") .. vim.fn.execute("messages")
        if #_G.bad > 0 or all:find("ECONNRESET", 1, true) then
          error((all:gsub("\n", " / ")), 0)
        end
        return next(require("dap").sessions()) == nil
      end)()]],
      note = "no broken connection (ECONNRESET) and no session left behind",
    },
  },
  manual = {
    "the dap.nvim UI of the real config (dap-view, virtual text) shows the stopped frame of a spec",
  },
}
