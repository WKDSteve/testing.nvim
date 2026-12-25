---@module 'testing.machines_places'
---@brief How many places of a machine are taken and free, for `testing machines` (`testing-machines/1`).
---@description
--- A place is what a heavy run takes. Where it is known depends on the machine:
---
--- - `ssh`: the probe looks at the lock of each place (`testing.machines`, `places <taken>`).
--- - `local`: the queue of this machine, the same list as `testing queue` (`testing.queue`). Its slots count, not the
---   `slots` of the user's list. The lanes beside it (`quick`, `ci`) take no place; what runs there is told when no
---   heavy run does.
--- - `wsl`: the checks in WSL2 (`testing.ci.wsl`). They take no place in the queue of Windows but wait for the lock of
---   their mirror: one place.
---
--- What cannot be told is missing, never 0: a queue that is switched off, a WSL that does not answer, a machine without
--- `flock`. Names of runs are cut to what runs and the name of the repository: no folder, no path.

local M = {}

---@class Testing.Machines.Places
---@field slots? integer Missing: the list of the machines says it.
---@field busy integer
---@field waiting? integer
---@field current? { what: string, repo?: string, sha?: string, since?: string }

---What an entry of the queue is, in the words of `current`. The words a run gave end with a commit and the name of a
---folder (`ci commit 0123abc in x.nvim`): only what runs is taken from them, the repository from its `meta`. A check in
---WSL2 is noted as `x.nvim@0123abcd quick`.
---@param e Testing.Queue.Entry
---@return { what: string, repo?: string, sha?: string, since?: string }
function M.current(e)
  local since = e.since and os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(e.since)) --[[@as string]]
    or nil
  local name, sha = (e.what or ""):match("^([%w._-]+)@(%x+)%f[%s%z]")
  if name then
    return { what = "ci commit", repo = name, sha = sha:sub(1, 8), since = since }
  end
  local words = (e.what or ""):gsub("%s+in%s.*$", ""):gsub("%s+of%s.*$", "")
  words = vim.trim((words:gsub("%s+%x%x%x%x%x%x%x+$", "")))
  local meta = e.meta or {}
  local repo = type(meta.repo) == "string"
      and vim.fs.basename((meta.repo:gsub("\\", "/"):gsub("/%.git/?$", ""):gsub("/+$", "")))
    or nil
  return {
    what = words ~= "" and words or "busy",
    repo = repo ~= "" and repo or nil,
    sha = type(meta.sha) == "string" and meta.sha ~= "" and meta.sha:sub(1, 8) or nil,
    since = since,
  }
end

---@param entries Testing.Queue.Entry[]
---@return integer busy, integer waiting, table|nil current
local function count(entries)
  local held, busy, waiting, current = {}, 0, 0, nil
  for _, e in ipairs(entries) do
    if e.state == "running" then
      -- a run of an older version may hold the same slot at the old place of the lock
      if e.slot == nil or not held[e.slot] then
        busy = busy + 1
      end
      held[e.slot or 0] = true
      current = current or M.current(e)
    else
      waiting = waiting + 1
    end
  end
  return busy, waiting, current
end

---The places of this machine, or nil when its queue says nothing (none, or switched off).
---@param q Testing.Queue|nil
---@return Testing.Machines.Places|nil
function M.own(q)
  if not q or q.off then
    return nil
  end
  local queue = require("testing.queue")
  local slots = q.slots or queue.DEFAULT_SLOTS
  local busy, waiting, current = count(queue.list(q))
  for _, name in ipairs({ "quick", queue.CI_LANE }) do
    if current then
      break
    end
    current = select(3, count(queue.list(queue.lane(q, name))))
  end
  return { slots = slots, busy = math.min(busy, slots), waiting = waiting, current = current }
end

---The place of WSL2, or nil when it did not answer.
---@param entries Testing.Queue.Entry[]
---@param known? boolean The second result of `testing.ci.wsl.lane`.
---@return Testing.Machines.Places|nil
function M.wsl(entries, known)
  if not known then
    return nil
  end
  local busy, waiting, current = count(entries)
  return { slots = 1, busy = math.min(busy, 1), waiting = waiting, current = current }
end

---Put the places into the machine `out` of the document; without `places` nothing: not known.
---@param out table
---@param places Testing.Machines.Places|nil
function M.put(out, places)
  if not places then
    return
  end
  out.slots = places.slots or out.slots
  out.busy = math.min(places.busy, out.slots)
  out.free = out.slots - out.busy
  out.waiting = places.waiting
  out.current = out.current or places.current
end

return M
