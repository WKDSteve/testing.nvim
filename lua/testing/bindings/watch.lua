---@module 'testing.bindings.watch'
---@brief `:Testing watch`: while it is on, a change below the project runs the specs it can reach.
---@description
--- The editor side of watching (the CLI has its own loop, `--watch`, `testing.run.watch`). Per project root:
---
---   * the directories that hold code and specs (`lua`, `plugin`, `TESTS`, `tests`, `test`, `spec`, the ones
---     that exist) are watched with `lib.nvim.fs.watch` (recursive; Linux inotify watches the top level only),
---     and a `:write` of a buffer below the root counts as a change too (covers what inotify misses);
---   * a change waits for quiet (`lib.nvim.debounce`, `DEBOUNCE_MS`), then one run starts in a headless child:
---     `--changed --ff`, the specs the uncommitted changes can reach, what failed last time first. Which file
---     changed is not needed: the working tree against HEAD answers that, also for a burst of changes;
---   * never two runs at once: a change while a run goes marks the next run, which starts when it ends.
---
--- The result shows like any run from the editor (notification, quickfix list, diagnostics). `state(root)` is
--- what the statusline reads; it starts nothing.

local testing_paths = require("testing.paths")
local M = {}

---Quiet time after the last change before a run (ms).
M.DEBOUNCE_MS = 300

---The directories below the root that are watched, where they exist.
M.DIRS = { "lua", "plugin", "TESTS", "tests", "test", "spec" }

---Where a run is started; a spec replaces it. Same contract as `testing.bindings.child.start`.
---@type fun(sub: string, opts: Testing.Child.Opts, on_done: fun(verdict: Testing.Child.Verdict)): boolean, string|nil
M.start_child = function(sub, opts, on_done)
  return require("testing.bindings.child").start(sub, opts, on_done)
end

---Where a verdict is shown; a spec replaces it.
---@type fun(verdict: Testing.Child.Verdict, title: string)
M.show = function(verdict, title)
  require("testing.bindings.child").show(verdict, title)
end

---@class Testing.Watch.Entry
---@field handles Lib.Fs.Watch.Handle[]
---@field augroup integer
---@field debounced Lib.Debounce.Handle
---@field running boolean
---@field pending boolean A change came while a run went.
---@field runs integer Runs started.
---@field last_level? "info"|"warn"|"error" Level of the verdict of the last run.
---@field last_failed? integer Cases that did not pass in the last run.
---@field error? string The latest watcher error.

---@type table<string, Testing.Watch.Entry>
local entries = {}

---@param root string
local function run(root)
  local e = entries[root]
  if not e then
    return
  end
  if e.running then
    e.pending = true
    return
  end
  e.running, e.pending = true, false
  e.runs = e.runs + 1
  local ok, err = M.start_child(
    "run",
    { root = root, flags = { changed = true, ff = true } },
    function(verdict)
      local now = entries[root]
      if now == e then
        e.running = false
        e.last_level = verdict.level
        e.last_failed = #verdict.items
      end
      M.show(verdict, "testing watch")
      if now == e and e.pending then
        run(root)
      end
    end
  )
  if not ok then
    e.running = false
    require("testing.notify").get().error(("watch: cannot start the run: %s"):format(tostring(err)))
  end
end

---Watch the project at `root`.
---@param root string Absolute, forward slashes.
---@return boolean started False when it already watches (nothing changes) or nothing could be watched.
---@return string|nil err
function M.start(root)
  if entries[root] then
    return false, "already watching " .. root
  end
  local watch = require("lib.nvim.fs.watch")
  local debounce = require("lib.nvim.debounce")
  ---@type Testing.Watch.Entry
  local e = {
    handles = {},
    augroup = vim.api.nvim_create_augroup("testing.watch:" .. root, { clear = true }),
    debounced = debounce.new(function()
      vim.schedule(function()
        run(root)
      end)
    end, M.DEBOUNCE_MS),
    running = false,
    pending = false,
    runs = 0,
  }
  local errors = {}
  for _, name in ipairs(M.DIRS) do
    local dir = testing_paths.below(root) .. name
    if vim.fn.isdirectory(dir) == 1 then
      local h, err = watch.start(dir, function()
        e.debounced.call()
      end, {
        debounce_ms = 50,
        recursive = true,
        on_error = function(msg)
          e.error = msg
        end,
      })
      if h then
        e.handles[#e.handles + 1] = h
      else
        errors[#errors + 1] = tostring(err)
      end
    end
  end
  -- Neovim resolves the folder in the name of a buffer: below a linked root it is spelled another way. Not looked at for
  -- a share, and only the folder of the file: a link in the project is written through it.
  local real_root = root:sub(1, 2) ~= "//" and vim.uv.fs_realpath(root) or nil
  local real_base = real_root and testing_paths.norm(real_root):gsub("/+$", "") .. "/" or nil
  ---@param file string
  ---@return boolean
  local function below_real(file)
    if not real_base or file:sub(1, 2) == "//" or file:find("^%a[%w+.-]+://") then
      return false
    end
    local dir = vim.uv.fs_realpath(vim.fs.dirname(file))
    return dir ~= nil and vim.startswith(testing_paths.below(testing_paths.norm(dir)), real_base)
  end
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = e.augroup,
    desc = "testing.nvim: a written file below a watched project runs its specs",
    callback = function(args)
      local file = testing_paths.norm(vim.api.nvim_buf_get_name(args.buf))
      if vim.startswith(file, testing_paths.below(root)) or below_real(file) then
        e.debounced.call()
      end
    end,
  })
  entries[root] = e
  if #e.handles == 0 and #errors > 0 then
    e.error = table.concat(errors, "; ")
  end
  return true, e.error
end

---Stop watching `root`.
---@param root string
---@return boolean stopped False when it did not watch.
function M.stop(root)
  local e = entries[root]
  if not e then
    return false
  end
  entries[root] = nil
  e.debounced.cancel()
  for _, h in ipairs(e.handles) do
    h.stop()
  end
  pcall(vim.api.nvim_del_augroup_by_id, e.augroup)
  return true
end

---Stop every watch (tests, `VimLeavePre`).
function M.stop_all()
  for root in pairs(vim.deepcopy(entries)) do
    M.stop(root)
  end
end

---Start or stop.
---@param root string
---@return boolean watching After the call.
---@return string|nil err
function M.toggle(root)
  if entries[root] then
    M.stop(root)
    return false
  end
  local _, err = M.start(root)
  return true, err
end

---Trigger the debounced run as a change would (specs, `:Testing watch` right after starting).
---@param root string
function M.changed(root)
  local e = entries[root]
  if e then
    e.debounced.call()
  end
end

---What the statusline reads; nil when `root` is not watched.
---@param root string
---@return { running: boolean, pending: boolean, runs: integer, last_level?: string, last_failed?: integer, error?: string }|nil
function M.state(root)
  local e = entries[root]
  if not e then
    return nil
  end
  return {
    running = e.running,
    pending = e.pending,
    runs = e.runs,
    last_level = e.last_level,
    last_failed = e.last_failed,
    error = e.error,
  }
end

---The roots being watched, sorted.
---@return string[]
function M.roots()
  local out = vim.tbl_keys(entries)
  table.sort(out)
  return out
end

return M
