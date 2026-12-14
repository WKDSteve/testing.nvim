-- TESTS/sheets/act-tasks-live.sheet.lua -- `:Testing act` to a task with the REAL tasks engine (the CLI of tasks.nvim)
-- and a throwaway vault: a dry run and the question first (Cancel writes nothing into the vault), Create writes the
-- task, a second `:Testing act` on the same finding says "already there" without a question. The fixture is the one of
-- `act.sheet.lua` (`_act_fixture.lua`), without the tasks recorder. No `feature`: it needs a tasks.nvim checkout next to
-- this repository (`$TASKS_NVIM_DIR`, `.deps/tasks.nvim`, a sibling), which the hosted CI does not provide.
return {
  id = "testing.act-tasks-live",
  title = ":Testing act creates a task in a throwaway vault through the real tasks engine, once",
  task = "testing.nvim/sheet-testing-act-im-editor",
  engine = "rpc",
  sizes = { { rows = 30, cols = 120 } },
  requires = {
    {
      lua = [[(function()
        local found = require("testing.deps").resolve("tasks.nvim", vim.fn.getcwd(), { marker = "lua/tasks_nvim" })
        if found and found.dir and vim.uv.fs_stat(found.dir .. "/scripts/tasks.lua") then
          _G.tasks_nvim_dir = found.dir
          return true
        end
        -- a worktree of this repository (`<repos>/testing.nvim/.claude/worktrees/<name>`): a sibling further up
        local dir = vim.fs.normalize(vim.fn.getcwd())
        for _ = 1, 6 do
          local parent = vim.fs.dirname(dir)
          if not parent or parent == dir then
            break
          end
          dir = parent
          if vim.uv.fs_stat(dir .. "/tasks.nvim/scripts/tasks.lua") then
            _G.tasks_nvim_dir = dir .. "/tasks.nvim"
            return true
          end
        end
        return false
      end)()]],
      reason = "needs a tasks.nvim checkout ($TASKS_NVIM_DIR, .deps/tasks.nvim or a sibling of this repository)",
    },
  },
  steps = {
    {
      note = "the act fixture without the tasks recorder; a throwaway vault whose area is the fixture's repository",
      lua = [==[
        dofile(vim.fn.getcwd() .. "/TESTS/sheets/_act_fixture.lua")({ real_tasks = true })
        local vault = _G.sheet_root .. "-vault"
        _G.area_dir = vault .. "/" .. vim.fs.basename(_G.sheet_root)
        vim.fn.mkdir(_G.area_dir .. "/ROADMAP/tasks", "p")
        vim.env.TASKS_VAULT = vault
        vim.env.TASKS_NVIM_DIR = _G.tasks_nvim_dir
        ---The task files of the throwaway vault.
        function _G.vault_tasks()
          return vim.fn.globpath(_G.area_dir .. "/ROADMAP/tasks", "*.md", false, true)
        end
      ]==],
    },
    {
      lua = [[vim.cmd.edit(vim.fn.fnameescape(_G.sheet_root .. "/TESTS/demo_spec.lua")); _G.spec_win = vim.api.nvim_get_current_win(); vim.cmd("Testing file")]],
      note = ":Testing file in the spec's buffer",
    },
    {
      wait = [[_G.verdict_shown and #require("testing.state").load(_G.sheet_root).cases == 3]],
      timeout = 120000,
      note = "the run recorded the three cases and its verdict is shown (the quickfix list is there)",
    },
    {
      lua = [[vim.fn.setqflist({}, "r"); _G.asked, _G.answers = {}, { 1 }; _G.act_at(2, { 1 })]],
      timeout = 60000,
      note = "task for the first red case (the cursor on its line), answer Cancel",
    },
    {
      expect = [[#_G.asked == 1 and _G.asked[1]:find("would create a task", 1, true) ~= nil and #_G.vault_tasks() == 0]],
      note = "the engine's dry run, the question; Cancel: the vault stays empty",
    },
    {
      lua = [[_G.asked, _G.answers = {}, { 2 }; _G.mark = #_G.noted + 1; _G.act_at(2, { 1 })]],
      timeout = 60000,
      note = "task again, answer Create",
    },
    {
      expect = [[#_G.asked == 1 and #_G.vault_tasks() == 1 and _G.noted_has("created task", _G.mark)]],
      note = "Create: one task file in the vault",
    },
    {
      expect = [[table.concat(vim.fn.readfile(_G.vault_tasks()[1]), "\n"):find("testing-finding:", 1, true) ~= nil]],
      note = "the task names the finding (testing-finding:<fp>), the way back of testing act --list",
    },
    {
      lua = [[_G.asked, _G.answers = {}, { 2 }; _G.mark = #_G.noted + 1; _G.act_at(2, { 1 })]],
      timeout = 60000,
      note = "task a third time for the same finding",
    },
    {
      expect = [[#_G.asked == 0 and #_G.vault_tasks() == 1 and _G.noted_has("already there", _G.mark)]],
      note = "already there: no question, still one task",
    },
  },
}
