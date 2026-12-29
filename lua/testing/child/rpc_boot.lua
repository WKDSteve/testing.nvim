---@module 'testing.child.rpc_boot'
---@brief Runs INSIDE an RPC child (`testing.rpc`): captures, baselines, probes. Not a script: a module.
---@description
--- The driver (`testing.rpc`) starts `nvim --embed` and, as its first request, puts this checkout on
--- the child's runtimepath and calls `install(opts)`. Everything below is driven by later requests
--- (`require("testing.child.rpc_boot").settle_state()`, ...); nothing here runs on its own.
---
--- WHAT IT DOES
---   * `vim.notify` capture: every call is pushed to the parent as a `testing:event` notification
---     (`notify`, `{ msg, level }`) and, by default, passed on to the original `vim.notify`. The parent
---     keeps its own copy, so the notifications of a child that died are still there for the trace.
---     Limit: a plugin that cached `vim.notify` in a local BEFORE `install` ran bypasses the capture.
---   * prompt capture: `input`, `inputlist`, `inputdialog`, `inputsecret`, `confirm` answer with
---     "cancelled" and are reported (`prompt`), so a spec that asks a question fails or goes on
---     deterministically instead of blocking the RPC request for ever. `prompts = "real"` leaves them
---     alone (a spec that answers them through `child.input`). When the guard module
---     (`testing.guard`) is present it owns the prompt guard (answers, stack traces); the capture here
---     is then off, unless the guard's own prompt guard is `off`.
---   * the guard hook: if `testing.guard` exists, `guard.install(cfg)` is called ONCE (a missing module
---     is fine, an install that raises is an error of the spawn). What it returns is kept as the guard
---     handle: `guard_call(method, args)` forwards to it (`begin_case`, `end_case`, `collect`,
---     `answer_prompts`, ...) and `effects()` returns what `handle:collect()` gathered (its `effects`
---     field: `{ spawned, network, fs_outside_tmp }`). A guard module whose `install` returns nothing
---     but which has a module-level `collect()` works as well.
---   * `settle` state: a baseline of the active libuv handles by type plus a counter of scheduled
---     callbacks that have not run (`vim.schedule` is wrapped to count). See `settle_state`.
---   * `reset`: wipes buffers, windows, tabs, the command line and the cwd, lets the callbacks this scheduled run (at
---     most `DRAIN_MS`), then names what the baseline says is still different.
---   * `screen`: a text grid of the screen.

local M = {}

local uv = vim.uv or vim.loop

---@class Testing.RpcBoot.State
---@field chan? integer Channel of the parent (stdio).
---@field handles table<string, integer> Baseline of active handles by type.
---@field jobs integer Baseline of running jobs (`jobstart`, `termopen`: libuv hides these from `uv.walk`).
---@field pending integer Scheduled callbacks that have not run yet.
---@field schedule? fun(fn: fun()) The `vim.schedule` of the editor.
---@field held? fun()[] Callbacks kept back while a `round` is on.
---@field cwd? string
---@field snap? table Baseline of autocmds, keymaps and globals.
---@field guard "absent"|"installed"
---@field guard_handle? table What `testing.guard.install` returned.
---@field prompts "cancel"|"real"
---@field notify_passthrough boolean
local state = {
  handles = {},
  jobs = 0,
  pending = 0,
  from = {}, ---@type table<integer, string> id of a pending callback -> where it was scheduled
  guard = "absent",
  prompts = "cancel",
  notify_passthrough = true,
}

---Handle types that nvim itself starts and stops all the time: never part of a settle decision.
local IGNORED_TYPES =
  { signal = true, async = true, tty = true, check = true, prepare = true, idle = true }

---Tell the parent something. Never raises: a child without a parent channel just records nothing.
---@param kind string
---@param payload table
local function emit(kind, payload)
  if state.chan then
    pcall(vim.rpcnotify, state.chan, "testing:event", kind, payload)
  end
end

