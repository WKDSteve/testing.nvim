---@module 'testing.export.mirror'
-- @cache-allow env
-- (the whole environment is handed to git, less the variables that point it at another repository; nothing here
-- decides by one)
---@brief `testing export --mirror=<clone>`: the export folder of this machine in a mirror repository, committed and pushed.
---@description
--- ```
--- testing export --mirror=<clone> [--machine=<name>] [<what `testing export --out` takes, but --out>]
--- ```
---
--- The mirror is a git repository of its own that a reader without a hub (testing mobile) fetches: one folder per
--- machine, each an export folder as `testing export --out` writes it (`testing.export.folder`, the same documents, data
--- classes, leak check and workstation rule).
---
---   <clone>/laptop/testing-export.json, fleet.json, repos/..., findings/..., links.json
---   <clone>/desk/...
---
--- The name of the folder is chosen, never derived: `--machine=<name>`, else `testing.exportMachine` in the clone's own
--- git configuration (it stays on this machine, no commit carries it). Without one nothing is written. A name that is the
--- host name, or holds it, is refused: it would end in a repository.
---
--- What this command commits is the manifest, the files it lists, and the removal of those it no longer lists, all below
--- its own folder. Nothing else can go out: a clone with other uncommitted changes is refused before anything is
--- written, and so is a push when an unpushed commit touches a path outside the folder.
---
--- Not every repository is a mirror: the clone is refused unless its commits hold nothing but folders of machines (each
--- with a manifest) and a few files such as a README. A mistyped path never puts the export into a code repository,
--- which may be public. A mirror that is public itself is pushed to, with a warning before anything is written: `gh` is
--- asked, without a prompt; when it cannot say (no `gh`, no login, not on GitHub), a note says that nobody checked.
---
--- Two machines push to the same branch, each to its own folder: the commit is rebased on what the remote has, and a
--- push that lost the race starts again (`M.ATTEMPTS`). A rebase with a conflict means two machines use one name: it
--- is taken back, and nothing is pushed. Never a force push. A commit that could not be pushed stays, the next run
--- sends it.
---
--- Exit codes: 0 written and pushed (also: nothing new), 2 usage, no name or the clone refused (nothing written),
--- 3 not built, not committed or not pushed.

local M = {}

M.EXIT_OK, M.EXIT_USAGE, M.EXIT_INFRA = 0, 2, 3

---The key in the clone's git configuration that names this machine.
M.CONFIG_KEY = "testing.exportMachine"

---How often a push that lost against another machine is tried.
M.ATTEMPTS = 5

---Longest time of one git call. The network ones (fetch, push) are among them.
M.GIT_TIMEOUT_MS = 120000

---Longest time `gh` may take to say whether the mirror is public.
M.GH_TIMEOUT_MS = 15000

---How long a second mirror run of the same clone waits, and when a lock is a crashed run's: longer than a run that uses
---all its attempts.
M.LOCK_TIMEOUT_MS = 60000
M.LOCK_STALE_MS = 3600000

M.USAGE = table.concat({
  "usage: testing export --mirror=<clone> [--machine=<name>] [<repo>...] [--repos-root=<dir>] [--remote] [...]",
  "  --mirror=<clone>    a clone of the mirror repository: writes <clone>/<name>/, commits and pushes it",
  "  --machine=<name>    the neutral name of this machine (a-z, 0-9, -), never its host name; default:",
  "                      git -C <clone> config testing.exportMachine <name>",
  "  the other options are those of `testing export --out <dir>`",
  "  exit: 0 written and pushed (or nothing new), 2 usage or the clone refused, 3 not built or not pushed",
}, "\n")

---Names Windows cannot use for a folder.
local RESERVED = { con = true, prn = true, aux = true, nul = true }

---Files a mirror may have beside the folders of the machines.
---@param name string
---@return boolean
local function plain_file(name)
  return name == ".gitattributes"
    or name == ".gitignore"
    or name:match("^README[%w%.]*$") ~= nil
    or name:match("^LICENSE[%w%.]*$") ~= nil
end

