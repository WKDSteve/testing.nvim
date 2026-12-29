---@module 'testing.start'
--- `vim.system` for a program testing.nvim starts itself: the argv goes through `testing.start_argv`, so a file of the
--- current folder is never the one that starts. A program that is not installed raises what `vim.system` raises for its
--- bare name: the path `start_argv` made up for it stays out of the message.

---@param argv string[]
---@param opts? vim.SystemOpts
---@param on_exit? fun(res: vim.SystemCompleted)
---@return vim.SystemObj
return function(argv, opts, on_exit)
  local ok, res = pcall(vim.system, require("testing.start_argv")(argv), opts, on_exit)
  if ok then
    ---@cast res vim.SystemObj
    return res
  end
  if type(res) == "string" then
    res = res:gsub("%a:[/\\]<not on PATH>[/\\]", "")
  end
  error(res, 0)
end
