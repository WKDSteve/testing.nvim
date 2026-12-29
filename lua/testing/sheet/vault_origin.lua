---@module 'testing.sheet.vault_origin'
---@brief The tasks of the vault as `origin/main` has them, when the checkout lags behind it.
---@description
--- A vault checkout that several sessions share is not pulled by any of them (they read `origin/main` and write from
--- worktrees of their own), so its files can be days behind: a task created or finished since is not in them. A
--- check that asks the engine about that checkout would call the task missing. `M.snapshot` writes the part of
--- `origin/main` the engine needs to answer for some areas -- the files at the root of the vault and the `ROADMAP/`
--- and `Backlog/` of each area -- into a cache folder of testing.nvim, never into the vault: the tree is read
--- through an index file of its own (`GIT_INDEX_FILE`), so neither the vault's index nor its files change. Nothing
--- is fetched (no network): `origin/main` is what the last `git fetch` of any session left. A checkout that has
--- `origin/main` already (HEAD descends from it) needs no snapshot. One snapshot per commit and set of areas is
--- kept; those of older commits are removed when a new one is written.

local testing_paths = require("testing.paths")
local M = {}

M.REF = "origin/main"
M.TIMEOUT_MS = 30000

---@param vault string
---@param args string[]
---@param opts? { env?: table<string, string>, stdin?: string }
---@return vim.SystemCompleted
local function git(vault, args, opts)
  opts = opts or {}
  local argv = { "git", "-C", vault }
  vim.list_extend(argv, args)
  local ok, res = pcall(function()
    return require("testing.start")(argv, { text = true, env = opts.env, stdin = opts.stdin }):wait(
      M.TIMEOUT_MS
    )
  end)
  if not ok then
    return { code = -1, signal = 0, stdout = "", stderr = tostring(res) }
  end
  return res
end

---An area as a folder name of the vault: no path of its own.
---@param area string
---@return boolean
local function plain_area(area)
  return area ~= "" and not area:find("[/\\]") and not area:match("^%.")
end

---Where the snapshots live.
---@return string
function M.default_dir()
  return testing_paths.norm(vim.fn.stdpath("cache")) .. "/testing/vault-origin"
end

---The part of `origin/main` the engine needs for `areas`, as a folder to hand it as the vault; nil when the checkout
---is not behind (or has no `origin/main`, or is no git checkout), or the snapshot could not be written.
---@param vault string
---@param areas string[]
---@param opts? { dir?: string }
---@return string|nil path, string|nil why
function M.snapshot(vault, areas, opts)
  opts = opts or {}
  local wanted = {}
  for _, a in ipairs(areas) do
    if plain_area(a) then
      wanted[#wanted + 1] = a
    end
  end
  if #wanted == 0 then
    return nil, "no area to look up"
  end
  table.sort(wanted)
  local rev = git(vault, { "rev-parse", "--verify", "--quiet", M.REF .. "^{commit}" })
  if rev.code ~= 0 then
    return nil, "no " .. M.REF
  end
  local sha = vim.trim(rev.stdout or "")
  if git(vault, { "merge-base", "--is-ancestor", sha, "HEAD" }).code == 0 then
    return nil, "the checkout has " .. M.REF
  end
  local root = opts.dir or M.default_dir()
  local key = sha:sub(1, 12) .. "-" .. vim.fn.sha256(table.concat(wanted, "\n")):sub(1, 8)
  local dir = root .. "/" .. key
  if vim.uv.fs_stat(dir .. "/.complete") then
    return dir .. "/snap"
  end
  -- written beside, renamed into place: a second run at the same time takes either one
  local tmp = ("%s.tmp-%d"):format(dir, vim.uv.os_getpid())
  vim.fn.delete(tmp, "rf")
  vim.fn.mkdir(tmp, "p")
  local function fail(why)
    vim.fn.delete(tmp, "rf")
    return nil, why
  end
  local env = { GIT_INDEX_FILE = tmp .. "/index" }
  if git(vault, { "read-tree", sha }, { env = env }).code ~= 0 then
    return fail("the tree of " .. M.REF .. " could not be read")
  end
  local ls = git(vault, { "ls-files", "-z" }, { env = env })
  if ls.code ~= 0 then
    return fail("the files of " .. M.REF .. " could not be listed")
  end
  local paths = {}
  for path in (ls.stdout or ""):gmatch("[^%z]+") do
    local keep = not path:find("/", 1, true)
    for _, a in ipairs(wanted) do
      keep = keep
        or path:sub(1, #a + 9) == a .. "/ROADMAP/"
        or path:sub(1, #a + 9) == a .. "/Backlog/"
    end
    if keep then
      paths[#paths + 1] = path
    end
  end
  local out = git(
    vault,
    { "checkout-index", "-z", "--stdin", "--prefix=" .. tmp .. "/snap/" },
    { env = env, stdin = table.concat(paths, "\0") }
  )
  if out.code ~= 0 then
    return fail("the files of " .. M.REF .. " could not be written")
  end
  vim.fn.delete(tmp .. "/index")
  local f = io.open(tmp .. "/.complete", "wb")
  if not f then
    return fail("the snapshot could not be marked complete")
  end
  f:write(sha, "\n")
  f:close()
  vim.fn.delete(dir, "rf")
  if not vim.uv.fs_rename(tmp, dir) then
    vim.fn.delete(tmp, "rf")
    if not vim.uv.fs_stat(dir .. "/.complete") then
      return nil, "the snapshot could not be put in place"
    end
  end
  -- the snapshots of older commits go (another run on this commit, for other areas, keeps its own; one being
  -- written has its own .tmp- name)
  local handle = vim.uv.fs_scandir(root)
  while handle do
    local name = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if name:sub(1, 12) ~= key:sub(1, 12) and not name:find(".tmp-", 1, true) then
      vim.fn.delete(root .. "/" .. name, "rf")
    end
  end
  return dir .. "/snap"
end

return M
