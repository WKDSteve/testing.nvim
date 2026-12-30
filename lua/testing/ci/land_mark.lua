---@module 'testing.ci.land_mark'
---@brief The proof `testing ci land` leaves for the pre-push hook of its checkout, one push at a time.
---@description
--- Before each of its pushes (the check branch, main after the hosted CI was green, a deletion) `testing ci land`
--- writes a mark into the git directory of the checkout: a random nonce, the ref it pushes, the commit (none for a
--- deletion), whether it is the push of main after green, and an expiry a few minutes ahead. It sets
--- `TESTING_LAND_PUSH=<nonce>` for that one push and removes the mark afterwards.
---
--- The pre-push hook trusts the variable only with a mark that matches it:
---   * `testing ci hook guard` (the hook's first step, it reads the pushed refs) lets a push with the variable through
---     only when the push is exactly the one the mark names, a push of the branch land lands on only when the mark is
---     the one after green; any other push with the variable is refused;
---   * `testing ci verify` answers `landed` only when the nonce names an unexpired mark, else it checks as usual;
---   * `testing ci trust --pushed` releases commits for the runner under the variable only at the push of main after
---     green (the hosted CI has checked them); the check branch and a deletion release nothing.
--- So `TESTING_LAND_PUSH=1 git push` is no way around the hook: without a mark it is an ordinary push.

local testing_paths = require("testing.paths")
local M = {}

---How long a mark stays valid: a push with its hook, not the wait for the hosted CI.
M.TTL_S = 600

---The files in the git directory (of the worktree: each worktree has its own), one per push and named by its nonce:
---two lands in one checkout never clear each other's mark.
M.PREFIX = "testing-land-push-"

---An absolute, normalized path without a trailing slash.
---@param p string
---@return string
local function absolute(p)
  return (testing_paths.root(p):gsub("(.)/$", "%1"))
end

---The git directory `<root>/.git` names, read as git reads it: the folder itself, or the `gitdir: <path>` line of the
---file a linked worktree (or a submodule) has there. No process: land and the hook resolve the same folder without a
---`git rev-parse` that a busy machine may not answer within its limit.
---@param root string
---@return string|nil
local function dot_git(root)
  local dot = root .. "/.git"
  local st = vim.uv.fs_stat(dot)
  if not st then
    return nil
  end
  if st.type == "directory" then
    return absolute(dot)
  end
  if st.type ~= "file" then
    return nil
  end
  local f = io.open(dot, "rb")
  if not f then
    return nil
  end
  local text = f:read("*a") or ""
  f:close()
  local target = vim.trim(text:match("^gitdir:%s*([^\r\n]+)") or "")
  if target == "" then
    return nil
  end
  if not (target:match("^%a:[/\\]") or target:match("^[/\\]")) then
    target = root .. "/" .. target
  end
  local dir = absolute(target)
  return vim.fn.isdirectory(dir) == 1 and dir or nil
end

---The git directory of a checkout (absolute; of the worktree in a linked worktree: each has its own), nil when there
---is none, with the reason. From `<root>/.git` first; `git rev-parse --absolute-git-dir` only for a checkout whose
---`.git` names nothing readable (the hook refused land's mark with "has no git directory" when that call failed under
---load, 2026-12-07/08, and said no more).
---@param root string
---@return string|nil dir
---@return string|nil err
function M.git_dir(root)
  local dir = dot_git(root)
  if dir then
    return dir
  end
  local ok, res = pcall(function()
    return require("testing.start")(
      { "git", "-C", root, "rev-parse", "--absolute-git-dir" },
      { text = true }
    ):wait(15000)
  end)
  if not ok or not res then
    return nil, "git rev-parse --absolute-git-dir did not start: " .. tostring(res)
  end
  if res.code ~= 0 then
    local said = vim.trim((res.stderr or ""):gsub("%s+", " "))
    return nil,
      ("git rev-parse --absolute-git-dir: exit %s%s"):format(
        tostring(res.code),
        res.code == 124 and " (no answer within 15 s)" or (said ~= "" and (": " .. said) or "")
      )
  end
  dir = vim.trim(res.stdout or "")
  if dir == "" then
    return nil, "git rev-parse --absolute-git-dir answered nothing"
  end
  return dir
end

---The file of the mark a nonce names; nil for anything but 32 hex digits (no path comes in from the variable).
---@param root string
---@param nonce string
---@return string|nil path
---@return string|nil err Why there is no git directory (a nonce that is none has no reason).
function M.path(root, nonce)
  if type(nonce) ~= "string" or not nonce:match("^%x+$") or #nonce ~= 32 then
    return nil
  end
  local dir, err = M.git_dir(root)
  if not dir then
    return nil, err
  end
  return dir .. "/" .. M.PREFIX .. nonce .. ".json"
end

---Write the mark of one push of land; the nonce its push carries in `TESTING_LAND_PUSH`.
---@param root string
---@param mark { ref: string, sha?: string, main?: boolean } `sha` nil: a deletion of `ref`.
---@param now? integer
---@return string|nil nonce
---@return string|nil err
function M.write(root, mark, now)
  local bytes = vim.uv.random(16)
  if type(bytes) ~= "string" then
    return nil, "no random bytes"
  end
  local nonce = bytes:gsub(".", function(c)
    return ("%02x"):format(c:byte())
  end)
  local path, gerr = M.path(root, nonce)
  if not path then
    return nil, ("no git directory in %s (%s)"):format(root, tostring(gerr))
  end
  local doc = {
    nonce = nonce,
    ref = mark.ref,
    sha = mark.sha and mark.sha:lower() or nil,
    delete = mark.sha == nil,
    main = mark.main == true,
    expires = (now or os.time()) + M.TTL_S,
  }
  local tmp = path .. ".tmp"
  local f, err = io.open(tmp, "wb")
  if not f then
    return nil, err
  end
  f:write(vim.json.encode(doc))
  f:close()
  local ok, rerr = vim.uv.fs_rename(tmp, path)
  if not ok then
    os.remove(tmp)
    return nil, rerr
  end
  return nonce
end

---Remove the mark of a nonce (after its push, whatever the push gave).
---@param root string
---@param nonce string
function M.clear(root, nonce)
  local path = M.path(root, nonce)
  if path then
    os.remove(path)
  end
end

---The mark the value of `TESTING_LAND_PUSH` names: unexpired and with that nonce; nil otherwise.
---@param root string
---@param value string|nil
---@param now? integer
---@return table|nil
function M.read(root, value, now)
  local path = M.path(root, value --[[@as string]])
  local f = path and io.open(path, "rb")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  local ok, doc = pcall(vim.json.decode, text)
  if not ok or type(doc) ~= "table" or doc.nonce ~= value then
    return nil
  end
  if type(doc.expires) ~= "number" or doc.expires < (now or os.time()) then
    return nil
  end
  return doc
end

---Is the push (the lines git hands a pre-push hook) exactly the one push the mark names?
---@param mark table
---@param refs string
---@return boolean
function M.covers(mark, refs)
  local n = 0
  for line in (refs or ""):gmatch("[^\r\n]+") do
    local _, sha, remote_ref = line:match("^(%S+)%s+(%x+)%s+(%S+)")
    if not sha or remote_ref ~= mark.ref then
      return false
    end
    if mark.delete then
      if sha:find("[^0]") then
        return false
      end
    elseif sha:lower() ~= mark.sha then
      return false
    end
    n = n + 1
  end
  -- land pushes one ref at a time
  return n == 1
end

---Why the value of `TESTING_LAND_PUSH` does not let this push through: which of the checks failed, with what the hook
---saw. A refusal once said only "no mark, an expired one, or other refs", and a second land after a red one could not
---tell which (2026-12-07).
---@param root string
---@param value string|nil
---@param refs string
---@param now? integer
---@return string
function M.why_not(root, value, refs, now)
  now = now or os.time()
  local path, gerr = M.path(root, value --[[@as string]])
  if not path then
    if type(value) ~= "string" or not value:match("^%x+$") or #value ~= 32 then
      return ("the value %q is no nonce of land (32 hex digits)"):format(tostring(value))
    end
    return ("%s has no git directory to look for the mark in (%s)"):format(root, tostring(gerr))
  end
  local f = io.open(path, "rb")
  if not f then
    return ("no mark %s (land writes it before its push and removes it after)"):format(path)
  end
  local text = f:read("*a")
  f:close()
  local ok, doc = pcall(vim.json.decode, text)
  if not ok or type(doc) ~= "table" or doc.nonce ~= value then
    return ("the mark %s is unreadable or names another nonce"):format(path)
  end
  if type(doc.expires) ~= "number" or doc.expires < now then
    return ("the mark %s expired %s s ago"):format(
      path,
      type(doc.expires) == "number" and tostring(now - doc.expires) or "?"
    )
  end
  return M.why_not_covered(doc, refs)
end

---Why a valid mark does not let this push through (`M.why_not` once the mark is read).
---@param mark table
---@param refs string
---@return string
function M.why_not_covered(mark, refs)
  local lines = {}
  for line in (refs or ""):gmatch("[^\r\n]+") do
    lines[#lines + 1] = line
  end
  if #lines == 0 then
    -- git runs the hook even for a push that updates nothing: the ref is on the remote at that commit already
    return "git handed the hook no refs on stdin: most likely the push changes nothing, the remote ref is at that commit already"
  end
  if not M.covers(mark, refs) then
    return ("the push names %s, the mark %s %s"):format(
      table.concat(lines, " | "),
      tostring(mark.ref),
      mark.delete and "(deletion)" or tostring(mark.sha)
    )
  end
  return "the mark is not the one after green, and this push is to the branch land lands on"
end

return M
