---@module 'testing.statusline'
---@brief The statusline component of the last test run: `test: ✓ 42`, `test: ✗ 3`, `test: …` while a watch runs.
---@description
--- `require("testing.statusline").statusline()` is a string for any statusline (ui.nvim's modules, lualine, a plain
--- `%{%v:lua...%}`). It says, for the project of the current buffer:
---
---   test: ✓ 42          the last result (`testing.state`, `last.json`): 42 cases, none red
---   test: ✗ 3           3 cases red
---   test: … ✗ 3         a watch run goes (the counts are the last result's)
---   ... stale           a spec file changed (or went away) since its result
---   ... watch           `:Testing watch` is on for the project
---
--- and "" when the project has no result and no watch. The result is the one every run writes, from the editor or a
--- terminal. The component starts nothing and blocks on nothing large: it is drawn on every redraw, so it reads a
--- cache; every `REFRESH_AFTER` seconds it compares the mtime of `last.json` (one `stat`), reads the file only when
--- that changed and recounts the stale files (one `stat` per spec file). Nothing here loads a window, a buffer or a
--- keymap.

local testing_paths = require("testing.paths")
local M = {}

---Seconds after which the component looks at `last.json` and the spec files again.
M.REFRESH_AFTER = 5

---Per project root: `{ at, mtime?, st?, snap? }`.
---@type table<string, table>
M.cache = {}

---How the result of a project is read; a spec replaces it.
---@type fun(root: string): Testing.State
M.load = function(root)
  return require("testing.state").load(root, {})
end

---The mtime of `last.json` as a string ("" when there is none); a spec replaces it.
---@type fun(root: string): string
M.mtime = function(root)
  local stat = vim.uv.fs_stat(require("testing.state").path(root, {}))
  if not stat then
    return ""
  end
  return ("%d.%09d"):format(stat.mtime.sec, stat.mtime.nsec)
end

---The watch state of a project, or nil; a spec replaces it. Asks only when the watch module is loaded: a statusline
---must not load what the user never used.
---@type fun(root: string): table|nil
M.watch = function(root)
  local watch = package.loaded["testing.bindings.watch"]
  return watch and watch.state(root) or nil
end

---The text of a snapshot (`testing.state.snapshot`) and a watch state (`testing.bindings.watch.state`).
---@param snap? table
---@param watch? table
---@return string
function M.text(snap, watch)
  local result = type(snap) == "table" and (snap.cases or 0) > 0 and snap or nil
  local running = watch and watch.running
  if not result and not watch then
    return ""
  end
  local parts = { "test:" }
  if running then
    parts[#parts + 1] = "…"
  end
  if result then
    if (result.failed or 0) > 0 then
      parts[#parts + 1] = "✗ " .. result.failed
    else
      parts[#parts + 1] = "✓ " .. result.cases
    end
    if (result.stale or 0) > 0 then
      parts[#parts + 1] = "stale"
    end
  end
  if watch then
    parts[#parts + 1] = "watch"
  end
  return table.concat(parts, " ")
end

---Refresh the cache of a root now (also when `REFRESH_AFTER` has not passed).
---@param root string
---@return table entry
function M.refresh(root)
  local entry = M.cache[root] or {}
  M.cache[root] = entry
  entry.at = os.time()
  local mtime = M.mtime(root)
  if mtime == "" then
    entry.mtime, entry.st, entry.snap = "", nil, nil
    return entry
  end
  if mtime ~= entry.mtime or not entry.st then
    -- the mtime is taken only with a result read: a read that failed is tried again
    entry.st = M.load(root)
    entry.mtime = mtime
  end
  entry.snap = require("testing.state").snapshot(entry.st)
  return entry
end

---The project root of a buffer name, as the component found it (the search walks up the directories). Emptied when
---it grows past `ROOT_CACHE_MAX` names.
---@type table<string, string>
M.root_of = {}
M.ROOT_CACHE_MAX = 500
local root_count = 0

---@param name string
---@return string
local function buffer_root(name)
  local root = M.root_of[name]
  if root then
    return root
  end
  root = require("testing.bindings.usrcmds").resolve_root(nil, name)
  if root_count >= M.ROOT_CACHE_MAX then
    M.root_of, root_count = {}, 0
  end
  -- a buffer without a name is the current directory's, which changes: not cached
  if name ~= "" then
    M.root_of[name], root_count = root, root_count + 1
  end
  return root
end

---The statusline component.
---@param root? string Default: the project of the current buffer.
---@return string
function M.statusline(root)
  root = testing_paths.norm(root or buffer_root(vim.api.nvim_buf_get_name(0)))
  local entry = M.cache[root]
  if not entry or os.time() - (entry.at or 0) >= M.REFRESH_AFTER then
    local ok, fresh = pcall(M.refresh, root)
    entry = ok and fresh or M.cache[root] or {}
  end
  return M.text(entry.snap, M.watch(root))
end

---Look at the result again at the next draw; the text stays until then (a run just ended).
---@param root string
function M.expire(root)
  local entry = M.cache[testing_paths.norm(root)]
  if entry then
    entry.at = 0
  end
end

---Forget the cache (all roots, or one).
---@param root? string
function M.reset(root)
  if root then
    M.cache[testing_paths.norm(root)] = nil
  else
    M.cache, M.root_of, root_count = {}, {}, 0
  end
end

return M
