-- TESTS/testing/child_clipboard_ui_spec.lua -- the fake clipboard of a child whose UI is there before its startup files
-- (`ui = "before-enter"`): it was refused as an editor of the user, nobody said so, and `+` was the machine's clipboard.
-- Held here for both values of `ui`, with an init that uses `+` itself, after a restart, for `clipboard = "real"`, and
-- for a start in which the fake comes too late.
--
-- Never the clipboard of this machine, in a red run either: a script `autoload/provider/clipboard.vim` of the spec is
-- first on the child's runtimepath, before its first command. Where Neovim's own one would look for a program, it writes
-- a line into a file. With a `g:clipboard` table (the fake) it hands over to Neovim's, which then starts none.
-- @cache-allow spawn
return function(H)
  local ok = H.ok
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/child/support.lua")
  local sheet = require("testing.sheet")
  local NAME = require("testing.child.clipboard").NAME

  ---@param got any
  ---@param want any
  ---@param msg string
  local function eq(got, want, msg)
    ok(
      vim.deep_equal(got, want),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(want), vim.inspect(got))
    )
  end

  S.run(function()
    local root = vim.fs.normalize(assert(vim.uv.fs_realpath(S.new_dir())))
    local spy, log = root .. "/spy", root .. "/spy/used.log"
    vim.fn.mkdir(spy .. "/autoload/provider", "p")
    vim.fn.writefile({
      "if exists('g:loaded_clipboard_provider') | finish | endif",
      "if exists('g:clipboard') && type(g:clipboard) == v:t_dict",
      "  source $VIMRUNTIME/autoload/provider/clipboard.vim",
      "  finish",
      "endif",
      "let g:loaded_clipboard_provider = 2",
      "let s:log = expand('<sfile>:p:h:h:h') .. '/used.log'",
      "function! provider#clipboard#Executable() abort",
      "  return 'spy'",
      "endfunction",
      "function! provider#clipboard#Call(method, args) abort",
      "  call writefile([a:method .. ' ' .. string(a:args)], s:log, 'a')",
      "  return a:method ==# 'get' ? [[''], 'v'] : 0",
      "endfunction",
    }, spy .. "/autoload/provider/clipboard.vim")
    local SPY = { "--cmd", "set runtimepath^=" .. vim.fn.fnameescape(spy) }

    ---@param name string
    ---@param lines string[]
    ---@return string path
    local function init(name, lines)
      local path = root .. "/" .. name .. ".lua"
      vim.fn.writefile(lines, path)
      return path
    end
    -- the init uses + before anything else
    local early = init("early", {
      "vim.o.swapfile = false",
      "vim.o.clipboard = 'unnamedplus'",
      "vim.g.had = vim.fn.has('clipboard')",
      "vim.fn.setreg('+', 'INIT')",
      "vim.g.got = vim.fn.getreg('+')",
    })

    ---@param fields table
    ---@return string status
    ---@return string failures
    ---@return string used What reached the spy.
    local function run(fields)
      os.remove(log)
      local s = assert(sheet.validate(vim.tbl_extend("force", {
        id = "clip.ui",
        title = "clip",
        sizes = { { rows = 10, cols = 40 } },
      }, fields, { args = vim.list_extend(vim.deepcopy(SPY), fields.args or {}) })))
      -- a `clipboard = "real"` sheet runs only when asked for (`testing.sheet.session.desktop_gate`); here it may:
      -- the provider it reaches is the spy
      local r = sheet.run(
        s,
        { root = root, ci = false, update = false, real_desktop = s.clipboard == "real" or nil }
      )
      local used = vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}
      return r.status, table.concat(r.failures, "\n"), table.concat(used, "\n")
    end

    local FAKE = { expect = ("vim.g.clipboard and vim.g.clipboard.name == %q"):format(NAME) }
    for _, ui in ipairs({ "before-enter", "after-start" }) do
      local status, failures, used = run({
        ui = ui,
        minit = early,
        steps = {
          FAKE,
          { expect = "vim.g.had == 1 and vim.g.got == 'INIT'", note = "+ of the init" },
          { lua = "vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'a line' })" },
          { keys = "yy" },
          { expect = "vim.fn.getreg('+') == 'a line\\n'", note = "a yank with unnamedplus" },
          { restart = true },
          FAKE,
          { lua = "vim.fn.setreg('*', 'STAR')" },
          { expect = "vim.fn.getreg('*') == 'STAR'", note = "* after the restart" },
        },
      })
      eq(used, "", ui .. ": nothing reaches the clipboard of the machine")
      eq({ status, failures }, { "pass", "" }, ui .. ": + and * work in the child")

      -- on purpose it is reached; this also shows that the spy sees it
      status, failures, used = run({
        ui = ui,
        minit = S.minit,
        clipboard = "real",
        steps = { { lua = "vim.fn.setreg('+', 'REAL')" } },
      })
      eq({ status, failures }, { "pass", "" }, ui .. ', clipboard = "real": the sheet runs')
      ok(
        used:find("REAL", 1, true) ~= nil,
        ui .. ', clipboard = "real": the provider of the machine is used (got ' .. used .. ")"
      )

      -- the init decides
      status, failures, used = run({
        ui = ui,
        minit = init("own", {
          "local none = function() return {} end",
          "vim.g.clipboard = { name = 'own', copy = { ['+'] = none, ['*'] = none }, paste = { ['+'] = none, ['*'] = none } }",
        }),
        steps = { { expect = "vim.g.clipboard.name == 'own'" } },
      })
      eq({ status, failures, used }, { "pass", "", "" }, ui .. ": a g:clipboard of the init wins")

      -- a --cmd runs before the fake can be there: the sheet says so instead of going on
      status, failures = run({
        ui = ui,
        minit = S.minit,
        args = { "--cmd", "call setreg('+', 'TOO EARLY')" },
        steps = { { expect = "true" } },
      })
      eq(status, "fail", ui .. ": a fake that comes too late fails the sheet")
      ok(
        failures:find("the fake clipboard is not in place", 1, true) ~= nil,
        ui .. ": ... and says why (got " .. failures .. ")"
      )
    end

    -- an editor with a UI that does not say it is a throwaway one is the user's: refused as before
    local child = S.spawn({ minit = S.minit, ui = "before-enter", args = SPY })
    eq(
      child.lua("vim.g.clipboard = nil return { require('testing.child.clipboard').install() }"),
      { false, "the editor has a UI" },
      "an editor with a UI keeps its clipboard"
    )
  end)
end
