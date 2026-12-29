---@module 'testing.rpc'
-- handrolled-ok: a kill-retry interval inside vim.wait, not a throttle
---@brief RPC child driver: an embedded, headless, isolated Neovim that a spec drives like a user would.
---@description
--- `require("testing.rpc").spawn(opts)` starts
---
---   nvim --embed --headless --clean -n -i NONE -u <testing/child/rpc_init.lua>
---
--- in a private sandbox (XDG and temp directories, `testing.child.env`) with an allowlisted
--- environment (`$NVIM`, `$NVIM_LISTEN_ADDRESS` and secrets never reach it) plus determinism variables
--- (`LANG`/`LC_ALL=C.UTF-8`, `TZ=UTC`), talks msgpack-rpc over its stdio (`testing.rpc.wire`) and
--- returns a handle with the surface documented in `docs/CHILD.md`.
---
--- DECISIONS
---   * Own libuv client instead of `jobstart({ rpc = true })` (the concept sketch): `vim.rpcrequest`
---     blocks without a timeout (a child in an endless loop would hang the run) and an `rpc = true` job
---     may call the PARENT's API. Here every call has a timeout and a request from the child is
---     refused. The process is started by `testing.child.spawn` (the same code that runs the per-file
---     children: process-tree kill, drain, abandon).
---   * No `--listen`. nvim still opens its own default server (a named pipe on Windows, a socket in the
---     private `XDG_RUNTIME_DIR` elsewhere); nothing here uses it.
---   * Calls are SYNCHRONOUS from the spec's point of view: the caller waits with `vim.wait` (the event
---     loop keeps running), so a spec reads like straight-line code.
---   * A call that times out kills the child (`kill_on_timeout`, default true): after a timeout the
---     state of the child is unknowable and every later call would queue behind the stuck one.
---   * Handles (buffer, window, tab) travel as plain integers and are never cached here: the child
---     validates them when the call EXECUTES (`E5555: Invalid buffer id`), and `b`/`w`/`bo`/`wo` always
---     mean the CURRENT buffer/window at that moment (ERR-33).
---
--- A dead child is never a hang: the next call (and `ensure_alive`) raises `child died: <exit code or
--- signal>; stderr: <tail>`, and, with a `trace_dir`, the failing call has written the trace file
--- (`testing.rpc.trace`).

local testing_paths = require("testing.paths")
local child_mod = require("testing.child")
local wire_mod = require("testing.rpc.wire")
local trace_mod = require("testing.rpc.trace")

local M = {}
local uv = vim.uv or vim.loop

---Default timeout of one RPC call (ms).
M.CALL_TIMEOUT_MS = 10000
---Default time the editor may take to start and run the project's init (ms).
M.BOOT_TIMEOUT_MS = 20000

---Does the child parse treesitter synchronously (`ts_sync`)? As given; without a word, yes for a minimal init (a
---settle on a loaded machine is not held up by the stepwise parse) and no for the user's real config (`user_config`:
---it behaves as the real editor, a measuring run sees the real parse).
---@param opts Testing.Rpc.Opts
---@return boolean
function M.ts_sync_of(opts)
  if opts.ts_sync ~= nil then
    return opts.ts_sync == true
  end
  return opts.user_config == nil
end
---How long `kill` waits for the process to end before it is abandoned (ms).
M.REAP_MS = 10000
---How long `restart({ quit = true })` waits for the editor to quit by itself (ms).
M.QUIT_MS = 10000

---The prompts a child can stand in, by the mode `nvim_get_mode` answers. While one is up, the editor runs no call
---(`nvim_exec_lua`, `nvim_command`, ...) until it is answered; `nvim_get_mode` and `nvim_input` it still answers.
M.PROMPTS = { r = "hit-enter", rm = "more", ["r?"] = "confirm" }
---With `watch_prompts`: how often a waiting call asks whether the child stands in a prompt (ms).
M.PROMPT_PROBE_MS = 50
---How long `screen()` waits in a prompt for a picture that shows it (ms); then it answers with the picture there is
---(a plugin may draw the prompt its own way).
M.PROMPT_DRAW_MS = 2000

---The mode of an answer of `nvim_get_mode` when it is a prompt that waits for an answer (a key of `M.PROMPTS`), else
---nil. For hit-enter the mode alone is not enough: while the editor still works through keys (`nvim_feedkeys` with
---`x`, `:normal`) it passes a hit-enter state that the remaining keys end, and then `blocking` is false; only a
---hit-enter that waits for input holds the calls back. `confirm()` reads its answer without `blocking`, more with it.
---@param answer any
---@return string|nil
function M.prompt_mode(answer)
  local mode = type(answer) == "table" and answer.mode or nil
  if not M.PROMPTS[mode] or (mode == "r" and answer.blocking ~= true) then
    return nil
  end
  return mode
end
---The prompt of an answer of `nvim_get_mode`, as `M.prompt_mode`, for an editor that processes requests while a
---hit-enter prompt waits (`events`: Neovim 0.13 and later, news.txt "The hit-enter prompt processes events"). There a
---waiting hit-enter reports `blocking` false like one the editor only passes while it works through keys; `confirm`
---tells them apart: it asks the mode with a request that is not fast, which the editor answers in a hit-enter that
---waits for input, and only after the keys in the other case (then it is no longer `r`).
---@param answer any
---@param events boolean
---@param confirm fun(): any The mode as such a request answers it.
---@return string|nil
function M.waiting_prompt(answer, events, confirm)
  local mode = M.prompt_mode(answer)
  if mode or not events or type(answer) ~= "table" or answer.mode ~= "r" then
    return mode
  end
  return confirm() == "r" and "r" or nil
end

---Calls the editor answers at once, also in a prompt: no prompt watch for them.
local FAST = { nvim_get_mode = true, nvim_input = true, nvim_input_mouse = true }

---The request that asks the mode without being fast: the editor answers it where it would answer any other call, so in a
---hit-enter that waits it says `r` (0.13+, `M.waiting_prompt`).
M.MODE_CODE = "return vim.api.nvim_get_mode().mode"
---How many times in a row a hit-enter that lets calls through (0.13+) has to be found before a call fails on it.
M.PROMPT_FINDS = 2

---Does the editor of `S` process requests while a hit-enter prompt waits (Neovim 0.13 and later)? Known once the boot
---request was answered; false before.
---@param S Testing.Rpc.State
---@return boolean
local function hit_enter_events(S)
  if S.hit_enter_events == nil then
    local major, minor = tostring(S.boot and S.boot.nvim):match("^(%d+)%.(%d+)")
    if not major then
      return false
    end
    S.hit_enter_events = tonumber(major) > 0 or tonumber(minor) >= 13
  end
  return S.hit_enter_events
end

---The error of a call that waits behind a prompt: `testing.rpc: the child shows a <name> prompt (mode <m>): ...`.
---@param mode string The mode of `nvim_get_mode` (a key of `M.PROMPTS`).
---@param method string
---@param args any[]
---@return string
function M.prompt_message(mode, method, args)
  local what = method == "nvim_exec_lua"
      and type(args) == "table"
      and type(args[1]) == "string"
      and vim.trim(args[1]):match("^[^\n]*"):sub(1, 80)
    or method
  return ("testing.rpc: the child shows a %s prompt (mode %s): %s waits behind it until it is answered"):format(
    M.PROMPTS[mode] or "?",
    mode,
    what
  )
end

---How many of the last lines of the screen the failure of a start behind a prompt quotes.
M.BOOT_PROMPT_LINES = 6

