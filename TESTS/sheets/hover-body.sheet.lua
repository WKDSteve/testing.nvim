-- TESTS/sheets/hover-body.sheet.lua -- `:Testing hover` inside the body of an `it` in a real (child) editor: a fixture
-- spec with a red case whose body holds a long string at column 0 runs with `:Testing file`; the hover on a line of
-- that body (even the unindented one) shows the case and its failure, the closing `end)` line shows the file, the body
-- of the second case shows that case. Where no Lua parser loads, the body is the indentation rule (the unindented line
-- of the long string then answers with the file). A second spec with an `xdescribe`: its line shows the skipped group,
-- its body before the first case is no case body.
return {
  id = "testing.hover-body",
  feature = "testing.editor",
  title = ":Testing hover in the body of an it shows that case",
  task = "testing.nvim/hover-cursor-im-testrumpf-zeigt-das-ergebnis-des-umgebenden",
  engine = "rpc",
  sizes = { { rows = 30, cols = 120 } },
  steps = {
    {
      note = "a fixture project with one describe/it spec: a red case with a long string at column 0, a green one",
      lua = [==[
        local root = vim.fs.normalize(vim.fn.tempname()) .. "-hover-sheet"
        vim.fn.mkdir(root .. "/TESTS", "p")
        vim.fn.writefile({
          'describe("demo", function()',
          '  it("compares", function()',
          "    local want = [[",
          "two",
          "]]",
          '    assert(want == "one", "the text differs")',
          "  end)",
          "",
          '  it("passes", function()',
          "    assert(true)",
          "  end)",
          "end)",
        }, root .. "/TESTS/demo_spec.lua")
        vim.env.TESTING_TRUST = "1"
        vim.cmd.cd(vim.fn.fnameescape(root))
        _G.sheet_root = root
        vim.notify = function() end
        _G.has_parser = pcall(vim.treesitter.get_string_parser, "local x = 1", "lua")
        ---The title (in the float's border) and the text of the hover float at `row` of the spec's buffer: every open
        ---float is closed first.
        function _G.hover_at(row)
          for _, w in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_get_config(w).relative ~= "" then
              vim.api.nvim_win_close(w, true)
            end
          end
          vim.api.nvim_set_current_win(_G.spec_win)
          vim.api.nvim_win_set_cursor(0, { row, 0 })
          vim.cmd("Testing hover")
          for _, w in ipairs(vim.api.nvim_list_wins()) do
            local cfg = vim.api.nvim_win_get_config(w)
            if cfg.relative ~= "" then
              local title = cfg.title or ""
              if type(title) == "table" then
                local parts = {}
                for _, chunk in ipairs(title) do
                  parts[#parts + 1] = type(chunk) == "table" and chunk[1] or tostring(chunk)
                end
                title = table.concat(parts)
              end
              local b = vim.api.nvim_win_get_buf(w)
              return title, table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
            end
          end
          return "", ""
        end
        ---Whether the title of the hover at `row` contains `s` (plain).
        function _G.title_at(row, s)
          local title = _G.hover_at(row)
          return title:find(s, 1, true) ~= nil
        end
        ---Whether the text of the hover at `row` contains `s` (plain).
        function _G.text_at(row, s)
          local _, text = _G.hover_at(row)
          return text:find(s, 1, true) ~= nil
        end
      ]==],
    },
    {
      lua = [[vim.cmd.edit(vim.fn.fnameescape(_G.sheet_root .. "/TESTS/demo_spec.lua")); _G.spec_win = vim.api.nvim_get_current_win(); vim.cmd("Testing file")]],
      note = ":Testing file in the spec's buffer",
    },
    {
      wait = [[#require("testing.state").load(_G.sheet_root).cases == 2]],
      timeout = 120000,
      note = "the run recorded both cases",
    },
    {
      expect = [[_G.title_at(3, "compares") and _G.text_at(3, "the text differs")]],
      note = "a line of the body: the red case with its failure, not the file",
    },
    {
      expect = [[_G.title_at(4, _G.has_parser and "compares" or "demo_spec.lua")]],
      note = "the long string's line at column 0: still the case (the file where no parser loads)",
    },
    {
      expect = [[_G.title_at(6, _G.has_parser and "compares" or "demo_spec.lua")]],
      note = "the assertion line below the long string: the case (the file where no parser loads)",
    },
    {
      expect = [[_G.title_at(7, "demo_spec.lua")]],
      note = "the closing end) of the case: the file",
    },
    {
      expect = [[_G.title_at(8, "demo_spec.lua")]],
      note = "the blank line between two cases: the file",
    },
    { expect = [[_G.title_at(10, "passes")]], note = "the body of the second case: that case" },
    {
      note = "a second spec with an xdescribe (never run: the runners do not know xdescribe) in the same window",
      lua = [==[
        vim.fn.writefile({
          'describe("outer", function()',
          '  xdescribe("off", function()',
          "    local x = 1",
          '    it("one", function()',
          "      assert(x == 1)",
          "    end)",
          "  end)",
          "end)",
        }, _G.sheet_root .. "/TESTS/skip_spec.lua")
        vim.api.nvim_set_current_win(_G.spec_win)
        vim.cmd.edit(vim.fn.fnameescape(_G.sheet_root .. "/TESTS/skip_spec.lua"))
      ]==],
    },
    {
      expect = [[_G.title_at(2, "outer > off") and _G.text_at(2, "skipped group") and _G.text_at(2, "skip: one")]],
      note = "the xdescribe line: the skipped group with the case it holds, not a skipped case",
    },
    {
      expect = [[_G.title_at(3, "skip_spec.lua")]],
      note = "the xdescribe body before its first case: no case body, the file",
    },
    {
      expect = [[_G.title_at(5, "one")]],
      note = "the body of the case inside the group: that case",
    },
  },
}