---The channel the parent is connected on (the one on our stdio).
---@return integer|nil
local function parent_channel()
  for _, c in ipairs(vim.api.nvim_list_chans()) do
    if c.stream == "stdio" and c.mode == "rpc" then
      return c.id
    end
  end
  return nil
end

---The files Neovim itself watches for 'autoread' (0.13+, `plugin/autoread.lua`): one handle per loaded file (`fs_event`; on
---Windows `fs_poll`), there for as long as the buffer is, so no sign that anything is still going on.
---`_watched_path` is internal to Neovim: an answer that is no string, or an error, leaves the handle counted.
---@return table<string, boolean>
local function autoread_paths()
  local paths = {}
  local autoread = package.loaded["nvim.autoread"]
  if autoread and autoread._watched_path then
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      local answered, path = pcall(autoread._watched_path, buf)
      if answered and type(path) == "string" then
        paths[vim.fs.normalize(path, { expand_env = false })] = true
      end
    end
  end
  return paths
end

---Active libuv handles by type.
---@return table<string, integer>
local function handle_counts()
  local counts = {}
  local watched = autoread_paths()
  uv.walk(function(h)
    if uv.is_closing(h) or not uv.is_active(h) then
      return
    end
    local t = uv.handle_get_type(h)
    if (t == "fs_event" or t == "fs_poll") and next(watched) then
      ---@cast h uv.uv_fs_event_t|uv.uv_fs_poll_t
      local path = h:getpath()
      path = path and vim.fs.normalize(path, { expand_env = false })
      if path and watched[path] then
        -- one per file: a second watcher on it belongs to somebody else and counts
        watched[path] = nil
        return
      end
    end
    if t and not IGNORED_TYPES[t] then
      counts[t] = (counts[t] or 0) + 1
    end
  end)
  return counts
end

---Running jobs of the editor (`jobstart`, `termopen`, `vim.fn.system` in flight). `uv.walk` only sees the
---handles luv itself made: a job's process and pipes are invisible to it, its channel is not.
---@return integer
local function job_count()
  local n = 0
  for _, c in ipairs(vim.api.nvim_list_chans()) do
    if c.stream == "job" then
      n = n + 1
    end
  end
  return n
end

---Where a function was called from, short: `vim/treesitter/languagetree.lua:600` (the path below `lua/`), else the
---file name with its line.
---@param info? debuginfo
---@return string
local function short_where(info)
  if not info then
    return "?"
  end
  local src = tostring(info.source or "?"):gsub("^@", ""):gsub("\\", "/")
  src = src:match("/lua/(.+)$") or src:match("([^/]+)$") or src
  return ("%s:%s"):format(src:sub(-80), tostring(info.currentline or "?"))
end

