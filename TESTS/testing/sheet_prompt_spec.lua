-- TESTS/testing/sheet_prompt_spec.lua -- prompts of the child editor (hit-enter, more, `confirm()`) in an rpc sheet.
-- While one is up the editor runs no call; a step `prompt = name` waits for it through `nvim_get_mode`, which it still
-- answers, `screen` reads it from what the attached UI was told, an `input` answers it, and any other step that runs
-- into it fails at once with its name and how to answer it, instead of the RPC timeout killing the child.
-- @cache-allow spawn
-- (it starts child editors)
---@diagnostic disable: missing-fields
return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      msg .. " (got " .. tostring(haystack):sub(1, 800) .. ")"
    )
  end
  local sheet = require("testing.sheet")
  local session_mod = require("testing.sheet.session")
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-prompt"
  vim.fn.mkdir(root .. "/TESTS", "p")
  local f = assert(io.open(root .. "/TESTS/minimal_init.lua", "wb"))
  f:write("vim.o.swapfile = false\n")
  f:close()

  ---@class Testing.SheetPromptSpec.Answer : Testing.Sheet.StepResult
  ---@field wall_ms number How long the step took on the wall clock (ms), measured here.

  ---Run a sheet step by step; every step's answer (with the screen after it) in order, and the result.
  local function stepped(t)
    local s = assert(sheet.validate(t))
    local session = session_mod.open(s, { root = root, ci = true, capture_screen = true })
    local answers = {}
    while session:peek() do
      local started = vim.uv.hrtime()
      local res = session:step() --[[@as Testing.SheetPromptSpec.Answer?]]
      if not res then
        break
      end
      res.wall_ms = (vim.uv.hrtime() - started) / 1e6
      answers[#answers + 1] = res
    end
    session:close()
    return answers, session:result()
  end
  local size = { { rows = 12, cols = 50 } }

  -- 1. hit-enter: wait for it, see it, answer it, go on ---------------------------------------------------------------
  do
    local answers, res = stepped({
      id = "p.hit-enter",
      title = "hit-enter",
      sizes = size,
      steps = {
        { input = [[:echo "a\nb\nc"<CR>]] },
        { prompt = "hit-enter", note = "the prompt is up" },
        { input = "<CR>" },
        { wait = "vim.api.nvim_get_mode().mode == 'n'" },
        { expect = "vim.fn.mode() == 'n'" },
      },
    })
    eq(
      res.status,
      "pass",
      "a sheet that answers its prompt is green: " .. vim.inspect(res.failures)
    )
    local seen = table.concat(answers[2].screen or {}, "\n")
    has(seen, "Press ENTER", "the screen of the prompt step shows the prompt (read from the UI)")
    has(seen, "b", "... with the message")
  end

  -- 2. a step that runs into the prompt fails at once, with what to do, and the child lives -----------------------------
  do
    local answers, res = stepped({
      id = "p.stuck",
      title = "stuck",
      sizes = size,
      steps = {
        { input = [[:echo "a\nb\nc"<CR>]] },
        { settle = 200 },
        { wait = "vim.g.never == 1", timeout = 5000 },
      },
    })
    eq(res.status, "fail", "the step fails")
    local failed = answers[#answers]
    has(
      failed.reason,
      'the child shows a hit-enter prompt; answer it with { input = "<CR>" }',
      "it says which prompt and how to answer it"
    )
    has(
      failed.reason,
      "(the screen says: ",
      "... and quotes the screen, which names the message behind it"
    )
    has(failed.reason, "Press ENTER", "... up to the prompt line")
    ok(
      not tostring(failed.reason):find("died", 1, true),
      "no child died: " .. tostring(failed.reason)
    )
    ok(failed.wall_ms < 4000, ("it does not wait for a timeout (%d ms)"):format(failed.wall_ms))
    has(
      table.concat(failed.screen or {}, "\n"),
      "Press ENTER",
      "the screen after it shows the prompt"
    )
  end

  -- 3. confirm() and the more prompt ------------------------------------------------------------------------------------
  do
    local _, res = stepped({
      id = "p.confirm",
      title = "confirm",
      sizes = size,
      steps = {
        { input = [[:let g:answer = confirm("Save?", "&Yes\n&No")<CR>]] },
        { prompt = "confirm" },
        { input = "n" },
        { wait = "vim.g.answer == 2" },
        { lua = "vim.o.more = true" },
        { input = [[:for i in range(1, 60) | echo i | endfor<CR>]] },
        { prompt = "more" },
        { input = "q" },
        { wait = "vim.api.nvim_get_mode().mode == 'n'" },
      },
    })
    eq(res.status, "pass", "confirm and more are answered: " .. vim.inspect(res.failures))
  end

  -- 3b. with prompts = "real" a confirm from Lua reaches the prompt too (by default it answers "cancelled" at once) -----
  do
    local _, res = stepped({
      id = "p.lua-confirm",
      title = "lua confirm",
      prompts = "real",
      sizes = size,
      steps = {
        { input = [[:lua vim.g.answer = vim.fn.confirm("Delete?", "&Yes\n&No")<CR>]] },
        { prompt = "confirm", timeout = 5000 },
        { input = "y" },
        { wait = "vim.g.answer == 1" },
      },
    })
    eq(res.status, "pass", "vim.fn.confirm from Lua is answered: " .. vim.inspect(res.failures))
    local _, bad =
      sheet.validate({ id = "x", title = "T", prompts = "yes", steps = { { lua = "x()" } } })
    ok(
      tostring(bad):find('prompts is "cancel" or "real"', 1, true) ~= nil,
      "prompts: " .. tostring(bad)
    )
  end

  -- 4. a prompt that does not come, and the wrong one -------------------------------------------------------------------
  do
    local answers, res = stepped({
      id = "p.none",
      title = "none",
      sizes = size,
      steps = { { prompt = "hit-enter", timeout = 150 } },
    })
    eq(res.status, "fail", "no prompt: the step fails")
    has(answers[1].reason, "no hit-enter prompt after 150 ms", "... and says so")
    local wrong = stepped({
      id = "p.wrong",
      title = "wrong",
      sizes = size,
      steps = {
        { input = [[:echo "a\nb\nc"<CR>]] },
        { prompt = "confirm", timeout = 300 },
      },
    })
    has(wrong[2].reason, "(the child shows a hit-enter prompt)", "another prompt is named")
  end

  -- 6. a hit-enter state the editor only passes is no prompt ----------------------------------------------------------
  -- While the editor still works through keys (`keys` feeds with `x`) it can stand in mode `r` for a moment without
  -- waiting for input (`blocking` false): the keys end it by themselves, so a call that waits then must not fail.
  -- Seen live: tasks.nvim's sheet `tasks.dashboard-follows-vault-switch` (`:TasksVault switch` with a Snacks picker)
  -- failed its keys step on it. `confirm()` reads its answer without `blocking`, so only hit-enter needs it.
  do
    local rpc = require("testing.rpc")
    eq(rpc.prompt_mode({ mode = "r", blocking = false }), nil, "mode r without blocking: no prompt")
    eq(
      rpc.prompt_mode({ mode = "r", blocking = true }),
      "r",
      "mode r that waits for input: hit-enter"
    )
    eq(rpc.prompt_mode({ mode = "rm", blocking = true }), "rm", "the more prompt")
    eq(rpc.prompt_mode({ mode = "r?", blocking = false }), "r?", "confirm() without blocking")
    eq(rpc.prompt_mode({ mode = "n", blocking = true }), nil, "normal mode: no prompt")
    eq(rpc.prompt_mode(nil), nil, "no answer: no prompt")
    -- Neovim 0.13+ processes requests in a waiting hit-enter and reports `blocking` false there too: a request that is
    -- not fast tells it from the state the editor only passes (answered in the prompt: still `r`; after the keys: not)
    local asked = 0
    local function answers(mode)
      return function()
        asked = asked + 1
        return mode
      end
    end
    eq(
      rpc.waiting_prompt({ mode = "r", blocking = false }, true, answers("r")),
      "r",
      "0.13: a hit-enter that waits (the request is answered in it): hit-enter"
    )
    eq(
      rpc.waiting_prompt({ mode = "r", blocking = false }, true, answers("n")),
      nil,
      "0.13: a hit-enter the keys end: no prompt"
    )
    eq(asked, 2, "0.13: ... each asked once more")
    eq(
      rpc.waiting_prompt({ mode = "r", blocking = false }, false, answers("r")),
      nil,
      "before 0.13: mode r without blocking stays no prompt"
    )
    eq(
      rpc.waiting_prompt({ mode = "r", blocking = true }, true, answers("n")),
      "r",
      "blocking: hit-enter"
    )
    eq(rpc.waiting_prompt({ mode = "rm", blocking = false }, true, answers("n")), "rm", "more")
    eq(
      rpc.waiting_prompt({ mode = "n", blocking = false }, true, answers("r")),
      nil,
      "normal: none"
    )
    eq(asked, 2, "... and only mode r without blocking asks")
  end

  -- 5. the screen from the UI is the screen of the child ----------------------------------------------------------------
  do
    local child = assert(require("testing.rpc").spawn({
      root = root,
      minit = root .. "/TESTS/minimal_init.lua",
      size = { rows = 10, cols = 40 },
      guard = false,
      watch_prompts = true,
    }))
    child.lua([[
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two wide 世界", "three" })
      vim.o.laststatus = 2
      vim.cmd("normal! G$")
      local buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "float" })
      vim.api.nvim_open_win(buf, false, { relative = "editor", row = 2, col = 10, width = 8, height = 1, border = "single" })
      for i = 1, 30 do vim.api.nvim_buf_set_lines(0, -1, -1, false, { "line " .. i }) end
      vim.cmd("normal! G")
    ]])
    local real = child.screen()
    local same = vim.wait(2000, function()
      local ui = child.ui_screen(real.mode)
      return ui ~= nil
        and vim.deep_equal(ui.lines, real.lines)
        and vim.deep_equal(ui.attrs, real.attrs)
        and vim.deep_equal(ui.cursor, real.cursor)
    end, 20)
    local ui = child.ui_screen(real.mode) or {}
    ok(
      same,
      ("the UI's screen is the child's: %s\nvs\n%s"):format(
        table.concat(ui.lines or {}, "\n"),
        table.concat(real.lines, "\n")
      )
    )
    eq(ui.cursor, real.cursor, "... the cursor too")
    eq(child.prompt(), nil, "no prompt")
    -- a real hit-enter prompt, on whichever Neovim runs the spec (0.13+: `blocking` false, `M.waiting_prompt`)
    child.input([[:echo "a\nb\nc"<CR>]])
    ok(
      vim.wait(3000, function()
        return child.prompt() == "r"
      end, 50),
      "a hit-enter that waits for input: child.prompt() sees it"
    )
    child.input("<CR>")
    ok(
      vim.wait(3000, function()
        return child.prompt() == nil
      end, 50),
      "answered: no prompt"
    )
    -- the watch does not touch a call that is not held back
    eq(child.lua_get("1 + 1"), 2, "a call goes through")
    child.kill()
  end

  -- 5b. a redraw during a `confirm()` --------------------------------------------------------------------------------------
  -- A callback of the child that redraws while the prompt is up sends a picture without the line of the choices (the
  -- cursor in column 1); the editor draws the line again when the callback is done. The callback stays in between here
  -- until it is told to go on, what a busy machine did by chance to a `screen` step behind `prompt = "confirm"`.
  do
    local rpc = require("testing.rpc")
    local child = assert(rpc.spawn({
      root = root,
      minit = root .. "/TESTS/minimal_init.lua",
      size = { rows = 10, cols = 40 },
      guard = false,
      prompts = "real",
      watch_prompts = true,
    }))
    child.screen()
    child.lua([[
      vim.api.nvim_create_autocmd("CmdlineEnter", { callback = function()
        if vim.api.nvim_get_mode().mode ~= "r?" then return end
        vim.g.go = 0
        vim.schedule(function()
          vim.cmd("redraw")
          vim.wait(20000, function() return vim.g.go == 1 end, 5)
        end)
      end })
    ]])
    local function ask()
      child.input([[:let g:answer = confirm("Save?", "&Yes\n&No")<CR>]])
      ok(
        vim.wait(10000, function()
          local ui = child.ui_screen()
          return child.prompt() == "r?" and ui ~= nil and ui.cursor.col == 1
        end, 5),
        "the picture without the choices is there while the child is in the prompt"
      )
    end
    local function go_on()
      child.exec_async("vim.g.go = 1", {}, function() end)
    end

    ask()
    vim.defer_fn(go_on, 100)
    has(child.screen().text, "[Y]es, (N)o:", "screen() waits for the line with the choices")
    child.input("n")
    ok(
      vim.wait(10000, function()
        return child.prompt() == nil
      end, 5),
      "the prompt is answered"
    )
    eq(child.lua_get("vim.g.answer"), 2, "... with No")

    -- the wait has an end: the picture there is
    local limit = rpc.PROMPT_DRAW_MS
    rpc.PROMPT_DRAW_MS = 50
    ask()
    local shot = child.screen()
    rpc.PROMPT_DRAW_MS = limit
    ok(not shot.text:find("(N)o", 1, true), "after the time limit: the picture without the choices")
    child.kill()

    local function drawn(line, col, above)
      local cells = { vim.split(above or "    ", ""), vim.split(line, "") }
      return rpc._prompt_drawn({ cursor = { row = 2, col = col }, cells = cells })
    end
    eq(drawn("ab: ", 4), true, "the cursor behind the text")
    eq(drawn("    ", 1), false, "an empty line")
    eq(drawn("    ", 3), false, "blanks before the cursor")
    eq(drawn("    ", 1, "abc:"), true, "a text that fills its line")
  end

  vim.fn.delete(root, "rf")
end
