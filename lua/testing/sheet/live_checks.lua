---@module 'testing.sheet.live_checks'
---@brief The live-check tasks of a vault that have neither a test sheet nor a line that says why (rule TASKS-14).
---@description
--- The other direction of the conformance check K16 (a sheet names a task that exists): a live-check task is one that is
--- open, not `parked`, and carries the tag `needs-live-test` or `needs-user`. It has a sheet when a sheet of the roots of
--- the report names it, or when its generated block (`testing.sheet.tasks`) lists one. Else its text says why not, in a
--- line of its own (a list item or a date may stand in front):
---
---   Testblatt: nein (<class>): <a sentence>     no sheet can check it; the classes are `M.CLASSES`
---   Testblatt: offen: <what is missing>         a sheet is possible and not built
---
--- The last such line counts. A line `Blatt-Bewertung` or `Testblatt-Prüfung` of an earlier round counts as one. Text in a
--- fenced code block or in the generated block is none.
---
--- It only reports: nothing is written, and what it finds never changes an exit code. The tasks come from the engine of
--- tasks.nvim (one `call snapshot` for ids, status and tags, `call bodies` for the texts), never from the files.

local M = {}

---How long a call of the live checks may take: they read every task of the vault at once, which took 151 s on a loaded
---machine (a call about one task has `testing.sheet.tasks.TIMEOUT_MS`).
M.TIMEOUT_MS = 600000
M.TAGS = { ["needs-live-test"] = true, ["needs-user"] = true }
M.CLASSES = { "urteil", "hardware", "langzeit", "macos", "konto", "workstation", "keine-pruefung" }

---@class Testing.LiveChecks.Found
---@field kind "no"|"open"|"earlier"|"class"|"broken" `class`: a class nobody knows; `broken`: a part is missing.
---@field class? string

---@class Testing.LiveChecks.Report
---@field total integer
---@field sheet integer Tasks with a sheet.
---@field no integer Tasks that say why there is none.
---@field earlier integer Tasks with a line of an earlier round only.
---@field open string[] Ids: a sheet is possible and not built.
---@field class { id: string, class: string }[] Ids whose line names a class nobody knows.
---@field broken string[] Ids whose line lacks its class or its sentence.
---@field missing string[] Ids with neither.
---@field unread string[] Ids whose text did not come, or not whole and without a line in what came.
---@field left_out integer Files of the vault the engine could not read: what they hold is in no number here.

---What a line says about a sheet, or nil when it is another line.
---@param line string
---@return Testing.LiveChecks.Found|nil
function M.line(line)
  -- a list mark, a checkbox, a date and bold in front of the word
  local s = line:gsub("^[%s>*+-]+", ""):gsub("^%[[ xX]%]%s*", "")
  s = s:gsub("^%d%d%d%d%-%d%d%-%d%d[%s:,]*", ""):gsub("%*%*", "")
  if s:find("^Blatt%-Bewertung%f[^%w]") or s:find("^Testblatt%-Prüfung%f[^%w]") then
    return { kind = "earlier" }
  end
  local rest = s:match("^Testblatt:%s*(.*)$")
  if not rest then
    return nil
  end
  local word, after = rest:match("^(%a+)%s*(.-)%s*$")
  word = (word or ""):lower()
  if word == "offen" then
    return { kind = after:match("^:%s*%S") and "open" or "broken" }
  elseif word == "nein" then
    local class, why = after:match("^%(([^()]*)%)%s*:%s*(.*)$")
    class = class and vim.trim(class) or ""
    if class == "" or why == "" then
      return { kind = "broken" }
    end
    if not vim.tbl_contains(M.CLASSES, class) then
      return { kind = "class", class = class }
    end
    return { kind = "no", class = class }
  end
  -- prose that begins with the word ("Testblatt: the part of ... is covered by ...")
  return nil
end

---What the text of a task says, and whether its block lists a sheet.
---@param body string
---@return Testing.LiveChecks.Found|nil found The last line of the new form, else one of an earlier round.
---@return boolean has_block
function M.read(body)
  local tasks = require("testing.sheet.tasks")
  body = body:gsub("\r\n?", "\n")
  local lines, fenced = tasks.lines_of(body)
  local block, first, last = tasks.extract(body)
  local has_block = false
  for line in (block or ""):gmatch("[^\n]+") do
    if vim.startswith(line, tasks.STATES) and line:find("[%w_.%-]+=%l+") then
      has_block = true
    end
  end
  local found, earlier
  for i, line in ipairs(lines) do
    if not fenced[i] and not (first and i >= first and i <= last) then
      local f = M.line(line)
      if f and f.kind == "earlier" then
        earlier = f
      elseif f then
        found = f
      end
    end
  end
  return found or earlier, has_block
