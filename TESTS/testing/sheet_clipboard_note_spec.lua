-- TESTS/testing/sheet_clipboard_note_spec.lua -- a sheet whose init or step sets g:clipboard to a provider outside the
-- child, without clipboard = "real", keeps its status and gets one note: in the case (IR), in the lines of a green run
-- and in the output and the documents of `testing sheets run`.
--
-- Nothing here uses + or *, and in a red run none could reach the clipboard of this machine either: a script
-- `autoload/provider/clipboard.vim` of the spec is first on the child's runtimepath and only writes into a file.
-- @cache-allow spawn
return function(H)
  local ok = H.ok
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/child/support.lua")
  local sheet = require("testing.sheet")
  local policy = require("testing.policy")
  local R = require("testing.core.result")

  local function eq(got, want, msg)
    ok(
      vim.deep_equal(got, want),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(want), vim.inspect(got))
    )
  end
  ---How many of `lines` hold `text`.
  local function count(lines, text)
    local n = 0
    for _, l in ipairs(lines or {}) do
      n = n + (l:find(text, 1, true) and 1 or 0)
    end
    return n
  end

  S.run(function()
    local root = vim.fs.normalize(assert(vim.uv.fs_realpath(S.new_dir())))
    local spy, log = root .. "/spy", root .. "/spy/used.log"
    vim.fn.mkdir(spy .. "/autoload/provider", "p")
    vim.fn.writefile({
      "let g:loaded_clipboard_provider = 2",
      "let s:log = expand('<sfile>:p:h:h:h') .. '/used.log'",
      "call writefile(['loaded'], s:log, 'a')",
      "function! provider#clipboard#Executable() abort",
      "  return 'spy'",
      "endfunction",
      "function! provider#clipboard#Call(method, args) abort",
      "  call writefile([a:method], s:log, 'a')",
      "  return a:method ==# 'get' ? [[''], 'v'] : 0",
      "endfunction",
    }, spy .. "/autoload/provider/clipboard.vim")

    ---A sheet with an init that runs `line` after the one of the fixture, in two sizes.
    local function make(line, fields)
      local path = vim.fn.tempname() .. ".lua"
      vim.fn.writefile({ ("dofile(%q)"):format(S.minit), line or "" }, path)
      return assert(sheet.validate(vim.tbl_extend("force", {
        id = "clip.note",
        title = "clip",
        minit = path,
        -- (a sheet with targets has none)
        sizes = not (fields and fields.targets)
            and { { rows = 10, cols = 40 }, { rows = 12, cols = 50 } }
          or nil,
        args = { "--cmd", "set runtimepath^=" .. vim.fn.fnameescape(spy) },
        steps = { { expect = "true" } },
      }, fields or {})))
    end
    local OPTS = { root = root, ci = false, update = false, real_desktop = true }
    local function notes(line, fields, what)
      local r = sheet.run(make(line, fields), OPTS)
      eq({ r.status, r.failures }, { "pass", {} }, what .. ": the status stays")
      return r.notes or {}
    end

    local COMMANDS = "vim.g.clipboard = { name = 'mine', copy = { ['+'] = %s, ['*'] = %s },"
      .. " paste = { ['+'] = %s, ['*'] = %s } }"
    local function commands(cmd)
      return (COMMANDS:gsub("%%s", function()
        return cmd
      end))
    end

    local got = notes("vim.g.clipboard = 'lemonade'", nil, "a text in the init")
    eq(#got, 1, "a text in the init: one note for two sizes")
    ok(count(got, '"lemonade"') == 1, "... with the provider: " .. vim.inspect(got))
    ok(count(got, 'clipboard = "real"') == 1, "... and what to say instead")

    got = notes(nil, { steps = { { lua = "vim.g.clipboard = 'osc52'" } } }, "a text set by a step")
    eq(count(got, '"osc52"'), 1, "a text set by a step is seen")
    got = notes(commands("{ '/usr/bin/xclip', '-i' }"), nil, "a table with a program")
    eq(count(got, '"xclip"'), 1, "a table that runs a clipboard program")
    got = notes(commands("'win32yank.exe -i'"), nil, "a table with a command line")
    eq(count(got, '"win32yank.exe"'), 1, "a table with a command line")

    eq(notes(nil, nil, "the fake"), {}, "the fake: no note")
    eq(
      notes(commands("function() return {} end"), nil, "a table with functions"),
      {},
      "functions: no note"
    )
    eq(notes(commands("'my-recorder -i'"), nil, "an own program"), {}, "an own program: no note")
    eq(
      notes("vim.g.clipboard = 'lemonade'", { clipboard = "real" }, 'clipboard = "real"'),
      {},
      'clipboard = "real": no note'
    )

    -- a target of a sheet with several does not know the field of its sheet
    local function multi(clipboard)
      return {
        engine = "multi",
        clipboard = clipboard,
        targets = { a = { engine = "rpc" }, b = { engine = "rpc" } },
        steps = { { on = "a", expect = "true" }, { on = "b", expect = "true" } },
      }
    end
    got = notes("vim.g.clipboard = 'lemonade'", multi(nil), "two targets")
    eq(#got, 1, "two targets: one note")
    got = notes("vim.g.clipboard = 'lemonade'", multi("real"), "two targets, real")
    eq(got, {}, 'two targets, clipboard = "real": no note')

    -- the case that runs the sheet carries it, and a green run shows it
    local case = policy.guard({}, function()
      local c = R.new_case({ file = "TESTS/sheets_spec.lua", name = "sheet:clip.note" })
      sheet.check(make("vim.g.clipboard = 'lemonade'"), OPTS)
      c.status = "pass"
      c.assertions[1] = { ok = true, kind = "sheet" }
      return c
    end)
    eq({ case.status, count(case.notes, '"lemonade"') }, { "pass", 1 }, "the note is in the case")
    local result = R.new({ project_key = "x", nvim = "0" })
    R.add_case(result, case)
    R.finalize(result)
    eq(
      count(require("testing.report.util").said_notes(result), '"lemonade"'),
      1,
      "the terminal run says it"
    )
    local agent = require("testing.report.agent")
    eq(count(agent.render(result, { command = "x" }), '"lemonade"'), 1, "the agent reporter too")

    -- `testing sheets run`: its lines, --result and --json
    local repo = root .. "/repo"
    vim.fn.mkdir(repo .. "/TESTS/sheets", "p")
    vim.fn.writefile(
      { 'return { id = "a", title = "A", steps = { { keys = "x" } } }' },
      repo .. "/TESTS/sheets/a.sheet.lua"
    )
    local out, ir = {}, root .. "/ir.json"
    local code = require("testing.sheet.run").main(
      { "--all", "--root", repo, "--json", ir, "--result" },
      {
        out = function(l)
          out[#out + 1] = l
        end,
        err = function() end,
      },
      {
        getenv = function() end,
        trust_check = function() end,
        run = function()
          return sheet.run(make("vim.g.clipboard = 'lemonade'"), OPTS)
        end,
      }
    )
    eq(code, 0, "sheets run stays green")
    ok(count(out, "sheet a: note: ") == 1, "sheets run prints it once: " .. vim.inspect(out))
    local doc = vim.json.decode(out[#out])
    eq(count(doc.sheets[1].notes, '"lemonade"'), 1, "--result has it")
    local schema_file = S.repo .. "/schemas/testing-sheet-run/1/testing-sheet-run.schema.json"
    local schema = vim.json.decode(table.concat(vim.fn.readfile(schema_file), "\n"))
    local _, problems = require("testing.export.schema").validate(schema, doc)
    eq(problems, {}, "... and is valid")
    local written = vim.json.decode(table.concat(vim.fn.readfile(ir), "\n"))
    eq(count(written.cases[1].notes, '"lemonade"'), 1, "--json has it")

    eq(vim.fn.filereadable(log), 0, "no provider was loaded, let alone used")
  end)
end
