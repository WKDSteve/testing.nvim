-- TESTS/testing/child_rpc_boot_prompt_spec.lua -- with `watch_prompts` a start that ends in a hit-enter prompt fails, on
-- Neovim 0.13 too: there the editor answers the boot request in the prompt, so the start passed.
--
-- The answers of 0.13 are given to the parent (`fixtures/child/answers_013.lua`): it shows what the parent makes of them,
-- not that 0.13 gives them. The real prompt at a start is in sheet_ui_before_enter_spec, on the Neovim that runs it.
-- @cache-allow spawn
return function(H)
  local ok = H.ok
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/child/support.lua")
  local answers = dofile(dir .. "/fixtures/child/answers_013.lua")
  local rpc = require("testing.rpc")

  ---@param got any
  ---@param want any
  ---@param msg string
  local function eq(got, want, msg)
    ok(
      vim.deep_equal(got, want),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(want), vim.inspect(got))
    )
  end

  ---Start a child whose editor answers as 0.<minor>, in these modes one after the other (the last one stays).
  ---@param minor integer
  ---@param modes string[]
  ---@param opts table
  ---@return table result Whether it started, the error, how often the mode was asked by a request that is not fast.
  local function start(minor, modes, opts)
    return answers.with(minor, function(state)
      state.mode = function()
        return #modes > 1 and table.remove(modes, 1) or modes[1]
      end
      local child, err = rpc.spawn(vim.tbl_extend("force", {
        root = S.repo,
        minit = S.minit,
        guard = false,
        trace_dir = S.new_dir(),
      }, opts))
      local queued = state.queued
      if child then
        child.kill()
      end
      return { child ~= nil, tostring(err), queued }
    end)
  end

  S.run(function()
    local WANT = "the child did not start: testing.rpc: the child shows a hit-enter prompt (mode r): "
      .. "its start (the minit, args or VimEnter) raised it"
    for _, ui in ipairs({ "before-enter", "after-start" }) do
      local r = start(13, { "r" }, { watch_prompts = true, ui = ui })
      eq(r[1], false, "0.13, " .. ui .. ": a start that ends in a prompt fails")
      ok(
        r[2]:find(WANT, 1, true) ~= nil,
        "0.13, " .. ui .. ": ... with the message of 0.12 (got " .. r[2] .. ")"
      )
      ok(not r[2]:find("nvim_get_mode", 1, true), "0.13, " .. ui .. ": ... without our request")
    end
    eq(start(13, { "n" }, { watch_prompts = true })[1], true, "0.13: no prompt, it starts")
    eq(
      start(13, { "r", "n" }, { watch_prompts = true })[1],
      true,
      "0.13: a hit-enter that is gone at the next look is no prompt"
    )
    local r = start(13, { "r" }, { watch_prompts = false })
    eq({ r[1], r[3] }, { true, 0 }, "0.13, not watched: it starts and no mode is asked")
    r = start(12, { "r" }, { watch_prompts = true })
    eq({ r[1], r[3] }, { true, 0 }, "0.12: a mode r without blocking is none, nothing is asked")
  end)
end
