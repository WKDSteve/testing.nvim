---@module 'testing.bindings.release'
---@brief `:Testing release [<owner/repo>] [<sha>]`: the release of a commit for the self-hosted runner, guided in the editor.
---@description
--- The same way as `testing ci release` in a terminal (docs/RUNNER-GUARD.md), with a choice and a buffer instead of
--- questions on a prompt:
---
---   1. the repository: given, else chosen (the one of the current folder first, then those on the list of reviewed
---      commits);
---   2. the commit: given, else chosen from the last 10 of the default branch (title, author, date, `(released)`);
---   3. a scratch buffer with what changed since the last reviewed commit: the commits, the number of files, and the
---      files to look at closely (a workflow, a hook, a script the runner starts) highlighted;
---   4. one question: release it, or not. Esc or "no" releases nothing;
---   5. the release and the re-run of the failed runs of that commit; the result as a notification and in the buffer.
---
--- Every step is a child process `testing ci release ... --json` (document `testing-ci-release/1`): GitHub and the
--- release never make the editor wait. Only a person answers the question: without a UI (a headless editor) nothing is
--- released, and nothing in this module releases without that answer.

local M = {}

M.YES = "Release it for the runner and re-run its failed runs"
M.NO = "Do not release"

---How long one step may take (ms): a `gh` call of the child has its own limit of 30 s.
M.TIMEOUT_MS = 120000

---The highlight of a file to look at closely.
M.HL_FLAG = "DiagnosticWarn"

---Replaced by a spec: the child processes. Typed by hand, so a spec that swaps it for a three-argument
---function does not change what LuaLS infers for the callers (redundant-parameter).
---@type fun(cmd: string[], opts?: vim.SystemOpts, on_exit?: fun(out: vim.SystemCompleted)): vim.SystemObj
M.system = vim.system

---Replaced by a spec: is there a person who can answer the question?
---@return boolean
function M.interactive()
  return #vim.api.nvim_list_uis() > 0
end

local function notify()
  return require("testing.notify").get()
end

