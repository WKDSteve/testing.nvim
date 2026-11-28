---@diagnostic disable: need-check-nil, missing-fields
-- TESTS/testing/sheet_ui_before_enter_spec.lua -- when an rpc child gets its UI (`ui` of a sheet, `testing.rpc` `ui`):
-- by default after its start (`nvim_list_uis()` is empty at VimEnter), with `ui = "before-enter"` before it sources its
-- startup files, as a start in a terminal: the args and VimEnter see the UI, a restart too, the asynchronous start
-- too, and a hit-enter prompt at startup fails the start at once with the prompt's name.
-- @cache-allow time
-- (the clock only bounds how long the failed start may take; it decides nothing else)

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
  local rpc = require("testing.rpc")
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/child/support.lua")
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-sheets-ui"
  vim.fn.mkdir(root .. "/TESTS/sheets", "p")

  -- what the startup sees: the UIs at VimEnter and in a `+cmd` of the command line
  local ARGS = {
    "--cmd",
    "autocmd VimEnter * let g:uis_at_enter = len(nvim_list_uis())",
    "+let g:uis_in_cmd = len(nvim_list_uis())",
  }

  local function sheet_with(ui, steps)
    local s, err = sheet.validate({
      id = "ui-" .. tostring(ui),
      title = "ui",
      minit = S.minit,
      ui = ui,
      args = ARGS,
      steps = steps,
      sizes = { { rows = 20, cols = 60 } },
    })
    assert(s, err)
    return s
  end

  S.run(function()
    -- "validate: after-start and before-enter, for an rpc sheet only"
    do
      for _, value in ipairs({ "after-start", "before-enter" }) do
        ok(
          sheet.validate({ id = "a", title = "T", ui = value, steps = { { keys = "x" } } }),
          "ui = " .. value .. " is accepted"
        )
      end
      local _, err =
        sheet.validate({ id = "a", title = "T", ui = "early", steps = { { keys = "x" } } })
      has(err, 'ui is "after-start" or "before-enter"', "an unknown value is refused")
      _, err = sheet.validate({
        id = "a",
        title = "T",
        engine = "browser",
        ui = "before-enter",
        steps = { { open = "x" } },
      })
      has(err, "for an rpc sheet", "ui of a browser sheet is refused")
    end

    -- "before-enter: VimEnter, the args and a restart see the UI of the sheet's size"
    do
      local s = sheet_with("before-enter", {
        { expect = "vim.g.uis_at_enter == 1", note = "one UI at VimEnter" },
        { expect = "vim.g.uis_in_cmd == 1", note = "one UI in a +cmd of the args" },
        { expect = "vim.o.columns == 60 and vim.o.lines == 20", note = "the sheet's size" },
        { restart = true },
        { expect = "vim.g.uis_at_enter == 1", note = "the restart has its UI at VimEnter too" },
      })
      local r = sheet.run(s, { root = root, ci = false, update = false })
      eq({ r.ok, r.status, r.failures }, { true, "pass", {} }, "every step passes")
    end

    -- "default: the UI comes after the start (VimEnter sees none)"
    do
      local s = sheet_with(nil, {
        { expect = "vim.g.uis_at_enter == 0", note = "no UI at VimEnter" },
        { expect = "vim.g.uis_in_cmd == 0", note = "none in the args" },
        { expect = "#vim.api.nvim_list_uis() == 1", note = "attached before the first step" },
      })
      local r = sheet.run(s, { root = root, ci = false, update = false })
      eq({ r.ok, r.status, r.failures }, { true, "pass", {} }, "every step passes")
    end

    -- "rpc: the asynchronous start attaches the UI before the boot as well"
    do
      local done, child, err = false, nil, nil
      rpc.spawn_async({
        root = S.repo,
        minit = S.minit,
        guard = false,
        ui = "before-enter",
        args = ARGS,
        size = { rows = 15, cols = 50 },
        trace_dir = S.new_dir(),
      }, function(c, e)
        done, child, err = true, c, e
      end)
      ok(
        vim.wait(30000, function()
          return done
        end, 10),
        "the asynchronous start answers"
      )
      ok(child ~= nil, "it started: " .. tostring(err))
      if child then
        eq(
          child.lua_get("{ vim.g.uis_at_enter, vim.o.columns }"),
          { 1, 50 },
          "one UI of the size at VimEnter"
        )
        child.kill()
      end
    end

    -- "rpc: a hit-enter prompt at startup fails the start at once with the prompt's name"
    do
      local t0 = vim.uv.hrtime()
      local child, err = rpc.spawn({
        root = S.repo,
        minit = S.minit,
        guard = false,
        ui = "before-enter",
        watch_prompts = true,
        boot_timeout_ms = 15000,
        args = { "+echo 'one' | echo 'two' | echo 'three'" },
        trace_dir = S.new_dir(),
      })
      if child then
        child.kill()
      end
      ok(child == nil, "the start fails")
      has(err, "hit-enter prompt", "the failure names the prompt")
      has(
        err,
        "its start (the minit, args or VimEnter) raised it",
        "... says the start raised it, not a call of the plugin"
      )
      ok(
        not tostring(err):find("__testing_final_rtp", 1, true),
        "... without the code of the boot request: " .. tostring(err)
      )
      has(err, "the screen says: ", "... and quotes the screen")
      has(err, "three", "... with the message that caused it")
      ok((vim.uv.hrtime() - t0) / 1e6 < 10000, "at once, not after the boot's time limit")
    end
  end)
  vim.fn.delete(root, "rf")
end
