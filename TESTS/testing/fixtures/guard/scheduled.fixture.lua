---@diagnostic disable: param-type-mismatch
-- Scenarios of the scheduled-error guard (RED: an error nobody sees, GREEN: callbacks that work).
-- Run by TESTS/testing/guard_scheduled_spec.lua in a real child editor.

local B = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/boot.lua")
local uv = vim.uv

local function only_sched(extra)
  ---@type table<string, any>
  local g = { scheduled_error = vim.tbl_extend("force", { mode = "error" }, extra or {}) }
  for _, name in ipairs({ "fs", "state", "prompt", "deprecation", "process_net", "clock" }) do
    g[name] = "off"
  end
  return { guards = g }
end

B.case("red_schedule_callback", {
  cfg = only_sched(),
  body = function()
    -- no wait here: `check` settles the loop itself
    vim.schedule(function()
      error("boom-sched")
    end)
  end,
})

B.case("red_luv_timer", {
  cfg = only_sched(),
  body = function()
    local t = assert(uv.new_timer())
    t:start(1, 0, function()
      t:close()
      error("boom-timer")
    end)
    vim.wait(150)
  end,
})

B.case("red_schedule_made_before_the_window", {
  cfg = only_sched(),
  setup = function()
    vim.schedule(function()
      error("boom-early")
    end)
  end,
  body = function()
    vim.wait(50)
  end,
})

B.case("red_error_in_autocmd", {
  cfg = only_sched(),
  body = function()
    vim.cmd("autocmd User GuardFx lua error('boom-autocmd')")
    pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "GuardFx" })
    vim.cmd("autocmd! User GuardFx")
  end,
})

B.case("red_notify_error", {
  cfg = only_sched({ notify = "error" }),
  body = function()
    vim.notify("kaput-notify", vim.log.levels.ERROR)
  end,
})

B.case("info_notify_error_default", {
  cfg = only_sched(),
  body = function()
    vim.notify("expected user error", vim.log.levels.ERROR)
    vim.notify("just info", vim.log.levels.INFO)
  end,
})

B.case("green_callbacks_work", {
  cfg = only_sched(),
  body = function()
    local hits = 0
    vim.schedule(function()
      hits = hits + 1
    end)
    local t = assert(uv.new_timer())
    t:start(1, 0, function()
      t:close()
      hits = hits + 1
    end)
    vim.wait(100, function()
      return hits == 2
    end)
    assert(hits == 2, "callbacks did not run")
    pcall(error, "caught on purpose")
    local ok = pcall(vim.cmd, "lua error('caught too')")
    assert(not ok)
  end,
})

B.case("green_allow_pattern", {
  cfg = only_sched({ allow_patterns = { "expected%-boom" } }),
  body = function()
    vim.schedule(function()
      error("expected-boom on purpose")
    end)
  end,
})

---The error is made by the editor itself, in its own words.
---@param name string
---@param make fun()
local function real(name, make)
  B.case("real_" .. name, { cfg = only_sched(), body = make })
end

real("autocmd_lua", function()
  local id = vim.api.nvim_create_autocmd("User", {
    pattern = "GuardReal",
    callback = function()
      error("boom-real")
    end,
  })
  pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "GuardReal" })
  vim.api.nvim_del_autocmd(id)
end)

real("autocmd_vim", function()
  -- another name than above: Neovim names a place only when it is not that of the error before
  vim.cmd("autocmd User GuardRealVim call BoomReal()")
  pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "GuardRealVim" })
  vim.cmd("autocmd! User GuardRealVim")
end)

real("function", function()
  vim.cmd("function! GuardRealFn(...)\n call BoomReal()\nendfunction")
  vim.cmd("call timer_start(1, 'GuardRealFn')")
  vim.wait(100)
end)

real("source", function()
  local file = vim.fn.tempname() .. ".vim"
  vim.fn.writefile({ "call BoomReal()" }, file)
  vim.api.nvim_feedkeys(":source " .. vim.fn.fnameescape(file) .. "\r", "nx", false)
end)

real("command", function()
  vim.api.nvim_create_user_command("GuardReal", function()
    error("boom-real")
  end, {})
  vim.api.nvim_feedkeys(":GuardReal\r", "nx", false)
  vim.api.nvim_del_user_command("GuardReal")
end)

real("keymap", function()
  vim.keymap.set("n", "Q", function()
    error("boom-real")
  end)
  vim.api.nvim_feedkeys("Q", "mx", false)
  vim.keymap.del("n", "Q")
end)

real("on_key", function()
  local ns = vim.api.nvim_create_namespace("guard_real")
  vim.on_key(function()
    error("boom-real")
  end, ns)
  vim.api.nvim_feedkeys("j", "nx", false)
  vim.on_key(nil, ns)
end)

real("timer_start", function()
  vim.fn.timer_start(1, function()
    error("boom-real")
  end)
  vim.wait(100)
end)

real("job_exit", function()
  local ended = false
  vim.fn.jobstart({ vim.v.progpath, "--version" }, {
    on_exit = function()
      ended = true
      error("boom-real")
    end,
  })
  vim.wait(5000, function()
    return ended
  end)
end)

real("luv_fs", function()
  vim.uv.fs_stat(".", function()
    error("boom-real")
  end)
  vim.wait(100)
end)

B.case("green_a_plugin_says_error_in", {
  cfg = only_sched({ notify = "off" }),
  body = function()
    for _, text in ipairs({
      "Error in config: no such key",
      "Error in the config:",
      "Error in config:\nno such key",
      "3 files read. Error in b.lua:",
      "No Error in function F:",
    }) do
      vim.notify(text, vim.log.levels.WARN)
      vim.api.nvim_echo({ { text } }, true, {})
    end
  end,
})

B.finish()
