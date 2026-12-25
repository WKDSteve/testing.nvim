---@module 'testing.export.findings'
-- @cache-allow env
-- (the vault an export asks is read through a function the caller hands in: only the command-line entry gives it
-- `os.getenv`, for the export after a run, so a spec never sees it)
---@brief The findings of an export folder (`findings/<fp>.json`) and the way back to their tasks (`links.json`).
---@description
--- `testing.export` builds the documents of a repository; this module says which findings (`testing-finding/1`) of it go
--- into the folder, and which tasks name them.
---
--- * Only for a repository the export already released (`testing.export.release`); `testing.finding.build` asks the data
---   classes once more, so a private or unclassified repository gives no file and no name in the manifest.
--- * At most `M.MAX` findings and `M.MAX_BYTES` bytes per repository. A finding that still holds something of this
---   machine after the redaction is left out as well. What is left out is a number (`omitted`), never silent.
--- * The vault is asked once per export (`tasks call find`), with a time limit, and never after a run of one repository
---   (somebody waits for that run). A vault that does not answer changes nothing else: `answer` says so, and the links of
---   the export before stay.
--- * A link names a task only when its area is `public` or `internal` on this device; any other is counted (`private`).

local M = {}

---Findings of one repository in the folder, and their bytes together (as the files are written).
M.MAX = 50
M.MAX_BYTES = 64 * 1024
---The most findings one question to the vault names (`tasks_nvim.find.MAX_REFS`).
M.MAX_ASKED = 50
---How long the vault may take. The export holds the lock of its folder meanwhile (another writer waits 30 s).
M.VAULT_TIMEOUT_MS = 15000
---The folder of the findings, and the file of the links.
M.DIR = "findings"
M.LINKS = "links.json"

---What `answer` of `links.json` says: `vault` (it answered), `not_asked` (only one repository was exported so far),
---`nothing` (there is no finding to ask about), `no_vault` (none is named), `timeout`, `failed`.
---@type table<string, true>
M.ANSWERS = {
  vault = true,
  not_asked = true,
  nothing = true,
  no_vault = true,
  timeout = true,
  failed = true,
}

---Which finding stays when there are too many: the red pipeline, the red cases, the flaky ones.
local RANK = { ["ci-run"] = 1, case = 2, guard = 3, lint = 4, sheet = 5, flaky = 6 }

---The path of a finding in the export folder.
---@param fp string
---@return string
function M.path(fp)
  return M.DIR .. "/" .. fp .. ".json"
end

---The fingerprint a path of the export folder names, or nil when it is no finding's.
---@param path string
---@return string|nil fp
function M.fp_of(path)
  local fp = path:match("^findings/(%x+)%.json$")
  return fp and #fp == 16 and fp == fp:lower() and fp or nil
end

---@param docs table[]
local function by_rank(docs)
  table.sort(docs, function(a, b)
    local ra, rb = RANK[a.kind] or 9, RANK[b.kind] or 9
    if ra ~= rb then
      return ra < rb
    end
    return a.fp < b.fp
  end)
end