---Replaced by the specs.
M.deps = {
  ---@return string
  hostname = function()
    return vim.uv.os_gethostname()
  end,
  ---@param argv string[]
  ---@param opts table
  ---@return { code: integer, stdout: string?, stderr: string? }
  system = function(argv, opts)
    local okr, proc = pcall(require("testing.start"), argv, opts)
    if not okr or not proc then
      return { code = 127, stdout = "", stderr = tostring(proc) }
    end
    return proc:wait()
  end,
}

---Is `name` a neutral machine name? The same pattern says which folders of a mirror belong to machines.
---@param name any
---@param host? string The host name it must not give away.
---@return boolean ok
---@return string|nil why
function M.check_name(name, host)
  if type(name) ~= "string" or not name:match("^[a-z0-9][a-z0-9%-]*$") or #name > 32 then
    return false, "a machine name is a-z, 0-9 and -, at most 32 characters, no - in front"
  end
  if RESERVED[name] or name:match("^com%d$") or name:match("^lpt%d$") then
    return false, ("%s is a device name of Windows, no folder can have it"):format(name)
  end
  local short = (host or ""):lower():match("^[^%.]*") or ""
  if name == short or (#short >= 4 and name:find(short, 1, true)) then
    return false, "the machine name must not be or hold the host name: it ends in a repository"
  end
  return true
end

---@class Testing.Export.Mirror.Git
---@field run fun(args: string[], stdin?: string): boolean, string, string, integer ok, stdout, the last words, exit code
---@field line fun(args: string[]): string|nil The first line of the answer, nil when git failed or said nothing.

---@param dir string
---@return Testing.Export.Mirror.Git
local function git_of(dir)
  local env = {}
  local place = require("testing.git_env").PLACE -- a run started by a hook has them
  for name, value in pairs(vim.fn.environ()) do
    if not place[name:upper()] then
      env[name] = value
    end
  end
  env.GIT_TERMINAL_PROMPT = "0" -- nobody is there to answer
  env.GIT_EDITOR = "true"
  env.LC_ALL = "C"
  local git = {}
  function git.run(args, stdin)
    local argv = vim.list_extend({ "git", "-C", dir }, args)
    local res = M.deps.system(
      argv,
      { stdin = stdin, env = env, clear_env = true, timeout = M.GIT_TIMEOUT_MS }
    )
    local said = vim.trim(res.stderr or "")
    if said == "" then
      said = res.code == 124 and "timed out" or ("exit " .. tostring(res.code))
    end
    -- a remote's address may carry a token
    said = require("testing.export").redact_secrets(said)
    return res.code == 0, res.stdout or "", said:gsub("%s*\n%s*", "; "), res.code
  end
  function git.line(args)
    local ok, out = git.run(args)
    local first = ok and out:match("^[^\r\n]+") or nil
    return first
  end
  return git
end

---Why the commit `rev` is no state of a mirror repository, or nil.
---@param git Testing.Export.Mirror.Git
---@param rev string
---@return string|nil problem
local function not_a_mirror(git, rev)
  local ok, out, err = git.run({ "ls-tree", "-z", "--full-tree", rev })
  if not ok then
    return "git ls-tree: " .. err
  end
  local manifest = require("testing.export").MANIFEST
  for _, entry in ipairs(vim.split(out, "\0", { plain = true, trimempty = true })) do
    local mode, kind, name = entry:match("^(%d+) (%a+) %x+\t(.*)$")
    if kind == "tree" then
      local folder = M.check_name(name)
        and git.run({ "cat-file", "-e", ("%s:%s/%s"):format(rev, name, manifest) })
      if not folder then
        return ("its folder %s is no export of a machine"):format(name)
      end
    elseif kind ~= "blob" or mode == "120000" or not plain_file(name) then
      return ("it holds %s"):format(tostring(name))
    end
  end
  return nil
end

---The `<owner>/<repo>` of a GitHub address, nil for any other.
---@param url string
---@return string|nil slug
function M.github_slug(url)
  local rest = url:match("^https?://github%.com/(.+)$")
    or url:match("^https?://[^/@]*@github%.com/(.+)$")
    or url:match("^ssh://git@github%.com/(.+)$")
    or url:match("^git@github%.com:(.+)$")
  local owner, repo = (rest or ""):match("^([%w][%w%-]*)/([%w%._%-]+)/?$")
  if not owner then
    return nil
  end
  return owner .. "/" .. (repo:gsub("%.git$", ""))
end

---What the user is told about who can read the mirror; nil when it is not public.
---@param git Testing.Export.Mirror.Git
---@param remote string
---@return string|nil
local function readers(git, remote)
  local function unknown(why)
    return ("note: whether the mirror repository is public could not be checked (%s): it should be private"):format(
      why
    )
  end
  -- the address a push goes to, which may differ from the one of a fetch
  local slug = M.github_slug(git.line({ "remote", "get-url", "--push", remote }) or "")
  if not slug then
    return unknown("no address on github.com")
  end
  local res = M.deps.system(
    { "gh", "repo", "view", slug, "--json", "visibility", "--jq", ".visibility" },
    { env = { GH_PROMPT_DISABLED = "1" }, timeout = M.GH_TIMEOUT_MS }
  )
  local said = res.code == 0 and vim.trim(res.stdout or ""):upper() or ""
  if said == "PUBLIC" then
    return ("WARNING: the mirror repository %s is PUBLIC: everybody can read what this command pushes there"):format(
      slug
    )
  elseif said == "PRIVATE" or said == "INTERNAL" then
    return nil
  end
  return unknown(res.code == 127 and "no gh" or "gh gave no answer")
end

---The paths of `list` (NUL separated) that lie outside the folder `machine`.
---@param list string
---@param machine string
---@return string[]
local function outside(list, machine)
  local out = {}
  for _, path in ipairs(vim.split(list, "\0", { plain = true, trimempty = true })) do
    if path:sub(1, #machine + 1) ~= machine .. "/" then
      out[#out + 1] = path
    end
  end
  return out
end

---Keep the bytes of the folder: the manifest carries their sums, and a clone with `core.autocrlf` would write CRLF at
---the next checkout. Written to the clone's own attributes, which no commit carries.
---@param path string The clone's `info/attributes`.
---@param machine string
---@return string|nil problem
local function keep_bytes(path, machine)
  local want = ("/%s/** -text"):format(machine)
  local f = io.open(path, "rb")
  local text = f and f:read("*a") or ""
  if f then
    f:close()
  end
  for line in vim.gsplit(text, "\r?\n") do
    if line == want then
      return nil
    end
  end
  pcall(vim.fn.mkdir, vim.fs.dirname(path), "p")
  local w, err = io.open(path, "ab")
  if not w then
    return ("%s: %s"):format(path, tostring(err))
  end
  -- a full disk may show at the write or only when the buffer goes out at the close
  local written, werr = w:write((text ~= "" and text:sub(-1) ~= "\n") and "\n" or "", want, "\n")
  local closed, cerr = w:close()
  if not written or not closed then
    return ("%s: %s"):format(path, tostring(werr or cerr))
  end
  return nil
end

---@class Testing.Export.Mirror.Place
---@field dir string The root of the clone.
---@field machine string
---@field remote string
---@field ref string The branch on the remote (`refs/heads/...`).
---@field gitdir string
---@field attributes string Its `info/attributes`.

---Everything that can be refused before a byte is written.
---@param clone string
---@param machine? string `--machine`.
---@return Testing.Export.Mirror.Place|nil place
---@return string problem
---@return Testing.Export.Mirror.Git git
local function inspect(clone, machine)
  local dir = (
    vim.fs
      .normalize(vim.fn.fnamemodify(clone, ":p"), { expand_env = false })
      :gsub("([^:/])/+$", "%1")
  )
  local git = git_of(dir)
  if vim.fn.isdirectory(dir) ~= 1 then
    return nil, ("%s is not a directory"):format(clone), git
  end
  -- one call for four answers (the empty prefix of the root is an empty line)
  local okp, answers = git.run({
    "rev-parse",
    "--is-inside-work-tree",
    "--absolute-git-dir",
    "--git-path",
    "info/attributes",
    "--show-prefix",
  })
  local at = vim.split(answers, "\r?\n")
  if not okp or at[1] ~= "true" then
    return nil, ("%s is no clone (git finds no work tree)"):format(clone), git
  end
  if (at[4] or "") ~= "" then
    return nil, ("%s is a folder inside a repository, not the root of a clone"):format(clone), git
  end
  local attributes = at[3]
  if not attributes:match("^/") and not attributes:match("^%a:[/\\]") then
    attributes = dir .. "/" .. attributes
  end
  local name = machine or git.line({ "config", "--local", "--get", M.CONFIG_KEY })
  if not name then
    return nil,
      ("no name for this machine: git -C %s config %s <name> (or --machine=<name>); nothing is written without one"):format(
        clone,
        M.CONFIG_KEY
      ),
      git
  end
  local okn, why = M.check_name(name, M.deps.hostname())
  if not okn then
    return nil, tostring(why), git
  end
  local branch = git.line({ "symbolic-ref", "--short", "-q", "HEAD" })
  if not branch then
    return nil, ("%s is on no branch (a detached HEAD, or a rebase under way)"):format(clone), git
  end
  local _, listed = git.run({ "config", "-z", "--get-regexp", "^(branch|remote)\\." })
  local config = {}
  for _, entry in ipairs(vim.split(listed, "\0", { plain = true, trimempty = true })) do
    local key, value = entry:match("^([^\n]*)\n(.*)$")
    if key then
      config[key] = value
    end
  end
  local remote = config[("branch.%s.remote"):format(branch)] or "origin"
  local ref = config[("branch.%s.merge"):format(branch)] or ("refs/heads/" .. branch)
  if not config[("remote.%s.url"):format(remote)] then
    return nil, ("%s has no remote %s to push to"):format(clone, remote), git
  end
  if git.line({ "rev-parse", "-q", "--verify", "HEAD^{commit}" }) then
    local problem = not_a_mirror(git, "HEAD")
    if problem then
      return nil, ("%s is no mirror repository: %s"):format(clone, problem), git
    end
  end
  local st = vim.uv.fs_lstat(dir .. "/" .. name)
  if st and st.type ~= "directory" then
    return nil, ("%s/%s is not a plain directory (a link?)"):format(clone, name), git
  end
  local oks, dirty, serr = git.run({
    "status",
    "--porcelain",
    "-z",
    "--untracked-files=no",
    "--",
    ".",
    (":(exclude)%s"):format(name),
  })
  if not oks then
    return nil, "git status: " .. serr, git
  end
  if dirty ~= "" then
    return nil,
      ("%s has uncommitted changes outside %s/ (%s)"):format(
        clone,
        name,
        (dirty:match("^[^%z]*") or ""):sub(4)
      ),
      git
  end
  return {
    dir = dir,
    machine = name,
    remote = remote,
    ref = ref,
    gitdir = at[2],
    attributes = attributes,
  },
    "",
    git
end

---Commit the folder: the manifest, what it lists, and what is tracked there and gone. A leftover of a write or a file
---someone put there is not among them.
---@param git Testing.Export.Mirror.Git
---@param place Testing.Export.Mirror.Place
---@return boolean|nil committed false: nothing changed; nil: failed.
---@return string problem
---@return integer gone Documents of repositories that left the export.
local function commit(git, place)
  local export = require("testing.export")
  local base = place.machine .. "/"
  local f = io.open(place.dir .. "/" .. base .. export.MANIFEST, "rb")
  local doc = f and export.read(f:read("*a"))
  if f then
    f:close()
  end
  if not doc or type(doc.files) ~= "table" then
    return nil, "the manifest that was just written cannot be read", 0
  end
  local listed = { [base .. export.MANIFEST] = true }
  for _, file in ipairs(doc.files) do
    listed[base .. file.path] = true
  end
  local okl, tracked, lerr = git.run({ "ls-files", "-z", "--", base })
  if not okl then
    return nil, "git ls-files: " .. lerr, 0
  end
  for _, path in ipairs(vim.split(tracked, "\0", { plain = true, trimempty = true })) do
    listed[path] = true
  end
  local paths = vim.tbl_keys(listed)
  table.sort(paths)
  -- `-f`: an ignore rule of the user (`*.json`) must not leave a file out that the manifest lists
  local oka, _, aerr = git.run(
    { "--literal-pathspecs", "add", "-A", "-f", "--pathspec-from-file=-", "--pathspec-file-nul" },
    table.concat(paths, "\0")
  )
  if not oka then
    return nil, "git add: " .. aerr, 0
  end
  local okd, staged, derr = git.run({ "diff", "--cached", "--no-renames", "--name-status", "-z" })
  if not okd then
    return nil, "git diff: " .. derr, 0
  end
  if staged == "" then
    return false, "", 0
  end
  local gone = 0
  for status, path in staged:gmatch("(%a)%z([^%z]*)") do
    if status == "D" and path:find("/repos/", 1, true) then
      gone = gone + 1
    end
  end
  local okc, _, cerr = git.run({ "commit", "-q", "-m", ("export: %s"):format(place.machine) })
  if not okc then
    return nil, "git commit: " .. cerr, 0
  end
  return true, "", gone
end

---Bring the commits of this clone to the remote, on top of what other machines pushed meanwhile.
---@param git Testing.Export.Mirror.Git
---@param place Testing.Export.Mirror.Place
---@return "pushed"|"current"|nil state
---@return string problem
local function push(git, place)
  local last, seen = "", nil
  for _ = 1, M.ATTEMPTS do
    -- the branch may not exist yet: the first machine of an empty mirror
    local okr, _, rerr, code = git.run({ "ls-remote", "--exit-code", place.remote, place.ref })
    local tip
    if okr then
      local okf, _, ferr = git.run({ "fetch", "-q", "--no-tags", place.remote, place.ref })
      tip = okf and git.line({ "rev-parse", "FETCH_HEAD^{commit}" })
      if not tip then
        return nil, "git fetch: " .. ferr
      end
    elseif code ~= 2 then
      return nil, "git ls-remote: " .. rerr
    end
    if last ~= "" and seen == tip then
      -- nobody was faster: the remote refused it for another reason
      return nil, "git push: " .. last
    end
    seen = tip
    -- what the unpushed commits change; without a common commit (the clone was made while the mirror was empty)
    -- everything they hold
    local list = { "ls-tree", "-r", "--name-only", "-z", "HEAD" }
    if tip then
      if git.line({ "rev-parse", "HEAD" }) == tip then
        return "current", ""
      end
      local problem = not_a_mirror(git, tip)
      if problem then
        return nil, "the remote is no mirror repository: " .. problem
      end
      local common = git.line({ "merge-base", tip, "HEAD" })
      if common then
        list = { "diff", "--name-only", "--no-renames", "-z", common, "HEAD" }
      end
    end
    local okm, mine, merr = git.run(list)
    if not okm then
      return nil, ("git %s: %s"):format(list[1], merr)
    end
    local foreign = outside(mine, place.machine)
    if #foreign > 0 then
      return nil,
        ("unpushed commits change files outside %s/ (%s): not pushed, push or drop them by hand"):format(
          place.machine,
          foreign[1]
        )
    end
    if tip and not git.run({ "merge-base", "--is-ancestor", tip, "HEAD" }) then
      local okb, _, berr = git.run({ "rebase", "-q", tip })
      if not okb then
        git.run({ "rebase", "--abort" })
        return nil,
          ("git rebase: %s (does another machine use the name %s?)"):format(berr, place.machine)
      end
      if git.line({ "rev-parse", "HEAD" }) == tip then
        return "current", ""
      end
    end
    local okp, _, perr = git.run({ "push", "-q", place.remote, "HEAD:" .. place.ref })
    if okp then
      return "pushed", ""
    end
    last = perr
  end
  return nil, ("git push: lost against other machines %d times: %s"):format(M.ATTEMPTS, last)
end

---Take the options of the mirror out of the arguments; the rest is for `testing export --out`.
---@param argv string[]
---@return { mirror?: string, machine?: string, out: boolean, help: boolean, rest: string[] }|nil args
---@return string|nil problem
function M.parse(argv)
  local args = { rest = {}, out = false, help = false }
  local i = 1
  while i <= #argv do
    local a = argv[i]
    local key, value = a:match("^%-%-([%w%-]+)=(.*)$")
    key = key or a:match("^%-%-([%w%-]+)$")
    if key == "mirror" or key == "machine" then
      if value == nil then
        i = i + 1
        value = argv[i]
      end
      if value == nil or value == "" or value:sub(1, 1) == "-" then
        return nil, ("--%s needs a value"):format(key)
      end
      args[key] = value
    else
      args.out = args.out or key == "out"
      args.help = args.help or key == "help" or a == "-h"
      args.rest[#args.rest + 1] = a
    end
    i = i + 1
  end
  return args
end

---Is this call one of the mirror?
---@param argv string[] The arguments after `export`.
---@return boolean
function M.wanted(argv)
  for _, a in ipairs(argv) do
    if
      a:match("^%-%-mirror$")
      or a:match("^%-%-mirror=")
      or a:match("^%-%-machine$")
      or a:match("^%-%-machine=")
    then
      return true
    end
  end
  return false
end

---`testing export --mirror=<clone> ...`.
---@param argv string[] The arguments after `export`.
---@param sv { out: fun(s: string), err: fun(s: string), state_dir?: string, export_vault?: string }
---@return integer exit_code
function M.main(argv, sv)
  local function refuse(why, code)
    sv.err("testing export: " .. why)
    return code or M.EXIT_USAGE
  end
  local args, problem = M.parse(argv)
  if not args then
    sv.err("testing export: " .. tostring(problem))
    sv.err(M.USAGE)
    return M.EXIT_USAGE
  end
  if args.help then
    sv.out(M.USAGE)
    return M.EXIT_OK
  end
  if not args.mirror or args.out then
    sv.err(
      "testing export: "
        .. (
          args.mirror and "--mirror and --out are two ways, not both"
          or "--machine goes with --mirror"
        )
    )
    sv.err(M.USAGE)
    return M.EXIT_USAGE
  end
  local folder = require("testing.export.folder")
  -- the folder comes later: a typo is said before the clone is looked at
  local rest = vim.list_extend({ "--out", args.mirror }, args.rest)
  local parsed, perr = folder.parse(rest)
  if not parsed then
    return refuse(tostring(perr))
  end
  local place, why, git = inspect(args.mirror, args.machine)
  if not place then
    return refuse(why .. ": refused, nothing was written")
  end
  local told = readers(git, place.remote)
  if told then
    sv.err("testing export: " .. told)
  end
  local code = M.EXIT_INFRA
  local locked, note = require("testing.statelock").with(
    place.gitdir .. "/testing-mirror",
    function()
      local aerr = keep_bytes(place.attributes, place.machine)
      if aerr then
        code = refuse(aerr .. ": nothing was written", M.EXIT_INFRA)
        return
      end
      rest[2] = place.dir .. "/" .. place.machine
      code = folder.main(rest, sv)
      if code ~= M.EXIT_OK then
        return
      end
      local committed, cerr, gone = commit(git, place)
      if committed == nil then
        code = refuse(("written, but not committed: %s"):format(cerr), M.EXIT_INFRA)
        return
      end
      if gone > 0 then
        sv.err(
          ("testing export: note: %d repositories left the mirror, but its history still has their documents: when one became private, create the mirror anew"):format(
            gone
          )
        )
      end
      local state, uerr = push(git, place)
      if not state then
        code = refuse(
          ("%s, but not pushed (the next run sends it): %s"):format(
            committed and "committed" or "nothing new",
            uerr
          ),
          M.EXIT_INFRA
        )
        return
      end
      sv.out(
        ("mirror: %s %s"):format(
          place.machine,
          state == "pushed" and "pushed" or "unchanged, nothing to push"
        )
      )
    end,
    { timeout_ms = M.LOCK_TIMEOUT_MS, stale_ms = M.LOCK_STALE_MS }
  )
  if not locked then
    return refuse(
      ("another run works on this clone (%s): nothing was written"):format(tostring(note))
    )
  end
  return code
end

return M
