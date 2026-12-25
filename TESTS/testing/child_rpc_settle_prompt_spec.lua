-- TESTS/testing/child_rpc_settle_prompt_spec.lua -- REAL child editors: `settle` in front of a hit-enter prompt is never
-- "idle". Up to Neovim 0.12 the prompt holds the probe back; from 0.13 the editor answers it there and reports
-- `blocking` false (news.txt, "The hit-enter prompt processes events"), and settle said true.
--
-- Part 1 is a real prompt, with the same expectation on every version. Part 2 gives an older editor the answers of
-- 0.13: the mode in the child (`vim.api.nvim_get_mode`) and the answers to the parent (`nvim_get_mode`,
-- the version in the answer of the boot request) on the wire. It shows what settle makes of these answers, not that 0.13 gives them.
-- @cache-allow spawn
-- (it starts child editors)
---@diagnostic disable: duplicate-set-field
return function(H)
  local ok = H.ok
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/child/support.lua")
  local wire_mod = require("testing.rpc.wire")
  local PROMPT = "hit-enter prompt (mode r)"
  local WATCHED = "testing.rpc: the child shows a " .. PROMPT

  ---@param got any
  ---@param needle string
  ---@param msg string
  local function has(got, needle, msg)
    ok(tostring(got):find(needle, 1, true) ~= nil, msg .. " (got " .. tostring(got) .. ")")
  end

  ---A child that gives the answers of Neovim 0.13 in a hit-enter. `modes(...)` lists what the child's own
  ---`nvim_get_mode` answers next: a settle probe reads one, and the request `child.prompt()` confirms with another.
  ---@param watch boolean
  ---@param minor? integer The version the child names (default 13).
  ---@return table child
  ---@return fun(first: string[], rest: string) modes
  local function child_013(watch, minor)
    local new = wire_mod.new
    wire_mod.new = function(o)
      local w = new(o)
      local asked = {}
      function w:request(method, args, on_done)
        local id, err = getmetatable(self).__index.request(self, method, args, on_done)
        if id then
          local boot = method == "nvim_exec_lua" and args[1]:find("install(...)", 1, true)
          asked[id] = boot and "boot" or method
        end
        return id, err
      end
      function w:_dispatch(msg)
        local method = msg[1] == 1 and asked[msg[2]]
        if method == "nvim_get_mode" then
          msg[4] = { mode = "r", blocking = false }
        elseif method == "boot" and type(msg[4]) == "table" then
          msg[4].nvim = ("0.%d.0"):format(minor or 13)
        end
        return getmetatable(self).__index._dispatch(self, msg)
      end
      return w
    end
    local spawned, c = pcall(S.spawn, { minit = S.minit, watch_prompts = watch })
    wire_mod.new = new
    assert(spawned, c)
    return c,
      function(first, rest)
        c.lua(
          [[
            local first, rest = ...
            _G.real_mode = _G.real_mode or vim.api.nvim_get_mode
            vim.api.nvim_get_mode = function()
              return { mode = table.remove(first, 1) or rest, blocking = false }
            end
          ]],
          first,
          rest
        )
      end
  end

  S.run(function()
    -- 1. a real prompt, on the Neovim that runs the spec ----------------------------------------------------------------
    for _, watch in ipairs({ true, false }) do
      local name = "real prompt, watch_prompts = " .. tostring(watch)
      local c = S.spawn({ minit = S.minit, watch_prompts = watch })
      c.screen()
      c.input(":echo 'one' | echo 'two' | echo 'three'<CR>")
      ok(
        S.wait(5000, function()
          return c.prompt() == "r"
        end),
        name .. ": the child stands in it"
      )
      local called, settled, why = pcall(c.settle, watch and 1500 or 300)
      ok(not (called and settled == true), name .. ": settle does not call it idle")
      if watch then
        ok(not called, name .. ": settle raises")
        has(settled, WATCHED, name .. ": ... the prompt's message")
        c.input("<CR>")
        ok(c.settle(5000), name .. ": answered, the child settles")
      elseif called then
        has(why, PROMPT, name .. ": the reason names the prompt")
      else
        has(settled, "timed out", name .. ": the prompt held the probe back to its timeout")
      end
    end

    -- 2. the answers of 0.13, on any version -----------------------------------------------------------------------------
    do
      local c, modes = child_013(true)
      modes({}, "r")
      local called, err = pcall(c.settle, 1500)
      ok(not called, "0.13, watched: settle raises")
      has(err, WATCHED, "0.13, watched: ... the message of 0.12")
      has(err, "waits behind it until it is answered", "0.13, watched: ... all of it")
    end
    do
      local c, modes = child_013(false)
      modes({}, "r")
      ok(
        vim.deep_equal(
          c.lua("return require('testing.child.rpc_boot').settle_state()"),
          { prompt = "r" }
        ),
        "the child reports a mode r without blocking"
      )
      local settled, why = c.settle(100)
      ok(settled == false, "0.13, not watched: settle answers false")
      ok(
        why == "not idle after 100 ms: " .. PROMPT,
        "0.13, not watched: ... and names the prompt (got " .. tostring(why) .. ")"
      )
      settled, why = c.settle(0)
      ok(settled == false, "0.13, not watched: without any time too")
      has(why, PROMPT, "0.13, not watched: ... by its name")
      has(
        select(2, pcall(c.settle, 50, { raise = true })),
        PROMPT,
        "0.13, not watched: raise = true raises it"
      )
      ok(c.lua_get("1 + 1") == 2, "0.13, not watched: the child lives on")

      -- the keys were still running: the confirming request finds another mode
      modes({ "r", "n" }, "n")
      ok(c.settle(1500), "0.13: a hit-enter the keys end is no prompt")
      -- one probe met a prompt, the next one did not
      modes({ "r", "r" }, "n")
      ok(c.settle(1500), "0.13: a prompt in one probe alone does not count")
      modes({ "r", "r", "n", "r", "r" }, "n")
      ok(c.settle(1500), "0.13: ... nor in two that do not follow each other")
    end
    -- before 0.13 a mode r without blocking is one the editor passes: as it was
    do
      local c, modes = child_013(true, 12)
      modes({}, "r")
      ok(c.settle(1500), "0.12: a mode r without blocking is no prompt")
    end
  end)
end