end

---Is it a live-check task?
---@param task table An entry of `tasks.snapshot`.
---@return boolean
function M.is_live_check(task)
  if type(task) ~= "table" or type(task.id) ~= "string" then
    return false
  end
  if task.status == "parked" or task.status == "done" then
    return false
  end
  for _, tag in ipairs(type(task.tags) == "table" and task.tags or {}) do
    if M.TAGS[tag] then
      return true
    end
  end
  return false
end

---@param entries Testing.SheetReport.Entry[] The sheets of the roots.
---@param call Testing.SheetTasks.Call
---@return Testing.LiveChecks.Report|nil
---@return string|nil err
function M.check(entries, call)
  local tasks = require("testing.sheet.tasks")
  local named = {}
  for _, e in ipairs(entries) do
    local id = tasks.task_of(e)
    if id then
      named[id] = true
    end
  end
  local doc, err = call("snapshot", {})
  if not doc then
    return nil, err or "snapshot failed"
  end
  if type(doc.tasks) ~= "table" then
    return nil, "tasks.nvim call snapshot gave no list of tasks"
  end
  ---@type Testing.LiveChecks.Report
  local r = {
    total = 0,
    sheet = 0,
    no = 0,
    earlier = 0,
    open = {},
    class = {},
    broken = {},
    missing = {},
    unread = {},
    left_out = type(doc.incomplete) == "table" and #doc.incomplete or 0,
  }
  local ids = {}
  for _, t in ipairs(doc.tasks) do
    if M.is_live_check(t) then
      r.total = r.total + 1
      if named[t.id] then
        r.sheet = r.sheet + 1
      else
        ids[#ids + 1] = t.id
      end
    end
  end
  table.sort(ids)
  for from = 1, #ids, tasks.MAX_IDS do
    local some = vim.list_slice(ids, from, from + tasks.MAX_IDS - 1)
    local items, berr = tasks.read_bodies(call, some)
    if not items then
      return nil, tostring(berr)
    end
    for _, id in ipairs(some) do
      local item = items[id]
      local found, has_block = nil, false
      if item then
        found, has_block = M.read(tostring(item.body or ""))
      end
      if has_block then
        r.sheet = r.sheet + 1
      elseif not found then
        table.insert((not item or item.body_truncated) and r.unread or r.missing, id)
      elseif found.kind == "no" or found.kind == "earlier" then
        r[found.kind] = r[found.kind] + 1
      elseif found.kind == "class" then
        table.insert(r.class, { id = id, class = found.class })
      else
        table.insert(found.kind == "open" and r.open or r.broken, id)
      end
    end
  end
  return r
end

---The report in lines, for the terminal.
---@param r Testing.LiveChecks.Report
---@return string[]
function M.lines(r)
  local out = {
    ("live checks: %d open, %d with a sheet, %d with a reason, %d judged in an earlier round, %d to be built, %d with neither"):format(
      r.total,
      r.sheet,
      r.no,
      r.earlier,
      #r.open,
      #r.missing
    ),
  }
  if r.left_out > 0 then
    out[#out + 1] = ("live checks: %d file(s) of the vault could not be read and are not counted"):format(
      r.left_out
    )
  end
  for _, id in ipairs(r.missing) do
    out[#out + 1] = ("live checks: %s has no sheet and no line that says why"):format(id)
  end
  for _, c in ipairs(r.class) do
    -- the text of a task: cut, and without what a terminal would act on
    out[#out + 1] = ("live checks: %s names the unknown class %s (known: %s)"):format(
      c.id,
      (c.class:gsub("%c", " "):sub(1, 40)),
      table.concat(M.CLASSES, ", ")
    )
  end
  for _, id in ipairs(r.broken) do
    out[#out + 1] = ("live checks: %s has a line that lacks its class or its sentence"):format(id)
  end
  for _, id in ipairs(r.unread) do
    out[#out + 1] = ("live checks: %s could not be read whole"):format(id)
  end
  for _, id in ipairs(r.open) do
    out[#out + 1] = ("live checks: %s waits for a sheet to be built"):format(id)
  end
  return out
end

return M