---The findings of a released repository that go into the export folder, sorted by `fp`, and how many do not. nil when
---they could not be read (unknown, not none).
---@param dir string
---@param opts Testing.Export.Opts
---@return { docs: table[], omitted: integer }|nil found
function M.of(dir, opts)
  local export = require("testing.export")
  local okc, docs, err = pcall(require("testing.finding").collect, {
    dir = dir,
    state_dir = opts.state_dir,
    classes = opts.classes,
  })
  if not okc or type(docs) ~= "table" then
    if type(opts.warn) == "function" then
      opts.warn(
        ("%s: its findings could not be read (%s): none is exported"):format(
          vim.fs.basename(dir),
          tostring(okc and err or docs)
        )
      )
    end
    return nil
  end
  by_rank(docs)
  local out, seen, bytes, omitted = {}, {}, 0, 0
  for _, doc in ipairs(docs) do
    if not seen[doc.fp] then
      seen[doc.fp] = true
      local text = export.encode(doc, { indent = 2 })
      -- the name of the repository and of its area are names the user chose, as in the fleet: no leak
      local view = vim.tbl_extend("force", {}, doc, { repo = "", area = "" })
      local leaks = export.leaks(view, { roots = { dir, opts.state_dir } })
      local free = not (opts.blocked_findings or {})[doc.fp]
      if free and #out < M.MAX and text and #leaks == 0 and bytes + #text <= M.MAX_BYTES then
        out[#out + 1] = doc
        bytes = bytes + #text
      else
        omitted = omitted + 1
      end
    end
  end
  table.sort(out, function(a, b)
    return a.fp < b.fp
  end)
  return { docs = out, omitted = omitted }
end

---The areas a task may be named of: `public` or `internal` in the main vault's table, and private in no other vault's (the
---vault asked may be another one than the main one).
---@param copts? table The options of `lib.nvim.data_classes.load`.
---@return fun(area: string): boolean
local function releases(copts)
  local okl, dc = pcall(require, "lib.nvim.data_classes")
  local classes = okl and dc.load(copts or {}) or nil
  if not classes or classes.problem then
    return function()
      return false
    end
  end
  return function(area)
    if not classes:allows(area) then
      return false
    end
    for _, vault in ipairs(classes:vaults()) do
      local entry = classes:for_vault(vault):entry(area)
      if entry and entry.class ~= "public" and entry.class ~= "internal" then
        return false
      end
    end
    return true
  end
end

---A task as `links.json` names it, or nil when it may not be named (then it is counted).
---@param t any `id`, `status`, `location`
---@param allowed fun(area: string): boolean
---@return { id: string, status: string, location: "open"|"done" }|nil
local function task_of(t, allowed)
  local id = type(t.id) == "string" and t.id or ""
  local area = id:match("^([%w_%.%-]+)/[%w_%.%-]+$")
  if not area or not allowed(area) or #require("testing.export").leaks(id) > 0 then
    return nil
  end
  local status = type(t.status) == "string" and t.status:match("^[a-z_%-]+$") or "unknown"
  return { id = id, status = status, location = t.location == "done" and "done" or "open" }
end

---The entry of one finding.
---@param fp string
---@param tasks any[]
---@param private integer Tasks counted before that are not named.
---@param allowed fun(area: string): boolean
---@return { fp: string, tasks: table[], private: integer }
local function entry_of(fp, tasks, private, allowed)
  local entry, seen = { fp = fp, tasks = {}, private = private }, {}
  for _, t in ipairs(tasks) do
    if type(t) == "table" and not seen[t.id or ""] then
      seen[t.id or ""] = true
      local task = task_of(t, allowed)
      if task then
        entry.tasks[#entry.tasks + 1] = task
      else
        entry.private = entry.private + 1
      end
    end
  end
  table.sort(entry.tasks, function(a, b)
    return a.id < b.id
  end)
  return entry
end

---The content of `links.json` for the findings of the folder: one entry per finding the vault was asked about. A finding
---without an entry was never asked about, which is not the same as one without a task.
---@param findings table[] The findings of the folder.
---@param before table|nil The `links.json` of the folder before.
---@param opts Testing.Export.Opts `find_tasks` asks the vault; nil: none is named.
---@return { answer: string, links: table[] }
function M.links(findings, before, opts)
  local allowed = releases(opts.classes)
  local here, by_fp = {}, {}
  for _, doc in ipairs(findings) do
    here[doc.fp] = true
  end
  for _, e in
    ipairs(type(before) == "table" and type(before.links) == "table" and before.links or {})
  do
    if type(e) == "table" and type(e.fp) == "string" and here[e.fp] then
      -- asked again: an area may have become private since
      by_fp[e.fp] = entry_of(
        e.fp,
        type(e.tasks) == "table" and e.tasks or {},
        type(e.private) == "number" and e.private or 0,
        allowed
      )
    end
  end
  local answer
  if #findings == 0 then
    answer = "nothing"
  elseif opts.only then
    -- the word of the last whole export stays, or every run of one repository would write the file anew
    local last = type(before) == "table" and before.answer
    answer = M.ANSWERS[last] and last ~= "nothing" and last or "not_asked"
  elseif not opts.find_tasks then
    answer = "no_vault"
  else
    local asked = vim.list_slice(findings, 1)
    by_rank(asked)
    asked = vim.list_slice(asked, 1, M.MAX_ASKED)
    local prefix = require("testing.act").REF_PREFIX
    local refs = {}
    for i, doc in ipairs(asked) do
      refs[i] = prefix .. doc.fp
    end
    local okc, doc, _, kind = pcall(opts.find_tasks, refs)
    if okc and type(doc) == "table" and type(doc.matches) == "table" then
      answer = "vault"
      local tasks = {}
      for _, m in ipairs(doc.matches) do
        local fp = type(m) == "table"
          and type(m.ref) == "string"
          and m.ref:sub(1, #prefix) == prefix
          and m.ref:sub(#prefix + 1)
        -- a meeting that names a finding is no task about it
        if fp and m.kind ~= "meeting" then
          tasks[fp] = tasks[fp] or {}
          table.insert(tasks[fp], m)
        end
      end
      for _, d in ipairs(asked) do
        by_fp[d.fp] = entry_of(d.fp, tasks[d.fp] or {}, 0, allowed)
      end
    else
      answer = okc and kind == "timeout" and "timeout" or "failed"
    end
  end
  local fps = vim.tbl_keys(by_fp)
  table.sort(fps)
  local links = {}
  for i, fp in ipairs(fps) do
    links[i] = by_fp[fp]
  end
  return { answer = answer, links = links }
end

---The vault an export asks, for the command-line entry only (`scripts/testing.lua`): `$TASKS_VAULT`. Never under a CI
---service and never in the processes a suite starts (`TESTING_QUEUE=off`): their export is a spec's.
---@param getenv fun(name: string): string|nil
---@return string|nil vault
function M.vault_from_env(getenv)
  local function value(name)
    local v = getenv(name)
    return (v and v ~= "") and v or nil
  end
  if value("CI") or value("TESTING_QUEUE") == "off" then
    return nil
  end
  return value("TASKS_VAULT")
end

---The question to a vault, for `opts.find_tasks`: one `tasks call find` with the time limit of an export.
---@param vault string|nil
---@return (fun(refs: string[]): table|nil, string|nil, string|nil)|nil
function M.finder(vault)
  if not vault then
    return nil
  end
  return function(refs)
    local tasks = require("testing.sheet.tasks")
    local cli, err = tasks.locate(vault, {})
    if not cli then
      return nil, err
    end
    return tasks.caller(cli, vault, { timeout_ms = M.VAULT_TIMEOUT_MS })("find", { refs = refs })
  end
end

return M
