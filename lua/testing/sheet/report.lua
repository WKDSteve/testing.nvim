---@module 'testing.sheet.report'
---@brief The list of live checks, made from the sheets and their last result.
---@description
--- `testing sheets report [<root>...] [--out <file>]` reads the sheets of each project
--- (`TESTS/sheets/*.sheet.lua`) and the last result of their spec cases (`testing.state`, the case
--- named `sheet:<id>`) and writes one Markdown list:
---
---   * Red, stale or not run: the sheet's case failed, its spec file changed since, it never ran, or its case ended
---     with `n/a` (a live sheet without `--live` or its key, a `requires` that is not met): such a case is `pass` or
---     `skip` in the result, but it proves nothing about the sheet;
---   * Review inbox: the automated part is green and the sheet has `judge` criteria; the snapshot files
---     to look at are listed;
---   * Manual: the steps only a person can do (`manual`, or a `manual` sheet);
---   * Automated: green, nothing left for a person.
---
--- A sheet that does not load is listed under red with the reason. Nothing is run here.

local testing_paths = require("testing.paths")
local M = {}

local sheet_mod = require("testing.sheet")

---@class Testing.SheetReport.Entry
---@field root string
---@field rel string The sheet file relative to the root.
---@field sheet? Testing.Sheet
---@field error? string Why the sheet did not load.
---@field case? Testing.State.Case The last result of its spec case.
---@field stale? string Why that result is not current (the spec file changed, gone, ...).
---@field unproven? true The result is a green one from before the state kept `n/a`: it may have been a skip.
---@field proof? Testing.SheetResults.Proof Of a sheet that was skipped (or is `unproven`): its last run by `testing sheets run` that was no skip.
---@field snapshots string[] Snapshot files of the sheet, relative to the root.
---@field last_notes? Testing.SheetStep.NotesDoc The notes of its last stepped run (`testing sheets step`).
---@field result? Testing.Sheet.Result What the last run of the sheet answered (`testing sheets run`).
---@field timing? { runs: integer, rows: table[], measures: table[] } What `--repeat` measured over its runs (`testing.sheet.timing.aggregate`).
---@field new_notes? { date: string, notes: Testing.SheetStep.Note[] } A stepped run that just ended: its notes go into the task.
---@field answered? string[] Questions a stepped run that just ended answered yes.
---@field ended_at? integer When its run ended (`os.time()`), set by `testing sheets run` (`testing.sheet.results`).
---@field task_missing? boolean

---@param p string
---@return string
local function norm(p)
  return testing_paths.project(p)
end

