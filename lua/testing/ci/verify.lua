---@module 'testing.ci.verify'
---@brief `testing ci verify`: is this state already proven by a complete green `testing ci` run? Nothing is run.
---@description
--- ```
--- testing ci verify [--profile=<name>] [--json] [--allow-dirty] [--max-age=<7d>] [--root=<dir>] [--state-dir=<dir>]
--- ```
---
--- Reads `ci-<profile>.json` (the last complete run of the profile, `testing-ci/1`) from the project's state directory
--- and compares it with now: the tree (`HEAD^{tree}`, so a rebase or a reworded commit keeps the proof), the Neovim
--- version, the resolved pipeline (hash) and the version of every tool of the profile. The suite is asked last, through
--- `testing verify` on its stamp: that answer carries the trust levels (a local stamp in CI, a missing HMAC, ...).
--- The answer is one of the words of `testing verify`:
---
---   verified     same tree, same tools and pipeline, the suite stamp verifies; exit 0 and the sentinel
---                (the document of `testing ci --snapshot` is the proof of its tree: no stamp is asked)
---   changed      the tree is another one (or the suite's stamp says so): `rerun` names the steps that must run again
---                (a change that no spec can see leaves the suite out: `testing ci --reuse`)
---   rejected     Neovim, the pipeline, a tool version or the system differs, or a tool is missing
---   dirty        the working tree has uncommitted changes (`--allow-dirty` overrules, explicitly)
---   expired      the proof is older than `--max-age` (default 7 days)
---   untrusted, partial, invalid, no-stamp   as for `testing verify`; `no-stamp` also: no complete run of the profile
---   landed       `TESTING_LAND_PUSH` names an unexpired mark of `testing ci land` (`testing.ci.land_mark`): a push of
---                land (its check branch, main after the hosted CI was green, a deletion), which the hosted CI checks;
---                exit 0 without looking at the working tree, so the pre-push hook of the checkout land runs in lets
---                it through (not with `--json`). The variable without a mark is checked as usual
---
--- `--on=<target>` asks about a run in a container (`testing ci --on=linux|devcontainer`, `testing.ci.on`): its proof
--- is `ci-<profile>.<target>.json`, separate from the host's. The system, Neovim and the tools are those of the image:
--- what is compared instead is the id of the image now (the engine is asked; without it the answer is `rejected`), and
--- the document is the proof of its tree (the suite's stamp lives in the container's state, as for a snapshot run).
---
--- Exit 0 only for `verified`, 1 for any other answer, 2 a usage or pipeline error, 3 an internal failure.

local M = {}

M.EXIT_OK, M.EXIT_NOT_PROVEN, M.EXIT_USAGE, M.EXIT_INFRA = 0, 1, 2, 3

M.SCHEMA = "testing-ci-verify/1"

M.DEFAULT_MAX_AGE = "7d"

M.USAGE = table.concat({
  "usage: testing ci verify [--profile=<name>] [--json] [--allow-dirty] [--max-age=<7d>]",
  "                         [--on=<host|linux|darwin-like|devcontainer>] [--state-dir=<dir>] [--root=<dir>]",
  "  --profile=<name>  the profile whose last complete run is the proof (default: ci.default)",
  "  --json            print the document testing-ci-verify/1 instead of lines (no sentinel in it)",
  "  --allow-dirty     accept a working tree with uncommitted changes",
  "  --max-age=<d>     the oldest proof accepted: 7d, 12h, 30m, 90s (default 7d)",
  "  --on=<target>     the proof of a run in a container (testing ci --on=linux): ci-<profile>.<target>.json",
  "  --state-dir=<dir> where the document and the suite's stamp are (default: stdpath('state'))",
  "  --root=<dir>      the project root (default: the current directory)",
}, "\n")

---@class Testing.Ci.Verify.Args
---@field profile? string
---@field json boolean
---@field allow_dirty boolean
---@field max_age string
---@field state_dir? string
---@field root string
---@field help boolean
---@field on? string `--on=<target>`: the proof of a container run.

---How long the second question for a tool's version waits, after the first got no answer in time (ms).
M.VERSION_RETRY_MS = 60000

local VALUED = { profile = true, ["max-age"] = true, ["state-dir"] = true, root = true, on = true }

---@param argv string[] The arguments after `verify`.
---@return Testing.Ci.Verify.Args|nil args
---@return string|nil problem
function M.parse(argv)
  ---@type Testing.Ci.Verify.Args
  local args =
    { json = false, allow_dirty = false, max_age = M.DEFAULT_MAX_AGE, root = ".", help = false }
  local i = 1
  while i <= #argv do
    local a = argv[i]
    local key, value = a:match("^%-%-([%w%-]+)=(.*)$")
    key = key or a:match("^%-%-([%w%-]+)$")
    if a == "-h" or key == "help" then
      args.help = true
    elseif key == "json" and value == nil then
      args.json = true
    elseif key == "allow-dirty" and value == nil then
      args.allow_dirty = true
    elseif key and VALUED[key] then
      if value == nil then
        i = i + 1
        value = argv[i]
        if value ~= nil and value:sub(1, 1) == "-" then
          return nil, ("--%s needs a value (got the option %s)"):format(key, value)
        end
      end
      if value == nil or value == "" then
        return nil, ("--%s needs a value"):format(key)
      end
      args[key == "max-age" and "max_age" or key == "state-dir" and "state_dir" or key] = value
    else
      return nil, ("unknown argument %s"):format(a)
    end
    i = i + 1
  end
  local _, why = require("testing.stamp").parse_age(args.max_age)
  if why then
    return nil, "--max-age: " .. why
  end
  if args.on then
    local targets, bad = require("testing.ci.on").parse(args.on)
    if not targets or #targets ~= 1 then
      return nil, bad or "--on: one target"
    end
    args.on = targets[1] ~= "host" and targets[1] or nil
  end
  return args
end

---Ask `testing verify` about the suite's stamp, in this process; its document gives the answer.
---@param root string
---@param state_dir string|nil
---@param sv table The services of the outer run (only the sinks are replaced).
---@param opts? { allow_dirty?: boolean, max_age?: string }
---@return string status `verified`, `changed`, ... or `unknown` when no document came back.
---@return table|nil doc The `testing-verify/1` document.
function M.suite_status(root, state_dir, sv, opts)
  opts = opts or {}
  local argv = {
    "verify",
    root,
    "--stamp",
    require("testing.stamp").path(root, { state_dir = state_dir }),
    "--json",
  }
  if opts.allow_dirty then
    argv[#argv + 1] = "--allow-dirty"
  end
  if opts.max_age then
    vim.list_extend(argv, { "--max-age", opts.max_age })
  end
  local lines = {}
  local ok = pcall(
    require("testing.cli").main,
    argv,
    vim.tbl_extend("force", sv, {
      out = function(s)
        lines[#lines + 1] = s
      end,
      err = function() end,
    })
  )
  local okd, doc = pcall(vim.json.decode, table.concat(lines, "\n"))
  if not ok or not okd or type(doc) ~= "table" or type(doc.status) ~= "string" then
    return "unknown", nil
  end
  return doc.status, doc
end

---The seconds since an ISO-8601 UTC time (`2026-10-28T12:00:00Z`); nil when it is not a valid one. Negative for a
---time in the future. Plain UTC arithmetic: no time zone and no daylight saving time is involved.
---@param text any
---@return integer|nil
local function age_of(text)
  local y, mo, d, h, mi, s =
    tostring(text):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)Z$")
  if not y then
    return nil
  end
  y, mo, d, h, mi, s =
    tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(s)
  if mo < 1 or mo > 12 or d < 1 or d > 31 or h > 23 or mi > 59 or s > 60 or y < 1970 then
    return nil
  end
  -- days from civil (proleptic Gregorian), counted from 1970-01-01
  local yy = mo <= 2 and y - 1 or y
  local era = math.floor(yy / 400)
  local yoe = yy - era * 400
  local doy = math.floor((153 * (mo + (mo > 2 and -3 or 9)) + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  local days = era * 146097 + doe - 719468
  return os.time() - (days * 86400 + h * 3600 + mi * 60 + s)
end
M._age_of = age_of

---Why a document cannot be a proof at all (an incomplete or red run).
---@param doc any
---@return string|nil
local function unusable(doc)
  local ci = require("testing.ci")
  if type(doc) ~= "table" or doc.schema ~= ci.SCHEMA then
    return "not a testing-ci/1 document"
  end
  if doc.verdict ~= "green" then
    return ("the run was %s, not green"):format(tostring(doc.verdict))
  end
  if doc.partial == true or doc.head_moved == true or doc.tree_changed == true then
    return "the run was partial or the tree moved during it"
  end
  if doc.dirty ~= false then
    return "the run was on a working tree with uncommitted changes"
  end
  if type(doc.tree) ~= "string" or type(doc.steps) ~= "table" then
    return "the document names no tree or no steps"
  end
  return nil
end

---@param s string|nil
---@return string
local function short(s)
  return type(s) == "string" and s:sub(1, 8) or "?"
end

---The result: one status, the facts behind it.
---@class Testing.Ci.Verify.Result
---@field status string
---@field profile? string
---@field tree? string The tree now.
---@field proof_tree? string The tree of the proof.
---@field reasons string[]
---@field rerun string[] The steps that must run again.
---@field suite? string The suite stamp's answer.
---@field from_wsl? boolean The proof came from WSL2 (`ci commit --wsl`) and counts here.
---@field exit integer

---@param args Testing.Ci.Verify.Args
---@param sv table
---@return Testing.Ci.Verify.Result
local function check(args, sv)
  local ci = require("testing.ci")
  local schema = require("testing.ci.schema")
  local internal = ci.internal
  local root = vim.fs.normalize(vim.fn.fnamemodify(args.root, ":p")):gsub("/$", "")
  local state_dir = args.state_dir and vim.fn.fnamemodify(args.state_dir, ":p") or sv.state_dir
  ---@type Testing.Ci.Verify.Result
  local res = { status = "invalid", reasons = {}, rerun = {}, exit = M.EXIT_NOT_PROVEN }
  local function fail(status, exit, reason)
    res.status, res.exit = status, exit
    if reason then
      res.reasons[#res.reasons + 1] = reason
    end
    return res
  end

  if vim.fn.isdirectory(root) ~= 1 then
    return fail("usage", M.EXIT_USAGE, ("root %s is not a directory"):format(args.root))
  end
  local pipeline, problems = schema.load(root)
  if not pipeline then
    return fail("usage", M.EXIT_USAGE, table.concat(problems or {}, "; "))
  end
  local profile = args.profile or pipeline.default
  local names = pipeline.profiles[profile]
  if not names then
    return fail("usage", M.EXIT_USAGE, ("unknown profile %s"):format(profile))
  end
  res.profile = profile

  local path = require("testing.state").dir(root, { state_dir = state_dir })
    .. "/ci-"
    .. profile
    .. (args.on and ("." .. args.on) or "")
    .. ".json"
  local f = io.open(path, "rb")
  if not f then
    return fail(
      "no-stamp",
      M.EXIT_NOT_PROVEN,
      ("no complete run of profile %s is recorded (%s)"):format(profile, path)
    )
  end
  local text = f:read("*a")
  f:close()
  local okd, doc = pcall(vim.json.decode, text)
  local bad = okd and unusable(doc) or nil
  if not okd then
    bad = "the file is not JSON"
  end
  if bad then
    return fail("invalid", M.EXIT_NOT_PROVEN, bad)
  end
  res.proof_tree = doc.tree
  if args.on then
    return M._check_target(args, sv, root, pipeline, names, doc, res, fail)
  end

  -- every process of our own is started now and collected together: git facts, the tool versions
  local facts = internal.git_facts(root)
  local planned, _, why = internal.plan(pipeline, names, root)
  local started = planned and internal.start_versions(planned) or {}
  res.tree = facts.tree

  if not planned then
    res.status = "rejected"
    vim.list_extend(res.reasons, why or { "a tool of the profile is missing" })
    return res
  end
  if facts.tree == nil then
    return fail(
      "invalid",
      M.EXIT_NOT_PROVEN,
      "no git tree to compare (not a repository, no commit)"
    )
  end

  if facts.dirty == nil and not args.allow_dirty then
    return fail(
      "invalid",
      M.EXIT_NOT_PROVEN,
      "git status did not answer: the tree cannot be called clean"
    )
  end

  local rejected = {}
  -- a proof `ci commit --wsl` brought from WSL2 proves a profile without a Windows-specific step on Windows: its system,
  -- Neovim and tool versions are WSL2's, and the windows leg of the hosted CI checks what is Windows-specific (CI-06)
  local snapshot_run = require("testing.ci.snapshot_run")
  local from_wsl = snapshot_run.wsl_proof(doc) and snapshot_run.wsl_can_prove(pipeline, profile)
  res.from_wsl = from_wsl or nil
  if not from_wsl and doc.os ~= internal.this_os() then
    rejected[#rejected + 1] = ("system: proof on %s, now %s"):format(doc.os, internal.this_os())
  end
  if not from_wsl and doc.nvim ~= tostring(vim.version()) then
    rejected[#rejected + 1] = ("neovim: proof with %s, now %s"):format(
      tostring(doc.nvim),
      tostring(vim.version())
    )
  end
  local sha = vim.fn.sha256(require("lib.nvim.json.canonical").encode(pipeline.digest_input))
  if doc.pipeline_sha ~= sha then
    rejected[#rejected + 1] = "the pipeline (`ci` section) differs from the one that was proven"
  end
  local proven = {}
  for _, s in ipairs(doc.steps) do
    if type(s) == "table" and type(s.name) == "string" then
      proven[s.name] = s
    end
  end
  for _, p in ipairs(planned) do
    local name = p.step.name
    local s = proven[name]
    if not from_wsl and not p.skip and not p.step.inprocess then
      local was = s and s.tool_version
      local line = internal.collect(started[name])
      if line == nil and type(was) == "string" and started[name] ~= nil then
        -- a tool that started but did not answer in time (a busy machine, a scoop shim that is slow to resume its
        -- program) is not another tool: once more, longer, as `git rev-parse` after a run
        line = internal.collect(internal.start_versions({ p })[name], M.VERSION_RETRY_MS)
      end
      line = line and vim.trim(line:match("[^\r\n]+") or "") or nil
      if type(was) == "string" and line ~= was then
        rejected[#rejected + 1] = ("%s: proof with %s, now %s"):format(
          name,
          was,
          line or "no answer"
        )
      end
    end
  end
  if #rejected > 0 then
    res.status = "rejected"
    vim.list_extend(res.reasons, rejected)
    return res
  end

  if facts.dirty and not args.allow_dirty then
    if doc.snapshot == true and doc.tree == facts.tree then
      -- the commit itself is proven; what is not covered is whatever lies uncommitted (often another session's work)
      return fail(
        "dirty",
        M.EXIT_NOT_PROVEN,
        ("HEAD is proven by a snapshot run (tree %s); only the working tree has uncommitted changes, which no proof covers (--allow-dirty overrules)"):format(
          short(facts.tree)
        )
      )
    end
    return fail("dirty", M.EXIT_NOT_PROVEN, "git status is not empty (--allow-dirty overrules)")
  end
  local max_age = require("testing.stamp").parse_age(args.max_age) --[[@as integer]]
  local age = age_of(doc.time)
  if age == nil or age < -300 then
    return fail(
      "invalid",
      M.EXIT_NOT_PROVEN,
      "the document has no valid time (or one in the future)"
    )
  end
  if age > max_age then
    return fail(
      "expired",
      M.EXIT_NOT_PROVEN,
      ("the proof is %d s old, the limit is %s"):format(age, args.max_age)
    )
  end

  -- the suite last: it is the one answer that needs the spec keys, and it carries the trust levels
  local has_suite = false
  for _, p in ipairs(planned) do
    has_suite = has_suite or (p.step.inprocess == "run" and p.step.stamp == true)
  end
  local suite_ok = true
  -- the document of `testing ci --snapshot` is the proof of its tree: the suite ran on a snapshot, whose stamp names
  -- another root and cannot be checked from here (docs/CI.md). Not in CI: there a proof is the suite's stamp, written
  -- by CI itself on a trusted ref (`testing.stamp.verify`), and a local document says nothing about that.
  local snapshot_proof = doc.snapshot == true
    and doc.tree == facts.tree
    and not require("testing.affected").in_ci(sv.getenv)
  if has_suite and snapshot_proof then
    res.suite = "snapshot"
  elseif has_suite then
    res.suite = M.suite_status(root, state_dir, sv, {
      allow_dirty = args.allow_dirty or facts.dirty == true,
      max_age = args.max_age,
    })
    suite_ok = res.suite == "verified"
  end
  local same_tree = doc.tree == facts.tree
  if same_tree and suite_ok then
    res.status, res.exit = "verified", M.EXIT_OK
    return res
  end
  if not suite_ok then
    res.status = res.suite == "unknown" and "invalid" or res.suite --[[@as string]]
    res.reasons[#res.reasons + 1] = "the suite's stamp: " .. tostring(res.suite)
  else
    res.status = "changed"
  end
  if not same_tree then
    res.reasons[#res.reasons + 1] = ("tree %s, the proof is for %s"):format(
      short(facts.tree),
      short(doc.tree)
    )
  end
  for _, p in ipairs(planned) do
    local suite = p.step.inprocess == "run" and p.step.stamp == true
    if not p.skip and (not suite or not suite_ok) then
      res.rerun[#res.rerun + 1] = p.step.name
    end
  end
  return res
end

---The proof of a container run (`--on=<target>`): the tree, the pipeline, the image id, the age; nothing of this
---machine's tools (they are the image's).
---@param args Testing.Ci.Verify.Args
---@param sv table
---@param root string
---@param pipeline table
---@param names string[] The steps of the profile.
---@param doc table
---@param res Testing.Ci.Verify.Result
---@param fail fun(status: string, exit: integer, reason?: string): Testing.Ci.Verify.Result
---@return Testing.Ci.Verify.Result
function M._check_target(args, sv, root, pipeline, names, doc, res, fail)
  local target = args.on --[[@as string]]
  if doc.target ~= target then
    return fail(
      "invalid",
      M.EXIT_NOT_PROVEN,
      ("the document is of %s, not of %s"):format(tostring(doc.target), target)
    )
  end
  local facts = require("testing.ci").internal.git_facts(root)
  res.tree = facts.tree
  if facts.tree == nil then
    return fail(
      "invalid",
      M.EXIT_NOT_PROVEN,
      "no git tree to compare (not a repository, no commit)"
    )
  end
  local rejected = {}
  local sha = vim.fn.sha256(require("lib.nvim.json.canonical").encode(pipeline.digest_input))
  if doc.pipeline_sha ~= sha then
    rejected[#rejected + 1] = "the pipeline (`ci` section) differs from the one that was proven"
  end
  local copts = vim.deepcopy(sv.container or {})
  -- verify reads: a devcontainer image that is not built is no image of the proof, and nothing is built here
  local image, iwhy =
    require("testing.ci.on").image_of(target, root, pipeline, copts, { no_build = true })
  local id
  if image then
    copts.image = image
    id, iwhy = require("testing.container").digest(copts)
  end
  if not id then
    rejected[#rejected + 1] = ("the image of %s cannot be asked: %s"):format(target, tostring(iwhy))
  elseif id ~= doc.image then
    rejected[#rejected + 1] = ("image: proof in %s, now %s"):format(tostring(doc.image), id)
  end
  if #rejected > 0 then
    res.status = "rejected"
    vim.list_extend(res.reasons, rejected)
    return res
  end
  if facts.dirty ~= false and not args.allow_dirty then
    return fail("dirty", M.EXIT_NOT_PROVEN, "git status is not empty (--allow-dirty overrules)")
  end
  local max_age = require("testing.stamp").parse_age(args.max_age) --[[@as integer]]
  local age = age_of(doc.time)
  if age == nil or age < -300 then
    return fail(
      "invalid",
      M.EXIT_NOT_PROVEN,
      "the document has no valid time (or one in the future)"
    )
  end
  if age > max_age then
    return fail(
      "expired",
      M.EXIT_NOT_PROVEN,
      ("the proof is %d s old, the limit is %s"):format(age, args.max_age)
    )
  end
  if doc.tree == facts.tree then
    res.status, res.exit = "verified", M.EXIT_OK
    return res
  end
  res.status = "changed"
  res.reasons[#res.reasons + 1] = ("tree %s, the proof is for %s"):format(
    short(facts.tree),
    short(doc.tree)
  )
  vim.list_extend(res.rerun, names)
  return res
end

---@param res Testing.Ci.Verify.Result
---@return table
local function document(res)
  return {
    schema = M.SCHEMA,
    status = res.status,
    verified = res.status == "verified",
    profile = res.profile or vim.NIL,
    tree = res.tree or vim.NIL,
    proof_tree = res.proof_tree or vim.NIL,
    suite = res.suite or vim.NIL,
    reasons = res.reasons,
    rerun = res.rerun,
    exit = res.exit,
  }
end

---`testing ci verify ...`.
---@param argv string[] The arguments after `verify`.
---@param sv table `out`, `err`, `state_dir`.
---@return integer exit_code
function M.main(argv, sv)
  local args, problem = M.parse(argv)
  if not args then
    sv.err("testing ci verify: " .. tostring(problem))
    sv.err(M.USAGE)
    return M.EXIT_USAGE
  end
  if args.help then
    sv.out(M.USAGE)
    return M.EXIT_OK
  end
  -- a push of `testing ci land` (the check branch, main after green, a deletion): the hosted CI decides, never the
  -- working tree of the checkout land runs in (the pre-push hook asks verify first and stops there)
  -- the name as a literal: a computed name hides from the cache key what a spec loading this module reads.
  -- `testing ci` (the pipeline) drops the variable, so no spec of a run the hook starts sees it (`testing.ci`).
  -- Only with the mark land wrote for this push (`testing.ci.land_mark`; the guard before verify has matched it with
  -- the pushed refs): the variable alone is an ordinary push, checked as usual.
  local land_push = sv.land_push
  if land_push == nil then
    land_push = vim.uv.os_getenv("TESTING_LAND_PUSH")
  end
  if type(land_push) == "string" and land_push ~= "" and not args.json then
    local root = vim.fs.normalize(vim.fn.fnamemodify(args.root, ":p")):gsub("/$", "")
    local mark = (sv.read_mark or require("testing.ci.land_mark").read)(root, land_push)
    if mark then
      sv.out("ci verify: landed (a push of testing ci land with its mark: the hosted CI checks it)")
      sv.out(require("testing.ci").SENTINEL)
      return M.EXIT_OK
    end
    sv.err(
      "ci verify: TESTING_LAND_PUSH is set, but testing ci land left no mark for it here: checked as usual"
    )
  end
  local ok, res = pcall(check, args, sv)
  if not ok then
    sv.err("testing ci verify: " .. tostring(res))
    return M.EXIT_INFRA
  end
  if res.exit == M.EXIT_USAGE then
    for _, r in ipairs(res.reasons) do
      sv.err("testing ci verify: " .. r)
    end
    return M.EXIT_USAGE
  end
  if args.json then
    sv.out(require("lib.nvim.json.canonical").encode(document(res)))
    return res.exit
  end
  local head = ("ci verify: %s"):format(res.status)
  if res.profile then
    head = head .. (" (profile %s"):format(res.profile)
    if res.suite then
      head = head .. ", suite stamp " .. res.suite
    end
    if res.from_wsl then
      head = head .. ", proven in WSL2"
    end
    head = head .. ")"
  end
  sv.out(head)
  for _, r in ipairs(res.reasons) do
    sv.out("  " .. r)
  end
  if #res.rerun > 0 then
    sv.out(
      ("  run again: %s (testing ci --profile=%s --reuse)"):format(
        table.concat(res.rerun, ", "),
        res.profile
      )
    )
  end
  if res.exit == M.EXIT_OK then
    sv.out(require("testing.ci").SENTINEL)
  end
  return res.exit
end

return M
