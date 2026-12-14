---@module 'testing.ci.workflow_fleet'
---@brief `testing init --workflow=public --fleet`: which repositories below a root the current workflow template changes.
---@description
--- A change of the template (`testing.ci.workflow`) turns every repository whose profile runs `workflow-in-sync` red on its
--- next push, until someone runs `testing init --workflow=public --force` there. On 2026-12-14 that was 34 plugins at
--- once, and it was found only when two of them went red. This walks the repositories below one or more roots (the
--- ones with a `ci` section, `testing.ci.repos.scan`) and says, for each that has `ci.workflow`, whether its
--- `.github/workflows/ci.yml` is still the one this testing.nvim generates:
---
---   testing init --workflow=public --fleet [--repos-root=<dir>]...                 the list, changes nothing
---   testing init --workflow=public --fleet [--repos-root=<dir>]... --write [--sig=<sig>]...
---
--- A repository that differs gets the signature of its difference (the changed lines, hashed). A difference that comes
--- from the template is the same in every repository it reaches, so a signature shared by two or more repositories is
--- called `template`; one that only a single repository has is called `own` (an edit by hand, or a `.testing.lua`
--- changed without regenerating) and is never written unless its signature is named with `--sig`. `--write` replaces
--- the file of each `template` repository (and each named signature) and commits only that path there (`git commit
--- -- .github/workflows/ci.yml`, so the staged changes of other sessions stay out); it holds back a repository whose
--- `ci.yml` or `.testing.lua` has uncommitted changes, or whose HEAD is detached, and pushes nothing.
---
--- Exit codes: 0 every repository in sync (or written), 1 a difference is left (own, held, missing), 2 bad usage or no
--- repository, 3 a workflow could not be rendered, written or committed.

local M = {}

---How many hex digits of the hash name a difference.
M.SIG_LEN = 8

---The message of the commit `--write` makes in each repository.
M.COMMIT_MESSAGE = "ci: regenerate the workflow from the testing.nvim template\n\n"
  .. "Written by `testing init --workflow=public --fleet --write`: the difference came from the template\n"
  .. "(the same in every repository it reached), not from this repository."

---How long one git call may take, in milliseconds.
M.GIT_WAIT_MS = 30000

---@param system fun(cmd: string[], opts: table): table
---@param dir string
---@param args string[]
---@return integer code
---@return string stdout
---@return string stderr
local function git(system, dir, args)
  local ok, obj = pcall(
    system,
    vim.list_extend({ "git", "-C", dir }, args),
    { text = true, env = { LC_ALL = "C", LANGUAGE = "C" } }
  )
  if not ok then
    return -1, "", tostring(obj)
  end
  local res = obj:wait(M.GIT_WAIT_MS)
  return res.code or -1, res.stdout or "", res.stderr or ""
end

