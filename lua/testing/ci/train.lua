---@module 'testing.ci.train'
-- @cache-env CLAUDE_CODE_SESSION_ID XDG_CONFIG_HOME HOME USERPROFILE
---@brief `testing ci train`: a list of commits that wait to land, with approvals that can be taken back.
---@description
--- Several sessions of one machine hand over their commits as a slip (`add`), others approve a commit (`approve`) or
--- take the approval back (`revoke`), `status` says what waits for what. Nothing here pushes, and nothing here changes
--- a branch: the list is `testing.ci.train_store`, landing is still `testing ci land`.
---
--- `approve` asks for the device key first: it signs a commit object that no branch gets to know, and the signature has
--- to be one of the device registry (as `testing ci land-branch` checks it). It is refused on the workstation.
---
--- The orchestrator, whose approval a landing of high risk needs, is named in a file of this machine
--- (`~/.config/testing/land-train.json`: `{ "orchestrator": "<session id>" }`), never in code. A session says itself who
--- it is, so all of this guards against a mistake, not against intent.

local store = require("testing.ci.train_store")
local testing_paths = require("testing.paths")

local M = {}

M.SCHEMA = "testing-land-train/1"
M.SESSION_ENV = "CLAUDE_CODE_SESSION_ID"

M.EXIT_OK = 0
M.EXIT_REFUSED = 1
M.EXIT_USAGE = 2
M.EXIT_INFRA = 3

---Longest slip that is read.
M.MAX_SLIP_BYTES = 16384

M.USAGE = table.concat({
  "usage: testing ci train add --slip=<file>|- [--root=<dir>] [--branch=main] [--remote=origin] [--author=<session>] [--by=<name>]",
  "       testing ci train approve <entry> [--by=<name>] [--root=<dir>]",
  "       testing ci train revoke <entry> [--reason=<text>] [--by=<name>]",
  "       testing ci train status [--repo=<name>] [--json]",
  "a list of commits that wait to land: nothing here pushes",
  "  add               put a commit on the list, from its hand-over slip (lines of `key: value`, `-` reads stdin)",
  "  approve           approve the commit of an entry; needs a device key of the registry",
  "  revoke            take every approval of an entry back; says when it comes too late",
  "  status            what waits, and for what",
  "  <entry>           its id, or 7 or more digits of its commit",
  "  --author=<session>  the session that made the commit (default: this one); its own approval counts at low risk only",
  "  --by=<name>       the name to show (default: the start of the session id)",
  "exit: 0 done, 1 refused or too late, 2 usage, 3 the list could not be read or written",
}, "\n")

---Replaced by a spec.
M.deps = {
  ---@param dir string
  ---@param args string[]
  ---@return integer code
  ---@return string stdout
  ---@return string stderr
  git = function(dir, args)
    return require("testing.ci.land_branch").deps.git(dir, args)
  end,
  ---@return string
  home = function()
    return store.home()
  end,
  ---@param name string
  ---@return string|nil
  getenv = function(name)
    return vim.uv.os_getenv(name)
  end,
  ---@return "workstation"|"default"|nil
  ---@return string|nil problem
  role = function()
    return require("testing.machine").role()
  end,
  ---@return string|nil
  stdin = function()
    return io.read("*a")
  end,
}

---@class Testing.Train.Args
---@field verb "add"|"approve"|"revoke"|"status"
---@field entry? string
---@field root string
---@field remote string
---@field branch string
---@field slip? string
---@field author? string
---@field by? string
---@field reason? string
---@field repo? string
---@field json boolean
---@field help boolean

---What each verb takes. A flag that belongs to another one is a mistake, and is said.
local FLAGS = {
  add = { slip = true, root = true, branch = true, remote = true, author = true, by = true },
  approve = { by = true, root = true },
  revoke = { reason = true, by = true },
  status = { repo = true },
}

---@param s string|nil
---@return string
local function trim(s)
  return vim.trim(s or "")
end

