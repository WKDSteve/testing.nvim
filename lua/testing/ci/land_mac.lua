---@module 'testing.ci.land_mac'
---@brief The commits `testing ci land` put on the branch while their macOS job never got a runner.
---@description
--- With `ci.workflow.land = { mac_later = true }` (or `--mac-later`) a land may move the branch when Linux and Windows
--- are green and only the macOS job never got a runner (in two attempts, none of them red: `land.mac_history`).
--- Nothing may be forgotten then: each such land writes one entry before it pushes (no entry, no landing), and
--- `testing ci land --open-mac` lists them, asks the hosted CI again and drops an entry whose commit, or a descendant
--- of it on the branch, is green on every system.
---
--- One file per entry, `<state dir>/testing/land-open-mac/<sha12>-<owner>_<repo>.json`: two lands of different
--- repositories at the same time never write the same file, so none loses an entry. A file is
--- `{ repo, slug, sha, branch, remote, root, run_id, run_url, attempt, since }`.

local testing_paths = require("testing.paths")
local M = {}

---@param state_dir string
---@return string
function M.dir(state_dir)
  return (state_dir:gsub("[/\\]+$", "")) .. "/testing/land-open-mac"
end

---@param state_dir string
---@param entry table
---@return string
function M.path(state_dir, entry)
  local slug = tostring(entry.slug or entry.repo or "x"):gsub("[^%w%-]", "_")
  return ("%s/%s-%s.json"):format(M.dir(state_dir), tostring(entry.sha):sub(1, 12), slug)
end

---@param state_dir string
---@return table[] entries Oldest first; a file that cannot be read is left out.
function M.read(state_dir)
  local dir = M.dir(state_dir)
  local out = {}
  for name, kind in testing_paths.dir(dir) do
    if kind == "file" and name:match("%.json$") then
      local f = io.open(dir .. "/" .. name, "rb")
      if f then
        local text = f:read("*a")
        f:close()
        local ok, doc = pcall(vim.json.decode, text)
        if ok and type(doc) == "table" and type(doc.sha) == "string" then
          out[#out + 1] = doc
        end
      end
    end
  end
  table.sort(out, function(a, b)
    return (a.since or 0) < (b.since or 0)
  end)
  return out
end

---Write down an open macOS run (the same repository and commit replace their earlier entry).
---@param state_dir string
---@param entry table
---@return boolean ok
---@return string? err
function M.record(state_dir, entry)
  local path = M.path(state_dir, entry)
  local made, merr = pcall(vim.fn.mkdir, M.dir(state_dir), "p")
  if not made then
    return false, tostring(merr)
  end
  local tmp = ("%s.%d.tmp"):format(path, vim.uv.os_getpid())
  local f, err = io.open(tmp, "wb")
  if not f then
    return false, tostring(err)
  end
  local wrote = f:write(vim.json.encode(entry) .. "\n")
  f:close()
  if not wrote then
    os.remove(tmp)
    return false, "cannot write " .. tmp
  end
  local renamed, rerr = vim.uv.fs_rename(tmp, path)
  if not renamed then
    os.remove(tmp)
    return false, tostring(rerr)
  end
  return true
end

---Drop an entry (its commit is green on every system now, or its push did not happen).
---@param state_dir string
---@param entry table
---@return boolean ok
function M.remove(state_dir, entry)
  local path = M.path(state_dir, entry)
  os.remove(path)
  return vim.uv.fs_stat(path) == nil
end

return M
