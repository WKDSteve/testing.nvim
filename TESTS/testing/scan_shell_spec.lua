-- TESTS/testing/scan_shell_spec.lua -- a shell call written as text (`vim.cmd("!ls")`, `nvim_command("make")`,
-- `:r !date`) sets the `spawn` marker of the static scan; a `!` that is no shell call does not.

return function(H)
  local ok = H.ok
  local scan = require("testing.affected.scan")

  local function markers(src)
    return scan.analyze(src)
  end

  local shell = {
    { "bang", 'vim.cmd("!ls")' },
    { "bang without parentheses", 'vim.cmd"!ls"' },
    { "long string", "vim.cmd([[!ls]])" },
    { "long string, several lines", "vim.cmd([[\n  set nu\n  !git status\n]])" },
    { "long string, without parentheses", "vim.cmd[[\n  silent !make\n]]" },
    { "far down a long script", "vim.cmd([[\n" .. ("  set nu\n"):rep(100) .. "  !ls\n]])" },
    { "escaped line break", 'vim.cmd("set nu\\n!ls")' },
    { "after a bar", 'vim.cmd("write | !ls")' },
    { "colon", 'vim.cmd(":!ls")' },
    { "silent", 'vim.cmd("silent !ls")' },
    { "silent! and bang", 'vim.cmd("silent! !ls")' },
    { "other modifiers", 'vim.cmd("keepjumps vertical !ls")' },
    { "filter with a range", 'vim.cmd("%!sort")' },
    { "filter with a line range", 'vim.cmd("1,5!fmt")' },
    { "filter of the selection", [[vim.cmd("'<,'>!sort")]] },
    { "built name", 'vim.cmd("!" .. prog)' },
    { "formatted", 'vim.cmd(("!%s --version"):format(prog))' },
    { "string.format", 'vim.cmd(string.format("silent !%s", prog))' },
    { "nvim_command", 'vim.api.nvim_command("!ls")' },
    { "pcall", 'pcall(vim.cmd, "!ls")' },
    { "pcall nvim_command", 'pcall(vim.api.nvim_command, "silent !ls")' },
    {
      "nvim_cmd, table behind other keys",
      'vim.api.nvim_cmd({ args = { "x" }, cmd = "make" }, {})',
    },
    { "nvim_exec", 'vim.api.nvim_exec("!ls", false)' },
    { "nvim_exec2", 'vim.api.nvim_exec2("!ls", {})' },
    { "nvim_exec2, script", "vim.api.nvim_exec2([[\n  let x = 1\n  !ls\n]], {})" },
    { "fn.execute", 'vim.fn.execute("!ls")' },
    { "fn.execute, list", 'vim.fn.execute({ "set nu", "!ls" })' },
    { "read", 'vim.cmd(":r !date")' },
    { "read, no blank", 'vim.cmd("r!date")' },
    { "read with a range", 'vim.cmd("0r !date")' },
    { "write to a program", 'vim.cmd("w !sudo tee %")' },
    { "cmd.read", 'vim.cmd.read("!date")' },
    { "cmd.write", 'vim.cmd.write("!sort")' },
    { "cmd.silent", 'vim.cmd.silent("!ls")' },
    { "cmd.make", "vim.cmd.make()" },
    { "cmd.make, not called here", "local build = vim.cmd.make" },
    { "cmd.lmake", "vim.cmd.lmake({ bang = true })" },
    { "cmd.grep", 'vim.cmd.grep("foo")' },
    { "cmd.terminal", "vim.cmd.terminal()" },
    { "cmd[...]", 'vim.cmd["make"]()' },
    { "make as text", 'vim.cmd("make")' },
    { "silent make!", 'vim.cmd("silent! make! test")' },
    { "grep", 'vim.cmd("grep foo")' },
    { "terminal", 'vim.cmd("botright terminal")' },
    { "shell", 'vim.cmd("shell")' },
    { "nvim_cmd", 'vim.api.nvim_cmd({ cmd = "make" }, {})' },
    { "nvim_cmd, bang command", 'vim.api.nvim_cmd({ cmd = "!", args = { "ls" } }, {})' },
    { "execute in Vimscript", [==[vim.cmd([[exe "silent !make"]])]==] },
    { "system() in Vimscript", [[vim.cmd("call system('ls')")]] },
    { "nvim_eval", [[vim.api.nvim_eval("system('ls')")]] },
    { "typed command line", 'vim.api.nvim_feedkeys(":!ls\\r", "x", false)' },
    { "nvim_input", 'vim.api.nvim_input(":!ls<CR>")' },
    { "mapping", 'vim.cmd("nnoremap x :!ls<CR>")' },
    { "autocommand", 'vim.cmd("autocmd BufWritePost *.c silent !make")' },
  }
  for _, case in ipairs(shell) do
    local info = markers(case[2])
    ok(info.markers.spawn, case[1] .. ": spawn")
  end

  local none = {
    { "quit", 'vim.cmd(":q!")' },
    { "quit, no colon", 'vim.cmd("q!")' },
    { "quit all", 'vim.cmd("qa!")' },
    { "write quit", 'vim.cmd("wq!")' },
    { "forced write", 'vim.cmd("w! out.txt")' },
    { "forced write, no blank", 'vim.cmd("w!out.txt")' },
    { "silent!", 'vim.cmd("silent! edit a.txt")' },
    { "silent! before a command", 'vim.cmd("silent!write")' },
    { "autocmd!", 'vim.cmd("autocmd!")' },
    { "au! in a group", "vim.cmd([[\n  augroup x\n    au!\n    autocmd!\n  augroup END\n]])" },
    { "normal! x", 'vim.cmd("normal! x")' },
    { "normal! with a bang key", 'vim.cmd("normal! !!")' },
    { "normal keys after a bar", 'vim.cmd("normal! a|!x")' },
    { "not equal in Lua", "if a ~= b then end local x = a ~= 1" },
    { "not equal in Vimscript", 'vim.cmd("if a != b | echo 1 | endif")' },
    { "not equal on a line of its own", "vim.cmd([[\n  let x = a\n    \\ != b\n]])" },
    { "negation in Vimscript", "vim.cmd(\"if !exists('x') || !has('y') | endif\")" },
    { "highlight!", 'vim.cmd("highlight! link A B")' },
    { "command!", 'vim.cmd("command! Foo echo 1")' },
    { "text with a bang", "vim.cmd(\"echo 'done!'\")" },
    { "text that starts with a bang", 'vim.notify("!warning")' },
    { "a string alone", 'local s = "!ls"' },
    { "a script alone", "local s = [[\n!ls\n]]" },
    { "appended bang", 'vim.cmd(name .. "!")' },
    { "appended bang and argument", 'vim.cmd("edit" .. "! " .. file)' },
    { "comment line of a script", 'vim.cmd([[\n  " !ls\n  set nu\n]])' },
    { "a comment in Lua", '-- vim.cmd("!ls")' },
    { "make as a word", "vim.cmd(\"echo 'make'\")" },
    { "vimgrep", 'vim.cmd("vimgrep /x/ %")' },
    { "a member of a table", "local x = opts.cmd.make" },
    { "a prompt", 'vim.fn.input("Sure?!: ")' },
    { "feedkeys of normal keys", 'vim.api.nvim_feedkeys("!!sort", "x", false)' },
    { "a bang filled into a name", 'vim.cmd(("Cmd%s x"):format(bang and "!" or ""))' },
    { "a helper called cmd", 'cmd("GrepConfig", "live_grep", "grep in the config")' },
    { "a later argument of exec", 'vim.api.nvim_exec("echo 1", "!ls")' },
    { "execute! in a message", 'ok(e == nil, "execute! succeeds: " .. e)\nbulk.execute(plan, {})' },
    {
      "a markdown image",
      '-- ( a comment\nvim.cmd("normal! gg0")\n-- another (\nH.eq(r[1], "![a line](a.png)")',
    },
    {
      "a command word behind a command call",
      '-- comments ( shift nothing\n--[[ ( ]]\nvim.cmd("close")\nlocal m = require("terminal.usrcmds")',
    },
  }
  for _, case in ipairs(none) do
    local info = markers(case[2])
    ok(not info.markers.spawn, case[1] .. ": no spawn")
  end

  -- the line of the hit is what `testing explain` names
  ok(markers('local a\n\nvim.cmd("!ls")\n').where.spawn == 3, "the line of the command")
  ok(
    markers('--[[\n(\n]]\n-- "x"\nvim.cmd("!ls")\n').where.spawn == 5,
    "the line, comments in front"
  )
end