---The signature of a difference: the changed lines of the diff (not its positions, which differ between repositories
---whose files differ in length), hashed.
---@param diff string A unified diff.
---@return string
function M.signature(diff)
  local lines = {}
  for line in (diff .. "\n"):gmatch("(.-)\n") do
    local c = line:sub(1, 1)
    if (c == "+" or c == "-") and line:sub(1, 3) ~= "+++" and line:sub(1, 3) ~= "---" then
      lines[#lines + 1] = line
    end
  end
  return vim.fn.sha256(table.concat(lines, "\n")):sub(1, M.SIG_LEN)
end

---@class Testing.Ci.WorkflowFleet.Row
---@field dir string
---@field name string
---@field state "in-sync"|"drift"|"missing"|"error"
---@field sig? string
---@field diff? string
---@field want? string
---@field problem? string

---The state of one repository, or nil when it has no `ci.workflow` (not opted in: not checked).
---@param dir string
---@return Testing.Ci.WorkflowFleet.Row|nil
function M.inspect(dir)
  local workflow = require("testing.ci.workflow")
  local row = { dir = dir, name = vim.fs.basename(dir) }
  local loaded = require("testing.config.project").load(dir)
  if loaded.error then
    row.state, row.problem = "error", tostring(loaded.error)
    return row
  end
  local ci = loaded.config.ci
  if type(ci) ~= "table" or ci.workflow == nil then
    return nil
  end
  local want, problems = workflow.render(dir)
  if not want then
    row.state, row.problem = "error", table.concat(problems, "; ")
    return row
  end
  local have = require("lib.nvim.fs.read")(dir .. "/" .. workflow.PATH)
  if have == want then
    row.state = "in-sync"
  elseif not have then
    row.state = "missing"
  else
    row.state, row.want = "drift", want
    row.diff = workflow.diff(have, want)
    row.sig = M.signature(row.diff)
  end
  return row
end

---Why `--write` leaves a repository alone, or nil when it may write it.
---@param dir string
---@param system fun(cmd: string[], opts: table): table
---@return string|nil
function M.hold_reason(dir, system)
  local code, out, err = git(
    system,
    dir,
    { "status", "--porcelain", "--", require("testing.ci.workflow").PATH, ".testing.lua" }
  )
  if code ~= 0 then
    return "git status failed: " .. vim.trim(err ~= "" and err or out)
  end
  if vim.trim(out) ~= "" then
    return "uncommitted changes in ci.yml or .testing.lua"
  end
  code = git(system, dir, { "symbolic-ref", "-q", "HEAD" })
  if code ~= 0 then
    return "HEAD is detached"
  end
  return nil
end

---Write the generated workflow of `row` and commit only that path.
---@param row Testing.Ci.WorkflowFleet.Row
---@param system fun(cmd: string[], opts: table): table
---@return string|nil sha
---@return string|nil err
function M.write(row, system)
  local path = require("testing.ci.workflow").PATH
  local ok, err = require("lib.nvim.fs.write.atomic")(row.dir .. "/" .. path, row.want)
  if not ok then
    return nil, ("cannot write %s: %s"):format(path, tostring(err))
  end
  local code, out, gerr =
    git(system, row.dir, { "commit", "-q", "-m", M.COMMIT_MESSAGE, "--", path })
  if code ~= 0 then
    return nil, "git commit failed: " .. vim.trim(gerr ~= "" and gerr or out)
  end
  local _, sha = git(system, row.dir, { "rev-parse", "--short", "HEAD" })
  return vim.trim(sha)
end

---@class Testing.Ci.WorkflowFleet.Opts
---@field roots string[] Absolute directories whose children are the repositories.
---@field write? boolean
---@field sigs? string[] Signatures `--write` writes although only one repository has them.
---@field system? fun(cmd: string[], opts: table): table `vim.system` (a fake in the specs)

---`testing init --workflow=public --fleet`: one line per repository, the difference of each `template` signature once,
---a summary line; with `write` the repositories written.
---@param opts Testing.Ci.WorkflowFleet.Opts
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer exit_code
function M.run(opts, sv)
  local system = opts.system or vim.system
  local dirs = {}
  for _, root in ipairs(opts.roots) do
    if vim.fn.isdirectory(root) ~= 1 then
      sv.err(("testing: init --fleet: --repos-root %s is not a directory"):format(root))
      return 2
    end
    vim.list_extend(dirs, require("testing.ci.repos").scan(root))
  end
  local rows, count = {}, {}
  for _, dir in ipairs(dirs) do
    local row = M.inspect(dir)
    if row then
      rows[#rows + 1] = row
      if row.sig then
        count[row.sig] = (count[row.sig] or 0) + 1
      end
    end
  end
  if #rows == 0 then
    sv.err("testing: init --fleet: no repository with ci.workflow below the roots")
    return 2
  end
  local named = {}
  for _, s in ipairs(opts.sigs or {}) do
    named[s] = true
  end
  local function kind(row)
    return (count[row.sig] >= 2 or named[row.sig]) and "template" or "own"
  end

  local worst, totals =
    0, { ["in-sync"] = 0, template = 0, own = 0, missing = 0, error = 0, written = 0, held = 0 }
  local shown = {}
  for _, row in ipairs(rows) do
    local line
    if row.state == "in-sync" then
      totals["in-sync"] = totals["in-sync"] + 1
      line = "in sync"
    elseif row.state == "missing" then
      totals.missing, worst = totals.missing + 1, math.max(worst, 1)
      line = "missing: no " .. require("testing.ci.workflow").PATH
    elseif row.state == "error" then
      totals.error, worst = totals.error + 1, 3
      line = "error: " .. row.problem
    else
      local k = kind(row)
      totals[k] = totals[k] + 1
      line = ("out of sync %s (%s%s)"):format(
        row.sig,
        k,
        k == "template" and (", %d repositories"):format(count[row.sig]) or ": only this repository"
      )
      if opts.write and k == "template" then
        local why = M.hold_reason(row.dir, system)
        if why then
          totals.held, worst = totals.held + 1, math.max(worst, 1)
          line = line .. "; held: " .. why
        else
          local sha, err = M.write(row, system)
          if sha then
            totals.written = totals.written + 1
            line = line .. "; written " .. sha
          else
            worst = 3
            line = line .. "; " .. err
          end
        end
      else
        worst = math.max(worst, 1)
      end
    end
    sv.out(("%-28s %s"):format(row.name, line))
  end
  for _, row in ipairs(rows) do
    if row.sig and not shown[row.sig] then
      shown[row.sig] = true
      sv.out(
        ("\n%s (%d repositor%s):\n%s"):format(
          row.sig,
          count[row.sig],
          count[row.sig] == 1 and "y" or "ies",
          vim.trim(row.diff)
        )
      )
    end
  end
  sv.out(
    ("\ntesting init --fleet: %d repositor%s, %d in sync, %d template, %d own, %d missing, %d error%s"):format(
      #rows,
      #rows == 1 and "y" or "ies",
      totals["in-sync"],
      totals.template,
      totals.own,
      totals.missing,
      totals.error,
      opts.write and ("; %d written, %d held (nothing pushed)"):format(totals.written, totals.held)
        or (
          totals.template > 0 and "; --write regenerates the template ones and commits ci.yml" or ""
        )
    )
  )
  return worst
end

return M