---One step as a child: `testing ci release <args> --json`; `cb(doc, problem)` on the main loop.
---@param root string The folder the child runs in (the repository of "this folder").
---@param args string[]
---@param cb fun(doc: table|nil, problem: string|nil)
function M.step(root, args, cb)
  -- `testing ci release` takes no `--root`: the folder of the child is "this folder" (its repository comes first)
  local argv = {
    vim.v.progpath,
    "-n",
    "-i",
    "NONE",
    "--headless",
    "-u",
    "NONE",
    "-l",
    require("testing.bindings.child").driver(),
    "ci",
    "release",
  }
  vim.list_extend(argv, args)
  argv[#argv + 1] = "--json"
  local ok, started = pcall(
    M.system,
    argv,
    { cwd = root, text = true, timeout = M.TIMEOUT_MS },
    function(res)
      vim.schedule(function()
        local decoded, doc = pcall(vim.json.decode, vim.trim(res.stdout or ""))
        if not decoded or type(doc) ~= "table" or doc.schema ~= "testing-ci-release/1" then
          local why = vim.trim(res.stderr or "")
          if why == "" then
            why = ("the step ended with exit %s and no document"):format(tostring(res.code))
          end
          return cb(nil, why:sub(1, 300))
        end
        if doc.exit ~= 0 then
          return cb(doc, tostring(doc.problem or ("exit " .. tostring(doc.exit))))
        end
        cb(doc, nil)
      end)
    end
  )
  if not ok or not started then
    vim.schedule(function()
      cb(nil, "cannot start the step: " .. tostring(started))
    end)
  end
end

---@param r table A repository of the step `repos`.
---@return string
function M.repo_label(r)
  local parts = { tostring(r.name) }
  if r.here then
    parts[#parts + 1] = "(this folder)"
  end
  if r.mode then
    parts[#parts + 1] = ("[%s, %d reviewed]"):format(tostring(r.mode), tonumber(r.reviewed) or 0)
  end
  return table.concat(parts, "  ")
end

---@param c table A commit of the step `commits`.
---@return string
function M.commit_label(c)
  return ("%s  %s  (%s, %s)%s"):format(
    tostring(c.sha):sub(1, 10),
    tostring(c.title):sub(1, 70),
    tostring(c.author):sub(1, 20),
    tostring(c.date):sub(1, 10),
    c.released and "  (released)" or ""
  )
end

---The lines of the buffer for the step `show`, and the lines (0-based) of the files to look at closely.
---@param repo string
---@param show table
---@return string[] lines
---@return integer[] flagged
function M.show_lines(repo, show)
  local sha = tostring(show.sha)
  local lines = {
    ("Release %s of %s for the self-hosted runner?"):format(sha:sub(1, 12), repo),
    "",
  }
  local flagged = {}
  if show.already then
    lines[#lines + 1] =
      "This commit is on the list already: the release only re-runs its failed runs."
  elseif not show.prev then
    lines[#lines + 1] = ("No earlier reviewed commit of %s: review the whole tree at %s."):format(
      repo,
      sha:sub(1, 12)
    )
  elseif not show.compared then
    lines[#lines + 1] = ("Cannot compare %s...%s (%s): review the tree yourself."):format(
      tostring(show.prev):sub(1, 12),
      sha:sub(1, 12),
      tostring(show.problem)
    )
  else
    lines[#lines + 1] = ("Since %s: %s commit(s), status %s"):format(
      tostring(show.prev):sub(1, 12),
      tostring(show.total_commits),
      tostring(show.status)
    )
    if show.status ~= "ahead" then
      lines[#lines + 1] =
        "  note: not a plain successor of the last reviewed commit (history rewritten or another branch)"
    end
    for _, c in ipairs(show.commits or {}) do
      lines[#lines + 1] = ("  commit %s  %-20s %s"):format(
        tostring(c.sha):sub(1, 10),
        tostring(c.author):sub(1, 20),
        tostring(c.title):sub(1, 70)
      )
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = ("%d file(s) changed%s"):format(
      tonumber(show.files_total) or 0,
      show.truncated and " (the API lists at most 300)" or ""
    )
    local close = {}
    for _, f in ipairs(show.files or {}) do
      if f.flag then
        close[#close + 1] = f
      end
    end
    if #close > 0 then
      lines[#lines + 1] = ("Look closely (%d):"):format(#close)
      for _, f in ipairs(close) do
        flagged[#flagged + 1] = #lines
        lines[#lines + 1] = ("  [%s] %s (%s)"):format(
          tostring(f.flag),
          tostring(f.path),
          tostring(f.status)
        )
      end
    end
    for _, f in ipairs(show.files or {}) do
      if not f.flag then
        lines[#lines + 1] = ("  %s (%s)"):format(tostring(f.path), tostring(f.status))
      end
    end
  end
  return lines, flagged
end

---The lines of the result of the release.
---@param doc table|nil The document of the step `release`.
---@param problem string|nil
---@return string[]
function M.result_lines(doc, problem)
  local lines = { "" }
  local release = doc and doc.release
  if release and release.recorded then
    lines[#lines + 1] = release.already and "Released already: on the list."
      or "Released: the commit is on the list of reviewed commits."
    if #(release.reruns or {}) == 0 then
      lines[#lines + 1] = "No failed run of this commit to re-run."
    end
    for _, r in ipairs(release.reruns or {}) do
      lines[#lines + 1] = ("  re-run %s %s (was %s)%s"):format(
        tostring(r.id),
        tostring(r.name),
        tostring(r.was),
        r.ok and "" or (": FAILED " .. tostring(r.problem))
      )
    end
  else
    lines[#lines + 1] = "Not released."
  end
  if problem then
    lines[#lines + 1] = "Problem: " .. problem
  end
  return lines
end

---@class Testing.Release.Opts
---@field root string The folder the steps run in (its repository comes first).
---@field repo? string owner/name; chosen when nil.
---@field sha? string The commit; chosen when nil.
---@field buf? integer The review buffer, once it is open.
---@field on_done? fun(state: string) "released", "declined", "cancelled", "failed", "no-ui" or "usage".

local NS = vim.api.nvim_create_namespace("testing_release")

---The scratch buffer of the assistant, shown in a split.
---@param name string
---@return integer buf
local function open_buffer(name)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "testing-release"
  pcall(vim.api.nvim_buf_set_name, buf, name)
  vim.cmd("botright split")
  vim.api.nvim_win_set_buf(0, buf)
  return buf
end

---@param buf integer
---@param lines string[]
---@param append boolean
local function put(buf, lines, append)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.bo[buf].modifiable = true
  if append then
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, lines)
  else
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  end
  vim.bo[buf].modifiable = false
end

---Step 4 and 5: the question, then the release.
---@param o Testing.Release.Opts `repo`, `sha` and `buf` are set here.
local function confirm(o)
  local done = o.on_done or function() end
  if not M.interactive() then
    notify().warn("testing release: nobody can answer here (no UI): nothing released")
    return done("no-ui")
  end
  -- "no" first: a picker whose Enter takes the first entry, or an answer given in a hurry, releases nothing
  vim.ui.select({ M.NO, M.YES }, {
    prompt = ("testing: release %s of %s?"):format(o.sha:sub(1, 12), o.repo),
  }, function(choice)
    if choice ~= M.YES then
      put(o.buf, { "", "Not released (your answer)." }, true)
      notify().info("testing release: nothing released")
      return done("declined")
    end
    put(o.buf, { "", "Releasing ..." }, true)
    M.step(o.root, { o.repo, o.sha, "--yes" }, function(doc, problem)
      put(o.buf, M.result_lines(doc, problem), true)
      if problem then
        notify().error("testing release: " .. problem)
        return done("failed")
      end
      local n = #((doc and doc.release and doc.release.reruns) or {})
      notify().info(
        ("testing release: %s of %s released, %d run(s) started again"):format(
          o.sha:sub(1, 12),
          o.repo,
          n
        )
      )
      done("released")
    end)
  end)
end

---Step 3: what changed, in the buffer; then the question.
---@param o Testing.Release.Opts `repo` and `sha` are set here.
local function show(o)
  M.step(o.root, { o.repo, o.sha, "--show" }, function(doc, problem)
    if problem or not doc or type(doc.show) ~= "table" then
      notify().error("testing release: " .. tostring(problem or "no answer"))
      return (o.on_done or function() end)("failed")
    end
    local sha = type(doc.sha) == "string" and doc.sha or tostring(o.sha)
    local buf = open_buffer(("testing://release/%s/%s"):format(o.repo, sha:sub(1, 12)))
    local lines, flagged = M.show_lines(o.repo, doc.show)
    put(buf, lines, false)
    for _, row in ipairs(flagged) do
      vim.api.nvim_buf_set_extmark(buf, NS, row, 0, { line_hl_group = M.HL_FLAG })
    end
    confirm({ root = o.root, repo = o.repo, sha = sha, buf = buf, on_done = o.on_done })
  end)
end

---Step 2: the commit, chosen when it is not given.
---@param o Testing.Release.Opts `repo` is set here.
local function with_commit(o)
  if o.sha then
    return show(o)
  end
  M.step(o.root, { o.repo, "--commits" }, function(doc, problem)
    local list = doc and doc.commits
    if problem or type(list) ~= "table" or #list == 0 then
      notify().error("testing release: " .. tostring(problem or ("no commits of " .. o.repo)))
      return (o.on_done or function() end)("failed")
    end
    vim.ui.select(list, {
      prompt = ("testing: which commit of %s?"):format(o.repo),
      format_item = M.commit_label,
    }, function(c)
      if not c then
        return (o.on_done or function() end)("cancelled")
      end
      o.sha = c.sha
      show(o)
    end)
  end)
end

---The assistants of `:Testing assistant`, in the order of the menu.
M.ASSISTANTS = {
  { name = "Release a commit for the self-hosted runner", start = "release" },
}

---`:Testing assistant`: choose an assistant and start it (for now only the release).
---@param root string
---@param on_done? fun(state: string)
function M.assistant(root, on_done)
  vim.ui.select(M.ASSISTANTS, {
    prompt = "testing: which assistant?",
    format_item = function(a)
      return a.name
    end,
  }, function(a)
    if not a then
      return (on_done or function() end)("cancelled")
    end
    M.run({ root = root, on_done = on_done })
  end)
end

---`:Testing release [<owner/repo>] [<sha>]`.
---@param o Testing.Release.Opts
function M.run(o)
  local rg = require("testing.ci.runner_guard")
  if o.repo and not rg.repo_key(o.repo) then
    notify().error("testing release: not a repository (owner/name): " .. tostring(o.repo))
    return (o.on_done or function() end)("usage")
  end
  if o.sha and not (o.sha:match("^%x+$") and #o.sha >= 7 and #o.sha <= 40) then
    notify().error("testing release: not a commit id: " .. tostring(o.sha))
    return (o.on_done or function() end)("usage")
  end
  if o.repo then
    return with_commit(o)
  end
  M.step(o.root, { "--repos" }, function(doc, problem)
    local list = doc and doc.repos
    if problem or type(list) ~= "table" or #list == 0 then
      notify().error(
        "testing release: "
          .. tostring(problem or "no repository here and none on the list of reviewed commits")
      )
      return (o.on_done or function() end)("failed")
    end
    vim.ui.select(list, {
      prompt = "testing: release a commit of which repository?",
      format_item = M.repo_label,
    }, function(r)
      if not r then
        return (o.on_done or function() end)("cancelled")
      end
      o.repo = r.name
      with_commit(o)
    end)
  end)
end

return M