---Queue `run`, or keep it back while a `round` is on.
---@param run fun()
local function queue(run)
  if state.held then
    state.held[#state.held + 1] = run
    return
  end
  return state.schedule(run)
end

---Count the scheduled callbacks that have not run yet, and where each was scheduled (`settle` names it). Callbacks
---scheduled through a reference to `vim.schedule` taken before `install` are not counted (documented limit of
---`settle`).
local function track_schedule()
  state.schedule = vim.schedule
  local seq = 0
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.schedule = function(fn)
    state.pending = state.pending + 1
    seq = seq + 1
    local id = seq
    state.from[id] = short_where(debug.getinfo(2, "Sl"))
    local function run()
      state.pending = state.pending - 1
      state.from[id] = nil
      return fn()
    end
    return queue(run)
  end
end

---One round of the main loop: what is queued runs, what is scheduled meanwhile is kept back and queued afterwards.
---`vim.wait` alone has no end here: it empties the queue before it looks at the clock, so a callback that schedules itself
---again holds it for ever. Works in an editor without `install` as well (the runner's child per file); there a
---callback that goes through a reference to `vim.schedule` taken earlier is not kept back.
---@param ms integer How long to wait for `done` or for a callback to be kept back.
---@param done? fun(): boolean
---@return integer kept
function M.round(ms, done)
  local outer, held = state.held, {}
  local plain = not state.schedule and vim.schedule or nil
  local function keep(fn)
    held[#held + 1] = fn
  end
  if plain then
    vim.schedule = keep
  end
  state.held = held
  pcall(vim.wait, ms, function()
    return #held > 0 or (done ~= nil and done())
  end, 1)
  state.held = outer
  if plain and vim.schedule == keep then
    vim.schedule = plain
  end
  for _, run in ipairs(held) do
    (plain or queue)(run)
  end
  return #held
end

---Rounds until `done`, for at most `ms`.
---@param ms integer
---@param done fun(): boolean
function M.drain(ms, done)
  local deadline = uv.hrtime() + ms * 1e6
  local left = ms
  while left > 0 and not done() do
    M.round(left, done)
    left = math.ceil((deadline - uv.hrtime()) / 1e6)
  end
end

local PROMPTS = { input = "", inputdialog = "", inputsecret = "", inputlist = 0, confirm = 0 }

local function capture_prompts()
  for name, answer in pairs(PROMPTS) do
    vim.fn[name] = function(...)
      local first = select(1, ...)
      emit("prompt", { fn = name, text = type(first) == "string" and first or "" })
      return answer
    end
  end
end

---Does a module of this checkout/runtimepath exist? (without loading it)
---@param name string
---@return boolean
local function module_exists(name)
  local rel = name:gsub("%.", "/")
  return #vim.api.nvim_get_runtime_file("lua/" .. rel .. ".lua", false) > 0
    or #vim.api.nvim_get_runtime_file("lua/" .. rel .. "/init.lua", false) > 0
end

---@return table
local function snapshot()
  local autocmds = {}
  local idle_hook = require("testing.isolation.idle_hook")
  for _, a in ipairs(vim.api.nvim_get_autocmds({})) do
    -- the editor's own groups (`nvim.treesitter.query_cache_reset`, ...) appear lazily: not the spec's; nor is the
    -- one-shot idle hook of its matchparen
    if not tostring(a.group_name or ""):find("^nvim%.") and not idle_hook.is(a) then
      autocmds[a.id or 0] = ("%s in group %s (pattern %s)"):format(
        a.event,
        a.group_name or "<none>",
        a.pattern or "*"
      )
    end
  end
  local keymaps = {}
  for _, mode in ipairs({ "n", "i", "v", "x", "s", "o", "c", "t", "l" }) do
    for _, m in ipairs(vim.api.nvim_get_keymap(mode)) do
      keymaps[mode .. " " .. m.lhs] = true
    end
  end
  local globals = {}
  -- `pairs(vim.g)` iterates nothing (a proxy); `g:` as a dictionary lists every global variable
  for k in pairs(vim.api.nvim_eval("g:")) do
    globals[k] = true
  end
  return { autocmds = autocmds, keymaps = keymaps, globals = globals }
end

---@class Testing.RpcBoot.Opts
---@field prompts? "cancel"|"real" Default "cancel".
---@field notify_passthrough? boolean Also call the original `vim.notify` (default true).
---@field track_schedule? boolean Wrap `vim.schedule` to count pending callbacks (default true).
---@field ts_sync? boolean Treesitter parses synchronously (`vim.g._ts_force_sync_parsing`, unless already set;
---default true): its chunked parse (3 ms, then `vim.schedule`) would keep `settle` busy on a loaded machine.
---@field guard? table|false Config handed to `testing.guard.install` (default `{}`; `false`: no guard).

---Install the captures and take the baselines. Call once, after the project's minimal init ran.
---@param opts? Testing.RpcBoot.Opts
---@return { guard: string, nvim: string, chan?: integer }
function M.install(opts)
  opts = opts or {}
  state.chan = parent_channel()
  state.prompts = opts.prompts == "real" and "real" or "cancel"
  state.notify_passthrough = opts.notify_passthrough ~= false

  local orig_notify = vim.notify --[[@as function]]
  vim.notify = function(msg, level, o)
    emit("notify", { msg = tostring(msg), level = tonumber(level) or vim.log.levels.INFO })
    if state.notify_passthrough then
      return orig_notify(msg, level, o)
    end
  end

  if opts.guard ~= false and module_exists("testing.guard") then
    local g = require("testing.guard") --[[@as table]]
    if type(g.install) == "function" then
      local handle = g.install(type(opts.guard) == "table" and opts.guard or {})
      state.guard_handle = type(handle) == "table" and handle or nil
      state.guard = "installed"
    end
  end
  -- the guard owns the prompts only when its prompt guard is on (a live sheet's guard watches the network alone)
  local guards = type(opts.guard) == "table"
      and type(opts.guard.guards) == "table"
      and opts.guard.guards
    or {}
  local prompt_off = guards.prompt == "off"
    or (type(guards.prompt) == "table" and guards.prompt.mode == "off")
  if state.prompts == "cancel" and (state.guard ~= "installed" or prompt_off) then
    capture_prompts()
  end
  if opts.track_schedule ~= false then
    track_schedule()
  end
  if opts.ts_sync ~= false and vim.g._ts_force_sync_parsing == nil then
    vim.g._ts_force_sync_parsing = true
  end

  state.cwd = uv.cwd()
  state.snap = snapshot()
  state.handles = handle_counts()
  state.jobs = job_count()
  local v = vim.version()
  return {
    guard = state.guard,
    nvim = ("%d.%d.%d"):format(v.major, v.minor, v.patch),
    chan = state.chan,
  }
end

---Take the handle baseline again (after the caller deliberately started something long-lived).
function M.rebaseline()
  state.handles = handle_counts()
  state.jobs = job_count()
  state.pending = 0
  state.from = {}
end

---What keeps the editor busy right now. Empty table = quiet. One probe; the parent
---(`testing.rpc` `settle`) polls it until it is quiet twice in a row.
---
---HEURISTIC AND ITS LIMITS. "Quiet" means: no typed key waiting (`getchar(1)`), no mode that
---waits for the user (`nvim_get_mode().blocking`; a mode `r` without it is `prompt`, for the parent to judge), no scheduled callback that has not run (counted
---through the wrapped `vim.schedule`), and no more active libuv handles per type than at the
---baseline (timers started by `vim.defer_fn`/`vim.uv`, jobs, pipes, fs watchers). It does NOT know:
---a callback scheduled through a reference to `vim.schedule` taken before `install`; work a plugin
---has not started YET (a debounce that arms its timer only on the next event); a plugin that keeps a
---periodic timer for ever (that never settles: the parent reports the handle type; call
---`rebaseline` after the plugin was set up to accept it); work in other processes.
---@return table busy
function M.settle_state()
  local busy = {}
  local ok, ta = pcall(vim.fn.getchar, 1)
  if ok and ta ~= 0 then
    busy.typeahead = true
  end
  local mode = vim.api.nvim_get_mode()
  if mode.blocking then
    busy.blocking = mode.mode
  elseif mode.mode == "r" then
    -- Neovim 0.13+ answers requests in a waiting hit-enter and reports `blocking` false there, as for one the editor only
    -- passes: the parent tells them apart (`child.prompt()`)
    busy.prompt = mode.mode
  end
  if state.pending > 0 then
    busy.scheduled = state.pending
    local by, n = {}, 0
    for _, where in pairs(state.from) do
      if not by[where] then
        n = n + 1
      end
      if n <= 5 or by[where] then
        by[where] = (by[where] or 0) + 1
      end
    end
    if next(by) then
      busy.scheduled_by = by
    end
  end
  local over = {}
  for t, n in pairs(handle_counts()) do
    local extra = n - (state.handles[t] or 0)
    if extra > 0 then
      over[t] = extra
    end
  end
  if next(over) then
    busy.handles = over
  end
  local jobs = job_count() - state.jobs
  if jobs > 0 then
    busy.jobs = jobs
  end
  return busy
end

---Where callbacks were scheduled, for a message: ` (a.lua:3, b.lua:7 x2)`, at most five places; `""` for none.
---@param from table<integer, string>
---@return string
local function places(from)
  local by, names = {}, {}
  for _, where in pairs(from) do
    if not by[where] then
      names[#names + 1] = where
    end
    by[where] = (by[where] or 0) + 1
  end
  table.sort(names)
  for i, where in ipairs(names) do
    names[i] = by[where] > 1 and ("%s x%d"):format(where, by[where]) or where
  end
  if #names > 5 then
    names = vim.list_extend(vim.list_slice(names, 1, 5), { "..." })
  end
  return #names > 0 and (" (%s)"):format(table.concat(names, ", ")) or ""
end

M.internal = {
  ---The autocmds a snapshot holds, as `leaks` names them (specs).
  ---@return string[]
  autocmd_texts = function()
    return vim.tbl_values(snapshot().autocmds)
  end,
}

---Differences to the baseline, as readable sentences ("spec leaves autocmd X in group Y").
---@return string[]
function M.leaks()
  local out = {}
  if not state.snap then
    return out
  end
  local now = snapshot()
  local added = {}
  for id, text in pairs(now.autocmds) do
    if not state.snap.autocmds[id] then
      added[#added + 1] = text
    end
  end
  table.sort(added)
  for _, text in ipairs(added) do
    out[#out + 1] = "autocmd " .. text
  end
  local keys = {}
  for k in pairs(now.keymaps) do
    if not state.snap.keymaps[k] then
      keys[#keys + 1] = k
    end
  end
  table.sort(keys)
  for _, k in ipairs(keys) do
    out[#out + 1] = "global keymap " .. k
  end
  local globals = {}
  for k in pairs(now.globals) do
    if not state.snap.globals[k] then
      globals[#globals + 1] = k
    end
  end
  table.sort(globals)
  for _, k in ipairs(globals) do
    out[#out + 1] = "vim.g." .. k
  end
  local busy = M.settle_state()
  for t, n in pairs(busy.handles or {}) do
    out[#out + 1] = ("%d active %s handle(s)"):format(n, t)
  end
  if busy.jobs then
    out[#out + 1] = ("%d running job(s)"):format(busy.jobs)
  end
  if busy.scheduled then
    out[#out + 1] = ("%d scheduled callback(s) that have not run%s"):format(
      busy.scheduled,
      places(state.from)
    )
  end
  return out
end

---Delete every `t:` and `w:` variable of the one tab and window that are left, and the diagnostics of
---every namespace. Buffers are wiped (their `b:` variables with them), but the first tab page and window
---stay, and a plugin's bookkeeping in `vim.t` (a list of buffer numbers that no longer exist) or
---`vim.w` made the next file fail with "E86: Buffer N does not exist".
local function clear_scoped_state()
  local tok, tvars = pcall(vim.fn.gettabvar, vim.fn.tabpagenr(), "")
  if tok and type(tvars) == "table" then
    for name in pairs(tvars) do
      pcall(vim.api.nvim_tabpage_del_var, 0, name)
    end
  end
  local wok, wvars = pcall(vim.fn.getwinvar, 0, "")
  if wok and type(wvars) == "table" then
    for name in pairs(wvars) do
      pcall(vim.api.nvim_win_del_var, 0, name)
    end
  end
  -- (only when the module is loaded: nothing can have set a diagnostic otherwise, and a member must not
  -- load `vim.diagnostic` on its own account)
  if rawget(vim, "diagnostic") ~= nil then
    pcall(vim.diagnostic.reset)
  end
end

---How long `reset` lets scheduled callbacks run before it judges (ms). What is queued runs in the first round, however
---busy the machine is; only a callback that schedules itself again and again uses the time up.
M.DRAIN_MS = 100

---Bring the editor back to a plain state: no buffers, one window, one tab, normal mode, empty
---command line, the working directory of the baseline. Then name what is still different.
---Autocmds, mappings, globals and `package.loaded` are NOT undone (a reset cannot); they are
---reported, and the caller restarts the child when the list is not empty.
---
---The wiping itself may schedule callbacks: Neovim 0.13 does (`nvim/autoread.lua`: one per `BufUnload` and `BufWipeout`).
---They get to run first, in this request: the main loop has no turn before the answer. Still named are a callback that
---does not come to an end, one that was already waiting when the reset began, and what a callback left open.
---@return string[] leaks
function M.reset()
  local early = vim.deepcopy(state.from)
  for _, ex in ipairs({
    "stopinsert",
    "silent! tabonly!",
    "silent! only!",
    "silent! %bwipeout!",
    "silent! messages clear",
  }) do
    pcall(vim.api.nvim_command, ex)
    if ex == "stopinsert" then
      pcall(vim.api.nvim_feedkeys, vim.keycode("<Esc><Esc>"), "nx", false)
    end
  end
  clear_scoped_state()
  if state.cwd then
    pcall(vim.api.nvim_set_current_dir, state.cwd)
  end
  if state.pending <= 0 then
    return M.leaks()
  end
  M.drain(M.DRAIN_MS, function()
    return state.pending <= 0
  end)
  local out = M.leaks()
  for id in pairs(early) do
    if state.from[id] then
      early[id] = nil -- named by `leaks`
    end
  end
  if next(early) then
    out[#out + 1] = ("%d scheduled callback(s) from before the reset%s"):format(
      vim.tbl_count(early),
      places(early)
    )
  end
  return vim.list_extend(out, require("testing.child.pool_boot").structure())
end

---A copy of `v` that can travel over msgpack: functions, userdata and threads are dropped, cycles
---and deep nesting are cut. A guard's result may hold closures or handles of its own.
---@param v any
---@param depth? integer
---@param seen? table
---@return any
local function plain(v, depth, seen)
  local t = type(v)
  if t == "string" or t == "number" or t == "boolean" or v == vim.NIL then
    return v
  end
  if t ~= "table" then
    return nil
  end
  depth, seen = depth or 0, seen or {}
  if depth > 12 or seen[v] then
    return nil
  end
  seen[v] = true
  local out = {}
  for k, x in pairs(v) do
    if type(k) == "string" or type(k) == "number" then
      out[k] = plain(x, depth + 1, seen)
    end
  end
  seen[v] = nil
  return out
end

---Call a method of the guard handle (`begin_case`, `end_case`, `collect`, `answer_prompts`, ...).
---@param method string
---@param args any[]
---@return any
function M.guard_call(method, args)
  local h = state.guard_handle
  if not h then
    error(
      "no guard handle in this child (guard = false, no testing.guard module, or its install returned no handle)",
      0
    )
  end
  local f = h[method]
  if type(f) ~= "function" then
    error(("the guard handle has no method %q"):format(tostring(method)), 0)
  end
  return plain(f(h, unpack(args or {})))
end

---What the guard collected, or the empty ledger when there is no guard. The ledger shape is
---`{ spawned, network, fs_outside_tmp }`; a guard whose `collect()` returns a wrapper with an
---`effects` field (`testing.guard`) is unwrapped.
---@return table
function M.effects()
  local collected
  if state.guard_handle and type(state.guard_handle.collect) == "function" then
    collected = state.guard_handle:collect()
  elseif state.guard == "installed" then
    local g = require("testing.guard")
    if type(g.collect) == "function" then
      collected = g.collect()
    end
  end
  if type(collected) == "table" then
    return plain(type(collected.effects) == "table" and collected.effects or collected)
  end
  return { spawned = {}, network = {}, fs_outside_tmp = {} }
end

---The lines of `:messages`.
---@return string[]
function M.messages()
  local out = vim.api.nvim_exec2("messages", { output = true }).output or ""
  if out == "" then
    return {}
  end
  return vim.split(out, "\n", { plain = true })
end

---The screen cell of the cursor (1-based row and column).
---@return { row: integer, col: integer }
function M.cursor_cell()
  local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
  if ("niVvsSR" .. string.char(22) .. string.char(19)):find(mode, 1, true) then
    local pos = vim.fn.win_screenpos(0)
    if pos[1] > 0 and pos[2] > 0 then
      local row, col = pos[1] + vim.fn.winline() - 1, pos[2] + vim.fn.wincol() - 1
      -- the text starts below a winbar, and inside the border of a floating window
      if (vim.wo.winbar or "") ~= "" then
        row = row + 1
      end
      local border = vim.api.nvim_win_get_config(0).border
      if type(border) == "table" then
        row = row + ((border[2] or "") ~= "" and 1 or 0)
        col = col + ((border[8] or "") ~= "" and 1 or 0)
      end
      -- 'rightleft' draws the line mirrored: wincol() counts from the right edge
      if vim.wo.rightleft then
        col = pos[2] + vim.api.nvim_win_get_width(0) - vim.fn.wincol()
      end
      return { row = row, col = col }
    end
  end
  return { row = vim.fn.screenrow(), col = vim.fn.screencol() }
end

local ATTR_LETTERS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"

---A text grid of the screen. `lines[r]` is row r with one character per cell (a wide character's
---second cell is skipped); `attrs[r]` has one letter per cell: ' ' = no highlight, otherwise a letter
---per DISTINCT attribute in order of first appearance; `attr_ids` says which attribute a letter stands for, and the
---parent (`testing.rpc`) knows from its UI what that attribute is made of and letters the screen by look.
---`cells[r]` and `cell_attrs[r]` are the same row by SCREEN COLUMN: one entry per column, `""` (and
---the attribute ' ') for the second cell of a wide character; `testing.screen` masks by column with them.
---Needs an attached UI (the parent attaches one before the first call): without a UI nvim does not
---draw and `screenstring()` is empty.
---`cursor` is the cell of the cursor in the CURRENT window (its screen position plus the cursor's place in it):
---`screenrow()`/`screencol()` keep the place of the last draw, which is the window that was current before a
---switch. The command line, a terminal and a prompt keep them (the cursor is not in a window text there).
---@return table screen
function M.screen()
  vim.cmd("redraw")
  local rows, cols = vim.o.lines, vim.o.columns
  local lines, attrs, letters, nletters = {}, {}, {}, 0
  local attr_ids = vim.empty_dict()
  local grid, grid_attrs = {}, {}
  for r = 1, rows do
    local cells, marks = {}, {}
    local row_cells, row_marks = {}, {}
    for c = 1, cols do
      local s = vim.fn.screenstring(r, c)
      local a = vim.fn.screenattr(r, c)
      local mark = " "
      if a ~= 0 then
        if not letters[a] then
          nletters = nletters + 1
          letters[a] = ATTR_LETTERS:sub(nletters, nletters)
          if letters[a] == "" then
            letters[a] = "?"
          else
            attr_ids[letters[a]] = a
          end
        end
        mark = letters[a]
      end
      if s ~= "" then
        cells[#cells + 1] = s
        marks[#marks + 1] = mark
      end
      row_cells[c] = s
      row_marks[c] = s ~= "" and mark or " "
    end
    lines[r] = table.concat(cells)
    attrs[r] = table.concat(marks)
    grid[r] = row_cells
    grid_attrs[r] = table.concat(row_marks)
  end
  local trimmed = {}
  for r, l in ipairs(lines) do
    trimmed[r] = (l:gsub("%s+$", ""))
  end
  return {
    size = { rows = rows, cols = cols },
    cursor = M.cursor_cell(),
    mode = vim.api.nvim_get_mode().mode,
    lines = lines,
    attrs = attrs,
    text = table.concat(trimmed, "\n"),
    cells = grid,
    cell_attrs = grid_attrs,
    -- which attribute each letter stands for: the parent knows from its UI what the attribute is made of
    attr_ids = attr_ids,
  }
end

return M