---A session id as Claude Code hands it out. The author is compared with it, so a name typed there would make the
---author's own approval count.
---@param s string
---@return boolean
local function is_session(s)
  return s == store.TERMINAL or (#s == 36 and s:match("^%x+%-%x+%-%x+%-%x+%-%x+$") ~= nil)
end

---@param argv string[]
---@return Testing.Train.Args|nil
---@return string|nil problem
function M.parse(argv)
  ---@type Testing.Train.Args
  local args = {
    verb = "status",
    root = ".",
    remote = "origin",
    branch = "main",
    json = false,
    help = false,
  }
  if argv[1] == "-h" or argv[1] == "--help" then
    args.help = true
    return args
  end
  local verb = argv[1]
  if not verb or not FLAGS[verb] then
    return nil, verb and ("no such command: %s"):format(verb) or "add, approve, revoke or status"
  end
  args.verb = verb
  local names = {}
  for i = 2, #argv do
    local a = argv[i]
    local key, value = a:match("^%-%-([%w%-]+)=(.+)$")
    if a == "-h" or a == "--help" then
      args.help = true
      return args
    elseif a == "--json" and verb == "status" then
      args.json = true
    elseif key and FLAGS[verb][key] then
      args[key] = value
    elseif a:sub(1, 1) == "-" then
      return nil, ("%s has no argument %s, or it lacks its =<value>"):format(verb, a)
    else
      names[#names + 1] = a
    end
  end
  if verb == "approve" or verb == "revoke" then
    if #names ~= 1 then
      return nil, ("%s: name one entry"):format(verb)
    end
    args.entry = names[1]
  elseif #names > 0 then
    return nil, ("%s: what is %s?"):format(verb, names[1])
  end
  if verb == "add" and not args.slip then
    return nil, "add: --slip=<file>, or --slip=- for stdin"
  end
  if args.author then
    args.author = args.author:lower()
    if not is_session(args.author) then
      return nil, ("--author: a session id ($%s of that session)"):format(M.SESSION_ENV)
    end
  end
  for name, max in pairs({ by = 60, reason = store.MAX_TEXT }) do
    local v = args[name]
    if v then
      if #v > max or v:find("%c") then
        return nil, ("--%s: one line of at most %d characters"):format(name, max)
      end
      local why = store.private(v)
      if why then
        return nil, ("--%s: %s does not belong in the list"):format(name, why)
      end
    end
  end
  if not require("testing.ci.snapshot").valid_rev(args.remote) then
    return nil, ("not a remote: %s"):format(args.remote)
  end
  return args
end

-- ------------------------------------------------------------------------------------------------ who, and when

---@return string
local function now()
  return os.date("!%Y-%m-%dT%H:%M:%SZ") --[[@as string]]
end

---Microseconds since the epoch: the arrival order of two slips of the same second.
---@return integer
local function now_order()
  local sec, usec = vim.uv.gettimeofday()
  return sec * 1000000 + usec
end

---The session that runs this command.
---@return string
local function session()
  local id = trim(M.deps.getenv(M.SESSION_ENV)):lower()
  return id ~= "" and id or store.TERMINAL
end

---@param args Testing.Train.Args
---@return string
local function name_of(args)
  if args.by then
    return args.by
  end
  local id = session()
  return id == store.TERMINAL and id or ("session " .. id:sub(1, 8))
end

---Where this machine names its orchestrator.
---@return string|nil
function M.config_path()
  local xdg = trim(M.deps.getenv("XDG_CONFIG_HOME"))
  if xdg ~= "" then
    return testing_paths.norm(xdg .. "/testing/land-train.json")
  end
  local home = trim(M.deps.getenv("HOME"))
  if home == "" then
    home = trim(M.deps.getenv("USERPROFILE"))
  end
  return home ~= "" and testing_paths.norm(home .. "/.config/testing/land-train.json") or nil
end

---The session named as the orchestrator.
---@return string|nil session
---@return string|nil problem Why the file that is there names none.
function M.orchestrator()
  local path = M.config_path()
  if not path or not vim.uv.fs_stat(path) then
    return nil
  end
  local text = require("lib.nvim.fs.read")(path)
  local ok, doc = pcall(vim.json.decode, text or "")
  if not ok or type(doc) ~= "table" then
    return nil, "land-train.json is no JSON object"
  end
  local id = type(doc.orchestrator) == "string" and trim(doc.orchestrator):lower() or ""
  -- `terminal` is whoever has no id, so it can be nobody in particular
  if id == store.TERMINAL or not is_session(id) then
    return nil, "land-train.json: orchestrator is not a session id"
  end
  return id
end

---Can this machine sign as one of the registered devices? Tried with a commit object that no branch, and no log, ever
---shows.
---@param dir string A repository.
---@return string|nil problem Nil: it can.
function M.no_key(dir)
  local rg = require("testing.ci.runner_guard")
  local signers, note = rg.signers_path(nil, rg.root(nil))
  if not signers then
    return ("no device registry to check a signature against%s; set %s"):format(
      note and (" (" .. note .. ")") or "",
      rg.ENV_SIGNERS
    )
  end
  local git = M.deps.git
  local cfg = { "-c", "gpg.ssh.allowedSignersFile=" .. signers }
  local c, out, e = git(
    dir,
    vim.list_extend(vim.list_slice(cfg), { "commit-tree", "-S", "-m", "land-train", "HEAD^{tree}" })
  )
  local sha = trim(out)
  if c ~= 0 or not sha:match("^%x+$") then
    return "this machine cannot sign: " .. trim(e)
  end
  local bad = require("testing.ci.land_branch").unsigned(git, dir, sha, 1, cfg)
  return bad and ("the signature of this machine is not one of the registry:\n" .. bad) or nil
end

-- ------------------------------------------------------------------------------------------------ the verbs

---@param args Testing.Train.Args
---@return string|nil root
local function top_of(args)
  local c, top = M.deps.git(testing_paths.root(args.root), { "rev-parse", "--show-toplevel" })
  return c == 0 and trim(top) ~= "" and testing_paths.norm(trim(top)) or nil
end

---@param path string
---@return string|nil text
---@return string|nil problem
local function slip_text(path)
  local text
  if path == "-" then
    text = M.deps.stdin()
  else
    text = require("lib.nvim.fs.read")(testing_paths.root(path))
  end
  if not text or trim(text) == "" then
    return nil, "the slip is empty or cannot be read"
  end
  if #text > M.MAX_SLIP_BYTES then
    return nil, ("the slip is longer than %d bytes"):format(M.MAX_SLIP_BYTES)
  end
  return text
end

---@param args Testing.Train.Args
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer
local function add(args, sv)
  local git = M.deps.git
  local text, problem = slip_text(args.slip)
  if not text then
    sv.err("train add: " .. tostring(problem))
    return M.EXIT_USAGE
  end
  local slip
  slip, problem = store.parse_slip(text)
  if not slip then
    sv.err("train add: " .. tostring(problem))
    return M.EXIT_USAGE
  end
  local root = top_of(args)
  if not root then
    sv.err(("train add: %s is no git checkout"):format(args.root))
    return M.EXIT_USAGE
  end
  if git(root, { "check-ref-format", "refs/heads/" .. args.branch }) ~= 0 then
    sv.err(("train add: not a branch name: %s"):format(args.branch))
    return M.EXIT_USAGE
  end
  local lane, repo = require("testing.ci.land_queue").lane_name(root, args.remote, args.branch, git)
  if repo:lower() ~= slip.repo:lower() then
    sv.err(
      ("train add: the slip is for %s, this is a checkout of %s (--root=<dir>)"):format(
        slip.repo,
        repo
      )
    )
    return M.EXIT_REFUSED
  end
  if git(root, { "cat-file", "-e", slip.commit .. "^{commit}" }) ~= 0 then
    sv.err(("train add: %s is no commit here"):format(slip.commit:sub(1, 12)))
    return M.EXIT_REFUSED
  end
  local onto = ("refs/remotes/%s/%s"):format(args.remote, args.branch)
  if git(root, { "merge-base", "--is-ancestor", slip.commit, onto }) == 0 then
    sv.err(
      ("train add: %s is on %s/%s already"):format(slip.commit:sub(1, 12), args.remote, args.branch)
    )
    return M.EXIT_REFUSED
  end
  if not slip.base then
    local c, base = git(root, { "merge-base", slip.commit, onto })
    if c ~= 0 or trim(base) == "" then
      sv.err(
        ("train add: no common commit with %s/%s; name the base in the slip"):format(
          args.remote,
          args.branch
        )
      )
      return M.EXIT_REFUSED
    end
    slip.base = trim(base):lower()
  end
  if
    slip.base == slip.commit
    or git(root, { "merge-base", "--is-ancestor", slip.base, slip.commit }) ~= 0
  then
    sv.err(
      ("train add: the base %s is no commit below %s"):format(
        slip.base:sub(1, 12),
        slip.commit:sub(1, 12)
      )
    )
    return M.EXIT_REFUSED
  end
  slip.v = store.V
  -- one name for one repository, however the slip spells it: the id, the folder and the risk hang on it
  slip.repo = repo
  slip.lane = (lane:gsub("^land%-", ""))
  slip.id = store.id(slip)
  slip.branch = args.branch
  slip.author = args.author or session()
  slip.added = { at = now(), by = name_of(args), order = now_order() }
  -- an entry of high risk that was added without --author has the orchestrator as its author when the orchestrator
  -- added it, and never lands: the orchestrator naming the session that made it corrects that, and nothing else of
  -- an entry
  local orchestrator = M.orchestrator()
  local function corrects(old)
    local mistake = args.author ~= nil
      and orchestrator ~= nil
      and session() == orchestrator
      and old.author == orchestrator
      and slip.author ~= orchestrator
      and old.risk == "high"
      and slip.risk == "high"
      and old.commit == slip.commit
    return mistake and vim.tbl_extend("force", old, { author = slip.author }) or nil
  end
  local ok, err = store.add(store.dir(M.deps.home(), slip.repo, slip.lane), slip, corrects)
  if not ok then
    sv.err("train add: " .. tostring(err))
    return M.EXIT_REFUSED
  end
  sv.out(("train: %s is on the list, risk %s"):format(slip.id, slip.risk))
  -- (a corrected entry keeps its approvals: what is there is read, not assumed to be none)
  local entry = store.load(store.dir(M.deps.home(), slip.repo, slip.lane), slip.id)
    or { dir = "", slip = slip, marks = {} }
  local missing = store.missing(entry, (M.orchestrator()))
  sv.out(missing and ("  it lacks: " .. missing) or "  nothing is missing")
  return M.EXIT_OK
end

---@param args Testing.Train.Args
---@param kind "approve"|"revoke"
---@param entry Testing.Train.Entry
---@return Testing.Train.Mark
local function mark_of(args, kind, entry)
  local theirs
  if kind == "revoke" then
    local orchestrator, problem = M.orchestrator()
    -- not said when the configuration cannot be read: the revocation then holds like the orchestrator's
    if not problem then
      theirs = orchestrator ~= nil and session() == orchestrator
    end
  end
  return {
    kind = kind,
    orchestrator = theirs,
    commit = entry.slip.commit,
    by = name_of(args),
    session = session(),
    at = now(),
    reason = args.reason,
  }
end

---@param args Testing.Train.Args
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer
local function approve(args, sv)
  local role, rproblem = M.deps.role()
  if role ~= "default" then
    sv.err("train approve: " .. (rproblem or "not on the workstation"))
    return M.EXIT_REFUSED
  end
  local seen, nothing = store.find(M.deps.home(), args.entry)
  if not seen then
    sv.err("train approve: " .. tostring(nothing))
    return M.EXIT_REFUSED
  end
  local orchestrator, oproblem = M.orchestrator()
  local state = store.state(seen, { orchestrator = orchestrator })
  if state == "landed" or state == "red" or state == "conflict" then
    sv.err(("train approve: %s is %s; a new commit is a new entry"):format(seen.slip.id, state))
    return M.EXIT_REFUSED
  end
  local root = top_of(args)
  if not root then
    sv.err(("train approve: %s is no git checkout"):format(args.root))
    return M.EXIT_USAGE
  end
  local no = M.no_key(root)
  if no then
    sv.err("train approve: " .. no)
    return M.EXIT_REFUSED
  end
  local entry, problem = store.mark(seen.dir, seen.slip.id, mark_of(args, "approve", seen), seen)
  if not entry then
    sv.err("train approve: " .. tostring(problem))
    -- a revocation that came in between is a refusal, not a fault of this machine
    return tostring(problem):find("revoked meanwhile", 1, true) and M.EXIT_REFUSED or M.EXIT_INFRA
  end
  local _, holds = store.standing(entry, orchestrator)
  if holds then
    sv.err(
      ("train approve: the approval is noted, but %s stays revoked: only an approval of the orchestrator lifts the revocation by %s"):format(
        entry.slip.id,
        holds.by
      )
    )
    return M.EXIT_REFUSED
  end
  local missing = store.missing(entry, orchestrator)
  sv.out(
    ("train: %s approved for %s%s"):format(
      entry.slip.id,
      entry.slip.commit,
      missing and (", it still lacks: " .. missing) or ", nothing is missing"
    )
  )
  local _, lifted = store.standing(seen, orchestrator)
  if lifted then
    sv.out(
      ("  this lifts the revocation by %s, %s%s"):format(
        lifted.by,
        lifted.at,
        lifted.reason and (": " .. lifted.reason) or ""
      )
    )
  end
  if oproblem then
    sv.out("  " .. oproblem)
  end
  return M.EXIT_OK
end

---@param args Testing.Train.Args
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer
local function revoke(args, sv)
  local found, nothing = store.find(M.deps.home(), args.entry)
  if not found then
    sv.err("train revoke: " .. tostring(nothing))
    return M.EXIT_REFUSED
  end
  -- the answer is read back under the lock of the write: a push that is noted there before it began is seen
  local entry, problem = store.mark(found.dir, found.slip.id, mark_of(args, "revoke", found), found)
  if not entry then
    sv.err("train revoke: " .. tostring(problem))
    return M.EXIT_INFRA
  end
  local id = entry.slip.id
  if entry.run and entry.run.state == "landed" then
    sv.err(("train revoke: too late, %s has landed"):format(id))
    return M.EXIT_REFUSED
  end
  if entry.run and entry.run.state == "pushing" and store.is_live(entry) then
    sv.err(
      ("train revoke: too late, the push of %s runs; if it is refused, it is not tried again"):format(
        id
      )
    )
    return M.EXIT_REFUSED
  end
  if entry.broken then
    sv.err(
      ("train revoke: %s is revoked, but %s: whether its push runs is not known"):format(
        id,
        entry.broken
      )
    )
    return M.EXIT_INFRA
  end
  sv.out(("train: %s is revoked, it does not land"):format(id))
  return M.EXIT_OK
end

---The list as a document.
---@param entries Testing.Train.Entry[]
---@param problems string[]
---@param orchestrator string|nil
---@return table
function M.document(entries, problems, orchestrator)
  local doc = {
    schema = M.SCHEMA,
    generated = now(),
    orchestrator_named = orchestrator ~= nil,
    entries = {},
    problems = problems,
  }
  for _, e in ipairs(entries) do
    local s = e.slip
    local state, reason = store.state(e, { orchestrator = orchestrator })
    local approvals = {}
    for _, m in ipairs((store.standing(e, orchestrator))) do
      approvals[#approvals + 1] =
        { by = m.by, at = m.at, orchestrator = orchestrator ~= nil and m.session == orchestrator }
    end
    doc.entries[#doc.entries + 1] = {
      id = s.id,
      repo = s.repo,
      branch = s.branch,
      commit = s.commit,
      base = s.base,
      risk = s.risk,
      needs = s.needs,
      added = { at = s.added.at, by = s.added.by },
      task = s.task,
      tested = s.tested,
      not_tested = s.not_tested,
      reviewed = s.reviewed,
      note = s.note,
      machine = s.machine,
      agent = s.agent,
      model = s.model,
      state = state,
      reason = reason,
      approvals = approvals,
      landed_as = e.run and e.run.landed_as or nil,
    }
  end
  return doc
end

---@param args Testing.Train.Args
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer
local function status(args, sv)
  local all, problems = store.all(M.deps.home())
  local entries = vim.tbl_filter(function(e)
    return not args.repo or e.slip.repo:lower() == args.repo:lower()
  end, all)
  local orchestrator, oproblem = M.orchestrator()
  if oproblem then
    problems[#problems + 1] = oproblem
  end
  local doc = M.document(entries, problems, orchestrator)
  local code = #problems > 0 and M.EXIT_INFRA or M.EXIT_OK
  if args.json then
    sv.out(vim.json.encode(doc))
    return code
  end
  sv.out(("train: %d on the list; this session is %s"):format(#doc.entries, session()))
  for _, e in ipairs(doc.entries) do
    sv.out(
      ("  %-9s %s  onto %s, risk %s, by %s%s"):format(
        e.state,
        e.id,
        e.branch,
        e.risk,
        e.added.by,
        e.reason and (e.state == "waiting" and ", it lacks: " or ": ") .. e.reason or ""
      )
    )
    for _, a in ipairs(e.approvals) do
      sv.out(("            approved by %s, %s"):format(a.by, a.at))
    end
    for _, n in ipairs(e.needs) do
      sv.out(("            needs %s@%s"):format(n.repo, n.sha:sub(1, 12)))
    end
  end
  for _, p in ipairs(problems) do
    sv.err("train: " .. p)
  end
  return code
end

local VERBS = { add = add, approve = approve, revoke = revoke, status = status }

---`testing ci train ...`
---@param argv string[]
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer
function M.main(argv, sv)
  local args, problem = M.parse(argv)
  if not args then
    sv.err("testing ci train: " .. tostring(problem))
    sv.err(M.USAGE)
    return M.EXIT_USAGE
  end
  if args.help then
    sv.out(M.USAGE)
    return M.EXIT_OK
  end
  return VERBS[args.verb](args, sv)
end

return M
