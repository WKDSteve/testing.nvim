-- What the probes of this folder share: the folders of the plugin and of lib.nvim, a temp folder of its own with a real
-- folder and a link to it (a junction on Windows), one line per case, and the clean-up. Loaded with dofile.

local uv = vim.uv
-- one place for the output: whole lines on stdout, whatever `-l` does with print()
local function print(line)
  io.stdout:write(line, "\n")
  io.stdout:flush()
end
local M = { say = print, windows = vim.fn.has("win32") == 1, failed = 0 }

---@param path string
---@return string
local function slashes(path)
  return M.windows and (path:gsub("\\", "/")) or path
end
M.slashes = slashes

-- WINLINK_SIMULATE=1, for a system that resolves the link itself: a buffer and the working directory report the name they
-- were given, as Windows does. Shows that a probe can fail at all; no measurement.
local simulate = vim.env.WINLINK_SIMULATE == "1"
if simulate then
  local names, given_cwd = {}, nil
  local get_name, getcwd, cwd = vim.api.nvim_buf_get_name, vim.fn.getcwd, uv.cwd
  vim.api.nvim_buf_get_name = function(buf)
    buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
    return names[buf] or get_name(buf)
  end
  local set_name = vim.api.nvim_buf_set_name
  vim.api.nvim_buf_set_name = function(buf, name)
    set_name(buf, name)
    names[buf == 0 and vim.api.nvim_get_current_buf() or buf] = name
  end
  vim.fn.getcwd = function(...)
    return given_cwd or getcwd(...)
  end
  uv.cwd = function()
    return given_cwd or cwd()
  end
  M.note_name = function(buf, path)
    names[buf] = path
  end
  M.note_cwd = function(path)
    given_cwd = path
  end
end

---Put lib.nvim and the plugin on the runtime path: `nvim --clean -l <probe> <plugin folder> <lib.nvim folder>`, or the
---variables `<NAME>_NVIM_DIR` and `LIB_NVIM_DIR`.
---@param name string e.g. "language"
---@param want { branch: string, sha: string } what the probe was written for; another commit gets a line, no more
---@param more? string[] further plugins, each from its variable (or the third, fourth ... argument)
function M.load(name, want, more)
  local dirs = { { name, _G.arg[1], want } }
  if name ~= "lib" then
    dirs[2] = { "lib", _G.arg[2], { branch = "esp/lib-entry-key", sha = "c187267a" } }
  end
  for i, other in ipairs(more or {}) do
    dirs[#dirs + 1] = { other, _G.arg[2 + i] }
  end
  for _, d in ipairs(dirs) do
    local var = d[1]:upper() .. "_NVIM_DIR"
    local dir = d[2] or vim.env[var]
    if not dir or vim.fn.isdirectory(dir .. "/lua") == 0 then
      print(("n/a  no folder of %s.nvim: argument or %s"):format(d[1], var))
      os.exit(2)
    end
    dir = vim.fs.normalize(vim.fn.fnamemodify(dir, ":p")):gsub("/$", "")
    vim.opt.runtimepath:prepend(dir)
    local sha = vim
      .system({ "git", "-C", dir, "rev-parse", "--short=10", "HEAD" }, { text = true })
      :wait()
    print(
      ("#    %s.nvim at %s"):format(
        d[1],
        sha.code == 0 and vim.trim(sha.stdout) or "an unknown commit"
      )
    )
    local meant = d[3]
    if meant and not vim.startswith(sha.stdout or "", meant.sha) then
      print(
        ("#    WARNING: this is not the commit to measure, %s.nvim %s %s"):format(
          d[1],
          meant.branch,
          meant.sha
        )
      )
    end
  end
  if simulate then
    print("#    WINLINK_SIMULATE: names are made up, this is no measurement")
  end
end

---One line per case.
---@param good boolean
---@param case string
---@param is string the name Neovim reports for the buffer or the working directory
---@param other string the name it is compared with
---@param got? any
function M.case(good, case, is, other, got)
  M.failed = M.failed + (good and 0 or 1)
  local extra = good and "" or (" | got: " .. vim.inspect(got):gsub("%s+", " "))
  print(
    ("%s  %s | Neovim: %s | other: %s%s"):format(
      good and "OK    " or "FEHLER",
      case,
      slashes(is),
      slashes(other),
      extra
    )
  )
end

---@param path string
---@param lines? string[]
function M.write(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(lines or { "x" }, path)
end

---Open `path` by exactly this name, alone.
---@param path string
---@return integer buf
---@return string name as Neovim reports it
function M.open(path)
  M.wipe()
  vim.cmd("silent edit " .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  if M.note_name then
    M.note_name(buf, path)
  end
  return buf, vim.api.nvim_buf_get_name(buf)
end

function M.wipe()
  vim.cmd("silent! %bwipeout!")
end

---@param dir string
---@return string cwd as Neovim reports it
function M.cd(dir)
  vim.cmd.cd(vim.fn.fnameescape(dir))
  if M.note_cwd then
    M.note_cwd(dir)
  end
  return vim.fn.getcwd()
end

---Run `fn` with `<temp>/real` and `<temp>/link`, a link to it; then take both away and exit: 0 all OK, 1 a FEHLER.
---@param fn fun(real: string, link: string, root: string)
function M.run(fn)
  local before = vim.fn.getcwd()
  vim.o.swapfile, vim.o.hidden = false, true
  local root = vim.fn.tempname()
  vim.fn.mkdir(root .. "/real", "p")
  root = slashes(assert(uv.fs_realpath(root)))
  local real, link = root .. "/real", root .. "/link"
  local target = M.windows and real:gsub("/", "\\") or real
  local linked, why = uv.fs_symlink(target, link, { dir = true, junction = true })
  if not linked then
    print("n/a  this system lets the account make no link to a folder: " .. tostring(why))
    vim.fn.delete(root, "rf")
    os.exit(0)
  end
  local ok, err = xpcall(function()
    fn(real, link, root)
  end, debug.traceback)
  -- the link first and by itself: what it leads to is never deleted through it
  pcall(M.wipe)
  if M.note_cwd then
    M.note_cwd(nil)
  end
  vim.cmd.cd(vim.fn.fnameescape(before))
  local gone = uv.fs_unlink(link) or uv.fs_rmdir(link)
  if gone and not uv.fs_lstat(link) then
    vim.fn.delete(root, "rf")
  else
    print("#    the link is still there, nothing was deleted: " .. link)
  end
  if not ok then
    print("FEHLER  the probe itself stopped: " .. tostring(err))
  end
  os.exit((ok and M.failed == 0) and 0 or 1)
end

return M
