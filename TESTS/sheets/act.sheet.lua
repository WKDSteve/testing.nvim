-- TESTS/sheets/act.sheet.lua -- `:Testing act` in a real (child) editor, the editor part of the hand run
-- `testing.nvim/handlauf-testing-act-im-echten-editor-quickfix-eintrag-curso`. A fixture project with two red cases
-- in one spec runs with `:Testing file`; its findings come from the real state of that run (`testing.act.findings`,
-- with a throwaway `areas.json` that releases the project). Then `:Testing act` picks the finding of the cursor line,
-- of the current quickfix entry, or offers a choice when neither points at one. A task is a dry run, a question, and
-- the engine again only after "Create"; a second time it says "already there" without a question. The AI gets a
-- hand-over file in testing's own state folder and the command in register `+`; nothing is started. A rule without a
-- rule id asks for the family.
--
-- The engines are recorders (`testing.bindings.act.engines`): the real tasks and rules CLIs are not part of this
-- sheet (a model or the rules agent stay a hand run). The questions of the editor (`vim.ui.select`, `vim.ui.input`,
-- the yes/no of `testing.bindings.act.ask`) answer from a script and record what they were asked.
return {
  id = "testing.act",
  feature = "testing.act",
  title = ":Testing act picks the finding of the cursor, the quickfix entry or a choice, and asks before writing",
  task = "testing.nvim/sheet-testing-act-im-editor",
  engine = "rpc",
  sizes = { { rows = 30, cols = 120 } },
  steps = {
    {
      note = "a fixture project with two red cases in one spec, a throwaway areas.json, recorders for the questions and the engines",
      lua = [==[
        dofile(vim.fn.getcwd() .. "/TESTS/sheets/_act_fixture.lua")({ late_verdict_ms = 1500 })
      ]==],
    },
    {
      lua = [[vim.cmd.edit(vim.fn.fnameescape(_G.sheet_root .. "/TESTS/demo_spec.lua")); _G.spec_win = vim.api.nvim_get_current_win(); vim.cmd("Testing file")]],
      note = ":Testing file in the spec's buffer",
    },
    {
      wait = [[_G.verdict_shown and #require("testing.state").load(_G.sheet_root).cases == 3]],
      timeout = 120000,
      note = "the run recorded the three cases and its verdict is shown (held back 1.5 s, as on a slow host)",
    },
    {
      expect = [[(function()
        local docs = assert(require("testing.act").findings(_G.sheet_root))
        _G.findings = docs
        return #docs == 2
      end)()]],
      note = "the real state gives two findings (the two red cases)",
    },
    {
      lua = [[vim.fn.setqflist({}, "r"); vim.cmd.cclose(); _G.act_at(3, { nil })]],
      note = "no quickfix entry, the cursor in the body of the first case (its line is 2): no single finding there",
    },
    {
      expect = [[_G.prompt_has(1, "which finding?") and _G.prompts[1].n == 2]],
      note = "two findings in the file and the cursor on neither line: the choice of both",
    },
    {
      lua = [[_G.act_at(2, { nil })]],
      note = "the cursor on the line of the first red case",
    },
    {
      expect = [[#_G.prompts == 1 and _G.prompt_has(1, "first breaks") and _G.prompt_has(1, "what?")]],
      note = "the cursor line: the first step (what?) names the first case",
    },
    {
      lua = [[vim.fn.setqflist({}, "r", {
        items = { { filename = _G.sheet_root .. "/TESTS/demo_spec.lua", lnum = 6, text = "second" } },
      }); vim.cmd("cc 1"); _G.act_at(2, { nil })]],
      note = "a quickfix list whose current entry is the second case, the cursor still on the first",
    },
    {
      expect = [[#_G.prompts == 1 and _G.prompt_has(1, "second breaks")]],
      note = "the quickfix entry wins over the cursor",
    },
    {
      lua = [[vim.fn.setqflist({}, "r"); _G.act_at(1, {
        function(items) for i, d in ipairs(items) do if tostring(d.title):find("second", 1, true) then return i end end end,
        nil,
      })]],
      note = "no quickfix entry, the cursor on the describe line: choose the second finding, then dismiss what?",
    },
    {
      expect = [[#_G.prompts == 2 and _G.prompt_has(1, "which finding?") and _G.prompt_has(2, "second breaks")]],
      note = "without a target: the choice, then what? names the chosen finding",
    },
    {
      lua = [[_G.task_calls, _G.asked, _G.answers = {}, {}, { 1 }; _G.act_at(2, { 1 })]],
      note = "task for the first case, answer Cancel",
    },
    {
      expect = [[#_G.asked == 1 and _G.asked[1]:find("would create a task", 1, true) ~= nil
        and #_G.task_calls == 1 and _G.task_calls[1].yes == false and next(_G.made) == nil]],
      note = "a dry run, then the question; Cancel: the engine never got yes",
    },
    {
      lua = [[_G.task_calls, _G.asked, _G.answers = {}, {}, { 2 }; _G.mark = #_G.noted + 1; _G.act_at(2, { 1 })]],
      note = "task again, answer Create",
    },
    {
      expect = [[#_G.asked == 1 and #_G.task_calls == 2 and _G.task_calls[2].yes == true
        and _G.noted_has("created task act-sheet/fix-", _G.mark)]],
      note = "Create: the engine gets yes and the task is created",
    },
    {
      lua = [[_G.task_calls, _G.asked, _G.answers = {}, {}, { 2 }; _G.mark = #_G.noted + 1; _G.act_at(2, { 1 })]],
      note = "task a third time for the same finding",
    },
    {
      expect = [[#_G.asked == 0 and #_G.task_calls == 1 and _G.noted_has("already there: act-sheet/fix-", _G.mark)]],
      note = "already there, without a question and without yes",
    },
    {
      lua = [[_G.asked, _G.answers, _G.started = {}, { 2 }, {}; _G.mark = #_G.noted + 1
        _G.clip["+"] = nil; _G.watch_starts(true); _G.act_at(6, { 3, 1 }); _G.watch_starts(false)]],
      note = "AI for the second case (how: agent), answer Write",
    },
    {
      expect = [[(function()
        if #_G.prompts == 2 and _G.prompt_has(2, "how?") then
          return true
        end
        -- which questions came instead, and what :Testing act said (a target it did not find asks for the finding)
        local seen = {}
        for _, p in ipairs(_G.prompts) do
          seen[#seen + 1] = ("%s (%d)"):format(tostring(p.prompt), p.n)
        end
        error(("prompts: %s; asked: %s; testing act said: %s"):format(
          table.concat(seen, " | "), table.concat(_G.asked, " | "),
          table.concat(vim.list_slice(_G.noted, _G.mark), " | ")))
      end)()]],
      note = "the AI has two steps: what, then how",
    },
    {
      expect = [[(function()
        local doc
        for _, d in ipairs(_G.findings) do
          if tostring(d.title):find("second", 1, true) then doc = d end
        end
        local file = require("testing.act").handoff_file(_G.sheet_root, doc.fp)
        _G.handoff = file
        if not vim.uv.fs_stat(file) then
          -- what :Testing act said instead (a write that failed names its reason)
          error(("no hand-over at %s; testing act said: %s"):format(
            file, table.concat(vim.list_slice(_G.noted, _G.mark), " | ")))
        end
        return true
      end)()]],
      note = "Write: the hand-over file is there",
    },
    {
      expect = [[(function()
        local state = require("testing.history").dir(_G.sheet_root)
        return _G.handoff:sub(1, #state + 1) == state .. "/"
          and _G.handoff:sub(1, #_G.sheet_root + 1) ~= _G.sheet_root .. "/"
      end)()]],
      note = "it lies in testing's state folder, not in the project",
    },
    {
      expect = [[(vim.fn.getreg("+"):find('claude "Read ', 1, true) ~= nil)
        and vim.fn.getreg("+"):find(_G.handoff, 1, true) ~= nil and _G.noted_has("register +", _G.mark)]],
      note = "the command for Claude Code is in register + and names the hand-over",
    },
    {
      expect = [[#_G.started == 0]],
      note = "nothing was started (no process, no job)",
    },
    {
      lua = [[_G.rule_calls, _G.inputs, _G.typed, _G.asked, _G.answers = {}, {}, { "lua" }, {}, { 1 }
        _G.act_at(2, { 2, 1 })]],
      note = "rule for the first case (how: form): a case finding has no rule id",
    },
    {
      expect = [[#_G.inputs == 1 and _G.inputs[1]:find("Rule family", 1, true) ~= nil
        and #_G.rule_calls == 1 and _G.rule_calls[1].family == "LUA" and _G.rule_calls[1].yes == false
        and #_G.asked == 1]],
      note = "the editor asks for the family, the dry run gets it (upper case), then the question before writing",
    },
  },
}
