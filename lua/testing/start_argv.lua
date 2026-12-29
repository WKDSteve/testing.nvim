---@module 'testing.start_argv'
--- The argv of a program testing.nvim starts itself, never one of the current folder.
---
--- Windows looks for a bare program name in the current folder before $PATH, and so do `vim.system` and `uv.spawn`: a
--- project under test that holds a `powershell.exe` would have it started. `lib.nvim.cross.executable` answers with
--- the program of $PATH (a name with a folder in it, and every other system, stay as they are), and for a program that
--- is not there with a path that cannot exist, so that nothing starts. With a lib.nvim that does not have that yet, or
--- none at all, the argv is used as it is. Safe in a fast event.
---
--- This runs before the workspace trust too: a module that is not loaded yet comes from the files of the lib.nvim in
--- use, not from `require`, which would go on to the current folder (`testing.lib_in_use`).

---@param argv string[]
---@param opts? table `Lib.Cross.Executable.ProgramOpts` (`uv = true` for a start with `uv.spawn`)
---@return string[]
return function(argv, opts)
  local name = "lib.nvim.cross.executable"
  local executable = package.loaded[name] or require("testing.lib_in_use").load(name)
  if type(executable) == "table" and type(executable.argv) == "function" then
    return executable.argv(argv, opts)
  end
  return argv
end
