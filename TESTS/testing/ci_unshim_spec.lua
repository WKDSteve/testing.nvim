-- TESTS/testing/ci_unshim_spec.lua -- the tool a step runs (and asks for its `--version`) is the program a scoop
-- shim names, not the shim: a shim starts its program suspended and resumes it only after putting it into a job of
-- its own, and one that ends in between leaves the program suspended for good, holding the pipes of a `git push`.
-- Only files in the temp directory; no process is started.
return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      actual == expected,
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local unshim = require("testing.ci").internal.unshim

  local dir = vim.fs.normalize(vim.fn.tempname()) .. "-unshim"
  vim.fn.mkdir(dir .. "/shims", "p")
  vim.fn.mkdir(dir .. "/apps/tool", "p")
  local function write(path, text)
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local real = dir .. "/apps/tool/tool.exe"
  write(real, "")
  -- scoop writes the path the Windows way, with backslashes (elsewhere the path as it is)
  local real_win = require("testing.platform").is_windows() and (real:gsub("/", "\\")) or real
  local shim = dir .. "/shims/tool.exe"
  write(shim, "")

  write(dir .. "/shims/tool.shim", ('path = "%s"\r\n'):format(real_win))
  eq(unshim(shim), vim.fs.normalize(real), "a shim is replaced by the program it names")

  write(dir .. "/shims/tool.shim", ('path = "%s"\r\nargs = -E\r\n'):format(real_win))
  eq(unshim(shim), shim, "a shim that passes arguments of its own stays the shim")

  write(dir .. "/shims/tool.shim", ('path = "%s"\r\n'):format(dir .. "/apps/tool/gone.exe"))
  eq(unshim(shim), shim, "a shim that names no existing program stays the shim")

  write(dir .. "/shims/tool.shim", "nothing here\n")
  eq(unshim(shim), shim, "a .shim without a path stays the shim")

  os.remove(dir .. "/shims/tool.shim")
  eq(unshim(shim), shim, "an .exe without a .shim next to it is itself")
  eq(unshim(dir .. "/shims/tool.cmd"), dir .. "/shims/tool.cmd", "only an .exe is a shim")
  eq(unshim(nil), nil, "no tool stays no tool")

  vim.fn.delete(dir, "rf")
end
