-- TESTS/sheets/menu-click-live.sheet.lua -- the rows of testing.nvim in ui.nvim's context menu as a person uses them:
-- a right click on a case of a spec file opens the menu, "Testing" stands below "Integrations" and unfolds, and each
-- of its three rows does what it says -- "Run the test here" runs the one case, "Test this file" both, "Show the last
-- result" opens the float with the result. The runs are real (a child editor each). In a source file, and in the spec
-- after `setup({ integrations = { ui_menu = false } })`, the menu opens without the row.
-- Which rows there are is `testing.menu-live`; ui.nvim comes from .deps/ (CI: ci.workflow.checkouts in .testing.lua)
-- or beside this repository, without it the sheet is a reported skip on a developer's machine and red on CI.

local steps = {
  {
    note = "a fixture project with a spec of two cases and a source file; ui.nvim's menu on the right click",
    lua = [==[
      local root = vim.fs.normalize(vim.fn.tempname()) .. "-menu-click"
      vim.fn.mkdir(root .. "/TESTS", "p")
      vim.fn.mkdir(root .. "/lua", "p")
      vim.fn.writefile({ "local x = 1", "return { x = x }" }, root .. "/lua/x.lua")
      vim.fn.writefile({
        'describe("demo", function()',
        '  it("first", function()',
        "    assert(true)",
        "  end)",
        '  it("second", function()',
        "    assert(true)",
        "  end)",
        "end)",
      }, root .. "/TESTS/demo_spec.lua")
      vim.env.TESTING_TRUST = "1"
      vim.cmd.cd(vim.fn.fnameescape(root))
      vim.o.mouse = "a"
      vim.o.swapfile = false
      _G.notes = {}
      vim.notify = function(msg)
        table.insert(_G.notes, tostring(msg))
      end
      ---How many messages so far hold `s` (plain).
      function _G.said(s)
        return #vim.tbl_filter(function(m)
          return m:find(s, 1, true) ~= nil
        end, _G.notes)
      end
      ---Where the screen shows `text`: the 0-based row and column `nvim_input_mouse` takes, nil when it is not there.
      function _G.place(text)
        vim.cmd.redraw()
        for r = 1, vim.o.lines do
          local cells, at = {}, {}
          for c = 1, vim.o.columns do
            local cell = vim.fn.screenstring(r, c)
            for _ = 1, #cell do
              at[#at + 1] = c
            end
            cells[c] = cell
          end
          local from = table.concat(cells):find(text, 1, true)
          if from then
            return r - 1, at[from] - 1
          end
        end
        return nil
      end
      ---Click on the first place the screen shows `text`; an error when it is not there.
      function _G.click(button, text)
        local row, col = _G.place(text)
        if not row then
          error(("not on the screen: %q"):format(text), 0)
        end
        vim.api.nvim_input_mouse(button, "press", "", 0, row, col)
        vim.api.nvim_input_mouse(button, "release", "", 0, row, col)
      end
      function _G.floats()
        return #vim.tbl_filter(function(w)
          return vim.api.nvim_win_get_config(w).relative ~= ""
        end, vim.api.nvim_list_wins())
      end
      require("ui.menu").setup({})
      require("testing").setup({})
    ]==],
  },
  { keys = ":edit TESTS/demo_spec.lua<CR>", note = "the spec file" },
}

local function add(step)
  steps[#steps + 1] = step
end

---Right click on `text`, unfold "Testing" and click on `row`.
local function choose(text, row)
  add({ lua = ([[_G.click("right", %q)]]):format(text), note = "a right click on " .. text })
  add({
    wait = [[_G.place("Integrations") ~= nil and _G.place("Testing") ~= nil and (_G.place("Integrations")) < (_G.place("Testing"))]],
    timeout = 5000,
    note = "the menu is open, Testing stands below Integrations",
  })
  add({ lua = [[_G.click("left", "Testing")]], note = "a click on Testing" })
  add({
    wait = [[_G.place("Run the test here") ~= nil and _G.place("Test this file") ~= nil and _G.place("Show the last result") ~= nil]],
    timeout = 5000,
    note = "it unfolds: three rows",
  })
  add({ lua = ([[_G.click("left", %q)]]):format(row), note = "a click on " .. row })
end

choose('it("second"', "Run the test here")
add({
  wait = [[_G.said("all green: 1 passed") == 1]],
  timeout = 60000,
  note = "one case ran: the one that was clicked",
})
add({ expect = [[_G.floats() == 0]], note = "the menu is closed" })
choose('it("second"', "Test this file")
add({
  wait = [[_G.said("all green: 2 passed") == 1]],
  timeout = 60000,
  note = "both cases of the file ran",
})
choose('it("second"', "Show the last result")
add({
  wait = [[_G.floats() == 1 and _G.place("Run the test here") == nil and (function()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(w).relative ~= "" then
        local text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false), "\n")
        return text:find("pass", 1, true) ~= nil and text:find("just now", 1, true) ~= nil
      end
    end
  end)() == true]],
  timeout = 10000,
  note = "the float tells the result of the clicked case",
})
add({
  lua = [[for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then vim.api.nvim_win_close(w, true) end
  end]],
})

---Right click on `text`: the menu opens, but has no "Testing".
local function without(text, note)
  add({ lua = ([[_G.click("right", %q)]]):format(text), note = "a right click on " .. text })
  add({ wait = [[_G.place("Clipboard") ~= nil]], timeout = 5000, note = "the menu is open" })
  add({ expect = [[_G.place("Testing") == nil]], note = note })
  add({ input = "<Esc>", note = "close it" })
  add({ wait = [[_G.floats() == 0]], timeout = 5000 })
end

add({ keys = ":edit lua/x.lua<CR>", note = "a source file of the project" })
without("return { x", "no Testing in a source file")
add({ keys = ":edit TESTS/demo_spec.lua<CR>", note = "back in the spec" })
add({
  lua = [[require("testing").setup({ integrations = { ui_menu = false } })]],
  note = "switched off",
})
without('it("second"', "ui_menu = false: no Testing in the spec either")

return {
  id = "testing.menu-click-live",
  feature = "testing.menu",
  title = "A right click in a spec: Integrations > Testing runs the case, the file, and shows the last result",
  task = "testing.nvim/kontextmenue-beitrag-fuer-testing-nvim",
  engine = "rpc",
  sizes = { { rows = 40, cols = 110 } },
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
  steps = steps,
}
