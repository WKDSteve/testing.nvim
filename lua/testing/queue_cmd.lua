---@module 'testing.queue_cmd'
-- @cache-allow env
-- (reads the live lock files of the machine's queue; nothing a spec sees depends on them)
---@brief `testing queue`: the heavy runs of this machine, running and waiting.
---@description
--- ```
--- testing queue [--json]
--- ```
---
--- Lists what `testing.queue` knows right now: the runs that hold a slot (process, what runs, how long) and the runs
--- that wait for one, in their order (process, what, how long they have waited). A lock of a dead process is not
--- shown. An empty queue says so. A run that gave a `meta` (`ci commit` with its repository, commit and profile)
--- shows it. The `ci commit` checks in WSL2 take no turn in that queue, they wait for the lock of their mirror: they
--- follow as a list of their own (`lane` = `wsl` in the JSON). The other lanes of the queue follow the same way, each
--- with a header of its own, only when something runs or waits in it: `quick` (`ci commit --quick`), `ci` (jobs of a CI
--- service) and one `land` lane per repository and branch (`testing ci land`; its entries name the repository, the
--- branch and the commit from their `meta`); in the JSON their entries carry `lane` (`quick`, `ci`, `land-<hash>`), the
--- entries of the first list none. `flock` picks any of the waiting ones, so those have no
--- number, only the time they wait. Use it before a wave of child sessions: more heavy runs than slots means waiting. Only reads: allowed
--- on the workstation too.

local testing_paths = require("testing.paths")
local M = {}

M.USAGE = table.concat({
  "usage: testing queue [--json]",
  "  --json  the entries as a JSON list (state, pid, what, since, waited_s, meta, slot, lane: none for the heavy runs)",
}, "\n")

---@param s number
---@return string
local function span(s)
  s = math.max(0, math.floor(s))
  if s < 90 then
    return ("%d s"):format(s)
  end
  if s < 5400 then
    return ("%d min"):format(math.floor(s / 60 + 0.5))
  end
  return ("%.1f h"):format(s / 3600)
end

---The other lanes of the queue that something runs or waits in now, in a fixed order: `quick`, `ci`, then the land
---lanes by name. Reads only; a dead process is not an entry (`queue.list`).
---@param q Testing.Queue
---@return { name: string, entries: Testing.Queue.Entry[] }[] lanes
function M.lanes(q)
  local queue = require("testing.queue")
  local names = { "quick", "ci" }
  local base = vim.fs.basename(q.path):gsub("%.lock$", "")
  local ok_dir, iter = pcall(testing_paths.dir, vim.fs.dirname(q.path))
  if ok_dir then
    local land = {}
    for name in iter do
      local lane = name:match("^" .. vim.pesc(base) .. "%-(land%-%x+)%.lock$")
      if lane then
        land[#land + 1] = lane
      end
    end
    table.sort(land)
    vim.list_extend(names, land)
  end
  local out = {}
  for _, name in ipairs(names) do
    local entries = queue.list(queue.lane(q, name))
    if #entries > 0 then
      out[#out + 1] = { name = name, entries = entries }
    end
  end
  return out
end

---@param entries Testing.Queue.Entry[]
---@param now number
---@param title? string The header's name of the lane (default: the queue of heavy runs).
---@return string[] lines
function M.render(entries, now, title)
  if #entries == 0 then
    return { "queue of heavy runs: empty (nothing runs, nothing waits)" }
  end
  local run, wait = 0, 0
  for _, e in ipairs(entries) do
    if e.state == "running" then
      run = run + 1
    else
      wait = wait + 1
    end
  end
  local lines = { ("%s: %d running, %d waiting"):format(title or "queue of heavy runs", run, wait) }
  local place = 0
  for _, e in ipairs(entries) do
    local head
    if e.state == "running" then
      head = ("running  slot %d"):format(e.slot or 0)
    else
      place = place + 1
      head = ("waiting  #%d    "):format(place)
    end
    local parts = { head, ("pid %d"):format(e.pid) }
    if e.since then
      parts[#parts + 1] = (e.state == "running" and "for %s" or "waited %s"):format(
        span(now - e.since)
      )
    end
    local m = e.meta or {}
    if m.repo and m.repo ~= "" then
      local name = vim.fs.basename((tostring(m.repo):gsub("/%.git/?$", "")))
      parts[#parts + 1] = "repo " .. name
    end
    if m.branch and m.branch ~= "" then
      parts[#parts + 1] = "branch " .. tostring(m.branch)
    end
    if m.sha and m.sha ~= "" then
      parts[#parts + 1] = "sha " .. tostring(m.sha):sub(1, 8)
    end
    if m.profile and m.profile ~= "" then
      parts[#parts + 1] = "profile " .. m.profile
    end
    if e.what and e.what ~= "" then
      parts[#parts + 1] = e.what
    end
    lines[#lines + 1] = table.concat(parts, "  ")
  end
  return lines
end

---The checks in WSL2 (`testing.ci.wsl.lane`), one line each; nothing when there is none.
---@param entries Testing.Queue.Entry[]
---@param now number
---@return string[] lines
function M.render_wsl(entries, now)
  if #entries == 0 then
    return {}
  end
  local rows, run = {}, 0
  for _, e in ipairs(entries) do
    local running = e.state == "running"
    run = run + (running and 1 or 0)
    rows[#rows + 1] = ("%s  pid %d in WSL2  %s %s  %s"):format(
      running and "running" or "waiting",
      e.pid,
      running and "for" or "waited",
      span(now - e.since),
      e.what
    )
  end
  table.insert(rows, 1, ("checks in WSL2: %d running, %d waiting"):format(run, #entries - run))
  return rows
end

---@param argv string[]
---@param sv table The entry's services (`out`, `err`, `queue`, `now`, `wsl_lane`: the checks in WSL2).
---@return integer code
function M.main(argv, sv)
  local json = false
  for _, a in ipairs(argv) do
    if a == "--help" or a == "-h" then
      sv.out(M.USAGE)
      return 0
    elseif a == "--json" then
      json = true
    else
      sv.err("testing queue: unknown argument " .. a)
      sv.err(M.USAGE)
      return 2
    end
  end
  local q = sv.queue
  if q and q.off then
    sv.out("queue of heavy runs: switched off (TESTING_QUEUE=off): nothing is kept")
    return 0
  end
  local now = (sv.now or os.time)()
  local entries = require("testing.queue").list(q)
  local in_wsl = sv.wsl_lane and sv.wsl_lane() or {}
  local lanes = M.lanes(q)
  if json then
    local list = {}
    local all = vim.list_slice(entries, 1)
    for _, lane in ipairs(lanes) do
      for _, e in ipairs(lane.entries) do
        all[#all + 1] = vim.tbl_extend("force", e, { lane = lane.name })
      end
    end
    for _, e in ipairs(vim.list_extend(all, in_wsl)) do
      list[#list + 1] =
        vim.tbl_extend("force", e, { waited_s = e.since and math.max(0, now - e.since) or nil })
    end
    sv.out(#list == 0 and "[]" or vim.json.encode(list))
    return 0
  end
  local lines = M.render(entries, now)
  for _, lane in ipairs(lanes) do
    local first = lane.entries[1].meta or {}
    local title = "queue lane " .. (lane.name:match("^land%-") and "land" or lane.name)
    if lane.name:match("^land%-") and first.repo then
      title = ("%s (%s%s)"):format(title, first.repo, first.branch and (" " .. first.branch) or "")
    end
    vim.list_extend(lines, M.render(lane.entries, now, title))
  end
  for _, line in ipairs(vim.list_extend(lines, M.render_wsl(in_wsl, now))) do
    sv.out(line)
  end
  return 0
end

return M
