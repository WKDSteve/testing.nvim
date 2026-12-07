---@module 'testing.run.jitprof'
-- @cache-env TESTING_PROFILE_JIT
---@brief `--profile-jit`: LuaJIT's sampling profiler (`jit.profile`, the engine of `jit.p`) around each case.
---@description
--- With `TESTING_PROFILE_JIT=1` (set by `--profile-jit`, passed on to child editors) every case runs under
--- the sampling profiler: `start` when the case begins, `stop` when it ends. The case then carries `jit`:
---
---   { samples = <int>, interval_ms = 1, top = { { at = "lua/x.lua:12", samples = <int> }, ... },
---     vm = { N = <int>, I = <int>, C = <int>, G = <int>, J = <int> } }
---
--- `top` holds the source lines that were hit most (at most `MAX_TOP`), `vm` the state the VM was in
--- (N native/compiled code, I interpreted, C a C function, G garbage collector, J the JIT compiler). A
--- case that spends its time waiting (`vim.wait`, a child process) has few samples: the profiler samples
--- the Lua VM, not the wall clock. That is the point of it: `--profile` says WHICH case is slow, this
--- says WHERE its Lua time goes.
---
--- One profiler per VM: a case that opens while another profile is running (nested contexts, or a case
--- whose context was dropped before it ended) takes the profiler over, the older case ends without `jit`.
--- A spec that starts `jit.profile` itself replaces ours for the rest of its case. Without LuaJIT (`jit.profile` missing) nothing
--- happens. Paths are made relative to the working directory (`:~:.`); the IR is sanitized once more on
--- the way out, as every other path in it.

local M = {}

---Source lines kept per case.
M.MAX_TOP = 5
---Sampling interval (milliseconds).
M.INTERVAL_MS = 1
---Environment variable that switches the profiler on (also in child editors).
M.ENV = "TESTING_PROFILE_JIT"

---@class Testing.JitProf.Top
---@field at string `path:line`
---@field samples integer

---@class Testing.JitProf.Case
---@field samples integer
---@field interval_ms integer
---@field top Testing.JitProf.Top[]
---@field vm table<string, integer>

---@class Testing.JitProf.Session
---@field counts table<string, integer>
---@field vm table<string, integer>
---@field total integer
---@field open boolean
---@field prof? table The `jit.profile` it runs on.

---@type Testing.JitProf.Session|nil
local active = nil

---Is the profiler asked for (`TESTING_PROFILE_JIT` set to something other than "" and "0")?
---@return boolean
function M.enabled()
  -- a literal name: the result cache sees which variable this is (a computed name makes every spec that loads the
  -- runner uncacheable)
  local v = os.getenv("TESTING_PROFILE_JIT")
  return v ~= nil and v ~= "" and v ~= "0"
end

---@return table|nil profile `jit.profile`, nil without LuaJIT
local function engine()
  local ok, profile = pcall(require, "jit.profile")
  if ok and type(profile) == "table" and type(profile.start) == "function" then
    return profile
  end
  return nil
end

---Start sampling. Returns nil (and samples nothing) when a session is already running or there is no LuaJIT.
---@param prof? table Replaces `jit.profile` (specs).
---@return Testing.JitProf.Session|nil
function M.start(prof)
  if active then
    -- the newest case wins: a session whose case never ended (its context was dropped after a timeout) must not
    -- switch the profiler off for the rest of the process; the older case then has no `jit`
    M.stop(active)
  end
  prof = prof or engine()
  if not prof then
    return nil
  end
  ---@type Testing.JitProf.Session
  local sess = { counts = {}, vm = {}, total = 0, open = true }
  local ok = pcall(prof.start, "li" .. M.INTERVAL_MS, function(thread, samples, vmstate)
    local where = prof.dumpstack(thread, "pl", 1)
    sess.counts[where] = (sess.counts[where] or 0) + samples
    sess.vm[vmstate] = (sess.vm[vmstate] or 0) + samples
    sess.total = sess.total + samples
  end)
  if not ok then
    return nil
  end
  active = sess
  sess.prof = prof
  return sess
end

---@param where string
---@return string
local function relative(where)
  local path, line = where:match("^(.*):(%d+)$")
  if not path then
    return where
  end
  local ok, rel = pcall(vim.fn.fnamemodify, path, ":~:.")
  if ok and type(rel) == "string" and rel ~= "" then
    path = rel
  end
  return (path:gsub("\\", "/")) .. ":" .. line
end

---Stop sampling and summarize. Returns nil for a session that did not start (nil) or was already stopped.
---@param sess Testing.JitProf.Session|nil
---@return Testing.JitProf.Case|nil
function M.stop(sess)
  if not sess or not sess.open then
    return nil
  end
  sess.open = false
  pcall(sess.prof.stop)
  if active == sess then
    active = nil
  end
  -- the same line under two spellings of a path (relative() merges them) counts once
  local merged, top = {}, {}
  for where, n in pairs(sess.counts) do
    local at = relative(where)
    local prev = merged[at]
    if prev then
      prev.samples = prev.samples + n
    else
      merged[at] = { at = at, samples = n }
      top[#top + 1] = merged[at]
    end
  end
  table.sort(top, function(a, b)
    if a.samples ~= b.samples then
      return a.samples > b.samples
    end
    return a.at < b.at
  end)
  return {
    samples = sess.total,
    interval_ms = M.INTERVAL_MS,
    top = vim.list_slice(top, 1, M.MAX_TOP),
    vm = sess.vm,
  }
end

---Validate a `case.jit` that came from a child (the parent does not trust a fragment).
---@param v any
---@return string|nil problem
function M.check(v)
  if type(v) ~= "table" then
    return "must be a table"
  end
  local function count(n)
    return type(n) == "number" and n >= 0 and n == math.floor(n)
  end
  if not count(v.samples) then
    return "samples: must be an integer >= 0"
  end
  if not count(v.interval_ms) then
    return "interval_ms: must be an integer >= 0"
  end
  if type(v.top) ~= "table" or #v.top > M.MAX_TOP then
    return ("top: must be a list of at most %d entries"):format(M.MAX_TOP)
  end
  for i, e in ipairs(v.top) do
    if type(e) ~= "table" or type(e.at) ~= "string" or #e.at > 1024 or not count(e.samples) then
      return ("top[%d]: must be { at = string, samples = integer }"):format(i)
    end
  end
  if type(v.vm) ~= "table" then
    return "vm: must be a table"
  end
  for k, n in pairs(v.vm) do
    if type(k) ~= "string" or #k > 4 or not count(n) then
      return "vm: must map a VM state letter to an integer"
    end
  end
  return nil
end

return M
