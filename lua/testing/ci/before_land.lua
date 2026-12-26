---@module 'testing.ci.before_land'
---@brief The quick steps a commit must not have new findings in before `testing ci land` puts it on GitHub.
---@description
--- `testing ci commit <sha> --before-land` runs only these steps, on a snapshot of the commit, and compares what is red
--- with the base, as every `ci commit` does. `testing ci land` does the same before it pushes its check branch: a wrong
--- format or a stale generated file is told in seconds, not after a run on GitHub.
---
--- Which steps (`M.select`): the profile `fast`, the presets of `M.PRESETS` wherever a profile has them, and every step
--- that says `before_land = true`. Own steps are never guessed: a name does not say whether a script takes seconds or
--- minutes. Never the suite or what reads it. LuaLS (the preset) has its own check with its own memory
--- (`testing.ci.land`, `luals_*`) and comes last, since it takes minutes.
---
--- What was found free of new findings is kept per tree, base and runner (`M.keep`), also from a whole or a `--quick`
--- `ci commit` that ran the steps: the same tree is not checked twice.

local M = {}

---The presets that belong to it in every profile.
M.PRESETS = {
  stylua = true,
  luacheck = true,
  conformance = true,
  ["workflow-in-sync"] = true,
}

---In-process steps that never do: the suite takes minutes, and the others read what it left behind.
local NEVER = { run = true, surface = true, budget = true, sheets = true }

---@param pipeline Testing.Ci.Pipeline
---@param o? { no_luals?: boolean } `no_luals`: also without a step of the repository's own that is called `luals`.
---@return string[] names In the order of the default profile, the marked steps of the repository last.
function M.select(pipeline, o)
  local chosen, marked, seen = {}, {}, {}
  local function add(name, in_fast)
    local step = pipeline.steps[name]
    if not step or seen[name] then
      return
    end
    if step.preset == "luals" or (o and o.no_luals and name == "luals") then
      return
    end
    if step.before_land then
      seen[name] = true
      marked[#marked + 1] = name
    elseif (in_fast or M.PRESETS[step.preset or ""]) and not NEVER[step.inprocess or ""] then
      seen[name] = true
      chosen[#chosen + 1] = name
    end
  end
  for _, name in ipairs(pipeline.profiles.fast or {}) do
    add(name, true)
  end
  for _, name in ipairs(pipeline.profiles[pipeline.default] or {}) do
    add(name)
  end
  local profiles = vim.tbl_keys(pipeline.profiles)
  table.sort(profiles)
  for _, profile in ipairs(profiles) do
    for _, name in ipairs(pipeline.profiles[profile]) do
      add(name)
    end
  end
  local rest = vim.tbl_keys(pipeline.steps)
  table.sort(rest)
  for _, name in ipairs(rest) do
    if pipeline.steps[name].before_land then
      add(name)
    end
  end
  return vim.list_extend(chosen, marked)
end

---Leave out the steps that cannot run here (a tool is missing): they hold nothing, the hosted CI checks them.
---@param pipeline Testing.Ci.Pipeline
---@param names string[]
---@param root string
---@return string[] able
---@return string[] missing One line per step that was left out.
function M.able(pipeline, names, root)
  local able, missing = {}, {}
  for _, name in ipairs(names) do
    local planned, code, problems = require("testing.ci").internal.plan(pipeline, { name }, root)
    if not planned and code == require("testing.ci").EXIT_INFRA then
      missing[#missing + 1] = ("%s not checked here: %s"):format(
        name,
        vim.trim(tostring((problems or {})[1] or "a tool is missing"))
      )
    else
      able[#able + 1] = name
    end
  end
  return able, missing
end

---The steps of a run that were ended at their time limit or killed: no result, whatever they had printed.
---@param doc table|nil `testing-ci/1`
---@return string[]
function M.late(doc)
  local out = {}
  for _, s in ipairs(doc and type(doc.steps) == "table" and doc.steps or {}) do
    local reason = s.state == "red" and type(s.reason) == "string" and s.reason or ""
    if reason:find("^timed out after ") or reason:find("^killed by signal ") then
      out[#out + 1] = s.name
    end
  end
  return out
end

---@param state_dir string|nil
---@param tree string The tree object of the commit.
---@param base string
---@return string
local function path_of(state_dir, tree, base)
  local key =
    require("testing.cache.hash").sha256(base .. "\n" .. require("testing.ci.commit").runner_key())
  return ("%s/testing/before-land/%s-%s.json"):format(
    state_dir or vim.fn.stdpath("state"),
    tree,
    key:sub(1, 12)
  )
end

---The tree object of a commit; nil when git does not say.
---@param root string
---@param sha string
---@return string|nil
function M.tree_of(root, sha)
  local code, out = require("testing.ci.land").deps.git(
    root,
    { "rev-parse", "--verify", "--quiet", sha .. "^{tree}" }
  )
  out = vim.trim(out or "")
  return code == 0 and out:match("^%x+$") or nil
end

---The steps kept as free of new findings in `tree` against `base`, as a set.
---@param state_dir string|nil
---@param tree string
---@param base string
---@return table<string, boolean>
function M.kept(state_dir, tree, base)
  local text = require("lib.nvim.fs.read")(path_of(state_dir, tree, base))
  local ok, doc = pcall(vim.json.decode, text or "", { luanil = { object = true } })
  local set = {}
  if ok and type(doc) == "table" and doc.tree == tree and doc.base == base then
    for _, name in ipairs(type(doc.steps) == "table" and doc.steps or {}) do
      set[tostring(name)] = true
    end
  end
  return set
end

---Keep the steps of a run that ended with nothing new against `base`. Only a step that really ran: one that was skipped
---or could not run says nothing.
---@param state_dir string|nil
---@param tree string
---@param base string
---@param states { name: string, state: string, late?: boolean }[] `steps_head` of the result.
---@return boolean kept
function M.keep(state_dir, tree, base, states)
  local set = M.kept(state_dir, tree, base)
  local before = vim.tbl_count(set)
  for _, s in ipairs(states or {}) do
    if (s.state == "green" or s.state == "red") and not s.late then
      set[s.name] = true
    end
  end
  if vim.tbl_count(set) == before then
    return true
  end
  local names = vim.tbl_keys(set)
  table.sort(names)
  local okp, ok = pcall(
    require("lib.nvim.fs.write.atomic"),
    path_of(state_dir, tree, base),
    vim.json.encode({ tree = tree, base = base, steps = names }),
    { mkdirp = true }
  )
  return okp and ok and true or false
end

return M
