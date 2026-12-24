-- TESTS/testing/guard_scheduled_spec.lua -- the scheduled-error guard in a REAL child editor: errors in
-- vim.schedule / luv callbacks / autocmds that Neovim only prints become findings with the message
-- (and the stack where the wrapper saw it); working callbacks stay quiet.

return function(H)
  local ok, eq = H.ok, H.eq
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/guard_support.lua")
  local r = S.run("scheduled")

  for name, c in pairs(r) do
    eq(c.install_error, nil, name .. ": installs")
    eq(c.unrestored, {}, name .. ": uninstall restores everything")
  end

  local c = r.red_schedule_callback
  local f = S.find(c, "scheduled.schedule_callback", { "boom-sched" })
  ok(f ~= nil, "a throwing vim.schedule callback is a finding")
  eq(f.severity, "error", "severity error")
  eq(f.stack, true, "the finding carries the stack")
  eq(#c.findings, 1, "the message scan does not report the same error again")

  c = r.red_luv_timer
  ok(
    S.find(c, "scheduled.luv_callback", { "boom-timer" }) ~= nil,
    "an error in a luv timer callback"
  )

  c = r.red_schedule_made_before_the_window
  ok(
    S.find(c, "scheduled.schedule_callback", { "boom-early" }) ~= nil,
    "a callback scheduled before the window is found by the :messages scan"
  )

  c = r.red_error_in_autocmd
  ok(
    S.find(c, "scheduled.error_message", { "boom-autocmd" }) ~= nil,
    "E5108 of an autocmd nobody caught"
  )

  c = r.red_notify_error
  eq(
    S.find(c, "scheduled.notify_error", { "kaput-notify" }).severity,
    "error",
    "notify = error: ERROR notifications fail"
  )

  c = r.info_notify_error_default
  eq(#c.findings, 1, "only the ERROR notification is recorded")
  eq(c.findings[1].severity, "info", "by default an ERROR notification is info only")

  eq(r.green_callbacks_work.findings, {}, "working callbacks and caught errors: no finding")
  eq(r.green_callbacks_work.body_error, nil, "the green body itself ran")
  -- the editor's own words for an error that nobody caught, in this version
  local reals = 0
  for name, case in pairs(r) do
    if name:find("^real_") then
      reals = reals + 1
      eq(#case.findings, 1, name .. ": one error, one finding")
      local text = vim.inspect(case.findings):lower()
      ok(text:find("boom%-?real") ~= nil, name .. ": the finding says what went wrong: " .. text)
    end
  end
  eq(reals, 10, "every kind of error was made")
  eq(
    r.green_a_plugin_says_error_in.findings,
    {},
    "a plugin's own 'Error in ...' is no error of Neovim"
  )

  -- the words collected from Neovim 0.11.6 and 0.12.2, also those that need a screen to appear
  local classify = require("testing.guard.scheduled_error").classify
  local MSG = "scheduled.error_message"
  for _, case in ipairs({
    { 'Error in User Autocommands for "X":', "Lua callback: a.lua:1: boom" },
    { 'Error in TermClose Autocommands for "*":', "some text of :echoerr" },
    { "Error in function F:", "line    1:" },
    { "Error in function <SNR>12_f[3]..G:", "line   12:" },
    { "Error in modelines:", "line    1:" },
    { "Error in /tmp/a.vim:", "line    1:" },
    { "Error in /tmp/a.lua:", "E5113: Lua chunk: /tmp/a.lua:1: boom" },
    { "Error in command line:", "E117: Unknown function: Nope" },
    { "Lua :command callback: a.lua:1: boom" },
    { "vim.on_key() callbacks: vim/_core/editor.lua:0: " },
    { 'Decoration provider "win" (ns=n):', "Lua: a.lua:1: boom" },
    { 'Error in "grid_destroy" UI event handler (ns=u):', "Lua: a.lua:1: boom" },
    { "Error executing vim.on_key() callbacks: vim/_editor.lua:0: " },
    { 'Error in decoration provider "win" (ns=n):', "Error executing lua: a.lua:1: boom" },
    { "Error detected while processing modelines:", "line    1:" },
  }) do
    eq(classify(case[1], case[2]), MSG, "an error of Neovim: " .. case[1])
  end
  for _, case in ipairs({
    { "Error in config: E117: Unknown function", "line    1:" },
    { "Error in config:", "the key is not known" },
    { "Error in config:" },
    { "Plugin: Error in function F:", "line    1:" },
    { "Lua :command callback" },
    { "see vim.on_key() callbacks: they are slow" },
    { 'the Decoration provider "win" (ns=n):' },
  }) do
    eq(classify(case[1], case[2]), nil, "a text of a plugin: " .. case[1])
  end
  eq(r.green_allow_pattern.findings, {}, "allow_patterns lets a deliberate error through")
end
