---@module 'testing.ci.train_store'
-- @cache-allow env outside
-- (the list lies in the user's state directory and names no spec input; specs hand in a directory of their own)
---@brief The list of commits that wait to land: the slips, their approvals, and the state that follows from both.
---@description
--- One directory per repository and target branch below `<state home>/testing/land-train/` (`queue.state_home`: the
--- place all sessions and terminals of a machine share), three files per entry:
---
---   `<id>.slip.json`      what is to land, as it was handed over; never changed
---   `<id>.approval.json`  the approvals and revocations, in their order
---   `<id>.run.json`       how far a landing got
---
--- Three files, because three hands write them: a landing that notes its progress can never overwrite a revocation.
--- The state of an entry is not stored, it is worked out from the three (`M.state`). A file that cannot be read never
--- counts as an approval.
---
--- An approval is bound to the full SHA of the entry. Who may give it depends on the risk (`M.missing`):
---   low     one approval, the author's own too
---   normal  one of a session that is not the author's
---   high    two of two such sessions, one of them the orchestrator named in the configuration of this machine
--- A session names itself (`CLAUDE_CODE_SESSION_ID`): this guards against a mistake, not against intent.

local queue = require("testing.queue")

local M = {}

M.V = 1
M.RISKS = {
  niedrig = "low",
  low = "low",
  normal = "normal",
  hoch = "high",
  high = "high",
}
---Repositories others build on: always `high`, whatever the slip says. In lower case, as `M.is_foundation` asks.
M.FOUNDATIONS = { ["lib.nvim"] = true, ["appkit"] = true, ["testing.nvim"] = true }
---@param repo string In any spelling.
---@return boolean
function M.is_foundation(repo)
  return M.FOUNDATIONS[repo:lower()] == true
end

---The free texts of a slip.
M.TEXTS = { "task", "tested", "not_tested", "reviewed", "note", "machine", "agent", "model" }

---Longest text of one field of a slip.
M.MAX_TEXT = 600
---What a session is called that has no id: a command typed in a terminal.
M.TERMINAL = "terminal"

---@class Testing.Train.Slip
---@field v integer
---@field id string `<repo>-<first 12 digits of the commit>-<first 6 of the lane>`
---@field lane string 10 hex digits for the remote and the target branch (`testing.ci.land_queue`, `lane_name`).
---@field repo string As the checkout is called, in lower case.
---@field branch string The target.
---@field commit string
---@field base string
---@field risk "low"|"normal"|"high"
---@field needs { repo: string, sha: string }[]
---@field author string The session that made the commit.
---@field added { at: string, by: string, order?: integer } `order`: microseconds, for two of one second.
---@field task? string
---@field tested? string
---@field not_tested? string
---@field reviewed? string
---@field note? string
---@field machine? string
---@field agent? string
---@field model? string

---@class Testing.Train.Mark
---@field kind "approve"|"revoke"
---@field commit string
---@field by string The name to show.
---@field session string
---@field at string
---@field reason? string
---@field orchestrator? boolean Its giver was the orchestrator when it was given. Absent: not known, which on a
---revocation counts as true and on an approval as false.

---@class Testing.Train.Run
---@field state "running"|"pushing"|"landed"|"red"|"conflict"
---@field pid? integer
---@field since? number
---@field reason? string
---@field landed_as? string

-- ------------------------------------------------------------------------------------------------ the slip

local FIELDS = {
  repo = true,
  commit = true,
  base = true,
  task = true,
  needs = true,
  tested = true,
  not_tested = true,
  reviewed = true,
  risk = true,
  note = true,
  -- (voluntary, POOL-03: the name of the machine to show, of the session, and the model that wrote the commit)
  machine = true,
  agent = true,
  model = true,
}

---Why a text must not be in the list (it is printed, and read by the apps), or nil: an address of a machine or a
---person, or a link, which names an account.
---@param text string
---@return string|nil
function M.private(text)
  local lower = text:lower()
  for a, b, c, d in lower:gmatch("%f[%d](%d+)%.(%d+)%.(%d+)%.(%d+)%f[^%d]") do
    -- (no machine has an address that begins with 0; a version does)
    if
      tonumber(a) > 0
      and tonumber(a) < 256
      and tonumber(b) < 256
      and tonumber(c) < 256
      and tonumber(d) < 256
    then
      return "an IP address"
    end
  end
  -- (whole words: the end of `2026-12-25-10-30-45` is none)
  if lower:find("%f[%w]%x%x[:-]%x%x[:-]%x%x[:-]%x%x[:-]%x%x[:-]%x%x%f[%W]") then
    return "a MAC address"
  end
  for word in lower:gmatch("[%w_:]+") do
    -- `a::b` is a name in C++ and Rust: a digit, too
    if
      word:find("^[%x:]+$")
      and word:find("%d")
      and (word:find("::", 1, true) or word:find("%x+:%x+:%x+:%x+:%x+"))
    then
      return "an IP address"
    end
  end
  if lower:find("[/\\]users[/\\]+[^%s/\\]") or lower:find("/home/[^%s/]") then
    return "a path with the name of an account"
  end
  if lower:find("%.ts%.net") then
    return "a Tailnet name"
  end
  if lower:find("[%w.+_-]+@[%w-]+%.%a[%w.-]*") then
    return "an e-mail address"
  end
  if lower:find("%a[%w+.-]*://") then
    return "a link"
  end
  return nil
end

---@param s string
---@return boolean
local function is_repo(s)
  return #s <= 80 and s:match("^[%w_][%w._-]*$") ~= nil
end

---@param s string|nil
---@return string|nil sha
local function full_sha(s)
  -- (a slip edited by hand may hold anything)
  local sha = type(s) == "string" and s:lower():match("^(%x+)$")
  return sha and #sha == 40 and sha or nil
end

---Read a slip: `key: value` lines, `commit:` and `base:` may share one, an indented line goes on the one before it.
---@param text string
---@return table|nil slip `repo`, `commit`, `base`, `risk`, `needs` and the texts; no id yet.
---@return string|nil problem
function M.parse_slip(text)
  local raw, last = {}, nil
  for line in (text .. "\n"):gmatch("(.-)\r?\n") do
    if vim.trim(line) ~= "" and not line:match("^%s*```") then
      local key, value = line:match("^(%l[%l_]*):%s*(.-)%s*$")
      if key then
        if not FIELDS[key] then
          return nil, ("the slip has no field %q"):format(key)
        elseif raw[key] then
          return nil, ("%s is there twice"):format(key)
        end
        if key == "commit" then
          local commit, base = value:match("^(%S+)%s+base:%s*(%S+)$")
          if commit then
            value, raw.base = commit, base
          end
        end
        raw[key], last = value, key
      elseif last and line:match("^%s") then
        raw[last] = vim.trim(raw[last] .. " " .. vim.trim(line))
      else
        return nil, ("not a line of a slip: %s"):format(line:sub(1, 80))
      end
    end
  end
  local slip = { needs = {} }
  if not raw.repo or not is_repo(raw.repo) then
    return nil, "repo: the name of the repository is missing or not a name"
  end
  slip.repo = raw.repo
  slip.commit = full_sha(raw.commit)
  if not slip.commit then
    return nil, "commit: the full SHA (40 digits) is needed"
  end
  if (raw.base or "") ~= "" then
    slip.base = full_sha(raw.base)
    if not slip.base then
      return nil, "base: the full SHA (40 digits), or leave it out"
    end
  end
  for word in (raw.needs or ""):gmatch("[^%s,]+") do
    local repo, sha = word:match("^([^@]+)@(%x+)$")
    if not repo or not is_repo(repo) or #sha < 7 or #sha > 40 then
      return nil, ("needs: <repo>@<sha>, not %s"):format(word:sub(1, 80))
    end
    slip.needs[#slip.needs + 1] = { repo = repo, sha = sha:lower() }
  end
  -- a slip without a risk, or with one nobody knows, is not a small one
  local risk = vim.trim(raw.risk or "")
  if risk ~= "" and not M.RISKS[risk:lower()] then
    return nil, ("risk: niedrig, normal or hoch, not %s"):format(risk:sub(1, 40))
  end
  slip.risk = M.is_foundation(slip.repo) and "high" or M.RISKS[risk:lower()] or "high"
  for _, key in ipairs(M.TEXTS) do
    local v = raw[key]
    if v and v ~= "" then
      if #v > M.MAX_TEXT then
        return nil, ("%s: longer than %d characters"):format(key, M.MAX_TEXT)
      end
      local why = M.private(v)
      if why then
        return nil, ("%s: %s does not belong in the list"):format(key, why)
      end
      slip[key] = v
    end
  end
  return slip
end

-- ------------------------------------------------------------------------------------------------ the files

---The directory all lists lie in.
---@param getenv? fun(name: string): string|nil
---@return string
function M.home(getenv)
  return queue.state_home(getenv) .. "/testing/land-train"
end

---@param s string
---@return string
local function plain(s)
  return (s:gsub("[^%w._-]", "_"))
end

---The directory of one repository and target. `hash` tells two repositories of one name apart.
---@param home string
---@param repo string
---@param hash string
---@return string
function M.dir(home, repo, hash)
  return ("%s/%s-%s"):format(home, plain(repo), plain(hash))
end

---One commit can wait for two targets, and be in two repositories of one name: the lane tells them apart.
---@param slip { repo: string, commit: string, lane: string }
---@return string
function M.id(slip)
  return ("%s-%s-%s"):format(slip.repo, slip.commit:sub(1, 12), slip.lane:sub(1, 6))
end

---@param path string
---@return table|nil doc nil: not there, or not to be read (then with the reason)
---@return string|nil problem
local function read_doc(path)
  if not vim.uv.fs_stat(path) then
    return nil
  end
  local text = require("lib.nvim.fs.read")(path)
  local ok, doc = pcall(vim.json.decode, text or "", { luanil = { object = true, array = true } })
  if not ok or type(doc) ~= "table" then
    return nil, "cannot be read"
  end
  if doc.v ~= M.V then
    return nil, "is of another version"
  end
  return doc
end

---@param path string
---@param doc table
---@return boolean ok
---@return string|nil err
local function write_doc(path, doc)
  local called, ok, err = pcall(
    require("lib.nvim.fs.write.atomic"),
    path,
    vim.json.encode(doc) .. "\n",
    { mkdirp = true }
  )
  if not called then
    return false, tostring(ok)
  end
  return ok and true or false, err and tostring(err) or nil
end

---Do something while nobody else changes this list. One lock per directory, taken for a read and a write of small
---files only.
---@param dir string
---@param fn fun(): any, any
---@return boolean ran
---@return any ... What `fn` returned, or why it did not run.
function M.locked(dir, fn)
  return require("testing.statelock").with(dir .. "/list", fn)
end

---Are the fields of `doc` that are there texts?
---@param doc table
---@param names string[]
---@return boolean
local function texts(doc, names)
  for _, name in ipairs(names) do
    if doc[name] ~= nil and type(doc[name]) ~= "string" then
      return false
    end
  end
  return true
end

---@param list any
---@return boolean
local function are_needs(list)
  if type(list) ~= "table" or not vim.islist(list) then
    return false
  end
  for _, n in ipairs(list) do
    if type(n) ~= "table" or type(n.repo) ~= "string" or type(n.sha) ~= "string" then
      return false
    end
  end
  return true
end

---Everything a reader of an entry relies on: a slip somebody edited by hand is named as a problem, it ends no command.
---@param doc any
---@return boolean
local function is_slip(doc)
  return type(doc) == "table"
    and type(doc.id) == "string"
    and type(doc.repo) == "string"
    and is_repo(doc.repo)
    and type(doc.branch) == "string"
    and type(doc.lane) == "string"
    and doc.lane:match("^%x+$") ~= nil
    and #doc.lane == 10
    and full_sha(doc.commit) ~= nil
    and full_sha(doc.base) ~= nil
    and (doc.risk == "low" or doc.risk == "normal" or doc.risk == "high")
    and are_needs(doc.needs)
    and type(doc.author) == "string"
    and type(doc.added) == "table"
    and type(doc.added.at) == "string"
    and type(doc.added.by) == "string"
    and texts(doc, M.TEXTS)
    and doc.id == M.id(doc)
end

---@param doc table
---@return boolean
local function are_marks(doc)
  if type(doc.marks) ~= "table" or not vim.islist(doc.marks) then
    return false
  end
  for _, m in ipairs(doc.marks) do
    if
      type(m) ~= "table"
      or not (m.kind == "approve" or m.kind == "revoke")
      or type(m.commit) ~= "string"
      or type(m.session) ~= "string"
      or type(m.by) ~= "string"
      or type(m.at) ~= "string"
      or not texts(m, { "reason" })
      or not (m.orchestrator == nil or type(m.orchestrator) == "boolean")
    then
      return false
    end
  end
  return true
end

local RUN_STATES = { running = true, pushing = true, landed = true, red = true, conflict = true }

---@class Testing.Train.Entry
---@field dir string
---@field slip Testing.Train.Slip
---@field marks Testing.Train.Mark[]
---@field run Testing.Train.Run|nil
---@field broken string|nil Why the approvals or the progress cannot be trusted.

---Read one entry anew.
---@param dir string
---@param id string
---@return Testing.Train.Entry|nil
---@return string|nil problem
function M.load(dir, id)
  local at = ("%s/%s"):format(dir, id)
  local slip, problem = read_doc(at .. ".slip.json")
  if not slip then
    return nil, ("%s: the slip %s"):format(id, problem or "is not there")
  end
  -- (a slip that was copied into the folder of another target is none of that one)
  if not is_slip(slip) or slip.id ~= id or dir:sub(-10) ~= slip.lane then
    return nil, ("%s: the slip is not one"):format(id)
  end
  local entry = { dir = dir, slip = slip, marks = {} }
  local approval, aproblem = read_doc(at .. ".approval.json")
  if approval and are_marks(approval) then
    entry.marks = approval.marks
  elseif approval or aproblem then
    entry.broken = "the approvals " .. (aproblem or "cannot be read")
  end
  local run, rproblem = read_doc(at .. ".run.json")
  if run and RUN_STATES[run.state] and texts(run, { "reason", "landed_as" }) then
    entry.run = run
  elseif run or rproblem then
    entry.broken = "the progress " .. (rproblem or "cannot be read")
  end
  return entry
end

---Put a new slip on the list.
---@param dir string
---@param slip Testing.Train.Slip
---@param replaces? fun(old: table): table|nil What to write over the slip of the same id that is there; nil: nothing.
---@return boolean ok
---@return string|nil problem
function M.add(dir, slip, replaces)
  local path = ("%s/%s.slip.json"):format(dir, slip.id)
  local ran, ok, err = M.locked(dir, function()
    local doc = slip
    if vim.uv.fs_stat(path) then
      local old = replaces and read_doc(path)
      local corrected = old and replaces and replaces(old)
      if not corrected then
        return false, slip.id .. " is on the list already"
      end
      doc = corrected
    end
    return write_doc(path, doc)
  end)
  if not ran then
    return false, ok
  end
  return ok, err
end

---The revocations of an entry, in their order.
---@param entry Testing.Train.Entry
---@return Testing.Train.Mark[]
local function revocations(entry)
  return vim.tbl_filter(function(m)
    return m.kind == "revoke"
  end, entry.marks)
end

---Add an approval or a revocation. An approval lifts a revocation, so it only counts for the revocations its giver saw
---(`seen`): one that came since the entry was read stands, and the approval is refused. Read and written under one lock; an approval on top of a file that cannot be read is
---refused, a revocation replaces it (then the entry is revoked, and that is what was asked for).
---@param dir string
---@param id string
---@param mark Testing.Train.Mark
---@param seen Testing.Train.Entry The entry as it was read before the decision.
---@return Testing.Train.Entry|nil entry As it is now.
---@return string|nil problem
function M.mark(dir, id, mark, seen)
  local ran, entry, err = M.locked(dir, function()
    local e, problem = M.load(dir, id)
    if not e then
      return nil, problem
    end
    if mark.kind == "approve" and e.broken then
      return nil, ("%s: %s, nothing approved"):format(id, e.broken)
    end
    if mark.kind == "approve" and not vim.deep_equal(revocations(e), revocations(seen)) then
      return nil, ("%s was revoked meanwhile, nothing approved"):format(id)
    end
    e.marks[#e.marks + 1] = mark
    local ok, werr =
      write_doc(("%s/%s.approval.json"):format(dir, id), { v = M.V, marks = e.marks })
    if not ok then
      return nil, ("%s: not written: %s"):format(id, tostring(werr))
    end
    return (M.load(dir, id))
  end)
  if not ran then
    return nil, entry
  end
  return entry, err
end

---Every entry below `home`, oldest first within a repository.
---@param home string
---@return Testing.Train.Entry[]
---@return string[] problems
function M.all(home)
  local list, problems = {}, {}
  if not vim.uv.fs_stat(home) then
    return list, problems
  end
  for name, kind in require("testing.paths").dir(home) do
    if kind == "directory" then
      for file in require("testing.paths").dir(home .. "/" .. name) do
        local id = file:match("^(.+)%.slip%.json$")
        if id then
          local entry, problem = M.load(home .. "/" .. name, id)
          if entry then
            list[#list + 1] = entry
          else
            problems[#problems + 1] = problem
          end
        end
      end
    end
  end
  table.sort(list, function(a, b)
    if a.dir ~= b.dir then
      return a.dir < b.dir
    end
    local x, y = tostring(a.slip.added.at), tostring(b.slip.added.at)
    if x ~= y then
      return x < y
    end
    -- the time of a slip counts in seconds: of two of one second the microseconds say which came first
    local m, n = tonumber(a.slip.added.order) or 0, tonumber(b.slip.added.order) or 0
    if m ~= n then
      return m < n
    end
    return a.slip.id < b.slip.id
  end)
  table.sort(problems)
  return list, problems
end

---The entry a person means: its id, or the first digits (7 or more) of its commit.
---@param home string
---@param word string
---@return Testing.Train.Entry|nil
---@return string|nil problem
function M.find(home, word)
  local hits = {}
  local low = word:lower()
  local all, problems = M.all(home)
  for _, e in ipairs(all) do
    if
      e.slip.id == word or (low:match("^%x+$") and #low >= 7 and vim.startswith(e.slip.commit, low))
    then
      hits[#hits + 1] = e
    end
  end
  if #hits == 1 then
    return hits[1]
  end
  if #hits == 0 then
    -- one that is there and cannot be read is not "not there"
    for _, p in ipairs(problems) do
      -- (a slip is called by the first 12 digits of its commit, so a full SHA is looked for by those)
      if p:lower():find(low:match("^%x+$") and low:sub(1, 12) or low, 1, true) then
        return nil, p
      end
    end
    return nil, ("%s is not on the list"):format(word)
  end
  return nil,
    ("%s names %d entries, use the id: %s"):format(
      word,
      #hits,
      table.concat(
        vim.tbl_map(function(e)
          return ("%s (%s)"):format(e.slip.id, e.slip.branch)
        end, hits),
        ", "
      )
    )
end

-- ------------------------------------------------------------------------------------------------ what follows

---The approvals that count: for this commit, after the last revocation, one per session. A revocation of the
---orchestrator is lifted by an approval of the orchestrator alone (POOL-05), any other by any approval.
---@param entry Testing.Train.Entry
---@param orchestrator? string The session named in the configuration of this machine.
---@return Testing.Train.Mark[]
---@return Testing.Train.Mark|nil revoked The revocation, when nothing came after it.
function M.standing(entry, orchestrator)
  local list, seen, revoked = {}, {}, nil
  local by_orchestrator = false
  for _, m in ipairs(entry.marks) do
    if m.kind == "revoke" then
      list, seen = {}, {}
      -- one that does not say what its giver was counts as the orchestrator's: the configuration of today must
      -- not decide what an older revocation was
      local theirs = m.orchestrator ~= false
      -- the one that holds is named: another's revocation after the orchestrator's does not replace it
      if theirs or not by_orchestrator then
        revoked = m
      end
      by_orchestrator = by_orchestrator or theirs
    elseif m.commit == entry.slip.commit then
      if not by_orchestrator or m.orchestrator == true then
        revoked, by_orchestrator = nil, false
      end
      if not seen[m.session] then
        seen[m.session] = true
        list[#list + 1] = m
      end
    end
  end
  return list, revoked
end

---Is this mark the orchestrator's? Both: noted as that when it was written, and the session named today.
---@param mark Testing.Train.Mark
---@param orchestrator string|nil
---@return boolean
function M.of_orchestrator(mark, orchestrator)
  return orchestrator ~= nil and mark.orchestrator == true and mark.session == orchestrator
end

---What an entry lacks to be approved; nil: nothing.
---@param entry Testing.Train.Entry
---@param orchestrator string|nil The session named in the configuration of this machine.
---@return string|nil
function M.missing(entry, orchestrator)
  if entry.broken then
    return entry.broken
  end
  local slip = entry.slip
  local list = M.standing(entry, orchestrator)
  if slip.risk == "low" then
    return #list == 0 and "an approval" or nil
  end
  local others, by_orchestrator = 0, false
  for _, m in ipairs(list) do
    if m.session ~= slip.author then
      others = others + 1
      -- the orchestrator's counts when its giver was it when it was given, and is it now
      by_orchestrator = by_orchestrator or M.of_orchestrator(m, orchestrator)
    end
  end
  if slip.risk == "normal" then
    return others == 0 and "an approval of a session that is not the author's" or nil
  end
  if not orchestrator then
    return "an orchestrator named on this machine (nothing of high risk lands without one)"
  end
  if slip.author == orchestrator then
    return "an author who is not the orchestrator (add --author=<session> names the session that made it)"
  end
  local lacks = {}
  if not by_orchestrator then
    lacks[#lacks + 1] = "the approval of the orchestrator"
  end
  if others - (by_orchestrator and 1 or 0) < 1 then
    lacks[#lacks + 1] = "the approval of a second session"
  end
  return #lacks > 0 and table.concat(lacks, " and ") or nil
end

---The state of an entry, and why.
---@param entry Testing.Train.Entry
---@param o { orchestrator?: string, alive?: fun(pid: integer, since: number|nil): boolean }
---@return "waiting"|"approved"|"running"|"landed"|"red"|"conflict"|"revoked" state
---@return string|nil reason
function M.state(entry, o)
  local run = entry.run
  local ended = run and run.state
  if run and (ended == "landed" or ended == "red" or ended == "conflict") then
    ---@cast ended "landed"|"red"|"conflict"
    return ended, run.reason
  end
  local _, revoked = M.standing(entry, o.orchestrator)
  if M.is_live(entry, o.alive) then
    if run and run.state == "pushing" then
      return "running", revoked and "revoked too late: the push runs" or "the push runs"
    end
    if not revoked then
      return "running", run and run.reason or nil
    end
  end
  if revoked then
    return "revoked", revoked.reason
  end
  local missing = M.missing(entry, o.orchestrator)
  if missing then
    return "waiting", missing
  end
  return "approved"
end

---Does a landing of this entry go on right now? One whose process is gone does not.
---@param entry Testing.Train.Entry
---@param alive? fun(pid: integer, since: number|nil): boolean
---@return boolean
function M.is_live(entry, alive)
  local run = entry.run
  if not run or not (run.state == "running" or run.state == "pushing") then
    return false
  end
  return type(run.pid) == "number" and (alive or queue.alive)(run.pid, run.since)
end

return M