---Snapshot files written for a sheet (`testing.screen` puts them below `<dir>/sheets/<name>.sheet/`).
---@param root string
---@param rel string
---@return string[]
local function snapshot_files(root, rel)
  local dir = testing_paths.below(root)
    .. "TESTS/__snapshots__/"
    .. rel:gsub("^TESTS/", ""):gsub("%.lua$", "")
  local out = {}
  if vim.fn.isdirectory(dir) == 1 then
    for name, kind in testing_paths.dir(dir) do
      if kind == "file" and name:match("%.snap$") then
        out[#out + 1] = (dir .. "/" .. name):sub(#testing_paths.below(root) + 1)
      end
    end
  end
  table.sort(out)
  return out
end

M.MAX_IR_BYTES = 64 * 1024 * 1024

---The cases of a Result-IR file (`testing run --json <file>`) by name: the result of a run that did not
---write the editor's state (`scripts/test.sh` runs with a throwaway app name and stdpath).
---@param path string
---@return table<string, Testing.State.Case>|nil cases, string|nil err
function M.cases_from_ir(path)
  local f = io.open(path, "rb")
  if not f then
    return nil, "cannot read " .. path
  end
  local text = f:read(M.MAX_IR_BYTES + 1) or ""
  f:close()
  if #text > M.MAX_IR_BYTES then
    return nil, path .. " is too large for a Result-IR"
  end
  local ok, ir = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  if not ok or type(ir) ~= "table" or type(ir.cases) ~= "table" then
    return nil, path .. " is not a Result-IR (no cases)"
  end
  local out = {}
  for _, c in ipairs(ir.cases) do
    if type(c) == "table" and type(c.name) == "string" and type(c.status) == "string" then
      local msg
      for _, a in ipairs(type(c.assertions) == "table" and c.assertions or {}) do
        if type(a) == "table" and a.ok == false then
          msg = type(a.msg) == "string" and a.msg or nil
          break
        end
      end
      if not msg and type(c.error) == "table" and type(c.error.message) == "string" then
        msg = c.error.message
      end
      -- a skip has no failure: its reason (the `requires` text of a sheet) is the first note. Only a skip: the
      -- notes of another case are side remarks (`state: leaks ... not measured`), never the reason it failed
      if
        not msg
        and c.status == "skip"
        and type(c.notes) == "table"
        and type(c.notes[1]) == "string"
      then
        msg = c.notes[1]
      end
      out[c.name] = {
        id = tostring(c.id),
        file = tostring(c.file),
        name = c.name,
        status = c.status,
        duration_ms = type(c.duration_ms) == "number" and c.duration_ms or 0,
        na = type(c.na) == "string" and (c.na:match("^[^\n]*")) or false,
        message = msg and (msg:match("^[^\n]*")) or nil,
      }
    end
  end
  return out, nil
end

---When the last result of a spec file was recorded (Unix time), nil when unknown.
---@param st Testing.State
---@param spec_file string
---@return integer|nil
local function recorded_at(st, spec_file)
  local rec = st.files and st.files[(spec_file:gsub("\\", "/"))]
  if not rec or type(rec.ts) ~= "number" or rec.ts <= 0 then
    return nil
  end
  return rec.ts
end

---A Unix time as the stores of the sheets write it; two of them compare as text.
---@param ts integer
---@return string
local function utc(ts)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", ts) --[[@as string]]
end

---Was the sheet or one of its snapshots written after a result (`since`, UTC)? The state only watches the spec
---file (`TESTS/sheets_spec.lua`), a sheet is data that file reads.
---@param root string
---@param rel string
---@param snapshots string[]
---@param since string|nil
---@return string|nil reason
local function changed_since(root, rel, snapshots, since)
  if not since then
    return nil
  end
  local files = { rel }
  vim.list_extend(files, snapshots)
  for _, f in ipairs(files) do
    local stat = vim.uv.fs_stat(root .. "/" .. f)
    if stat and utc(stat.mtime.sec) > since then
      return ("%s changed since the run"):format(f)
    end
  end
  return nil
end

---Why a sheet has no result of its own: its case ended with `n/a` or a skip, or it is an old green entry that does
---not say (`unproven`). Nil for a sheet that ran, never had a case, does not load or is done by hand.
---@param e Testing.SheetReport.Entry
---@return string|nil reason
function M.not_run(e)
  local c = e.case
  if not e.sheet or e.sheet.engine == "manual" or not c then
    return nil
  end
  if c.status == "skip" or (c.status == "pass" and type(c.na) == "string") then
    local why = (type(c.na) == "string" and c.na or tostring(c.message or "")):gsub(
      "^%s*%[?[nN]/[aA]%]?:?%s*",
      ""
    )
    return why ~= "" and why or "skipped"
  end
  if e.unproven then
    return "it was kept before the state could tell a skipped sheet from a green one; run the suite again"
  end
  return nil
end

---What stands in front of an open point of a sheet: a box, or a plain bullet when nothing ran that a person could
---judge and tick off.
---@param e Testing.SheetReport.Entry
---@return string
function M.open_box(e)
  return not e.proof and M.not_run(e) and "- " or "- [ ] "
end

---Add to each entry that did not run its last run by `testing sheets run` that was no skip (a live sheet with
---`--live`), so that a later skip neither hides it nor makes it a fresh green.
---@param entries Testing.SheetReport.Entry[]
---@param opts? { state_dir?: string }
function M.add_proofs(entries, opts)
  local results = require("testing.sheet.results")
  local stores = {}
  for _, e in ipairs(entries) do
    if M.not_run(e) then
      stores[e.root] = stores[e.root]
        or results.read(e.root, { state_dir = opts and opts.state_dir })
      local r = stores[e.root][results.key(e.root, e.rel)]
      e.proof = r and r.id == e.sheet.id and results.proof(r) or nil
    end
  end
end

---A run by `testing sheets run` that is newer than the suite's skip is the last result of the sheet, unless the
---sheet changed since. A partial run of the suite may have been the one that skipped it: then its time counts.
---@param e Testing.SheetReport.Entry
---@param st Testing.State
local function take_newer_proof(e, st)
  local at = e.proof and recorded_at(st, e.case.file)
  if not at then
    return
  end
  if st.partial and type(st.ts) == "number" then
    at = math.max(at, st.ts)
  end
  local proof = e.proof --[[@as Testing.SheetResults.Proof]]
  if proof.ts > utc(at) and not changed_since(e.root, e.rel, e.snapshots, proof.ts) then
    -- no `duration_ms`: the proof does not keep it, and the list then names none
    local case = { id = e.case.id, file = e.case.file, name = e.case.name, na = false }
    case.status, case.message = proof.status, proof.message
    e.case = case --[[@as Testing.State.Case]]
    e.stale, e.unproven, e.proof = nil, nil, nil
  end
end

---Read the sheets and last results of the projects. `opts.cases` (from `cases_from_ir`) replaces the
---editor's state; it says nothing about staleness (an IR is one run).
---@param roots string[]
---`opts.notes_of` stands in for the notes of the last stepped run (specs).
---@param opts? { states?: table<string, Testing.State>, state_dir?: string, cases?: table<string, Testing.State.Case>, notes_of?: fun(root: string, id: string): Testing.SheetStep.NotesDoc|nil }
---@return Testing.SheetReport.Entry[]
function M.collect(roots, opts)
  opts = opts or {}
  local state = require("testing.state")
  local out = {}
  for _, r in ipairs(roots) do
    local root = norm(r)
    local st, by_name
    if opts.cases then
      by_name = opts.cases
    else
      st = (opts.states and opts.states[root]) or state.load(root, { state_dir = opts.state_dir })
      by_name = {}
      for _, c in ipairs(st.cases or {}) do
        if c.name then
          by_name[c.name] = c
        end
      end
    end
    for _, path in ipairs(sheet_mod.files(testing_paths.below(root) .. "TESTS/sheets")) do
      local rel = path:sub(#testing_paths.below(root) + 1)
      local s, err = sheet_mod.load(path)
      local e =
        { root = root, rel = rel, sheet = s, error = err, snapshots = snapshot_files(root, rel) }
      if s then
        e.last_notes = (opts.notes_of or require("testing.sheet.step").last_notes)(root, s.id)
        e.case = (by_name or {})[sheet_mod.spec_name(s)]
        if e.case and st then
          e.unproven = e.case.status == "pass" and e.case.na == nil or nil
          local stale, why = state.is_stale(st, e.case.file)
          local at = recorded_at(st, e.case.file)
          e.stale = stale and (why or "stale")
            or changed_since(root, rel, e.snapshots, at and utc(at))
        end
        M.add_proofs({ e }, opts)
        if e.proof and st then
          take_newer_proof(e, st)
        end
      end
      out[#out + 1] = e
    end
  end
  return out
end

---Where an entry belongs: "red", "inbox", "manual", "automated".
---@param e Testing.SheetReport.Entry
---@return string
function M.bucket(e)
  local s = e.sheet
  if not s then
    return "red"
  end
  if s.engine == "manual" then
    return "manual"
  end
  if not e.case or e.case.status ~= "pass" or e.stale or M.not_run(e) then
    return "red"
  end
  if #s.judge > 0 then
    return "inbox"
  end
  if #s.manual > 0 then
    return "manual"
  end
  return "automated"
end

---Text from a sheet or a result on ONE line: a newline in a title or a criterion would start a heading
---or a checkbox of its own in the list.
---@param v any
---@return string
local function one_line(v)
  return (tostring(v):gsub("[\r\n]+", " "))
end

---An inline code span that a backtick in the text cannot end.
---@param v any
---@return string
local function code(v)
  return "`" .. (one_line(v):gsub("`", "'")) .. "`"
end

---@param e Testing.SheetReport.Entry
---@param multi boolean Several projects: name the project.
---@return string
local function head(e, multi)
  local s = e.sheet
  local where = multi and (require("testing.sheet.tasks").project_name(e.root) .. "/" .. e.rel)
    or e.rel
  if not s then
    return ("- [ ] **%s**: does not load: %s"):format(one_line(where), one_line(e.error or "?"))
  end
  local task = s.task and (", task " .. code(s.task)) or ""
  return ("%s**%s** (%s%s) — %s"):format(
    M.open_box(e),
    one_line(s.title),
    code(s.id),
    task,
    code(where)
  )
end

---What a sheet that did not run says about itself, for the list and the block of a task.
---@param e Testing.SheetReport.Entry
---@return string|nil text Nil when it ran (`M.not_run`).
function M.not_run_text(e)
  local why = M.not_run(e)
  if not why then
    return nil
  end
  if e.proof then
    local failed = e.proof.message and (" (" .. one_line(e.proof.message) .. ")") or ""
    return ("last result %s of %s%s is not current, the last run did not repeat it: %s"):format(
      code(e.proof.status),
      one_line(e.proof.ts),
      failed,
      one_line(why)
    )
  end
  if e.unproven then
    return ("last result %s is not proven: %s"):format(code(e.case.status), one_line(why))
  end
  return "not run: " .. one_line(why)
end

---Checkbox items below an entry (`depth` 1) or below one of its lines (`depth` 2).
---@param out string[]
---@param list string[]
---@param depth integer
local function sub_items(out, list, depth)
  local indent = ("  "):rep(depth)
  for _, item in ipairs(list) do
    out[#out + 1] = indent .. "- [ ] " .. one_line(item)
  end
end

-- ── features ────────────────────────────────────────────────────────────────

---The states of a functionality, worst first: a functionality has the worst state of its sheets.
M.FEATURE_STATES = { "red", "stale", "never", "skipped", "inbox", "manual", "green" }
local RANK = {}
for i, s in ipairs(M.FEATURE_STATES) do
  RANK[s] = i
end

---What a sheet says about its functionality.
---@param e Testing.SheetReport.Entry
---@return string state One of `M.FEATURE_STATES`.
function M.feature_state(e)
  local s = e.sheet
  if not s then
    return "red"
  end
  if s.engine == "manual" then
    return "manual"
  end
  if not e.case then
    return "never"
  end
  if M.not_run(e) then
    return (e.proof or e.unproven) and "stale" or "skipped"
  end
  if e.stale then
    return "stale"
  end
  if e.case.status ~= "pass" then
    return "red"
  end
  if #s.judge > 0 then
    return "inbox"
  end
  if #s.manual > 0 then
    return "manual"
  end
  return "green"
end

---The feature catalog of each project (`testing.sheet.features`): `{ catalog }`, `{ error }`, or nothing (no file).
---@param roots string[]
---@return table<string, { catalog?: Testing.Sheet.Feature[], error?: string }>
function M.catalogs(roots)
  local out = {}
  for _, r in ipairs(roots) do
    local root = norm(r)
    local catalog, err = require("testing.sheet.features").load(root)
    if catalog or err then
      out[root] = { catalog = catalog, error = err }
    end
  end
  return out
end

---The section "Features" of one project.
---@param out string[]
---@param root string
---@param cat { catalog?: Testing.Sheet.Feature[], error?: string }
---@param entries Testing.SheetReport.Entry[] Of this project.
local function features_section(out, root, cat, entries)
  -- the repository, also from a worktree of it (`testing.metrics.repo_name`)
  local name = require("testing.metrics").repo_name(root)
  out[#out + 1] = ""
  if not cat.catalog then
    out[#out + 1] = ("## Features (%s): the catalog does not load"):format(one_line(name))
    out[#out + 1] = ""
    out[#out + 1] = "- " .. one_line(cat.error or "?")
    return
  end
  local known = require("testing.sheet.features").by_id(cat.catalog)
  -- the entries of a functionality that the last baseline of the surface gate has as not exercised
  local statuses = require("testing.surface.features").baseline_statuses(root)
  local function unmeasured(f)
    local list = statuses and require("testing.surface.features").unmeasured(f, statuses) or {}
    if #list == 0 then
      return ""
    end
    local parts = {}
    for _, entry in ipairs(list) do
      parts[#parts + 1] = code(entry)
    end
    return "; not exercised: " .. table.concat(parts, ", ")
  end
  local of, without, unknown = {}, {}, {}
  for _, e in ipairs(entries) do
    local s = e.sheet
    if s and s.feature and known[s.feature] then
      of[s.feature] = of[s.feature] or {}
      table.insert(of[s.feature], e)
    elseif s and s.feature then
      unknown[#unknown + 1] = ("%s (%s)"):format(code(s.feature), code(e.rel))
    elseif s then
      without[#without + 1] = code(s.id)
    end
  end
  local covered = 0
  for _, f in ipairs(cat.catalog) do
    covered = covered + (of[f.id] and 1 or 0)
  end
  out[#out + 1] = ("## Features (%s): %d of %d with a sheet"):format(
    one_line(name),
    covered,
    #cat.catalog
  )
  out[#out + 1] = ""
  -- the ones with a sheet first, worst first, then the catalog's order; then the ones without
  local listed = {}
  for i, f in ipairs(cat.catalog) do
    local list = of[f.id]
    if list then
      local worst = "green"
      local parts = {}
      table.sort(list, function(a, b)
        local ra, rb = RANK[M.feature_state(a)], RANK[M.feature_state(b)]
        if ra ~= rb then
          return ra < rb
        end
        return a.sheet.id < b.sheet.id
      end)
      for _, e in ipairs(list) do
        local st = M.feature_state(e)
        if RANK[st] < RANK[worst] then
          worst = st
        end
        local detail = st == "red"
            and e.case
            and e.case.message
            and (": " .. one_line(e.case.message))
          or ""
        parts[#parts + 1] = ("%s %s%s"):format(st, code(e.sheet.id), detail)
      end
      listed[#listed + 1] = {
        rank = RANK[worst],
        i = i,
        line = ("- **%s** – %s: %s%s"):format(
          one_line(f.id),
          worst,
          table.concat(parts, ", "),
          unmeasured(f)
        ),
      }
    end
  end
  table.sort(listed, function(a, b)
    if a.rank ~= b.rank then
      return a.rank < b.rank
    end
    return a.i < b.i
  end)
  for _, l in ipairs(listed) do
    out[#out + 1] = l.line
  end
  for _, f in ipairs(cat.catalog) do
    if not of[f.id] then
      out[#out + 1] = ("- %s – no sheet (%s)%s"):format(
        one_line(f.id),
        one_line(f.title),
        unmeasured(f)
      )
    end
  end
  if #without > 0 then
    out[#out + 1] = "- sheets without a feature: " .. table.concat(without, ", ")
  end
  if #unknown > 0 then
    out[#out + 1] = "- unknown feature of a sheet: " .. table.concat(unknown, ", ")
  end
end

---The Markdown list.
---@param entries Testing.SheetReport.Entry[]
---@param opts? { title?: string, date?: string, catalogs?: table<string, { catalog?: Testing.Sheet.Feature[], error?: string }> }
---@return string
function M.render(entries, opts)
  opts = opts or {}
  local roots = {}
  for _, e in ipairs(entries) do
    roots[e.root] = true
  end
  local multi = vim.tbl_count(roots) > 1
  local buckets = { red = {}, inbox = {}, manual = {}, automated = {} }
  for _, e in ipairs(entries) do
    table.insert(buckets[M.bucket(e)], e)
  end
  local out = {
    "# " .. (opts.title or "Live checks from test sheets"),
    "",
    ("Generated by `testing sheets report`%s from %d sheet(s): %d red or not run, %d to review, %d manual, %d automated."):format(
      opts.date and (" on " .. opts.date) or "",
      #entries,
      #buckets.red,
      #buckets.inbox,
      #buckets.manual,
      #buckets.automated
    ),
    "Do not edit by hand: change the sheets and run the report again.",
  }
  local function section(title, list, body)
    out[#out + 1] = ""
    out[#out + 1] = ("## %s (%d)"):format(title, #list)
    out[#out + 1] = ""
    if #list == 0 then
      out[#out + 1] = "(none)"
    end
    for _, e in ipairs(list) do
      out[#out + 1] = head(e, multi)
      body(e)
      local run = e.last_notes
      if run then
        out[#out + 1] = ("  - notes of the stepped run on %s (%s):"):format(
          one_line(run.date),
          one_line(run.status)
        )
        for _, note in ipairs(run.notes) do
          out[#out + 1] = ("    - step %d (%s): %s"):format(
            note.n,
            one_line(note.size),
            one_line(note.text)
          )
        end
      end
      if e.task_missing then
        out[#out + 1] = ("  - task %s is not an open task of the vault"):format(code(e.sheet.task))
      end
    end
  end
  section("Red, stale or not run", buckets.red, function(e)
    if not e.sheet then
      return
    end
    if not e.case then
      out[#out + 1] = "  - never ran (spec case `"
        .. sheet_mod.spec_name(e.sheet)
        .. "` has no result)"
    elseif M.not_run(e) then
      out[#out + 1] = "  - " .. M.not_run_text(e)
    elseif e.stale then
      out[#out + 1] = ("  - last result %s is not current: %s"):format(
        code(e.case.status),
        one_line(e.stale)
      )
    else
      out[#out + 1] = ("  - %s: %s"):format(
        code(e.case.status),
        one_line(e.case.message or "(no message)")
      )
    end
  end)
  section("Review inbox", buckets.inbox, function(e)
    out[#out + 1] = "  - automated part green; judge:"
    sub_items(out, e.sheet.judge, 2)
    if #e.snapshots > 0 then
      -- several projects: the snapshot paths name theirs, like the entry's own path does
      local prefix = multi and (require("testing.sheet.tasks").project_name(e.root) .. "/") or ""
      out[#out + 1] = "  - look at: "
        .. table.concat(
          vim.tbl_map(function(p)
            return code(prefix .. p)
          end, e.snapshots),
          ", "
        )
    end
    if #e.sheet.manual > 0 then
      out[#out + 1] = "  - and by hand:"
      sub_items(out, e.sheet.manual, 2)
    end
  end)
  section("Manual", buckets.manual, function(e)
    sub_items(out, e.sheet.manual, 1)
  end)
  section("Automated", buckets.automated, function(e)
    out[#out + 1] = "  - green"
      .. (e.case and e.case.duration_ms and (" (" .. e.case.duration_ms .. " ms)") or "")
  end)
  -- the functionalities of each project with a catalog, in the order the projects came
  local order, by_root = {}, {}
  for _, e in ipairs(entries) do
    if not by_root[e.root] then
      by_root[e.root] = {}
      order[#order + 1] = e.root
    end
    table.insert(by_root[e.root], e)
  end
  for root in pairs(opts.catalogs or {}) do
    if not by_root[root] then
      by_root[root] = {}
      order[#order + 1] = root
    end
  end
  for _, root in ipairs(order) do
    local cat = (opts.catalogs or {})[root]
    if cat then
      features_section(out, root, cat, by_root[root])
    end
  end
  return table.concat(out, "\n") .. "\n"
end

M.USAGE =
  "usage: testing sheets report [<root>...] [--from <ir.json>]... [--out <file>] [--tasks <vault> [--tasks-cli <tasks.lua>] [--dry-run] [--live-checks]]"

---`testing sheets report`: exit 0 written or printed, 1 a task could not be written (conflict, refused), 2 bad
---usage, 3 the file could not be written or the engine of tasks.nvim not reached. `--live-checks` also names the
---live-check tasks of the vault without a sheet and without a reason (`testing.sheet.live_checks`); that changes no code.
---@param argv string[] The arguments after `sheets`.
---@param sv { out: fun(s: string), err: fun(s: string) }
---@param deps? { call?: Testing.SheetTasks.Call } A stand-in for the engine (specs).
---@return integer
function M.main(argv, sv, deps)
  if argv[1] == "new" then
    return require("testing.sheet.new").main(vim.list_slice(argv, 2), sv, deps)
  end
  if argv[1] == "run" then
    return require("testing.sheet.run").main(vim.list_slice(argv, 2), sv, deps)
  end
  if argv[1] == "step" then
    return require("testing.sheet.step").main(vim.list_slice(argv, 2), sv, deps)
  end
  if argv[1] == "scan" then
    return require("testing.sheet.scan").main(vim.list_slice(argv, 2), sv, deps)
  end
  if argv[1] == "spec" then
    return require("testing.sheet.case_to_lua").main(vim.list_slice(argv, 2), sv)
  end
  if argv[1] == "lua" then
    return require("testing.sheet.case_to_sheet").main(vim.list_slice(argv, 2), sv)
  end
  if argv[1] == "accept" and vim.tbl_contains(argv, "--cases") then
    local rest = vim.tbl_filter(function(a)
      return a ~= "--cases"
    end, vim.list_slice(argv, 2))
    return require("testing.sheet.prompt_cases").accept(rest, sv)
  end
  if argv[1] == "prompt" and argv[2] == "cases" then
    return require("testing.sheet.prompt_cases").prompt(vim.list_slice(argv, 3), sv, deps)
  end
  if argv[1] == "accept" then
    return require("testing.sheet.prompt").accept(vim.list_slice(argv, 2), sv, deps)
  end
  if argv[1] == "prompt" and (argv[2] == "draft" or argv[2] == "explain") then
    return require("testing.sheet.prompt")[argv[2]](vim.list_slice(argv, 3), sv, deps)
  end
  if argv[1] ~= "report" then
    sv.err(
      M.USAGE
        .. "\n"
        .. require("testing.sheet.new").USAGE
        .. "\n"
        .. require("testing.sheet.run").USAGE
        .. "\n"
        .. require("testing.sheet.step").USAGE
        .. "\n"
        .. require("testing.sheet.scan").USAGE
        .. "\n"
        .. require("testing.sheet.case_to_lua").USAGE
        .. "\n"
        .. require("testing.sheet.case_to_sheet").USAGE
        .. "\n"
        .. require("testing.sheet.prompt").USAGE
        .. "\n"
        .. require("testing.sheet.prompt_cases").USAGE
    )
    return 2
  end
  local roots, out_file, cases = {}, nil, nil
  local vault, tasks_cli, dry_run, live_checks = nil, nil, false, false
  local dropped = require("testing.optspec").dropped(argv, {
    ["--out"] = "once",
    ["--from"] = "many",
    ["--tasks"] = "once",
    ["--tasks-cli"] = "once",
  })
  if dropped then
    sv.err("testing sheets: " .. dropped .. "\n" .. M.USAGE)
    return 2
  end
  local i = 2
  while i <= #argv do
    local a = argv[i]
    if a == "--dry-run" then
      dry_run = true
    elseif a == "--live-checks" then
      live_checks = true
    elseif a == "--out" or a == "--from" or a == "--tasks" or a == "--tasks-cli" then
      local v = argv[i + 1]
      if not v then
        sv.err(M.USAGE)
        return 2
      end
      if a == "--out" then
        out_file = v
      elseif a == "--tasks" then
        vault = v
      elseif a == "--tasks-cli" then
        tasks_cli = v
      else
        local got, ferr = M.cases_from_ir(v)
        if not got then
          sv.err("testing sheets: " .. tostring(ferr))
          return 2
        end
        cases = cases or {}
        for name, c in pairs(got) do
          cases[name] = c
        end
      end
      i = i + 1
    elseif a:match("^%-") then
      sv.err("testing sheets: unknown option " .. a .. "\n" .. M.USAGE)
      return 2
    else
      roots[#roots + 1] = a
    end
    i = i + 1
  end
  if #roots == 0 then
    roots = { vim.fn.getcwd() }
  end
  if (tasks_cli or dry_run or live_checks) and not vault then
    sv.err(
      "testing sheets: --tasks-cli, --dry-run and --live-checks belong to --tasks <vault>\n"
        .. M.USAGE
    )
    return 2
  end
  -- a root that is none would add nothing, without a word, while the report or the task blocks are written
  if out_file or vault then
    for _, r in ipairs(roots) do
      if vim.fn.isdirectory(require("testing.paths").root(r)) ~= 1 then
        sv.err("testing sheets: " .. r .. " is not a directory; nothing done")
        return 2
      end
    end
  end
  local entries = M.collect(roots, { cases = cases })
  local code_out = 0
  if vault then
    local tasks = require("testing.sheet.tasks")
    local call = deps and deps.call
    local cli, lerr
    if not call then
      cli, lerr = tasks.locate(vault, { cli = tasks_cli })
      if not cli then
        sv.err("testing sheets: " .. tostring(lerr))
        return 3
      end
      call = tasks.caller(cli, vault)
    end
    local results, serr = tasks.sync(entries, { call = call, dry_run = dry_run })
    if not results then
      sv.err("testing sheets: " .. tostring(serr))
      return 3
    end
    for _, r in ipairs(results) do
      sv.out(
        ("testing sheets: task %s %s%s"):format(
          r.id,
          r.outcome,
          r.message and (": " .. r.message) or ""
        )
      )
      if r.outcome == "failed" or r.outcome == "truncated" then
        code_out = 1
      end
    end
    if live_checks then
      local live = require("testing.sheet.live_checks")
      -- one read of the whole vault, which takes far longer than a call about one task
      local whole = deps and deps.call or tasks.caller(cli, vault, { timeout_ms = live.TIMEOUT_MS })
      local found, cerr = live.check(entries, whole)
      if found then
        for _, line in ipairs(live.lines(found)) do
          sv.out("testing sheets: " .. line)
        end
      else
        -- a report beside the work: that it could not be made fails nothing
        sv.err("testing sheets: live checks not checked: " .. tostring(cerr))
      end
    end
  end
  local text = M.render(entries, {
    date = os.date("!%Y-%m-%d") --[[@as string]],
    -- the Markdown only: the task block (`testing.sheet.tasks`) stays as it is
    catalogs = M.catalogs(roots),
  })
  if not out_file then
    sv.out((text:gsub("\n$", "")))
    return code_out
  end
  local ok, werr = require("lib.nvim.fs.write.atomic")(out_file, text, { mkdirp = true })
  if not ok then
    sv.err("testing sheets: cannot write " .. out_file .. ": " .. tostring(werr))
    return 3
  end
  sv.out("testing sheets: wrote " .. out_file)
  return code_out
end

return M
