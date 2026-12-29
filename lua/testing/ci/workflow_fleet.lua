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
--- The nightly file of `ci.workflow.linked_tmp = true` (`.github/workflows/linked-tmp.yml`) has a line of its own, only
--- in the repositories that switched it on: compared, signed and written like `ci.yml`, and `--write` also creates it
--- where it is missing. One that is left over after the switch was taken back is named, never deleted; one somebody
--- wrote by hand is named, never replaced, not even with `--sig`.
---
--- Exit codes: 0 every repository in sync (or written), 1 a difference is left (own, held, missing, left over, not
--- generated), 2 bad usage or no repository, 3 a workflow could not be rendered, written or committed.

local M = {}

---How many hex digits of the hash name a difference.
M.SIG_LEN = 8

---The message of the commit `--write` makes in each repository.
M.COMMIT_MESSAGE = "ci: regenerate the workflow from the testing.nvim template\n\n"
  .. "Written by `testing init --workflow=public --fleet --write`: the difference came from the template\n"
  .. "(the same in every repository it reached), not from this repository."

---The message for a nightly file that was not there yet.
M.COMMIT_MESSAGE_LINKED = "ci: add the nightly run behind a link\n\n"
  .. "Written by `testing init --workflow=public --fleet --write`: `.testing.lua` has\n"
  .. "`ci.workflow.linked_tmp = true` and the file was missing."

---How long one git call may take, in milliseconds.
M.GIT_WAIT_MS = 30000

---@param system fun(cmd: string[], opts: table): table
---@param dir string
---@param args string[]
---@return integer code
---@return string stdout
---@return string stderr
local function git(system, dir, args)
  -- `GIT_DIR` would win over `-C`: `--write` would commit into the repository it names
  local ok, obj = pcall(require("testing.git_env").own_repo, function()
    return system(
      vim.list_extend({ "git", "-C", dir }, args),
      { text = true, env = { LC_ALL = "C", LANGUAGE = "C" } }
    )
  end)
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
---@field path? string The workflow below `dir` (default `ci.yml`).
---@field state "in-sync"|"drift"|"missing"|"error"|"foreign"|"left-over" The last two only of the nightly file.
---@field sig? string
---@field diff? string
---@field want? string
---@field problem? string

---The state of one repository, or nil when it has no `ci.workflow` (not opted in: not checked).
---@param dir string
---@return Testing.Ci.WorkflowFleet.Row|nil
---@return Testing.Ci.WorkflowFleet.Row|nil linked The nightly file, when it is switched on or left over.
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
  local want, problems, linked = workflow.render(dir)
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
  local state, have_linked = workflow.linked_state(dir, linked)
  if not state then
    return row
  end
  local second =
    { dir = dir, name = row.name, path = workflow.LINKED_PATH, state = state, want = linked }
  if state == "drift" and have_linked and linked then
    second.diff = workflow.diff(have_linked, linked)
    -- the path goes in: a new action SHA changes the same lines of both files, and the two files of one repository
    -- must not count as two repositories
    second.sig = M.signature(second.diff .. "\n+" .. workflow.LINKED_PATH)
  end
  return row, second
end