---The error of a start that failed. Behind a prompt the boot request waits, but the start raised the prompt (the
---minit, `args`, `VimEnter`): the message says so and quotes the last lines of the screen when a UI drew them, never
---the boot request (code of testing.rpc, nothing the user wrote). Keeps the form `M.prompt_of` reads.
---@param S table
---@param res any
---@return string
function M.boot_failure(S, res)
  local msg = tostring(res)
  local name = M.prompt_of(msg)
  if name then
    local mode = msg:match("%(mode (%S+)%)") or "?"
    local ok, scr = pcall(M._ui_screen, S, mode)
    local lines = {}
    for _, l in ipairs(ok and type(scr) == "table" and scr.lines or {}) do
      local t = vim.trim(tostring(l))
      if t ~= "" then
        lines[#lines + 1] = t:sub(1, 200)
      end
    end
    lines = vim.list_slice(lines, math.max(1, #lines - M.BOOT_PROMPT_LINES + 1))
    msg = ("testing.rpc: the child shows a %s prompt (mode %s): its start (the minit, args or VimEnter) raised it%s"):format(
      name,
      mode,
      #lines > 0 and (" (the screen says: " .. table.concat(lines, " | ") .. ")") or ""
    )
  end
  return "the child did not start: " .. msg
end

---The name of the prompt an error of `M.prompt_message` names (`hit-enter`, `more`, `confirm`), nil for another error.
---@param err any
---@return string|nil
function M.prompt_of(err)
  return type(err) == "string" and err:match("^testing%.rpc: the child shows a (%S+) prompt") or nil
end

---@class Testing.Rpc.Opts
---@field root? string Working directory and base of `<REPO>` (default: the current directory).
---@field args? string[] Arguments after the editor's own (`+cmd`, a file): the command line of the child, no shell.
---@field minit? string Absolute path of the project's minimal init (run as the `-u` init).
---@field preload? { module: string, opts?: table }[] `require(module).install(opts)` in the child before the minit
---(`testing.child.rpc_init`); `testing perf` installs its spawn trace this way.
---@field user_config? Testing.UserConfig The user's installed config instead of `minit`, read only (`testing.child.user_config`).
---@field rtp_prepend? string[] Directories put first on the child's runtimepath (default: this checkout and lib.nvim).
---@field rtp? string[] Directories appended to the child's runtimepath.
---@field env_allow? string[] Extra environment names (see `testing.child.env`).
---@field extra_env? table<string, string> Variables set by the driver (default adds `TESTING_NVIM_DIR`, `LIB_NVIM_DIR`); paths, written with native separators on Windows.
---@field raw_env? table<string, string> Variables passed exactly as given (a live sheet's keys and URLs, which are not paths).
---@field parent_env? table<string, string> Replaces `vim.fn.environ()` (specs).
---@field nvim? string Executable (default `vim.v.progpath`).
---@field base? string Directory below which the sandbox is created.
---@field name? string Sandbox directory name (default unique).
---@field deterministic? boolean `LANG`/`LC_ALL=C.UTF-8`, `TZ=UTC` (default true; false passes the parent's through).
---@field isolate_home? boolean The child's home variables point into its sandbox (`testing.child.env.sandbox_env`; default false).
---@field disable_first_run? boolean lib.nvim first-run opt-out (default true).
---@field defer_plugins? boolean The runtimepath of `rtp_prepend`/`rtp`/`minit` is applied AFTER the editor sourced its `plugin/` files (default false: a real session, plugins of the project load at start). The warm pool sets it: a per-file child never has the project's `plugin/` files sourced either.
---@field call_timeout_ms? integer Timeout of one call (default `M.CALL_TIMEOUT_MS`); adjustable later: `child.call_timeout_ms = n`.
---@field boot_timeout_ms? integer Default `M.BOOT_TIMEOUT_MS`.
---@field kill_on_timeout? boolean Kill the child when a call times out (default true).
---@field watch_prompts? boolean A call that waits behind a prompt of the child (hit-enter, more, `confirm()`) fails at once with the prompt's name instead of running into its timeout, and `screen()` reads a prompt from the attached UI (default false).
---@field size? { rows: integer, cols: integer } Screen size for `screen()` (default 24x80).
---@field ui? "after-start"|"before-enter" When the UI is attached: at the first `screen()` (default `after-start`: the editor starts headless, `nvim_list_uis()` is empty at `VimEnter`), or before the editor sources its startup files (`before-enter`: `--embed` without `--headless` waits for `nvim_ui_attach`, so the UI is there at `VimEnter`, as in a start in a terminal or a GUI).
---@field prompts? "cancel"|"real" `input()`/`confirm()` answer "cancelled" (default) or are left alone.
---@field real_clipboard? boolean `+`/`*` reach the clipboard of the machine (a sheet's `clipboard = "real"`); default:
---an in-memory one (`testing.child.clipboard`), a child never writes the user's clipboard.
---@field notify_passthrough? boolean Also run the original `vim.notify` (default true).
---@field track_schedule? boolean Count scheduled callbacks for `settle` (default true).
---@field ts_sync? boolean Treesitter parses synchronously in the child (`vim.g._ts_force_sync_parsing`; default true, but false with `user_config`: a real config behaves as in a real editor).
---@field guard? table|false Config for `testing.guard.install` (default `{}`; false: none).
---@field trace_dir? string Where a trace file goes on timeout/crash (default `<tmp>/testing-traces`).
---@field run_dir? string Run directory: a trace below it is reported as `<RUN>/...`.
---@field trace_name? string File name stem of the trace (default `child`).

---@class Testing.Rpc.State
---@field opts Testing.Rpc.Opts
---@field seq? integer The place of this child among those registered (`M.mark`, `M.reap_since`); a restart takes a new one.
---@field root string
---@field proc Testing.Child.Handle Set by `start` (before the first call).
---@field plan Testing.Child.Plan
---@field wire Testing.Rpc.Wire
---@field trace Testing.Rpc.Trace
---@field notifies table[]
---@field prompts table[]
---@field kill_reason? "kill"|"timeout"|"protocol"
---@field timed_out_call? string The call that timed out and cost the child its life: a later call only sees a dead child.
---@field trace_artifact? { kind: string, path: string }
---@field api_params? table<string, string[]>
---@field api_info? table The answer of `nvim_get_api_info`, once per child.
---@field hit_enter_events? boolean The editor processes requests in a waiting hit-enter prompt (Neovim 0.13+).
---@field ui boolean
---@field hl table<integer, table> What the attached UI was told about each attribute id (`hl_attr_define`).
---@field default_colors? { fg?: string, bg?: string } The default colours of the attached UI (`default_colors_set`).
---@field boot? table
---@field generation integer
---@field async table<integer, fun(message: string)> Asynchronous calls waiting for an answer (failed when the process ends).
---@field stdin_closed? boolean
---@field keep? { base: string, name: string } A restart that keeps the sandbox: where it is (the process's end leaves it).
---@field args? string[] The arguments of the last restart that named its own (replace `opts.args`).
---@field death_output? string What the child left behind, read when its process ended (the sandbox is removed then).
---@field grid? table The grid of the attached UI being drawn (`grid_resize`, `grid_line`).
---@field drawn? { rows: integer, cols: integer, row: table, cursor: integer[] } The rows and cursor as of the last `flush`.
---@field changed_at? integer When a `flush` last changed what is drawn (`uv.hrtime()`).

---Children that are alive (or not yet cleaned up); the editor quitting kills them.
---@type table<Testing.Rpc.State, boolean>
local registry = {}
local leave_hooked = false
---The number of children registered so far (`S.seq`, `M.mark`).
local registered = 0

---@return table<integer, string>
local function level_names()
  local names = {}
  for name, value in pairs(vim.log.levels) do
    names[value] = name
  end
  return names
end

---Last `n` bytes of a file ("" when it does not exist).
---@param path string
---@param n integer
---@return string
local function file_tail(path, n)
  local f = io.open(path, "rb")
  if not f then
    return ""
  end
  local size = f:seek("end")
  f:seek("set", math.max(0, size - n))
  local text = f:read("*a") or ""
  f:close()
  return text
end

---What the child left behind that explains its end: its stderr (an embedded editor forwards none
---in practice), the reason of a failed start (`rpc_init`) and the tail of its own log.
---@param S Testing.Rpc.State
---@return string
local function stderr_tail(S)
  if not S.proc then
    return ""
  end
  if S.death_output then
    return S.death_output
  end
  local parts = {}
  local text = child_mod.text(S.proc.err)
  if #text > 2000 then
    text = "..." .. text:sub(-2000)
  end
  parts[#parts + 1] = text
  if S.plan then
    parts[#parts + 1] = file_tail(S.plan.sandbox .. "/boot-error.txt", 2000)
    parts[#parts + 1] = file_tail(S.plan.sandbox .. "/nvim.log", 1500)
  end
  local out = {}
  for _, t in ipairs(parts) do
    t = t:gsub("%s+$", "")
    if t ~= "" then
      out[#out + 1] = t
    end
  end
  return table.concat(out, "\n")
end

---Describe a dead child.
---@param S Testing.Rpc.State
---@param during? string The call that was running.
---@return string
local function death_message(S, during)
  local h = S.proc
  local how
  if S.kill_reason == "kill" then
    how = "it was killed by kill()"
  elseif S.kill_reason == "timeout" then
    how = "it was killed after a call timed out"
    if S.timed_out_call then
      how = how .. " (" .. S.timed_out_call .. ")"
    end
  elseif S.kill_reason == "protocol" then
    how = "it was killed after an rpc protocol error"
  elseif h and h.exit and (h.exit.code or h.exit.signal) then
    how = "it ended with " .. child_mod.describe_exit(h.exit)
  else
    how = "its process ended"
  end
  local msg = "child died"
  if during then
    msg = msg .. " during " .. during
  end
  msg = msg .. ": " .. how
  local tail = stderr_tail(S)
  if tail ~= "" then
    msg = msg .. "\nchild stderr:\n" .. tail
  end
  return msg
end

---Write the trace file (once per process).
---@param S Testing.Rpc.State
---@param reason string
---@return string|nil path
local function write_trace(S, reason)
  if S.trace_artifact then
    return S.trace_artifact.path
  end
  local dir = S.opts.trace_dir
  if not dir then
    dir = testing_paths.norm(vim.fs.dirname(vim.fn.tempname())) .. "/testing-traces"
  end
  local pid = S.proc and S.proc.pid or 0
  local path = ("%s/%s-%d-%d.trace.json"):format(
    dir,
    trace_mod.safe_stem(S.opts.trace_name or "child"),
    pid,
    S.generation
  )
  local snap = S.trace:snapshot({
    reason = reason,
    child = {
      pid = pid,
      exit = S.proc and S.proc.exit or nil,
      exit_text = S.proc and S.proc.exit and child_mod.describe_exit(S.proc.exit) or nil,
      kill_reason = S.kill_reason,
      argv = S.plan and S.plan.argv or nil,
      bytes_in = S.wire and S.wire.bytes_in or 0,
      bytes_out = S.wire and S.wire.bytes_out or 0,
    },
    stderr = stderr_tail(S),
  })
  local artifact = trace_mod.write(snap, { path = path, root = S.root, run_dir = S.opts.run_dir })
  if artifact then
    S.trace_artifact = artifact
    return artifact.path
  end
  return nil
end

---Kill the process tree and wait until the process is gone (never longer than `REAP_MS`).
---@param S Testing.Rpc.State
---@param reason "kill"|"timeout"|"protocol"
local function kill_process(S, reason)
  local h = S.proc
  if not h then
    return
  end
  if not h.ended then
    S.kill_reason = S.kill_reason or reason
    child_mod.kill_tree(h)
  end
  local t0 = uv.hrtime() / 1e6
  local last = t0
  vim.wait(M.REAP_MS, function()
    local t = uv.hrtime() / 1e6
    if not h.ended and t - last > 1000 then
      last = t
      child_mod.kill_tree(h)
    end
    return h.exited == true
  end, 5)
  if not h.exited then
    child_mod.abandon(h)
  end
end

---@class Testing.Rpc.ProcTable
---@field children? fun(pid: integer): integer[] The pids whose parent id is `pid` (default `nvim_get_proc_children`).
---@field info? fun(pid: integer): table|nil `{ name = ... }` of a process (default `nvim_get_proc`).
---@field started? fun(pid: integer): number|nil When it started (default `testing.proc_start.started`).

---Names of the processes below `pid` (children, grandchildren, ...), each name once, in the order found: what a
---child that timed out was waiting on (`git.exe`), read in the driver from the system's process list, not from the
---busy child. A call that only computes leaves it empty. Never raises.
---
---A process counts as a child only when it did not start before its parent (`testing.proc_start`): Windows keeps the
---parent id of a process after the parent has ended, so a pid that once was `smss.exe` and now is the child made
---`csrss.exe` and `winlogon.exe` look like its children (hosted windows CI, 2026-12-12: "it was waiting on csrss.exe,
---winlogon.exe, ..."). Where a start cannot be read the process counts, as before.
---@param pid integer
---@param sys? Testing.Rpc.ProcTable The process table (a spec fakes one).
---@return string[]
function M.descendant_names(pid, sys)
  sys = sys or {}
  local children = sys.children or vim.api.nvim_get_proc_children
  local proc_info = sys.info or vim.api.nvim_get_proc
  local started = sys.started
    or function(p)
      return require("testing.proc_start").started(p)
    end
  local names, seen, visited = {}, {}, {}
  local function walk(p, depth)
    if depth > 4 or visited[p] then
      return
    end
    visited[p] = true
    local ok, kids = pcall(children, p)
    if not ok or type(kids) ~= "table" then
      return
    end
    local got_parent, parent_start = pcall(started, p)
    parent_start = got_parent and tonumber(parent_start) or nil
    for _, k in ipairs(kids) do
      local got_kid, kid_start = pcall(started, k)
      kid_start = got_kid and tonumber(kid_start) or nil
      -- older than its "parent": the parent id names an ended process whose pid went to `p` (a stranger, not a child)
      local stranger = parent_start and kid_start and kid_start < parent_start
      local got, info = false, nil
      if not stranger then
        got, info = pcall(proc_info, k)
      end
      local name = got and type(info) == "table" and info.name or nil
      -- the console host Windows attaches to a console program is not what the child waits on
      if
        type(name) == "string"
        and name ~= ""
        and name:lower() ~= "conhost.exe"
        and not seen[name]
      then
        seen[name] = true
        names[#names + 1] = name
      end
      if not stranger then
        walk(k, depth + 1)
      end
    end
  end
  walk(pid, 1)
  return names
end

---@param S Testing.Rpc.State
local function remove_sandbox(S)
  if S.plan and S.plan.sandbox then
    ---@diagnostic disable-next-line: missing-fields
    pcall(child_mod.cleanup, { sandbox = S.plan.sandbox })
  end
end

---Is the process usable (running, pipes open)?
---@param S Testing.Rpc.State
---@return boolean
local function running(S)
  return S.proc ~= nil and not S.proc.ended and not S.proc.exited
end

---`vim.NIL` at the top of a result is `nil` for the caller.
---@param v any
---@return any
local function denil(v)
  if v == vim.NIL then
    return nil
  end
  return v
end

---One RPC call. With `watch_prompts` it fails with the prompt's message when a prompt of the child holds it back. A
---hit-enter of Neovim 0.13+ holds nothing back, so there the mode is asked in front of the call, by a request the editor
---answers in the same place, and a call that ran in the prompt fails too (up to 0.12 it runs once the prompt is answered).
---@param S Testing.Rpc.State
---@param method string
---@param args any[]
---@param timeout_ms? integer
---@param plain? boolean Do not look for a hit-enter that lets calls through: the call is part of that look.
---@return any
local function call(S, method, args, timeout_ms, plain)
  if not running(S) then
    error(death_message(S, method), 0)
  end
  local tc = S.trace:start(method, args)
  -- the prompt watch: a call the editor holds back while a prompt is up would only end at its timeout. Beside it
  -- `nvim_get_mode` is asked, one at a time (the editor answers it in a prompt, else when it waits for input).
  local watch = S.opts.watch_prompts and not FAST[method]
  local events = watch and not plain and hit_enter_events(S)
  -- written with the call, so it costs no round trip
  local before = events and S.wire:request("nvim_exec_lua", { M.MODE_CODE, {} }) or nil
  local id, werr = S.wire:request(method, args)
  if not id then
    if before then
      S.wire:forget(before)
    end
    S.trace:finish(tc, "error", werr)
    error(("testing.rpc: %s"):format(werr), 0)
  end
  local timeout = timeout_ms or S.opts.call_timeout_ms or M.CALL_TIMEOUT_MS
  local proc, wire = S.proc, S.wire
  local probe, probed, prompt = nil, uv.hrtime(), nil
  local function ask()
    probed = uv.hrtime()
    probe = wire:request("nvim_get_mode", {})
  end
  -- 0.13+: a mode `r` without `blocking` is confirmed by a second request (`M.waiting_prompt`); `finds` counts the
  -- confirmed ones in a row, `inside` says that the call itself was answered in the prompt (its answer has to wait)
  local seen, confirm, finds, inside = nil, nil, 0, false
  ---@return boolean decided
  local function found()
    finds = finds + 1
    if finds >= M.PROMPT_FINDS then
      prompt = "r"
      return true
    end
    ask()
    return false
  end
  vim.wait(timeout, function()
    if proc.exited or wire.broken ~= nil then
      return true
    end
    local first = before and wire:take(before)
    if first then
      before = nil
      if first.ok and first.result == "r" then
        inside = true
        if found() then
          return true
        end
      end
    end
    local slot = wire.pending[id]
    if (slot == nil or slot.done) and not inside then
      return true
    end
    if not watch then
      return false
    end
    local answer = probe and wire:take(probe)
    local confirmed = confirm and wire:take(confirm)
    if answer then
      probe = nil
      local mode = answer.ok and M.prompt_mode(answer.result) or nil
      if mode then
        prompt = mode
        return true
      end
      if events and answer.ok and type(answer.result) == "table" and answer.result.mode == "r" then
        seen = answer.result
        confirm = wire:request("nvim_exec_lua", { M.MODE_CODE, {} })
      else
        finds, inside = 0, false
      end
    elseif confirmed then
      confirm = nil
      local mode = M.waiting_prompt(seen, true, function()
        return confirmed.ok and confirmed.result
      end)
      if not mode then
        finds, inside = 0, false
      elseif found() then
        return true
      end
    elseif not probe and not confirm and uv.hrtime() - probed >= M.PROMPT_PROBE_MS * 1e6 then
      ask()
    end
    return false
  end, 1)
  for _, own in ipairs({ before or false, probe or false, confirm or false }) do
    if own then
      wire:forget(own)
    end
  end
  if prompt then
    -- the call stays queued in the child and runs once the prompt is answered; its answer is dropped
    wire:forget(id)
    S.trace:finish(tc, "error", "prompt " .. prompt)
    error(M.prompt_message(prompt, method, args), 0)
  end
  local slot = wire.pending[id]
  if slot and slot.done then
    wire:take(id)
    if slot.ok then
      S.trace:finish(tc, "ok")
      return denil(slot.result)
    end
    local e = slot.err or { message = "unknown error" }
    S.trace:finish(tc, "error", e.message)
    error(("child error in %s: %s"):format(method, e.message), 0)
  end
  wire:forget(id)
  if wire.broken then
    S.trace:finish(tc, "died", "rpc protocol error: " .. wire.broken)
    kill_process(S, "protocol")
    error(
      ("testing.rpc: rpc protocol error: %s\n%s"):format(wire.broken, death_message(S, method)),
      0
    )
  end
  if proc.exited then
    S.trace:finish(tc, "died", "child died")
    local path = write_trace(S, S.kill_reason or "crash")
    local msg = death_message(S, method)
    if path then
      msg = msg .. "\ntrace: " .. path
    end
    error(msg, 0)
  end
  -- timed out
  S.trace:finish(tc, "timeout")
  -- read before the kill: a step that starts many programs (git) is slow under load, not hung, and the message has to
  -- say so; without it a slow `git diff` read as a hang of git inside the child (2026-11-21, tasks.nvim)
  local waiting = M.descendant_names(proc.pid)
  local killed = S.opts.kill_on_timeout ~= false
  if killed then
    -- every Lua call is `nvim_exec_lua`: its code is what tells them apart
    local code = method == "nvim_exec_lua" and type(args[1]) == "string" and args[1] or method
    S.timed_out_call = vim.trim(code):match("^[^\n]*"):sub(1, 100)
    kill_process(S, "timeout")
  end
  local path = write_trace(S, "timeout")
  local msg = ("RPC call %s timed out after %d ms (child pid %d %s)"):format(
    method,
    timeout,
    proc.pid,
    killed and "was killed" or "is still running"
  )
  if #waiting > 0 then
    msg = msg
      .. ("; it was waiting on %s: a program it starts was slow or hung, a `lua` step of a sheet that starts many takes `timeout`"):format(
        table.concat(waiting, ", ")
      )
  end
  if path then
    msg = msg .. "\ntrace: " .. path
  end
  error(msg, 0)
end

---One RPC call that does not block: `cb(ok, result_or_message)` runs ONCE on the main loop, when the
---answer arrived or the process ended (whichever is first). There is no timeout of its own: the caller
---supervises its deadline and kills the process (`testing.child.kill_tree`), which ends the call with
---`ok = false` and the death message. Used by the warm pool (`testing.run.pool`), whose supervisor
---must go on while a spec file runs.
---@param S Testing.Rpc.State
---@param method string
---@param args any[]
---@param cb fun(ok: boolean, result: any)
local function request_async(S, method, args, cb)
  if not running(S) then
    vim.schedule(function()
      cb(false, death_message(S, method))
    end)
    return
  end
  local tc = S.trace:start(method, args)
  local finished = false
  local id
  local function finish(ok, result)
    if finished then
      return
    end
    finished = true
    if id then
      S.async[id] = nil
      S.wire.pending[id] = nil
    end
    cb(ok, result)
  end
  local werr
  id, werr = S.wire:request(method, args, function(slot)
    -- libuv callback (fast context): the callback of the caller runs on the main loop
    vim.schedule(function()
      if slot.ok then
        S.trace:finish(tc, "ok")
        finish(true, denil(slot.result))
      else
        local e = slot.err or { message = "unknown error" }
        S.trace:finish(tc, "error", e.message)
        finish(false, ("child error in %s: %s"):format(method, e.message))
      end
    end)
  end)
  if not id then
    S.trace:finish(tc, "error", werr)
    vim.schedule(function()
      finish(false, ("testing.rpc: %s"):format(tostring(werr)))
    end)
    return
  end
  S.async[id] = function(message)
    S.trace:finish(tc, "died", "child died")
    finish(false, message)
  end
end

---@param args table
---@param n integer
---@return any[]
local function pack_args(args, n)
  local out = {}
  for i = 1, n do
    local v = args[i]
    if v == nil then
      v = vim.NIL
    end
    out[i] = v
  end
  return out
end

---Metadata of the API (parameter types), fetched once per child, to turn `{}` into an empty dictionary where nvim wants one.
---@param S Testing.Rpc.State
---@return table<string, string[]>
local function api_params(S)
  if S.api_params then
    return S.api_params
  end
  local info = S.api_info or call(S, "nvim_get_api_info", {})
  S.api_info = info
  local map = {}
  local meta = type(info) == "table" and info[2] or nil
  for _, fn in ipairs(type(meta) == "table" and meta.functions or {}) do
    local types = {}
    for i, p in ipairs(fn.parameters or {}) do
      types[i] = p[1]
    end
    map[fn.name] = types
  end
  S.api_params = map
  return map
end

---@param S Testing.Rpc.State
---@param name string
---@param args any[]
local function coerce_dicts(S, name, args)
  local needs = false
  for _, a in ipairs(args) do
    if type(a) == "table" and next(a) == nil then
      needs = true
    end
  end
  if not needs then
    return
  end
  local types = api_params(S)[name] or {}
  for i, a in ipairs(args) do
    if
      type(a) == "table"
      and next(a) == nil
      and (types[i] == "Dict" or types[i] == "Dictionary")
    then
      args[i] = vim.empty_dict()
    end
  end
end

local BOOT = "require('testing.child.rpc_boot')"

---The `VimLeavePre` reaper exists only while a child does (a spec that drives children must not leave
---an autocmd behind, and an idle editor needs none).
local function hook_leave()
  if leave_hooked then
    return
  end
  leave_hooked = true
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("TestingRpcReaper", { clear = true }),
    callback = function()
      for S in pairs(registry) do
        if S.proc and not S.proc.ended then
          pcall(child_mod.kill_tree, S.proc)
        end
        remove_sandbox(S)
      end
    end,
  })
end

---@param S Testing.Rpc.State
local function unregister(S)
  registry[S] = nil
  if leave_hooked and next(registry) == nil then
    leave_hooked = false
    pcall(vim.api.nvim_del_augroup_by_name, "TestingRpcReaper")
  end
end

---The mark of the children registered so far: `M.reap_since(mark)` ends those registered after it.
---@return integer
function M.mark()
  return registered
end

---End the children registered after `mark` (`M.mark`) as `child.kill` does: the process tree, the sandbox, the
---registration (and with the last one the `VimLeavePre` reaper). A runner calls it when a case ran out of time: the
---case never reached its `child.close()`, and its editor would live to the end of the run. A child registered before
---the mark (one a file shares between its cases) is left alone. Never raises.
---@param mark integer
---@return integer ended
function M.reap_since(mark)
  local victims = {}
  for S in pairs(registry) do
    if (S.seq or 0) > mark then
      victims[#victims + 1] = S
    end
  end
  for _, S in ipairs(victims) do
    pcall(kill_process, S, "kill")
    pcall(remove_sandbox, S)
    unregister(S)
  end
  return #victims
end

---The arguments of `nvim_ui_attach` for a screen of `size` (default 24x80). `ext_hlstate`: every attribute comes with
---the highlight groups it is made of (`hl_attr_define`).
---@param size? { rows?: integer, cols?: integer }
---@return any[]
function M.ui_attach_args(size)
  size = size or {}
  return { size.cols or 80, size.rows or 24, { ext_linegrid = true, ext_hlstate = true } }
end

---Start (or restart) the process of `S`.
---@param S Testing.Rpc.State
---@param async_cb? fun(ok: boolean, err: string|nil) Do not wait for the boot request: report to this callback (main loop) instead.
---@return boolean ok
---@return string|nil err
local function start(S, async_cb)
  local opts = S.opts
  local before_enter = opts.ui == "before-enter"
  S.generation = S.generation + 1
  S.kill_reason, S.trace_artifact, S.api_params, S.ui, S.boot = nil, nil, nil, false, nil
  S.api_info, S.hit_enter_events = nil, nil
  -- what the attached UI was told about attributes: a new process numbers them anew
  S.hl, S.default_colors = {}, nil
  S.grid, S.drawn, S.changed_at = nil, nil, nil
  S.stdin_closed, S.death_output = nil, nil
  S.async = {}
  S.notifies, S.prompts = {}, {}
  S.trace = trace_mod.new()

  local deps = require("testing.deps")
  local self_dir = deps.self_dir()
  local prepend = opts.rtp_prepend
  local extra_env = vim.deepcopy(opts.extra_env or {})
  if not prepend then
    prepend = { self_dir }
    -- the lib.nvim of the project (itself when it is lib.nvim, or the one it resolves) before the runner's, as
    -- `run.options.child_rtp` (`testing.deps.project_lib`): in a worktree of lib.nvim, `$LIB_NVIM_DIR` names the main
    -- checkout, and the child loaded that one instead of the worktree's code
    local runner_lib = deps.resolve("lib.nvim", self_dir)
    local own = deps.resolve("lib.nvim", S.root)
    local lib = deps.project_lib(S.root, own and { own } or {}, runner_lib) or runner_lib
    if lib then
      prepend[#prepend + 1] = lib.dir
      extra_env[deps.env_name("lib.nvim")] = extra_env[deps.env_name("lib.nvim")] or lib.dir
    end
    -- the runner's behind it: what the runner needs and the project's lib.nvim lacks still comes from there
    if runner_lib and lib and not deps.same_dir(runner_lib.dir, lib.dir) then
      prepend[#prepend + 1] = runner_lib.dir
    end
    extra_env[deps.env_name("testing.nvim")] = extra_env[deps.env_name("testing.nvim")] or self_dir
    -- The project's minit looks for every dependency it declares. Without a sibling checkout or
    -- `.deps/` (a worktree, `ci commit`) only `$<NAME>_DIR` can tell it, and the allowlist drops that.
    local parent_env = opts.parent_env
    local resolve_opts = parent_env
        and {
          getenv = function(name)
            return parent_env[name]
          end,
        }
      or nil
    for _, name in ipairs(deps.declared(S.root)) do
      local var = deps.env_name(name)
      if not extra_env[var] then
        local found = deps.resolve(name, S.root, resolve_opts)
        if found then
          extra_env[var] = found.dir
        end
      end
    end
  end

  local e = child_mod.environment({
    parent_env = opts.parent_env,
    env_allow = opts.env_allow,
    -- the user's config reads the user's environment (`REPOS_DIR`, ...): all of it but `NVIM*`
    pass_env = opts.user_config ~= nil,
    extra_env = extra_env,
    raw_env = opts.raw_env,
    deterministic = opts.deterministic,
    isolate_home = opts.isolate_home,
    -- a restart that keeps the sandbox starts in the same directory (`child.restart({ keep_sandbox = true })`)
    base = S.keep and S.keep.base or opts.base,
    name = S.keep and S.keep.name or opts.name,
  })
  local mkdirp = require("lib.nvim.fs.mkdirp")
  for _, dir in pairs(e.dirs) do
    local ok, err = mkdirp(dir)
    if not ok then
      return false, ("cannot create %s: %s"):format(dir, tostring(err))
    end
  end
  local minit = opts.minit
  if opts.user_config then
    -- the user's config on top of the sandbox, read only (`testing.child.user_config`)
    local prepared, perr = require("testing.child.user_config").prepare(
      opts.user_config,
      e.sandbox,
      { config = e.dirs.config, data = e.dirs.data },
      prepend,
      require("testing.platform").is_windows()
    )
    if not prepared then
      return false, perr
    end
    for key, value in pairs(prepared.env) do
      e.env[key] = require("testing.platform").is_windows() and (value:gsub("/", "\\")) or value
    end
    minit = prepared.init
  elseif minit and minit ~= "" and vim.fn.filereadable(minit) == 0 then
    -- said here, by name: the child would only die with an exit code
    local shown, root = testing_paths.norm(minit), testing_paths.norm(S.root) .. "/"
    if shown:sub(1, #root) == root then
      shown = shown:sub(#root + 1)
    end
    return false, ("the init file %s is not there"):format(shown)
  end
  local job_file = e.sandbox .. "/job.json"
  local text, jerr = require("lib.nvim.json").encode({
    version = 1,
    rtp_prepend = prepend,
    rtp = opts.rtp or {},
    minit = minit,
    preload = opts.preload,
    disable_first_run = opts.disable_first_run ~= false,
    defer_plugins = opts.defer_plugins == true,
    real_clipboard = opts.real_clipboard == true,
    error_file = e.sandbox .. "/boot-error.txt",
  })
  if not text then
    return false, "cannot encode the job: " .. tostring(jerr)
  end
  local f, oerr = io.open(job_file, "wb")
  if not f then
    return false, ("cannot write %s: %s"):format(job_file, tostring(oerr))
  end
  f:write(text)
  f:close()
  local is_windows = require("testing.platform").is_windows()
  local function native(s)
    return is_windows and (s:gsub("/", "\\")) or s
  end
  e.env.TESTING_CHILD_JOB = native(job_file)
  -- the editor's own log lives in the sandbox (the default place is below XDG_STATE_HOME as well)
  e.env.NVIM_LOG_FILE = native(e.sandbox .. "/nvim.log")

  local init = testing_paths.norm(self_dir) .. "/lua/testing/child/rpc_init.lua"
  ---@diagnostic disable-next-line: missing-fields
  local plan = {
    argv = {
      opts.nvim or vim.v.progpath,
      "--embed",
      "--clean",
      "-n",
      "-i",
      "NONE",
      "-u",
      native(init),
    },
    cwd = native(S.root),
    env = e.env,
    detached = not is_windows,
    sandbox = e.sandbox,
    dirs = e.dirs,
    dropped_env = e.dropped_env,
    label = opts.defer_plugins and "a member of the warm pool" or nil,
  } --[[@as Testing.Child.Plan]]
  if not before_enter then
    -- headless: the editor starts at once, the UI comes with the first `screen()`
    table.insert(plan.argv, 3, "--headless")
  end
  -- the arguments of a restart (`child.restart({ args = ... })`), else those of the spawn
  vim.list_extend(plan.argv, S.args or opts.args or {})
  S.plan = plan

  local levels = level_names()
  local wire
  wire = wire_mod.new({
    write = function(bytes)
      local h = S.proc
      local pipe = h and h.stdin
      if not pipe or pipe:is_closing() then
        return false
      end
      local ok, req = pcall(pipe.write, pipe, bytes, function() end)
      return ok and req ~= nil
    end,
    -- libuv callback (fast context): tables only
    on_notify = function(method, args)
      if method == "redraw" then
        M._take_redraw(S, args)
        return
      end
      if method ~= "testing:event" then
        return
      end
      local kind, payload = args[1], args[2]
      if type(payload) ~= "table" then
        return
      end
      if kind == "notify" then
        local level = tonumber(payload.level) or 2
        local n = { msg = tostring(payload.msg), level = level, level_name = levels[level] or "?" }
        S.notifies[#S.notifies + 1] = n
        if #S.notifies > 500 then
          table.remove(S.notifies, 1)
        end
        S.trace:event("notify", n.msg, n.level_name)
      elseif kind == "prompt" then
        local p = { fn = tostring(payload.fn), text = tostring(payload.text or "") }
        S.prompts[#S.prompts + 1] = p
        if #S.prompts > 200 then
          table.remove(S.prompts, 1)
        end
        S.trace:event("prompt", p.fn .. ": " .. p.text)
      end
    end,
  })
  S.wire = wire

  local proc, serr = child_mod.spawn(plan, function(h)
    -- the process ended (main loop): keep what explains it, then the sandbox and the reaper are not needed
    if h ~= S.proc then
      return
    end
    S.death_output = stderr_tail(S)
    -- a restart that keeps the sandbox: the next process starts in it
    if not S.keep then
      remove_sandbox(S)
    end
    unregister(S)
    -- an asynchronous call that was waiting for an answer that will never come
    local message = death_message(S)
    for _, fail in pairs(vim.deepcopy(S.async, true)) do
      pcall(fail, message)
    end
  end, {
    on_stdout = function(data)
      local ok, err = pcall(wire.feed, wire, data)
      if not ok then
        wire.broken = tostring(err)
      end
    end,
  })
  if not proc then
    remove_sandbox(S)
    return false, serr
  end
  S.proc = proc
  registered = registered + 1
  S.seq = registered
  registry[S] = true
  hook_leave()

  -- `before-enter`: the editor waits for its UI before it sources its startup files (rpc_init too), and it answers
  -- every request that arrives while it waits, so the boot request is sent only once the UI is attached: it is then
  -- answered after the startup, `VimEnter` included
  local attach_args = before_enter and M.ui_attach_args(opts.size) or nil
  -- boot: runtimepath is in order (rpc_init), install the captures
  local boot_args = {
    -- a deferred runtimepath (`defer_plugins`) is put in place before anything is required
    -- (an editor whose start failed may still answer while it exits: that is no start)
    "local e = _G.__testing_start_failed; if e then error('testing child: ' .. e, 0) end; "
      .. "local r = _G.__testing_final_rtp; if r then vim.o.rtp = r; _G.__testing_final_rtp = nil end; return "
      .. BOOT
      .. ".install(...)",
    {
      {
        prompts = opts.prompts,
        notify_passthrough = opts.notify_passthrough,
        track_schedule = opts.track_schedule,
        ts_sync = M.ts_sync_of(opts),
        guard = opts.guard == nil and { repo = S.root } or opts.guard,
      },
    },
  }
  if async_cb then
    local boot_ms = opts.boot_timeout_ms or M.BOOT_TIMEOUT_MS
    local settled = false
    local gen = S.generation
    local function settle(ok, res)
      if settled then
        return
      end
      settled = true
      if ok then
        S.boot = res
        async_cb(true, nil)
        return
      end
      local why = M.boot_failure(S, res)
      pcall(child_mod.kill_tree, S.proc)
      kill_process(S, "kill")
      remove_sandbox(S)
      unregister(S)
      async_cb(false, why)
    end
    if attach_args then
      request_async(S, "nvim_ui_attach", attach_args, function(attached, aerr)
        if not attached then
          settle(false, aerr)
        elseif not settled and S.generation == gen then
          S.ui = true
          request_async(S, "nvim_exec_lua", boot_args, settle)
        end
      end)
    else
      request_async(S, "nvim_exec_lua", boot_args, settle)
    end
    vim.defer_fn(function()
      if not settled and S.generation == gen then
        settle(false, ("no answer within %d ms"):format(boot_ms))
      end
    end, boot_ms)
    return true, nil
  end
  local boot_ms = opts.boot_timeout_ms or M.BOOT_TIMEOUT_MS
  local ok, res = true, nil
  if attach_args then
    ok, res = pcall(call, S, "nvim_ui_attach", attach_args, boot_ms)
    S.ui = ok
  end
  if ok then
    ok, res = pcall(call, S, "nvim_exec_lua", boot_args, boot_ms)
  end
  if ok then
    S.boot = res
    -- Neovim 0.13+ answers the boot request in a hit-enter the startup raised, where up to 0.12 it waits and fails. The
    -- version is known only now, so the mode is asked once more: a watched call finds the prompt by itself
    if opts.watch_prompts and hit_enter_events(S) then
      ok, res = pcall(call, S, "nvim_exec_lua", { M.MODE_CODE, {} }, boot_ms)
    end
  end
  if not ok then
    local why = M.boot_failure(S, res)
    kill_process(S, "kill")
    remove_sandbox(S)
    unregister(S)
    return false, why
  end
  return true, nil
end

---@param S Testing.Rpc.State
---@param scope string
---@return table
local function scope_proxy(S, scope)
  return setmetatable({}, {
    __index = function(_, key)
      return call(S, "nvim_exec_lua", {
        "local scope, key = ...; return vim[scope][key]",
        { scope, key },
      })
    end,
    __newindex = function(_, key, value)
      if value == nil then
        value = vim.NIL
      end
      call(S, "nvim_exec_lua", {
        "local scope, key, value = ...; if value == vim.NIL then value = nil end; vim[scope][key] = value",
        { scope, key, value },
      })
    end,
  })
end

---@class Testing.Rpc.Child
---@field pid integer
---@field sandbox string Private directory of this child (removed by `kill`).
---@field dirs table<string, string> `config`, `data`, `state`, `cache`, `run`, `tmp`.
---@field call_timeout_ms integer Timeout of one call; may be changed.
---@field api table<string, fun(...): any> `child.api.nvim_*(...)` (the `nvim_` prefix is optional).
---@field fn table<string, fun(...): any> `child.fn.<vimfunction>(...)`.
---@field o table Options (`vim.o`): `child.o.lines`, `child.o.lines = 10`.
---@field bo table Buffer options of the CURRENT buffer.
---@field wo table Window options of the CURRENT window.
---@field g table `vim.g`.
---@field b table `vim.b` of the CURRENT buffer.
---@field w table `vim.w` of the CURRENT window.
---@field t table `vim.t` of the CURRENT tab.
---@field v table `vim.v`.
---@field env table `vim.env` of the child.
---@field request fun(method: string, args?: any[], timeout_ms?: integer): any
---@field lua fun(code: string, ...: any): any
---@field lua_get fun(expr: string, ...: any): any
---@field cmd fun(command: string)
---@field cmd_capture fun(command: string): string
---@field input fun(keys: string): integer
---@field feed fun(keys: string, feed_opts?: { remap?: boolean, typed?: boolean })
---@field mouse fun(button: string, action: string, mods: string, row: integer, col: integer, grid?: integer)
---@field settle fun(timeout_ms?: integer, settle_opts?: { interval_ms?: integer, rounds?: integer, raise?: boolean }): boolean, string|nil
---@field screen fun(): table
---@field ui_screen fun(mode?: string): table|nil The screen as the attached UI was last told it, no call into the child.
---@field ui_quiet_ms fun(): number|nil How long the screen the UI was told has not changed, nil before it drew.
---@field prompt fun(): string|nil The mode of the prompt the child stands in (`M.PROMPTS`), nil when none.
---@field notifies fun(nopts?: { clear?: boolean }): table[]
---@field prompts fun(nopts?: { clear?: boolean }): table[]
---@field messages fun(): string[]
---@field guard table<string, fun(...: any): any> Forwards to the guard handle in the child.
---@field effects fun(): table
---@field boot_info fun(): table
---@field rebaseline fun()
---@field alive fun(): boolean
---@field ensure_alive fun(): true
---@field status fun(): table
---@field stderr fun(): string
---@field trace fun(): table
---@field write_trace fun(reason?: string): { kind: string, path: string }|nil
---@field trace_artifact fun(): { kind: string, path: string }|nil
---@field close_stdin fun()
---@field reset fun(): string[]
---@field restart fun(): true
---@field kill fun(): true
---@field exec_async fun(code: string, args: any[], cb: fun(ok: boolean, result: any)) Run Lua code without blocking (see the function).
---@field proc fun(): Testing.Child.Handle The process handle (`testing.child`).
---@field death_text fun(): string What explains the end of the process.

---The state of a child that is about to start.
---@param opts Testing.Rpc.Opts
---@return Testing.Rpc.State
local function new_state(opts)
  ---@diagnostic disable-next-line: missing-fields
  return {
    opts = opts,
    root = testing_paths.root(opts.root or vim.fn.getcwd()),
    trace = trace_mod.new(),
    notifies = {},
    prompts = {},
    async = {},
    ui = false,
    hl = {},
    generation = 0,
  } --[[@as Testing.Rpc.State]]
end

---The handle a started child is driven through.
---@param S Testing.Rpc.State
---@param opts Testing.Rpc.Opts
---@return Testing.Rpc.Child
local function build_child(S, opts)
  -- a loose table: the members are assigned below (the class above documents them)
  ---@type table<string, any>
  local child = {
    pid = S.proc.pid,
    sandbox = S.plan.sandbox,
    dirs = S.plan.dirs,
    call_timeout_ms = opts.call_timeout_ms or M.CALL_TIMEOUT_MS,
  }

  ---Keep the user-visible timeout field in sync with the state the calls read.
  local function sync()
    S.opts.call_timeout_ms = child.call_timeout_ms
  end

  ---Raw request. `timeout_ms` overrides the default of this call.
  ---@param method string
  ---@param args? any[]
  ---@param timeout_ms? integer
  ---@return any
  function child.request(method, args, timeout_ms)
    sync()
    return call(S, method, args or {}, timeout_ms)
  end

  ---Run Lua code in the child (`nvim_exec_lua`); `...` are the arguments of the chunk (a `nil` arrives as `vim.NIL`).
  ---@param code string
  ---@param ... any
  ---@return any
  function child.lua(code, ...)
    sync()
    return call(S, "nvim_exec_lua", { code, pack_args({ ... }, select("#", ...)) })
  end

  ---Value of a Lua expression in the child: `child.lua_get("vim.fn.line('.')")`.
  ---@param expr string
  ---@param ... any
  ---@return any
  function child.lua_get(expr, ...)
    sync()
    return call(
      S,
      "nvim_exec_lua",
      { "return (" .. expr .. ")", pack_args({ ... }, select("#", ...)) }
    )
  end

  child.api = setmetatable({}, {
    __index = function(_, name)
      local full = name:sub(1, 5) == "nvim_" and name or ("nvim_" .. name)
      return function(...)
        sync()
        local args = pack_args({ ... }, select("#", ...))
        coerce_dicts(S, full, args)
        return call(S, full, args)
      end
    end,
  })
  child.fn = setmetatable({}, {
    __index = function(_, name)
      return function(...)
        sync()
        -- through `vim.fn` (not `nvim_call_function`): the prompt capture replaces `vim.fn.input` & co
        return call(S, "nvim_exec_lua", {
          "local name, args = ...; return vim.fn[name](unpack(args))",
          { name, pack_args({ ... }, select("#", ...)) },
        })
      end
    end,
  })

  ---Ex command(s).
  ---@param command string
  function child.cmd(command)
    sync()
    call(S, "nvim_command", { command })
  end

  ---Ex command with its output.
  ---@param command string
  ---@return string
  function child.cmd_capture(command)
    sync()
    local r = call(S, "nvim_exec2", { command, { output = true } })
    return type(r) == "table" and r.output or ""
  end

  for _, scope in ipairs({ "o", "bo", "wo", "g", "b", "w", "t", "v", "env" }) do
    child[scope] = scope_proxy(S, scope)
  end

  ---Type keys like a user (`nvim_input`): queued, NOT processed when this returns (use `settle`).
  ---@param keys string
  ---@return integer bytes
  function child.input(keys)
    sync()
    return call(S, "nvim_input", { keys })
  end

  ---Run keys to completion (`nvim_feedkeys` with the `x` flag: the typeahead is drained before this
  ---returns). `<Esc>`-style names are translated. Mappings apply (`remap`, default true); the keys are
  ---handled as typed (`t`).
  ---@param keys string
  ---@param feed_opts? { remap?: boolean, typed?: boolean, timeout?: integer } `timeout`: the RPC limit of the feed (ms).
  function child.feed(keys, feed_opts)
    sync()
    feed_opts = feed_opts or {}
    local mode = (feed_opts.remap == false and "n" or "m")
      .. (feed_opts.typed == false and "" or "t")
      .. "x"
    local codes = call(S, "nvim_replace_termcodes", { keys, true, false, true })
    call(S, "nvim_feedkeys", { codes, mode, false }, feed_opts.timeout)
  end

  ---Mouse event (`nvim_input_mouse`). `button`: "left", "right", "middle", "wheel", "move", "x1", "x2";
  ---`action`: "press", "drag", "release", "up", "down", "left", "right"; `mods`: "" or letters "SCAD";
  ---`row`/`col` are 0-based screen cells of `grid` (default 0 = the whole screen).
  ---@param button string
  ---@param action string
  ---@param mods string
  ---@param row integer
  ---@param col integer
  ---@param grid? integer
  function child.mouse(button, action, mods, row, col, grid)
    sync()
    call(S, "nvim_input_mouse", { button, action, mods or "", grid or 0, row, col })
  end

  ---Wait until the editor is idle: nothing typed is waiting, no mode waits for the user, no callback
  ---scheduled with `vim.schedule` is pending and no more libuv handles (timers, jobs, pipes, fs
  ---watchers) are active than at the baseline, in two probes in a row. See
  ---`testing.child.rpc_boot` `settle_state` for the heuristic and what it cannot know.
  ---
  ---A hit-enter prompt holds the probe back, so with `watch_prompts` settle raises the prompt's message. Neovim 0.13+
  ---answers the probe in the prompt: there the same is raised once two probes in a row found it (`child.prompt()`), and
  ---without `watch_prompts` the prompt is what was still busy when the time is up.
  ---@param timeout_ms? integer Default 1000.
  ---@param settle_opts? { interval_ms?: integer, rounds?: integer, raise?: boolean }
  ---@return boolean settled
  ---@return string|nil why What was still busy.
  function child.settle(timeout_ms, settle_opts)
    sync()
    settle_opts = settle_opts or {}
    local limit = timeout_ms or 1000
    local rounds = settle_opts.rounds or 2
    local t_end = uv.hrtime() / 1e6 + limit
    local quiet, last = 0, nil
    local probe = { "return " .. BOOT .. ".settle_state()", {} }
    local prompted = 0 -- probes in a row that found a waiting prompt
    while true do
      local remaining = math.max(100, t_end - uv.hrtime() / 1e6)
      local busy = call(S, "nvim_exec_lua", probe, remaining + 1000)
      local prompt = nil
      if type(busy) == "table" and busy.prompt then
        busy.prompt, prompt = nil, child.prompt()
      end
      prompted = prompt and prompted + 1 or 0
      if prompt and prompted >= 2 then
        if opts.watch_prompts then
          error(M.prompt_message(prompt, "nvim_exec_lua", probe), 0)
        end
        busy[("%s prompt (mode %s)"):format(M.PROMPTS[prompt], prompt)] = true
      end
      if prompt and prompted < 2 then
        quiet = 0 -- one probe alone may have met keys that pass a prompt: the next one decides
      elseif type(busy) == "table" and next(busy) == nil then
        quiet = quiet + 1
      elseif type(busy) == "table" then
        quiet, last = 0, busy
      else
        quiet = quiet + 1 -- an empty table arrives as nil
      end
      if quiet >= rounds then
        return true, nil
      end
      if prompted ~= 1 and uv.hrtime() / 1e6 >= t_end then
        local parts = {}
        for key, value in pairs(last or {}) do
          if type(value) == "table" then
            local items = {}
            for k, n in pairs(value) do
              items[#items + 1] = ("%s=%s"):format(k, tostring(n))
            end
            table.sort(items)
            parts[#parts + 1] = key .. " (" .. table.concat(items, ", ") .. ")"
          else
            parts[#parts + 1] = key .. (value == true and "" or (" " .. tostring(value)))
          end
        end
        table.sort(parts)
        local why = ("not idle after %d ms: %s"):format(limit, table.concat(parts, "; "))
        if last == nil then
          -- no probe found work: the probes themselves took longer than the limit (a busy machine), not a busy child
          why = (
            "not idle after %d ms: no probe found work, but %d quiet probe(s) in a row did not fit in the limit "
            .. "(a busy machine answers slowly: a longer settle, or TESTING_PRIORITY=normal)"
          ):format(limit, rounds)
        end
        if settle_opts.raise then
          error(why, 0)
        end
        return false, why
      end
      vim.wait(settle_opts.interval_ms or 5)
    end
  end

  ---Text grid of the screen: `{ size, cursor, mode, lines, attrs, text }` (`testing.child.rpc_boot` `screen`).
  ---@return table
  function child.screen()
    sync()
    if not S.ui then
      call(S, "nvim_ui_attach", M.ui_attach_args(opts.size))
      S.ui = true
    end
    if opts.watch_prompts then
      -- a prompt holds every call back: its screen comes from what the UI was told
      local mode = child.prompt()
      local deadline = uv.hrtime() + M.PROMPT_DRAW_MS * 1e6
      while mode do
        local shot = M._ui_screen(S, mode)
        if shot and (M._prompt_drawn(shot) or uv.hrtime() >= deadline) then
          return shot
        elseif not shot then
          error(M.prompt_message(mode, "screen", {}), 0)
        end
        vim.wait(5)
        mode = child.prompt()
      end
    end
    local ok, shot = pcall(call, S, "nvim_exec_lua", { "return " .. BOOT .. ".screen()", {} })
    if not ok then
      -- a prompt that came up while the screen was asked for
      local mode = M.prompt_of(shot) and child.prompt()
      local ui = mode and M._ui_screen(S, mode)
      if ui then
        return ui
      end
      error(shot, 0)
    end
    if type(shot) == "table" then
      M._by_look(S, shot)
    end
    return shot
  end

  ---The screen as the attached UI was last told it (`screen()` reads it this way in a prompt), without a call into the
  ---child; `mode` goes into the answer as it is. Nil before the UI drew anything.
  ---@param mode? string
  ---@return table|nil
  function child.ui_screen(mode)
    return M._ui_screen(S, mode or "?")
  end

  ---How long (ms) the screen the attached UI was told has not changed (no cell, no cursor), nil before it drew
  ---anything: what a snapshot waits for when parts of the UI draw debounced after the lines.
  ---@return number|nil
  function child.ui_quiet_ms()
    return S.changed_at and (uv.hrtime() - S.changed_at) / 1e6 or nil
  end

  ---The prompt the child stands in, by its mode (`r` hit-enter, `rm` more, `r?` `confirm()`; `M.PROMPTS`), nil when
  ---none. Asks `nvim_get_mode`, which the editor answers also in a prompt.
  ---@return string|nil mode
  function child.prompt()
    sync()
    local answer = call(S, "nvim_get_mode", {})
    if type(answer) ~= "table" or answer.mode ~= "r" or answer.blocking == true then
      return M.prompt_mode(answer)
    end
    -- Neovim 0.13+: a hit-enter that waits says `blocking` false too (`M.waiting_prompt`)
    return M.waiting_prompt(answer, hit_enter_events(S), function()
      return call(S, "nvim_exec_lua", { M.MODE_CODE, {} }, nil, true)
    end)
  end

  ---`vim.notify` calls the child made, oldest first: `{ msg, level, level_name }`. Kept by the parent:
  ---still there when the child died.
  ---@param nopts? { clear?: boolean }
  ---@return table[]
  function child.notifies(nopts)
    local out = vim.deepcopy(S.notifies)
    if nopts and nopts.clear then
      S.notifies = {}
    end
    return out
  end

  ---Prompts the child answered with "cancelled": `{ fn, text }`.
  ---@param nopts? { clear?: boolean }
  ---@return table[]
  function child.prompts(nopts)
    local out = vim.deepcopy(S.prompts)
    if nopts and nopts.clear then
      S.prompts = {}
    end
    return out
  end

  ---The lines of `:messages`.
  ---@return string[]
  function child.messages()
    sync()
    return call(S, "nvim_exec_lua", { "return " .. BOOT .. ".messages()", {} }) or {}
  end

  ---Forward a call to the guard handle that was installed in the child (`testing.guard.install`
  ---returns it): `child.guard.begin_case({ id = ... })`, `child.guard.end_case()`,
  ---`child.guard.collect()`, `child.guard.answer_prompts({ ... })`. Arguments and results must be
  ---plain data. Raises when no guard handle is installed.
  child.guard = setmetatable({}, {
    __index = function(_, method)
      return function(...)
        sync()
        return call(S, "nvim_exec_lua", {
          "return " .. BOOT .. ".guard_call(...)",
          { method, pack_args({ ... }, select("#", ...)) },
        })
      end
    end,
  })

  ---What the guard collected: the ledger `{ spawned, network, fs_outside_tmp }` (empty without a guard).
  ---@return table
  function child.effects()
    sync()
    return call(S, "nvim_exec_lua", { "return " .. BOOT .. ".effects()", {} }) or {}
  end

  ---Boot facts: `{ guard = "absent"|"installed", nvim = "0.12.2", chan }`.
  ---@return table
  function child.boot_info()
    return vim.deepcopy(S.boot or {})
  end

  ---Take the handle baseline again after something long-lived was started on purpose.
  function child.rebaseline()
    sync()
    call(S, "nvim_exec_lua", { BOOT .. ".rebaseline()", {} })
  end

  ---Is the process running? (never raises)
  ---@return boolean
  function child.alive()
    return running(S)
  end

  ---Raise `child died: ...` when the process is gone.
  ---@return true
  function child.ensure_alive()
    if not running(S) then
      local path = write_trace(S, S.kill_reason or "crash")
      local msg = death_message(S)
      if path then
        msg = msg .. "\ntrace: " .. path
      end
      error(msg, 0)
    end
    return true
  end

  ---`{ state, exit?, exit_text?, kill_reason? }`; `state` is "running", "exited" (ended by itself),
  ---"killed" or "crashed" (ended with a signal or a non-zero exit code on its own).
  ---@return table
  function child.status()
    local h = S.proc
    if running(S) then
      return { state = "running" }
    end
    local st = "exited"
    if S.kill_reason then
      st = "killed"
    elseif S.stdin_closed then
      st = "exited" -- an editor whose client went away quits with exit code 1: expected here
    elseif h and h.exit and ((h.exit.signal or 0) ~= 0 or (h.exit.code or 0) ~= 0) then
      st = "crashed"
    end
    return {
      state = st,
      exit = h and h.exit,
      exit_text = h and h.exit and child_mod.describe_exit(h.exit) or nil,
      kill_reason = S.kill_reason,
    }
  end

  ---Tail of the child's stderr.
  ---@return string
  function child.stderr()
    return S.proc and child_mod.text(S.proc.err) or ""
  end

  ---The trace (recent calls, events, stderr) as a table.
  ---@return table
  function child.trace()
    return S.trace:snapshot({
      reason = "snapshot",
      stderr = S.proc and child_mod.text(S.proc.err) or "",
    })
  end

  ---Write the trace file now (it is written by itself on timeout and crash).
  ---@param reason? string
  ---@return { kind: string, path: string }|nil artifact For `case.artifacts`.
  function child.write_trace(reason)
    S.trace_artifact = nil
    write_trace(S, reason or "requested")
    return S.trace_artifact and vim.deepcopy(S.trace_artifact) or nil
  end

  ---The artifact record of the trace file that was written (nil if none).
  ---@return { kind: string, path: string }|nil
  function child.trace_artifact()
    return S.trace_artifact and vim.deepcopy(S.trace_artifact) or nil
  end

  ---Close the child's stdin: an embedded editor quits when its client goes away (no hang).
  function child.close_stdin()
    local pipe = S.proc and S.proc.stdin
    if pipe and not pipe:is_closing() then
      S.stdin_closed = true
      pipe:close()
    end
  end

  ---Warm reset: buffers, windows, tabs, mode, command line, cwd back to the baseline; the
  ---captures are cleared. Returns what is still different (autocmds, global mappings, `vim.g` keys,
  ---handles): empty = clean; otherwise `restart()` is the correct answer.
  ---@return string[] leaks
  function child.reset()
    sync()
    S.notifies, S.prompts = {}, {}
    return call(S, "nvim_exec_lua", { "return " .. BOOT .. ".reset()", {} }) or {}
  end

  ---Kill the child (whole process tree) and start a new one with the same options; the handle stays
  ---the same, `pid` changes (and `sandbox` and `dirs`, unless they are kept).
  ---
  ---`quit = true` ends the editor the way a person does (`:qall!`: `VimLeavePre` and `VimLeave` run, a session
  ---plugin writes its files) and waits up to `quit_timeout_ms` (`M.QUIT_MS`) for it; an editor that does not quit is
  ---killed and the restart raises. `keep_sandbox = true` starts the new editor in the same sandbox (its `stdpath`
  ---and temp directories), so what the first one wrote is there for the second. `args` replaces the arguments of
  ---the command line (`opts.args`) for this start and the next ones.
  ---@param ropts? { quit?: boolean, keep_sandbox?: boolean, args?: string[], quit_timeout_ms?: integer }
  ---@return true
  function child.restart(ropts)
    ropts = ropts or {}
    local sandbox = S.plan and S.plan.sandbox
    -- set before the editor ends: the end of its process must leave the sandbox
    S.keep = ropts.keep_sandbox
        and sandbox
        and { base = vim.fs.dirname(sandbox), name = vim.fs.basename(sandbox) }
      or nil
    local qerr
    if ropts.quit and running(S) then
      local h = S.proc
      -- no answer comes: the editor is gone before it could send one
      request_async(S, "nvim_command", { "qall!" }, function() end)
      local timeout = ropts.quit_timeout_ms or M.QUIT_MS
      if not vim.wait(timeout, function()
        return h.exited == true
      end, 10) then
        qerr = ("the editor did not quit within %d ms (:qall!)"):format(timeout)
        S.keep = nil
      end
    end
    kill_process(S, "kill")
    if not S.keep then
      remove_sandbox(S)
    end
    unregister(S)
    if qerr then
      error("testing.rpc: restart failed: " .. qerr, 0)
    end
    if ropts.args then
      S.args = vim.deepcopy(ropts.args)
    end
    local rok, rerr = start(S)
    S.keep = nil
    if not rok then
      error("testing.rpc: restart failed: " .. tostring(rerr), 0)
    end
    child.pid, child.sandbox, child.dirs = S.proc.pid, S.plan.sandbox, S.plan.dirs
    return true
  end

  ---Kill the child and its whole process tree (`taskkill /T /F` on Windows, the process group
  ---elsewhere), wait until it is gone and remove its sandbox. Idempotent.
  function child.kill()
    kill_process(S, "kill")
    remove_sandbox(S)
    unregister(S)
    return true
  end

  ---Run Lua code in the child WITHOUT waiting: `cb(ok, result_or_message)` runs once on the main
  ---loop, when the answer arrived or the process ended. No timeout of its own: whoever calls this
  ---supervises the deadline and kills the process (`testing.child.kill_tree(child.proc())`), which
  ---completes the call with `ok = false` and the death message. `code` and `args` as in `lua`.
  ---@param code string
  ---@param args any[]
  ---@param cb fun(ok: boolean, result: any)
  function child.exec_async(code, args, cb)
    sync()
    request_async(S, "nvim_exec_lua", { code, pack_args(args, #args) }, cb)
  end

  ---The process handle (`testing.child`): what a supervisor needs to kill the tree or read the exit.
  ---@return Testing.Child.Handle
  function child.proc()
    return S.proc
  end

  ---What explains the end of the process (stderr tail, reason of a failed start, log tail).
  ---@return string
  function child.death_text()
    return stderr_tail(S)
  end

  return child --[[@as Testing.Rpc.Child]]
end

---The colour of an attribute (`foreground` of `hl_attr_define`) as `#rrggbb`.
---@param v any
---@return string|nil
local function rgb(v)
  return type(v) == "number" and ("#%06x"):format(v) or nil
end

-- The redraw events the screen of the attached UI is kept from (`M._take_grid`).
local GRID_EVENTS = {
  grid_resize = true,
  grid_clear = true,
  grid_line = true,
  grid_scroll = true,
  grid_cursor_goto = true,
  flush = true,
}
-- The letters of a screen read from the UI, as `rpc_boot.screen` gives them (before `_by_look`).
local UI_ATTR_LETTERS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"

-- The style keys of an attribute that a sheet may ask for.
local STYLES = { "bold", "italic", "underline", "undercurl", "strikethrough", "reverse" }

---Take the `redraw` batch of the attached UI: only what says what an attribute is made of. Fast context: tables only.
---@param S table
---@param args any
function M._take_redraw(S, args)
  if type(args) ~= "table" then
    return
  end
  for _, batch in ipairs(args) do
    if type(batch) == "table" and batch[1] == "hl_attr_define" then
      for i = 2, #batch do
        local def = batch[i]
        if type(def) == "table" and type(def[1]) == "number" then
          local attrs, info = type(def[2]) == "table" and def[2] or {}, def[4]
          local groups = {}
          for _, item in ipairs(type(info) == "table" and info or {}) do
            local name = type(item) == "table" and (item.hi_name or item.ui_name)
            if type(name) == "string" and name ~= "" and not vim.tbl_contains(groups, name) then
              groups[#groups + 1] = name
            end
          end
          local entry = {
            -- what the attribute looks like, all of it: the key the attribute table used before ext_hlstate
            look = M._look_key(attrs, def[3]),
            groups = groups,
            fg = rgb(attrs.foreground),
            bg = rgb(attrs.background),
            sp = rgb(attrs.special),
            reverse = attrs.reverse == true,
          }
          for _, k in ipairs(STYLES) do
            entry[k] = attrs[k] == true or nil
          end
          S.hl[def[1]] = entry
        end
      end
    elseif type(batch) == "table" and batch[1] == "default_colors_set" then
      local last = batch[#batch]
      if type(last) == "table" then
        S.default_colors = { fg = rgb(last[1]), bg = rgb(last[2]) }
      end
    elseif type(batch) == "table" and GRID_EVENTS[batch[1]] then
      M._take_grid(S, batch)
    end
  end
end

---A blank row of `cols` cells.
---@param cols integer
---@return { text: string[], hl: integer[] }
local function blank_row(cols)
  local text, hl = {}, {}
  for c = 1, cols do
    text[c], hl[c] = " ", 0
  end
  return { text = text, hl = hl }
end

---The screen as the attached UI was told it (`ext_linegrid`, the one grid of a UI without `ext_multigrid`), kept from
---the redraw events: what `screen()` reads while the child stands in a prompt and answers no call. `S.grid` is the
---grid being drawn, `S.drawn` the rows and cursor as of the last `flush` (a redraw may span several batches).
---Fast context: tables only.
---@param S table
---@param batch any[] `{ name, args... }`
function M._take_grid(S, batch)
  local name = batch[1]
  local g = S.grid
  if name == "grid_resize" then
    for i = 2, #batch do
      local a = batch[i]
      if type(a) == "table" and a[1] == 1 and type(a[2]) == "number" and type(a[3]) == "number" then
        g = { cols = a[2], rows = a[3], row = {}, cursor = { 0, 0 }, dirty = {} }
        for r = 1, g.rows do
          g.row[r], g.dirty[r] = blank_row(g.cols), true
        end
        S.grid, S.drawn = g, { rows = g.rows, cols = g.cols, row = {}, cursor = { 0, 0 } }
      end
    end
    return
  end
  if not g then
    return
  end
  if name == "grid_clear" then
    for r = 1, g.rows do
      g.row[r], g.dirty[r] = blank_row(g.cols), true
    end
  elseif name == "grid_line" then
    for i = 2, #batch do
      local a = batch[i]
      local row = type(a) == "table" and a[1] == 1 and type(a[2]) == "number" and g.row[a[2] + 1]
      if row and type(a[3]) == "number" and type(a[4]) == "table" then
        local c, hl = a[3] + 1, 0
        for _, cell in ipairs(a[4]) do
          if type(cell) == "table" then
            if type(cell[2]) == "number" then
              hl = cell[2]
            end
            for _ = 1, (type(cell[3]) == "number" and cell[3] or 1) do
              if c <= g.cols then
                row.text[c], row.hl[c] = tostring(cell[1]), hl
              end
              c = c + 1
            end
          end
        end
        g.dirty[a[2] + 1] = true
      end
    end
  elseif name == "grid_scroll" then
    for i = 2, #batch do
      local a = batch[i]
      -- { grid, top, bot, left, right, rows, cols }: the region moves up by `rows` (down when negative)
      if type(a) == "table" and a[1] == 1 and type(a[6]) == "number" and a[6] ~= 0 then
        local top, bot, left, right, n = a[2], a[3], a[4], a[5], a[6]
        local from, to, step = top, bot - n - 1, 1
        if n < 0 then
          from, to, step = bot - 1, top - n, -1
        end
        for r = from, to, step do
          local dst, src = g.row[r + 1], g.row[r + n + 1]
          if dst and src then
            for c = left + 1, right do
              dst.text[c], dst.hl[c] = src.text[c], src.hl[c]
            end
            g.dirty[r + 1] = true
          end
        end
      end
    end
  elseif name == "grid_cursor_goto" then
    local a = batch[#batch]
    if type(a) == "table" and a[1] == 1 then
      g.cursor = { tonumber(a[2]) or 0, tonumber(a[3]) or 0 }
    end
  elseif name == "flush" then
    local d = S.drawn
    -- `S.changed_at`: when a flush last changed a cell or the cursor (a redraw of the same picture does not count)
    local changed = d.cursor[1] ~= g.cursor[1] or d.cursor[2] ~= g.cursor[2]
    for r in pairs(g.dirty) do
      local row, old = g.row[r], d.row[r]
      if
        not changed
        and (
          not old
          or not vim.deep_equal(old.text, row.text)
          or not vim.deep_equal(old.hl, row.hl)
        )
      then
        changed = true
      end
      d.row[r] = { text = { unpack(row.text) }, hl = { unpack(row.hl) } }
    end
    g.dirty = {}
    d.cursor = { g.cursor[1], g.cursor[2] }
    if changed or not S.changed_at then
      S.changed_at = uv.hrtime()
    end
  end
end

---A screen as `rpc_boot.screen` answers it, from the last drawn state of the attached UI (`S.drawn`); `mode` is the
---mode the child is in. Nil before the UI drew anything.
---@param S table
---@param mode string
---@return table|nil
function M._ui_screen(S, mode)
  local d = S.drawn
  if not d or not d.row[1] then
    return nil
  end
  local lines, attrs, cells, cell_attrs, trimmed = {}, {}, {}, {}, {}
  local letters, n, attr_ids = {}, 0, vim.empty_dict()
  for r = 1, d.rows do
    local row = d.row[r] or blank_row(d.cols)
    local text, marks, rcells, rmarks = {}, {}, {}, {}
    for c = 1, d.cols do
      local s, id = row.text[c] or " ", row.hl[c] or 0
      local mark = " "
      if id ~= 0 then
        if not letters[id] then
          n = n + 1
          local letter = UI_ATTR_LETTERS:sub(n, n)
          letters[id] = letter ~= "" and letter or "?"
          if letter ~= "" then
            attr_ids[letter] = id
          end
        end
        mark = letters[id]
      end
      -- the right half of a wide character is an empty cell, as `screenstring()` says
      if s ~= "" then
        text[#text + 1], marks[#marks + 1] = s, mark
      end
      rcells[c], rmarks[c] = s, s ~= "" and mark or " "
    end
    lines[r], attrs[r] = table.concat(text), table.concat(marks)
    cells[r], cell_attrs[r] = rcells, table.concat(rmarks)
    trimmed[r] = (lines[r]:gsub("%s+$", ""))
  end
  local shot = {
    size = { rows = d.rows, cols = d.cols },
    cursor = { row = d.cursor[1] + 1, col = d.cursor[2] + 1 },
    mode = mode,
    lines = lines,
    attrs = attrs,
    text = table.concat(trimmed, "\n"),
    cells = cells,
    cell_attrs = cell_attrs,
    attr_ids = attr_ids,
    -- not read through the child: it holds no call while a prompt is up
    from_ui = true,
  }
  M._by_look(S, shot)
  return shot
end

---Does a screen taken in a prompt show the prompt? A callback of the child that redraws during a `confirm()` sends a
---picture without the line of the choices, the cursor in column 1, and the editor draws the line again behind it. The
---cursor of a drawn prompt stands behind its text, or below it when the text fills the line.
---@param shot table
---@return boolean
function M._prompt_drawn(shot)
  local row, col = shot.cursor.row, shot.cursor.col
  if col == 1 then
    local above = shot.cells[row - 1]
    return above ~= nil and above[#above] ~= " "
  end
  return table.concat(shot.cells[row], "", 1, col - 1):find("%S") ~= nil
end

---A table as one string, keys sorted: what an attribute looks like.
---@param t any
---@return string
local function flat(t)
  if type(t) ~= "table" then
    return ""
  end
  local keys = vim.tbl_keys(t)
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  local parts = {}
  for _, k in ipairs(keys) do
    parts[#parts + 1] = tostring(k) .. "=" .. tostring(t[k])
  end
  return table.concat(parts, ",")
end

---The look of an attribute: its rgb and cterm attributes.
---@param rgb_attrs any
---@param cterm_attrs any
---@return string
function M._look_key(rgb_attrs, cterm_attrs)
  return flat(rgb_attrs) .. "|" .. flat(cterm_attrs)
end

local LOOK_LETTERS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"

---The letters of a screen by LOOK, as before `ext_hlstate`: with it the editor keeps one attribute per group, so two
---groups that look the same would get two letters and every snapshot written before would differ. `attrs` and
---`cell_attrs` get one letter per distinct look, in order of first appearance (by screen column); the letters per
---attribute stay as `hl_attrs` / `hl_cell_attrs`, and `hl` says what each of those is. `look_groups[letter]` are the
---groups drawn with a look, in order of first appearance.
---@param S table
---@param shot table The answer of `rpc_boot.screen` (`attr_ids` is taken out).
function M._by_look(S, shot)
  local ids = shot.attr_ids
  shot.attr_ids = nil
  shot.hl = M._hl_of(S, ids)
  if type(ids) ~= "table" or type(shot.cell_attrs) ~= "table" then
    return
  end
  local to_look, by_key, n, look_groups = { [" "] = " ", ["?"] = "?" }, {}, 0, {}
  local function look_of(letter)
    if to_look[letter] then
      return to_look[letter]
    end
    local def = S.hl and S.hl[ids[letter]]
    local key = def and def.look or ("id:" .. tostring(ids[letter]))
    if not by_key[key] then
      n = n + 1
      by_key[key] = n <= #LOOK_LETTERS and LOOK_LETTERS:sub(n, n) or "?"
    end
    local look = by_key[key]
    to_look[letter] = look
    local groups = look_groups[look] or {}
    for _, g in ipairs(shot.hl[letter] and shot.hl[letter].groups or {}) do
      if not vim.tbl_contains(groups, g) then
        groups[#groups + 1] = g
      end
    end
    look_groups[look] = groups
    return look
  end
  shot.hl_attrs, shot.hl_cell_attrs = shot.attrs, shot.cell_attrs
  local cell_attrs, attrs = {}, {}
  for r, row in ipairs(shot.cell_attrs) do
    cell_attrs[r] = row:gsub(".", look_of)
  end
  for r, row in ipairs(shot.attrs or {}) do
    attrs[r] = row:gsub(".", look_of)
  end
  shot.cell_attrs, shot.attrs = cell_attrs, attrs
  shot.look_groups = look_groups
end

---What each attribute letter of a screen is: `{ [letter] = { groups, fg, bg, sp, bold, ... } }`, the colours of a
---cell as drawn (the default colours where the attribute has none). Nil when the child did not say which attribute a
---letter stands for (an older boot).
---@param S table
---@param attr_ids any `{ [letter] = id }` of `rpc_boot.screen`.
---@return table<string, table>|nil
function M._hl_of(S, attr_ids)
  if type(attr_ids) ~= "table" then
    return nil
  end
  local out = {}
  local default = S.default_colors or {}
  for letter, id in pairs(attr_ids) do
    local def = S.hl and S.hl[id] or {}
    local e = vim.deepcopy(def)
    e.groups = e.groups or {}
    e.fg, e.bg = e.fg or default.fg, e.bg or default.bg
    if e.reverse then
      e.fg, e.bg = e.bg, e.fg
    end
    out[letter] = e
  end
  -- a cell without a highlight: no group, the default colours
  out[" "] = { groups = {}, fg = default.fg, bg = default.bg }
  return out
end

---Start a child.
---@param opts? Testing.Rpc.Opts
---@return Testing.Rpc.Child|nil child
---@return string|nil err
function M.spawn(opts)
  opts = vim.deepcopy(opts or {})
  local S = new_state(opts)
  local ok, err = start(S)
  if not ok then
    unregister(S)
    return nil, err
  end
  return build_child(S, opts), nil
end

---Start a child without blocking: `cb(child)` or `cb(nil, err)` runs on the main loop once the
---editor answered its boot request (a parallel pool starts several at once).
---@param opts? Testing.Rpc.Opts
---@param cb fun(child: Testing.Rpc.Child|nil, err: string|nil)
function M.spawn_async(opts, cb)
  opts = vim.deepcopy(opts or {})
  local S = new_state(opts)
  local ok, err = start(S, function(started, serr)
    if not started then
      unregister(S)
      cb(nil, serr)
      return
    end
    cb(build_child(S, opts), nil)
  end)
  if not ok then
    unregister(S)
    vim.schedule(function()
      cb(nil, err)
    end)
  end
end

return M
