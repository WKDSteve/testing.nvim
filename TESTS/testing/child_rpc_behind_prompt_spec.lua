-- TESTS/testing/child_rpc_behind_prompt_spec.lua -- with `watch_prompts` no call and no step of a sheet goes on behind an
-- open hit-enter prompt. Up to Neovim 0.12 the prompt holds the call back; from 0.13 the editor runs it there and
-- answers, so a sheet went on in front of the prompt as if there were none.
--
-- Part 1 is a real prompt, with the same expectation on every version. Part 2 gives the parent the answers of 0.13
-- (`fixtures/child/answers_013.lua`). It shows what the parent makes of them, not that 0.13 gives them, nor in which
-- order it answers a call and the request in front of it.
-- @cache-allow spawn time
-- (it starts child editors; the clock only bounds how long a failure may take)
return function(H)
  local ok = H.ok
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/child/support.lua")
  local answers = dofile(dir .. "/fixtures/child/answers_013.lua")
  local sheet, sessions = require("testing.sheet"), require("testing.sheet.session")
  local ECHO = [[:echo "a\nb\nc"<CR>]]
  local WATCHED = "testing.rpc: the child shows a hit-enter prompt (mode r)"
  local STEP = 'the child shows a hit-enter prompt; answer it with { input = "<CR>" }'

  ---@param got any
  ---@param needle string
  ---@param msg string
  local function has(got, needle, msg)
    ok(tostring(got):find(needle, 1, true) ~= nil, msg .. " (got " .. tostring(got) .. ")")
  end
  ---@param got any
  ---@param want any
  ---@param msg string
  local function eq(got, want, msg)
    ok(
      vim.deep_equal(got, want),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(want), vim.inspect(got))
    )
  end

  local root = S.new_dir()
  vim.fn.mkdir(root .. "/TESTS", "p")
  vim.fn.writefile({ "vim.o.swapfile = false" }, root .. "/TESTS/minimal_init.lua")

  ---Run a sheet step by step.
  ---@param steps table[]
  ---@param each? fun(done: integer) Called with the number of steps that have run, before the next one.
  ---@return string status
  ---@return table last The answer of the last step that ran.
  ---@return integer ran
  local function run_sheet(steps, each)
    local s = assert(sheet.validate({
      id = "p.behind",
      title = "behind",
      sizes = { { rows = 12, cols = 50 } },
      steps = steps,
    }))
    local session = sessions.open(s, { root = root, ci = true })
    local last, ran = {}, 0
    while session:peek() do
      if each then
        each(ran)
      end
      local res = session:step()
      if not res then
        break
      end
      last, ran = res, ran + 1
    end
    session:close()
    return session:result().status, last, ran
  end

  local BEHIND = {
    { "lua", { lua = "vim.g.x = 1" } },
    { "expect", { expect = "true" } },
    { "wait", { wait = "true", timeout = 5000 } },
    { "keys", { keys = "ix<Esc>" } },
  }

  S.run(function()
    -- 1. a real prompt, on the Neovim that runs the spec ----------------------------------------------------------------
    for _, step in ipairs(BEHIND) do
      local status, last, ran = run_sheet({ { input = ECHO }, { prompt = "hit-enter" }, step[2] })
      eq(status, "fail", "real prompt: a step " .. step[1] .. " behind it fails")
      eq(ran, 3, "real prompt: ... it, not one before")
      has(last.reason, STEP, "real prompt: ... and says how to answer it")
    end
    eq((run_sheet({
      { input = ECHO },
      { prompt = "hit-enter" },
      { input = "<CR>" },
      { wait = "vim.api.nvim_get_mode().mode == 'n'" },
      { expect = "true" },
    })), "pass", "real prompt: input and prompt go on, and every step once it is answered")
    do
      local c = S.spawn({ minit = S.minit, watch_prompts = true })
      c.screen()
      c.input(ECHO)
      ok(
        S.wait(5000, function()
          return c.prompt() == "r"
        end),
        "real prompt: the child stands in it"
      )
      local called, err = pcall(c.lua, "return 41 + 1")
      ok(not called, "real prompt: a call behind it raises")
      has(
        err,
        WATCHED .. ": return 41 + 1 waits behind it",
        "real prompt: ... the prompt's message"
      )
      has(c.screen().text, "Press ENTER", "real prompt: the screen can be read")
      c.input("<CR>")
      ok(
        S.wait(5000, function()
          return c.prompt() == nil
        end),
        "real prompt: answered"
      )
      eq(c.lua("return 41 + 1"), 42, "real prompt: then a call goes through")
      -- a call that causes the prompt itself is held back by it
      called, err = pcall(c.lua, [[vim.cmd('echo "a\\nb\\nc"') return "done"]])
      ok(not called, "real prompt: a call that causes it raises too")
      has(err, WATCHED, "real prompt: ... the prompt's message")
    end

    -- 2. the answers of 0.13, on any version -----------------------------------------------------------------------------
    answers.with(13, function(state)
      for _, step in ipairs(BEHIND) do
        state.mode = "n"
        local status, last, ran = run_sheet({ { input = "l" }, step[2] }, function(done)
          state.mode = done == 0 and "n" or "r"
        end)
        eq({ status, ran }, { "fail", 2 }, "0.13: a step " .. step[1] .. " behind a prompt fails")
        has(last.reason, STEP, "0.13: ... and says how to answer it")
      end
      -- the prompt comes up while the step waits: its message, not the timeout
      state.mode = "n"
      local polls = 0
      local status, last = run_sheet({ { wait = "false", timeout = 8000 } }, function()
        state.mode = function(kind)
          polls = polls + (kind == "queued" and 1 or 0)
          return polls > 5 and "r" or "n"
        end
      end)
      eq(status, "fail", "0.13: a prompt during a wait fails it")
      has(last.reason, STEP, "0.13: ... with the prompt, not the timeout")
    end)

    answers.with(13, function(state)
      local c = S.spawn({ minit = S.minit, watch_prompts = true })
      eq(c.lua("return 41 + 1"), 42, "0.13: no prompt, a call goes through")
      state.mode = "r"
      local called, err = pcall(c.lua, "return 41 + 1")
      ok(not called, "0.13: a call the prompt lets through raises")
      has(err, WATCHED .. ": return 41 + 1 waits behind it", "0.13: ... the message of 0.12")
      eq(c.prompt(), "r", "0.13: prompt() still answers")
      ok(c.input("l") == 1, "0.13: input still goes through")

      ---The answers in their order; the last one stays.
      ---@param modes string[]
      local function in_order(modes)
        state.mode = function()
          return #modes > 1 and table.remove(modes, 1) or modes[1]
        end
      end
      -- keys that pass a hit-enter: found once, gone the next time
      in_order({ "r", "n" })
      eq(c.lua("return 1"), 1, "0.13: found in front of the call alone, it is no prompt")
      in_order({ "r", "r", "n" })
      eq(c.lua("return 2"), 2, "0.13: ... nor when the second look does not confirm it")

      -- a call that causes the prompt is held back in it: no prompt in front of it, one while it waits
      in_order({ "n", "r" })
      local started = vim.uv.hrtime()
      called, err = pcall(c.lua, "vim.wait(4000) return 'done'")
      ok(not called, "0.13: a call that causes the prompt raises")
      has(err, WATCHED, "0.13: ... the prompt's message")
      ok((vim.uv.hrtime() - started) / 1e6 < 3000, "0.13: ... at once, not when it ends")
    end)
    answers.with(13, function(state)
      local c = S.spawn({ minit = S.minit, watch_prompts = true })
      -- while it waits, the keys pass a hit-enter
      local modes = { "n", "r", "n" }
      state.mode = function()
        return #modes > 1 and table.remove(modes, 1) or modes[1]
      end
      eq(c.lua("vim.wait(300) return 'done'"), "done", "0.13: a passing hit-enter ends no call")
      -- without the watch nothing is asked and nothing raised
      local free = S.spawn({ minit = S.minit, watch_prompts = false })
      state.mode, state.queued = "r", 0
      eq(free.lua("return 41 + 1"), 42, "0.13, not watched: a call goes through")
      eq(state.queued, 0, "0.13, not watched: ... and no mode is asked")
    end)
    -- up to 0.12 a call asks nothing in front of it
    answers.with(12, function(state)
      local c = S.spawn({ minit = S.minit, watch_prompts = true })
      state.mode, state.queued = "r", 0
      eq(c.lua("return 41 + 1"), 42, "0.12: a mode r without blocking is no prompt")
      eq(state.queued, 0, "0.12: ... and nothing is asked in front of a call")
    end)
  end)
end
