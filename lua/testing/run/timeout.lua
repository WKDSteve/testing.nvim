---@module 'testing.run.timeout'
---@brief Best-effort in-process timeouts for a spec file and for single cases.
---@description
--- A spec that hangs must not hang the run (guard rail L2). Lua in one Neovim cannot be preempted, so
--- this module injects an error into the running spec instead, with two mechanisms:
---
---   * a COUNT HOOK (`debug.sethook(fn, "", N)`): every `N` VM instructions the hook compares the clock
---     with the deadlines and raises `testing: timeout: ...` when one has passed. This stops a spec that
---     spins in Lua (`while true do end`, a retry loop without exit). LuaJIT does not call hooks from
---     JIT-compiled traces, so the compiler is switched off for as long as a guard is active (and
---     back on afterwards, if it was on);
---   * a `vim.wait` WRAPPER: `vim.wait(ms, cond)` is clamped to the time that is left and raises when the
---     clamped wait ran out. This stops the other common hang, waiting for a condition that never comes.
---
--- Known limits (not hidden, see `docs`/`run/README.md`): a spec that blocks inside C, e.g.
--- `vim.system(...):wait()` without a timeout, `io.read`, a blocking `vim.fn.system`, a stuck RPC call,
--- cannot be interrupted. Only a child process that can be killed (the isolated driver of M2) gives a
--- hard kill. A spec that catches the raised error with `pcall` keeps running; the FILE deadline is
--- persistent (it raises again at the next check), the CASE deadline is one-shot (it must not fire
--- again inside the runner's own bookkeeping) and is re-armed by `guard:arm_case()`. The runner's own work after a
--- case is kept out of the deadlines' way: the guard layer's checks (`guard:suspend`) and putting back what captured
--- the case's output and judging it (`testing.policy`, `pause`/`resume`).
---
--- Guards nest (a run of this project inside one of its own specs): the hook checks every active
--- guard, innermost first, and the machinery (hook, JIT state, `vim.wait`) is restored only when the
--- last guard stops.

local M = {}

-- Everything the count hook touches is bound HERE, at load time. A spec may stub `vim.uv.hrtime`,
-- `os.clock` or `error` (a spec of the code under test that fakes time is common); the guard must
-- never read such a stub, or a faked clock turns into a bogus timeout (and a verdict that depends on
-- the instruction count between two hook calls). The hook calls nothing through `vim.uv`.
local hrtime = vim.uv.hrtime
local sethook = debug.sethook
local gethook = debug.gethook
local error_ = error
local ipairs_ = ipairs
local fmt = string.format
local huge = math.huge

---Prefix of every error this module raises; the driver recognizes a timeout case by it.
---@type string
M.MARKER = "testing: timeout:"

---While true, `start` hands out guards that install nothing (no hook, no `vim.wait` wrapper, no deadline): a run
---under a debugger (`--debug`, `testing.run.debug`) needs `debug.sethook` for the debugger's own hook, and a case
---that stands at a breakpoint must not time out.
---@type boolean
M.suspended = false

---Instructions between two clock checks. Small enough to react within milliseconds, large enough
---that the check is cheap.
---@type integer
M.HOOK_COUNT = 10000

---@class Testing.Timeout.Guard
---@field label string What is guarded (for the message), e.g. a spec path.
---@field file_ms integer|nil
---@field case_ms integer|nil
---@field file_deadline number|nil Clock value (ms) after which the file is over; nil = none.
---@field case_deadline number|nil Clock value of the current case window; nil = none or already fired.
---@field case_opened boolean A case window was opened (always, unless `defer_case`).
---@field fired_file boolean The file deadline passed.
---@field fired_case boolean A case deadline passed since the last `take_case`.
---@field stopped boolean
---@field cuts? table<string, { ms: integer, reason: string }> Deadlines `reserve` moved forward.
---@field clock fun(): number
local Guard = {}
Guard.__index = Guard

---@type Testing.Timeout.Guard[]
local active = {}

---@class Testing.Timeout.Saved
---@field hook function|nil
---@field mask string|nil
---@field count integer|nil
---@field jit_was_on boolean
---@field wait function

---@type Testing.Timeout.Saved|nil
local saved
---Open `pause` calls: while above 0, no guard raises (`M.pause`).
local paused = 0

local function hrtime_ms()
  return hrtime() / 1e6
end

---@param g Testing.Timeout.Guard
---@param what string
---@param ms integer
local function raise(g, what, ms)
  -- a deadline `reserve` moved forward: the time named is the one that really ended, and why
  local cut = g.cuts and g.cuts[what .. "_deadline"]
  local why = ""
  if cut then
    why = fmt("; %d ms before its %d ms limit, %s", cut.ms, ms, cut.reason)
    ms = ms - cut.ms
  end
  error_(
    fmt("%s %s exceeded %d ms (in-process best effort): %s%s", M.MARKER, what, ms, g.label, why),
    0
  )
end

---Check every active guard; raises when a deadline has passed. Called by the hook and the wait wrapper.
local function check()
  if paused > 0 then
    return
  end
  for i = #active, 1, -1 do
    local g = active[i]
    local now = g.clock()
    if g.file_deadline and now >= g.file_deadline then
      g.fired_file = true
      raise(g, "file", g.file_ms --[[@as integer]])
    end
    if g.case_deadline and now >= g.case_deadline then
      g.case_deadline = nil
      g.fired_case = true
      raise(g, "case", g.case_ms --[[@as integer]])
    end
  end
end

---Smallest time (ms) left before any deadline; nil when no guard has one.
---@return number|nil
local function remaining()
  if paused > 0 then
    return nil
  end
  local best
  for _, g in ipairs_(active) do
    local now = g.clock()
    for _, d in ipairs_({ g.file_deadline or huge, g.case_deadline or huge }) do
      if d ~= huge then
        local left = d - now
        if best == nil or left < best then
          best = left
        end
      end
    end
  end
  return best
end

---@param real function The unwrapped `vim.wait`.
---@return function
local function wrap_wait(real)
  return function(timeout, cond, interval, fast_only)
    local left = remaining()
    if left == nil or type(timeout) ~= "number" then
      return real(timeout, cond, interval, fast_only)
    end
    if left <= 0 then
      check()
    end
    local clamped = timeout > left
    if clamped then
      timeout = math.ceil(left) + 1
    end
    local ok, code = real(timeout, cond, interval, fast_only)
    if clamped and not ok then
      -- the clamped wait ran out: the deadline has passed (or is a millisecond away)
      check()
    end
    return ok, code
  end
end

local function install()
  local hook, mask, count = gethook()
  saved = {
    hook = hook,
    mask = mask,
    count = count,
    jit_was_on = (jit ~= nil and jit.status() == true),
    wait = vim.wait,
  }
  if jit then
    jit.off()
  end
  sethook(check, "", M.HOOK_COUNT)
  vim.wait = wrap_wait(saved.wait)
end

local function uninstall()
  local s = saved
  saved = nil
  if not s then
    return
  end
  sethook()
  if s.hook then
    sethook(s.hook, s.mask or "", s.count or 0)
  end
  vim.wait = s.wait
  if s.jit_was_on and jit then
    jit.on()
  end
end

---@class Testing.Timeout.Opts
---@field label? string
---@field file_ms? integer Deadline of the whole file, from now.
---@field case_ms? integer Window of one case, from now (re-armed with `arm_case`).
---@field defer_case? boolean The first case window does not open now but with `first_case` or `arm_case`: what a file does before its first case (big `describe` bodies) is not a stuck case, only `file_ms` counts, as for the hard limit of a child.
---@field clock? fun(): number Monotonic milliseconds (default: `uv.hrtime`, bound at load time).

---Start guarding. The caller MUST `stop` the guard (also after an error).
---@param opts? Testing.Timeout.Opts
---@return Testing.Timeout.Guard
function M.start(opts)
  opts = opts or {}
  local clock = opts.clock or hrtime_ms
  local now = clock()
  ---@type Testing.Timeout.Guard
  local g = setmetatable({
    label = opts.label or "?",
    file_ms = opts.file_ms,
    case_ms = opts.case_ms,
    file_deadline = opts.file_ms and (now + opts.file_ms) or nil,
    case_deadline = (opts.case_ms and not opts.defer_case) and (now + opts.case_ms) or nil,
    case_opened = not opts.defer_case,
    fired_file = false,
    fired_case = false,
    stopped = false,
    clock = clock,
  }, Guard)
  if M.suspended then
    g.file_deadline, g.case_deadline, g.file_ms, g.case_ms = nil, nil, nil, nil
    g.stopped = true
    return g
  end
  if #active == 0 then
    install()
  end
  active[#active + 1] = g
  return g
end

---A new case window starts now (the previous case ended).
function Guard:arm_case()
  self.fired_case = false
  self.case_opened = true
  if self.case_ms and not self.stopped then
    if self.cuts then
      self.cuts.case_deadline = nil
    end
    self.case_deadline = self.clock() + self.case_ms
  end
end

---A case is about to start: opens the window of a `defer_case` guard if none was open yet. Later cases
---keep the window the end of the previous one opened (`arm_case`).
function Guard:first_case()
  if not self.case_opened then
    self:arm_case()
  end
end

---True once (and clears the flag) when a case deadline fired since the last call.
---@return boolean
function Guard:take_case()
  local fired = self.fired_case
  self.fired_case = false
  return fired
end

---Run `fn` with this guard's deadlines out of the way and put them back afterwards: the runner's own
---bookkeeping (what the guard layer checks after a case, for instance) must not be cut off by the
---deadline the spec has just exceeded; the error would be blamed on the guard layer ("diff of env
---failed: testing: timeout"). The deadlines are persistent: the spec is stopped again as soon as `fn`
---is over.
---@param fn fun(): any, any
---@return any a The first result of `fn`.
---@return any b The second result of `fn`.
function Guard:suspend(fn)
  local file_deadline, case_deadline = self.file_deadline, self.case_deadline
  self.file_deadline, self.case_deadline = nil, nil
  local ok, a, b = pcall(fn)
  if not self.stopped then
    self.file_deadline = file_deadline
    -- a window that `fn` opened itself (`arm_case`) is the newer one and stays
    if self.case_deadline == nil then
      self.case_deadline = case_deadline
    end
  end
  if not ok then
    error(a, 0)
  end
  return a, b
end

---Pause every active guard until `resume`: no deadline raises in between (pauses nest). For the runner's own work
---after a case that knows no guard (`testing.policy`: putting `print`/`io.write` back and judging the case): a passed
---FILE deadline stays armed, and a raise in the middle of that work left the editor patched (a warm-pool member was
---then thrown away). The caller resumes also when its work raises.
function M.pause()
  paused = paused + 1
end

---End one `pause`.
function M.resume()
  if paused > 0 then
    paused = paused - 1
  end
end

---Let every active guard raise up to `ms` earlier until the returned function is called: a case that holds something
---of the user (the real clipboard of a sheet) needs the time to give it back. The parent of a run in processes of their
---own kills one soon after its limit, whatever it is doing. Never more than half of the time a deadline has left.
---@param ms integer
---@param reason? string What the time is kept for, for the message of a limit that ends early.
---@return fun() release Puts the deadlines back; one that has raised, or a newer window (`arm_case`), stays as it is.
function M.reserve(ms, reason)
  local moved = {}
  for _, g in ipairs_(active) do
    local now = g.clock()
    for _, key in ipairs_({ "file_deadline", "case_deadline" }) do
      local at = g[key]
      if at and at > now then
        local early = at - math.min(ms, (at - now) / 2)
        g[key] = early
        g.cuts = g.cuts or {}
        g.cuts[key] = {
          ms = math.floor(at - early),
          reason = reason or "kept for giving something back",
        }
        moved[#moved + 1] = { g = g, key = key, at = at, early = early }
      end
    end
  end
  return function()
    for _, m in ipairs_(moved) do
      if m.g[m.key] == m.early and not (m.key == "file_deadline" and m.g.fired_file) then
        m.g[m.key] = m.at
        m.g.cuts[m.key] = nil
      end
    end
    moved = {}
  end
end

---Stop guarding. Safe to call twice. Returns whether the FILE deadline fired.
---@return boolean fired_file
function Guard:stop()
  -- Every step is idempotent, so a caller whose `stop` was cut short by the hook of an OUTER guard
  -- can simply call it again.
  self.file_deadline, self.case_deadline = nil, nil
  self.stopped = true
  for i = #active, 1, -1 do
    if active[i] == self then
      table.remove(active, i)
      break
    end
  end
  if #active == 0 then
    uninstall()
  end
  return self.fired_file
end

---Run `fn` and `guard:stop()` as one guarded unit. The FILE deadline stays armed once it has passed, so the
---count hook can also raise in the few instructions between the end of `fn` and `stop`, outside whatever
---protection `fn` gives itself (seen once on Windows: `file exceeded 300 ms` out of `inproc.lua`, escaping the
---whole run). Wrapping both in one outer `pcall` here catches such a raise instead of losing every result `fn`
---already produced. After that, `stop` is retried up to 3 times (idempotent, see above) in case the hook
---interrupted `stop` itself.
---@param guard Testing.Timeout.Guard
---@param fn fun(): any, any A function run in its own `pcall`; returns at most two values.
---@return boolean ok Whether `fn` returned without raising (its own `pcall`'s result).
---@return any a The first value `fn` returned, or its error message when `ok` is false.
---@return any b The second value `fn` returned (nil when `ok` is false).
---@return boolean file_fired Whether the FILE deadline fired (`Guard:stop`'s own return); trailing, so a caller
---that does not need it can simply not capture it.
function M.run_guarded(guard, fn)
  -- (LuaJIT has no `table.pack`; `fn` returns at most two values, see the callers)
  local res
  local guarded, raised = pcall(function()
    res = { pcall(fn) }
    guard:stop()
  end)
  if not guarded and res == nil then
    res = { false, raised }
  end
  local file_fired = false
  for _ = 1, 3 do
    local sok, fired = pcall(guard.stop, guard)
    if sok then
      file_fired = fired
      break
    end
  end
  return res[1], res[2], res[3], file_fired
end

---Stop every guard above `depth` (newest first) and return their labels. A run that ends with an error leaves the
---guard of the file it was in behind otherwise: its deadline is persistent, so it would raise "file exceeded N ms"
---in whatever code runs next, in a place that has nothing to do with the spec (the merge of the cache, the report).
---@param depth integer What `M.depth()` was before the run.
---@return string[] labels
function M.release_above(depth)
  local labels = {}
  while #active > depth do
    local g = active[#active]
    labels[#labels + 1] = g.label
    if not pcall(g.stop, g) and active[#active] == g then
      table.remove(active)
    end
  end
  if #active == 0 then
    uninstall()
  end
  return labels
end

---Number of active guards (specs and the cleanup of a crashed run).
---@return integer
function M.depth()
  return #active
end

---Is this error message one of ours?
---@param message any
---@return boolean
function M.is_timeout(message)
  return type(message) == "string" and message:find(M.MARKER, 1, true) ~= nil
end

return M
