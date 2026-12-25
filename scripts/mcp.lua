-- scripts/mcp.lua -- the read-only MCP server of testing.nvim (stdio), for Claude Code and other clients.
--
--   nvim -n -i NONE --headless -u NONE -l scripts/mcp.lua [--repos-root=<dir>]
--
-- The tools are `testing.mcp` (the documents of `testing call`). `--repos-root` is the root of `testing_fleet`
-- (default `$TESTING_REPOS_ROOT`, then `$REPOS_DIR`). An MCP client starts this as a subprocess and speaks JSON-RPC
-- on its stdin/stdout; run by hand it waits for a line. lib.nvim is found as for scripts/testing.lua.

-- The working directory can be a repository nobody trusts, so no module comes from there: the relative entries leave
-- the search paths before the first `require` (testing.module_path; the same lines in every script).
local search = { path = package.path, cpath = package.cpath }
do
  local windows = package.config:sub(1, 1) == "\\"
  local function absolute(entry)
    if windows then
      return entry:find("^%a:[/\\]") ~= nil or entry:find("^[/\\][/\\][^/\\]") ~= nil
    end
    return entry:sub(1, 1) == "/"
  end
  local function filter(text, separator)
    local kept, all = {}, true
    for entry in text:gmatch("[^" .. separator .. "]+") do
      if absolute(entry) then
        kept[#kept + 1] = entry
      else
        all = false
      end
    end
    return table.concat(kept, separator), all
  end
  package.path, package.cpath = filter(search.path, ";"), filter(search.cpath, ";")
  for _, option in ipairs({ "runtimepath", "packpath" }) do
    -- a comma in a directory name is written `\,`
    local text, all = filter(vim.o[option]:gsub("\\,", "\1"), ",")
    if not all then
      vim.o[option] = text:gsub("\1", "\\,")
    end
  end
end

local this = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(this, { expand_env = false })))

---@param msg string
local function die(msg)
  io.stderr:write(msg, "\n")
  os.exit(3)
end

-- `$NAME` in a directory name: behind a backslash `runtimepath` takes it as written (as `testing.paths.rtp`)
vim.opt.rtp:prepend(package.config:sub(1, 1) == "\\" and repo or (repo:gsub("%$", "\\$")))
local deps = require("testing.deps")
local lib, why = deps.resolve("lib.nvim", repo)
if not lib then
  die(why or "testing: lib.nvim was not found")
  return
end
local too_old = deps.lib_problem(lib)
if too_old then
  die(too_old)
end
vim.opt.rtp:append(require("testing.paths").rtp(lib.dir))

local repos_root
for i = 1, #(arg or {}) do
  local v = arg[i]:match("^%-%-repos%-root=(.+)$")
  if not v then
    io.stderr:write(
      ("error: unknown argument %s (usage: scripts/mcp.lua [--repos-root=<dir>])\n"):format(arg[i])
    )
    os.exit(2)
  end
  repos_root = v
end

os.exit(require("testing.mcp").server({ repos_root = repos_root }):serve())
