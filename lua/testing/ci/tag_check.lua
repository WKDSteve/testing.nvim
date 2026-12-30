---@module 'testing.ci.tag_check'
---@brief `testing ci tag-check <repo>@<tag>`: was the commit of a tag green, locally and on GitHub?
---
--- The tag is resolved to its commit (an annotated tag to the commit it points at). Two answers are put side by
--- side: the local one, the verdict `testing ci commit` kept for that commit (a full run: a `--quick` verdict is no
--- proof and does not count), and the hosted one, the runs of the CI workflow on that exact commit per system
--- (`testing ci remote --sha`). It is the step "the commit of the tag was green on Linux and Windows" before tagging,
--- and the look back ("was v0.100.0 green?") afterwards.
---
--- `<repo>` is a directory, or the name of a checkout below `--repos-root` (default `$REPOS_DIR`).
---
--- Exit codes: 0 green locally and hosted, 1 red or missing (no kept local verdict, no or an unfinished hosted run, or
--- the hosted answer could not be had), 2 a usage error or an unknown tag.

local testing_paths = require("testing.paths")
local M = {}

M.EXIT_OK, M.EXIT_RED, M.EXIT_USAGE = 0, 1, 2

M.USAGE =
  "usage: testing ci tag-check <repo>@<tag> [--repos-root=<dir>] [--workflow=<name>] [--state-dir=<dir>]"

---Local verdicts of `testing ci commit` that say "nothing new is broken and the suite is not red": the rest
---(`known-red`, `regression`, `unclassified`) is red for a release.
M.GREEN =
  { clean = true, flaky = true, ["docs-only"] = true, empty = true, ["nothing-affected"] = true }

---Replaced by a spec.
M.deps = {
  ---@param dir string
  ---@param args string[]
  ---@return integer code, string stdout
  git = function(dir, args)
    local res =
      require("testing.start")(vim.list_extend({ "git", "-C", dir }, args), { text = true }):wait()
    return res.code, res.stdout or ""
  end,
}

---@param argv string[]
---@return table|nil args, string|nil problem
function M.parse(argv)
  local args = { help = false }
  for _, a in ipairs(argv) do
    local key, value = a:match("^%-%-([%w%-]+)=(.*)$")
    if a == "-h" or a == "--help" then
      args.help = true
    elseif key == "repos-root" or key == "workflow" or key == "state-dir" then
      if value == "" then
        return nil, ("--%s needs a value"):format(key)
      end
      args[key:gsub("%-", "_")] = value
    elseif a:sub(1, 1) == "-" then
      return nil, ("unknown argument %s"):format(a)
    elseif args.target then
      return nil, "one <repo>@<tag> only"
    else
      args.target = a
    end
  end
  if args.help then
    return args
  end
  if not args.target then
    return nil, "<repo>@<tag> is missing"
  end
  local repo, tag = args.target:match("^(.-)@(.+)$")
  if not repo or repo == "" then
    return nil, ("%s is not <repo>@<tag>"):format(args.target)
  end
  args.repo, args.tag = repo, tag
  return args
end

---The checkout of `repo`: a directory, else a name below the repos root.
---@param repo string
---@param repos_root? string
---@return string|nil dir
function M.locate(repo, repos_root)
  if vim.fn.isdirectory(repo) == 1 then
    return (testing_paths.root(repo):gsub("/$", ""))
  end
  local parent = repos_root or vim.uv.os_getenv("REPOS_DIR")
  if parent and parent ~= "" and not repo:find("[/\\]") then
    local dir = testing_paths.root(parent) .. "/" .. repo
    if vim.fn.isdirectory(dir) == 1 then
      return dir
    end
  end
  return nil
end

---The commit a tag names.
---@param dir string
---@param tag string
---@return string|nil sha, string|nil problem
function M.resolve_tag(dir, tag)
  -- the full ref: a branch of the same name must not stand in for the tag
  local code, out =
    M.deps.git(dir, { "rev-parse", "--verify", "--quiet", "refs/tags/" .. tag .. "^{commit}" })
  local sha = vim.trim(out):match("^(%x+)$")
  if code ~= 0 or not sha or #sha < 40 then
    return nil, ("the tag %s is not known in %s"):format(tag, dir)
  end
  return sha
end

---What `testing ci commit` kept for a commit: "green" (a full run with a verdict of `M.GREEN`), "red" (a full run
---that was not), or "none" (nothing kept, or only `--quick` results).
---@param dir string
---@param sha string
---@param state_dir? string
---@return { state: "green"|"red"|"none", verdict?: string }
function M.local_verdict(dir, sha, state_dir)
  local folder = require("testing.state").dir(dir, { state_dir = state_dir }) .. "/ci-commit"
  local found
  for name in testing_paths.dir(folder) do
    local kept = vim.startswith(name, sha .. "-") and vim.endswith(name, ".json")
    local fh = kept and io.open(folder .. "/" .. name, "rb")
    local text = fh and fh:read("a")
    if fh then
      fh:close()
    end
    local ok, doc = pcall(vim.json.decode, text or "")
    if
      ok
      and type(doc) == "table"
      and doc.sha == sha
      and not doc.quick
      and type(doc.verdict) == "string"
    then
      if M.GREEN[doc.verdict] then
        return { state = "green", verdict = doc.verdict }
      end
      found = found or { state = "red", verdict = doc.verdict }
    end
  end
  return found or { state = "none" }
end

---@param argv string[]
---@param sv { out: fun(s: string), err: fun(s: string), state_dir?: string }
---@return integer
function M.main(argv, sv)
  local args, problem = M.parse(argv)
  if not args then
    sv.err("testing ci tag-check: " .. tostring(problem))
    sv.err(M.USAGE)
    return M.EXIT_USAGE
  end
  if args.help then
    sv.out(M.USAGE)
    return M.EXIT_OK
  end
  local dir = M.locate(args.repo, args.repos_root)
  if not dir then
    sv.err(
      ("testing ci tag-check: %s is neither a directory nor a checkout below the repos root"):format(
        args.repo
      )
    )
    return M.EXIT_USAGE
  end
  local sha, why = M.resolve_tag(dir, args.tag)
  if not sha then
    sv.err("testing ci tag-check: " .. tostring(why))
    return M.EXIT_USAGE
  end
  local state_dir = args.state_dir or sv.state_dir or vim.fn.stdpath("state")

  local lv = M.local_verdict(dir, sha, state_dir)
  local remote = require("testing.ci.remote")
  local records = remote.collect({ { dir = dir, from_root = false } }, {
    workflow = args.workflow,
    state_dir = state_dir,
    sha = sha,
  })
  local rec = records[1]
  local hosted_green = rec ~= nil and rec.overall == "success"

  sv.out(("%s@%s -> %s"):format(vim.fs.basename(dir), args.tag, sha))
  if lv.state == "none" then
    sv.out(
      "local:  no kept full verdict (run: testing ci commit "
        .. sha:sub(1, 12)
        .. " --base=<parent>)"
    )
  else
    sv.out(("local:  %s (%s)"):format(lv.verdict, lv.state))
  end
  if rec then
    for _, line in ipairs(remote.render({ rec })) do
      if line ~= "" and not line:find("^fully green") then
        sv.out("hosted: " .. line)
      end
    end
  else
    sv.out("hosted: no answer")
  end
  local green = lv.state == "green" and hosted_green
  sv.out(green and "tag-check: GREEN" or "tag-check: NOT GREEN")
  return green and M.EXIT_OK or M.EXIT_RED
end

return M
