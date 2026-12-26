---@module 'testing.behind'
-- @cache-allow env
-- (what is read here decides whether one line is said, never a result)
--- Does a dependency checkout stand behind what the hosted CI takes (`origin/ci-verified`, else `origin/main`)? A run
--- with an old dependency reports findings that are fixed there, and nothing else in the run says why.
---
--- Only what is on disk, no network: the refs are as fresh as the last fetch of the checkout. The refs are read from
--- the files, so a checkout on the tip costs no process at all; git is asked only when the two commits differ.
local M = {}

local uv = vim.uv or vim.loop

---The refs a dependency is compared with, the first that exists.
M.REFS = { "origin/ci-verified", "origin/main" }

---`TESTING_BEHIND=off` silences the note: the runs `ci commit` starts, whose parent has said it.
M.ENV = "TESTING_BEHIND"

local GIT_MS = 2000
local MAX_PACKED_BYTES = 4 * 1024 * 1024

---@param path string
---@param max integer
---@return string|nil
local function read(path, max)
  local st = uv.fs_stat(path)
  if not st or st.type ~= "file" or st.size > max then
    return nil
  end
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  return text
end

---@param s string|nil
---@return string|nil
local function sha_of(s)
  local sha = s and s:match("^(%x+)")
  return sha and (#sha == 40 or #sha == 64) and sha or nil
end

---The git dir of the checkout and the one that holds its shared refs (both the same outside a linked worktree).
---@param dir string
---@return string|nil gitdir
---@return string|nil common
local function git_dirs(dir)
  local dot = dir .. "/.git"
  local st = uv.fs_stat(dot)
  if st and st.type == "directory" then
    return dot, dot
  end
  local gitdir, common = require("testing.git_worktree").links(dir)
  return gitdir, common or gitdir
end

---@param common string
---@param name string Full ref name.
---@param packed { text?: string } Read once per checkout.
---@return string|nil
local function ref_sha(common, name, packed)
  local loose = sha_of(read(common .. "/" .. name, 4096))
  if loose then
    return loose
  end
  packed.text = packed.text or ("\n" .. (read(common .. "/packed-refs", MAX_PACKED_BYTES) or ""))
  return packed.text:match("\n(%x+) " .. vim.pesc(name) .. "\r?\n")
end

---HEAD and the tip it is compared with, from the files; nil where either cannot be read.
---@param dir string
---@return string|nil head
---@return string|nil tip
---@return string|nil ref
function M.heads(dir)
  local gitdir, common = git_dirs(dir)
  if not gitdir or not common then
    return nil
  end
  local line = read(gitdir .. "/HEAD", 4096)
  if not line then
    return nil
  end
  local packed = {}
  local symbolic = line:match("^ref:%s*(%S+)")
  local head
  if symbolic then
    head = ref_sha(common, symbolic, packed)
  else
    head = sha_of(line)
  end
  if not head then
    return nil
  end
  for _, ref in ipairs(M.REFS) do
    local tip = ref_sha(common, "refs/remotes/" .. ref, packed)
    if tip then
      return head, tip, ref
    end
  end
  return nil
end

---@class Testing.Behind.Entry
---@field name string
---@field dir string
---@field ref string
---@field count integer Commits the checkout lacks.
---@field head string
---@field tip string

---The checkouts that lie behind, sorted by name. One with commits of its own is not judged.
---@param deps table<string, string> name -> checkout
---@return Testing.Behind.Entry[]
function M.find(deps)
  local names = vim.tbl_keys(deps)
  table.sort(names)
  local found = {}
  for _, name in ipairs(names) do
    local dir = deps[name]
    local head, tip, ref = M.heads(dir)
    if head and tip and ref and head ~= tip then
      local ok, res = pcall(function()
        return vim
          .system(
            { "git", "-C", dir, "rev-list", "--count", "--left-right", head .. "..." .. tip },
            { text = true }
          )
          :wait(GIT_MS)
      end)
      if ok and res and res.code == 0 then
        local ahead, behind = (res.stdout or ""):match("^(%d+)%s+(%d+)")
        if ahead == "0" and tonumber(behind) > 0 then
          found[#found + 1] = {
            name = name,
            dir = dir,
            ref = ref,
            count = tonumber(behind),
            head = head,
            tip = tip,
          }
        end
      end
    end
  end
  return found
end

---The one line a local run says about its dependencies; nil on CI, when silenced, and when nothing lies behind.
---@param deps table<string, string> name -> checkout
---@param getenv? fun(name: string): string|nil
---@return string|nil
function M.note(deps, getenv)
  getenv = getenv or vim.uv.os_getenv
  local ci = getenv("CI")
  if (ci and ci ~= "" and ci ~= "false" and ci ~= "0") or getenv(M.ENV) == "off" then
    return nil
  end
  local ok, found = pcall(M.find, deps)
  if not ok or #found == 0 then
    return nil
  end
  local parts = {}
  for _, e in ipairs(found) do
    parts[#parts + 1] = ("%s %d commit(s) behind %s (git -C %s pull)"):format(
      e.name,
      e.count,
      e.ref,
      e.dir
    )
  end
  return "testing: note: old dependency checkout: " .. table.concat(parts, "; ")
end

return M