---Why `--write` leaves a repository alone, or nil when it may write it.
---@param dir string
---@param system fun(cmd: string[], opts: table): table
---@param path? string The workflow to write (default `ci.yml`).
---@return string|nil
function M.hold_reason(dir, system, path)
  path = path or require("testing.ci.workflow").PATH
  -- untracked and ignored files are named whatever `status.showUntrackedFiles` says: no commit has their text
  local code, out, err = git(system, dir, {
    "status",
    "--porcelain",
    "--untracked-files=normal",
    "--ignored",
    "--",
    path,
    ".testing.lua",
  })
  if code ~= 0 then
    return "git status failed: " .. vim.trim(err ~= "" and err or out)
  end
  if vim.trim(out) ~= "" then
    return ("uncommitted changes in %s or .testing.lua"):format(vim.fs.basename(path))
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
  local path = row.path or require("testing.ci.workflow").PATH
  local full, new = row.dir .. "/" .. path, row.state == "missing"
  local ok, err = require("lib.nvim.fs.mkdirp")(vim.fs.dirname(full))
  if ok then
    ok, err = require("lib.nvim.fs.write.atomic")(full, row.want)
  end
  if not ok then
    return nil, ("cannot write %s: %s"):format(path, tostring(err))
  end
  if new then
    -- `git commit -- <path>` does not know a file git has never seen
    local added, aout, aerr = git(system, row.dir, { "add", "--", path })
    if added ~= 0 then
      return nil, "git add failed: " .. vim.trim(aerr ~= "" and aerr or aout)
    end
  end
  local message = new and M.COMMIT_MESSAGE_LINKED or M.COMMIT_MESSAGE
  local code, out, gerr = git(system, row.dir, { "commit", "-q", "-m", message, "--", path })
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
  local system = opts.system or require("testing.start")
  local dirs = {}
  for _, root in ipairs(opts.roots) do
    if vim.fn.isdirectory(root) ~= 1 then
      sv.err(("testing: init --fleet: --repos-root %s is not a directory"):format(root))
      return 2
    end
    vim.list_extend(dirs, require("testing.ci.repos").scan(root))
  end
  local rows, count, repos = {}, {}, 0
  for _, dir in ipairs(dirs) do
    local row, linked = M.inspect(dir)
    repos = repos + (row and 1 or 0)
    for _, r in ipairs({ row, linked }) do
      rows[#rows + 1] = r
      if r.sig then
        count[r.sig] = (count[r.sig] or 0) + 1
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

  local function zero()
    return { ["in-sync"] = 0, template = 0, own = 0, missing = 0, error = 0, written = 0, held = 0 }
  end
  local worst, main, nightly = 0, zero(), nil
  local shown = {}
  ---Write the file of `row`, or say why not.
  local function write(row, totals)
    local why = M.hold_reason(row.dir, system, row.path)
    if why then
      totals.held, worst = totals.held + 1, math.max(worst, 1)
      return "; held: " .. why
    end
    local sha, err = M.write(row, system)
    if not sha then
      worst = 3
      return "; " .. err
    end
    totals.written = totals.written + 1
    return "; written " .. sha
  end
  for _, row in ipairs(rows) do
    local line
    local totals = main
    if row.path then
      nightly = nightly or vim.tbl_extend("error", zero(), { foreign = 0, ["left-over"] = 0 })
      totals = nightly
    end
    if row.state == "in-sync" then
      totals["in-sync"] = totals["in-sync"] + 1
      line = (row.path and vim.fs.basename(row.path) .. " " or "") .. "in sync"
    elseif row.state == "missing" then
      totals.missing = totals.missing + 1
      line = "missing: no " .. (row.path or require("testing.ci.workflow").PATH)
      if opts.write and row.path then
        line = line .. write(row, totals)
      else
        worst = math.max(worst, 1)
      end
    elseif row.state == "foreign" then
      totals.foreign, worst = totals.foreign + 1, math.max(worst, 1)
      line = ("not generated: %s is kept as it is"):format(row.path)
    elseif row.state == "left-over" then
      totals["left-over"], worst = totals["left-over"] + 1, math.max(worst, 1)
      line = ("left over: %s (ci.workflow.linked_tmp is off; delete the file)"):format(row.path)
    elseif row.state == "error" then
      totals.error, worst = totals.error + 1, 3
      line = "error: " .. row.problem
    else
      local k = kind(row)
      totals[k] = totals[k] + 1
      line = ("%sout of sync %s (%s%s)"):format(
        row.path and vim.fs.basename(row.path) .. " " or "",
        row.sig,
        k,
        k == "template" and (", %d repositories"):format(count[row.sig]) or ": only this repository"
      )
      if opts.write and k == "template" then
        line = line .. write(row, totals)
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
      repos,
      repos == 1 and "y" or "ies",
      main["in-sync"],
      main.template,
      main.own,
      main.missing,
      main.error,
      opts.write and ("; %d written, %d held (nothing pushed)"):format(main.written, main.held)
        or (
          main.template > 0 and "; --write regenerates the template ones and commits ci.yml" or ""
        )
    )
  )
  if nightly then
    sv.out(
      ("%s: %d in sync, %d template, %d own, %d missing, %d not generated, %d left over%s"):format(
        require("testing.ci.workflow").LINKED_PATH,
        nightly["in-sync"],
        nightly.template,
        nightly.own,
        nightly.missing,
        nightly.foreign,
        nightly["left-over"],
        opts.write
            and ("; %d written, %d held (nothing pushed)"):format(nightly.written, nightly.held)
          or ""
      )
    )
  end
  return worst
end

return M
