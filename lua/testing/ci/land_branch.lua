---@module 'testing.ci.land_branch'
---@brief `testing ci land-branch <branch>`: land the branch of a cloud session, signed anew with the device key.
---@description
--- A cloud session pushes only to its own `claude/*` branch; a local session lands it. The steps, in one command:
---   1. fetch the branch and `<remote>/<target>` (default `origin/main`);
---   2. a detached worktree of its own at the target, below `<root>/.claude/worktrees`: the checkout the command runs
---      in (its branch, its working tree, another session's edits) is never touched;
---   3. each commit the target lacks: `git cherry-pick -S`, then `git commit --amend -S` with the same message. The
---      amend is there for the `commit-msg` hook, which git does not run for a cherry-pick (a hook that strips a
---      trailer would else leave it in, and a pre-push hook that looks for it refuses the push);
---   4. `git log --show-signature`, and every new commit must be `G` with an SSH key of the device registry
---      (`--signers`, else the registry of the runner guard, `testing.ci.runner_guard`), else nothing is pushed;
---   5. the list of what goes out and one question (`--yes` skips it);
---   6. a plain push, never forced, and `merge-base --is-ancestor` on the fetched target before it says "pushed".
--- A repository that lands through the hosted CI (`ci.workflow.land = true`) is refused: `testing ci land` is its way.
--- The registry is only read, and nothing is ever released for a runner here.

local testing_paths = require("testing.paths")
local M = {}

M.EXIT_OK = 0
M.EXIT_REFUSED = 1
M.EXIT_USAGE = 2
M.EXIT_INFRA = 3

M.USAGE = table.concat({
  "usage: testing ci land-branch <branch> [--root=<dir>] [--remote=origin] [--branch=main] [--signers=<file>] [--yes]",
  "replays the commits of <branch> onto <remote>/<target> in a worktree of its own, signed with this device's key,",
  "shows and checks the signatures, asks once, pushes (never forced) and checks that the push landed",
  "  <branch>          the branch on the remote (claude/...), always named",
  "  --root=<dir>      the repository (default .); its checkout stays as it is",
  "  --remote=<name>   default origin",
  "  --branch=<name>   the target, the branch the commits land on (default main)",
  "  --signers=<file>  the device registry (ssh allowed_signers) a signature must be in",
  "                    (default $TESTING_ALLOWED_SIGNERS, else allowed_signers in the folder of the runners)",
  "  --yes             do not ask before the push",
  "not for a repository with ci.workflow.land = true: that lands with testing ci land",
  "exit: 0 landed, 1 not landed (conflict, signature, declined, push refused), 2 usage, 3 git failed or no proof it landed",
}, "\n")

---How long one git call may take: a push runs the pre-push hook, which may wait in the queue behind heavy runs.
M.GIT_TIMEOUT_MS = 600000

---Replaced by a spec.
M.deps = {
  ---@param dir string
  ---@param args string[]
  ---@return integer code
  ---@return string stdout
  ---@return string stderr
  git = function(dir, args)
    local ok, res = pcall(function()
      return require("testing.start")(vim.list_extend({ "git", "-C", dir }, args), { text = true }):wait(
        M.GIT_TIMEOUT_MS
      )
    end)
    if not ok or not res then
      return 127, "", tostring(res)
    end
    if res.code == 124 then
      return 124, res.stdout or "", ("git %s did not finish in time"):format(tostring(args[1]))
    end
    return res.code or 1, res.stdout or "", res.stderr or ""
  end,
  ---The one question before the push. No answer (a closed stdin) is no.
  ---@param prompt string
  ---@return boolean
  confirm = function(prompt)
    io.stdout:write(prompt .. " [y/N] ")
    io.stdout:flush()
    local line = io.read("*l")
    return line ~= nil and line:lower():match("^%s*y") ~= nil
  end,
}

---@class Testing.Ci.LandBranch.Args
---@field cloud string The branch to land.
---@field branch string The target.
---@field remote string
---@field root string
---@field signers? string
---@field yes boolean
---@field help boolean

local VALUED = { root = true, remote = true, branch = true, signers = true }

---@param s string|nil
---@return string
local function trim(s)
  return vim.trim(s or "")
end

---@param argv string[]
---@return Testing.Ci.LandBranch.Args|nil args
---@return string|nil problem
function M.parse(argv)
  ---@type Testing.Ci.LandBranch.Args
  local args =
    { cloud = "", root = ".", remote = "origin", branch = "main", yes = false, help = false }
  local names = {}
  for _, a in ipairs(argv) do
    local key, value = a:match("^%-%-([%w%-]+)=(.+)$")
    if a == "-h" or a == "--help" then
      args.help = true
    elseif a == "--yes" then
      args.yes = true
    elseif key and VALUED[key] then
      args[key] = value
    elseif a:sub(1, 1) == "-" then
      return nil, ("unknown argument, or one without its =<value>: %s"):format(a)
    else
      names[#names + 1] = a
    end
  end
  if args.help then
    return args
  end
  if #names ~= 1 then
    return nil,
      args.yes and "--yes only goes with the one branch to land named"
        or "name the one branch to land"
  end
  args.cloud = names[1]
  -- git would read a leading "-" as an option of its own
  if not require("testing.ci.snapshot").valid_rev(args.remote) then
    return nil, ("not a remote: %s"):format(args.remote)
  end
  if args.cloud == args.branch then
    return nil, ("%s cannot land on itself"):format(args.cloud)
  end
  return args
end

---Is every one of the commits signed well (`G`) by an SSH key of the registry `cfg` points git at? `G` alone is not
---enough: an OpenPGP signature is `G` by the keyring of the account, which is no device registry; the fingerprint of an
---SSH key starts with its hash (`SHA256:`).
---@param git fun(dir: string, args: string[]): integer, string, string
---@param dir string
---@param range string
---@param count integer How many commits the range must have.
---@param cfg string[] The `-c` arguments.
---@return string|nil problem Nil: all good.
function M.unsigned(git, dir, range, count, cfg)
  -- log.showSignature would mix the words of ssh-keygen into the lines read here
  local query = { "log", "--no-show-signature", "--format=%h|%G?|%GF|%s", range }
  local c, out, e = git(dir, vim.list_extend(vim.list_slice(cfg), query))
  if c ~= 0 then
    return "  git log: " .. trim(e)
  end
  local bad, n = {}, 0
  for line in out:gmatch("[^\r\n]+") do
    n = n + 1
    local sha, mark, key, subject = line:match("^(%x+)|(.-)|(.-)|(.*)$")
    if mark ~= "G" or not key:find("^SHA256:") then
      bad[#bad + 1] = ("  %s (%%G? %s) %s"):format(sha or "?", mark or "?", subject or line)
    end
  end
  if n ~= count then
    bad[#bad + 1] = ("  %d commit(s) read, %d expected"):format(n, count)
  end
  return #bad > 0 and table.concat(bad, "\n") or nil
end

---The work in the worktree: replay, check, ask, push, look.
---@param args Testing.Ci.LandBranch.Args
---@param say fun(s: string)
---@param at { root: string, wt: string, onto: string, onto_sha: string, commits: string[], cfg: string[], refspec: string }
---@return integer
local function land_in(args, say, at)
  local git = M.deps.git
  ---@param list string[]
  local function signed(list)
    return git(at.wt, vim.list_extend(vim.list_slice(at.cfg), list))
  end
  for _, sha in ipairs(at.commits) do
    local c, _, e = signed({ "cherry-pick", "-S", sha })
    if c ~= 0 then
      local _, unmerged = git(at.wt, { "diff", "--name-only", "--diff-filter=U" })
      local files = table.concat(vim.split(trim(unmerged), "%s*\n%s*", { trimempty = true }), ", ")
      say(
        files ~= ""
            and ("land-branch: %s conflicts with %s in %s; nothing landed, land it by hand"):format(
              sha:sub(1, 7),
              at.onto,
              files
            )
          or ("land-branch: git cherry-pick -S %s: %s"):format(sha:sub(1, 7), trim(e))
      )
      return M.EXIT_REFUSED
    end
    -- git runs no commit-msg hook for a cherry-pick; the amend does
    c, _, e = signed({ "commit", "--amend", "--no-edit", "--allow-empty", "--quiet", "-S" })
    if c ~= 0 then
      say(("land-branch: git commit --amend -S (%s): %s"):format(sha:sub(1, 7), trim(e)))
      return M.EXIT_REFUSED
    end
  end

  local hc, head = git(at.wt, { "rev-parse", "HEAD" })
  head = trim(head)
  if hc ~= 0 or not head:match("^%x+$") then
    say("land-branch: no HEAD after the replay")
    return M.EXIT_INFRA
  end
  local range = ("%s..%s"):format(at.onto_sha, head)

  local _, shown = signed({ "log", "--show-signature", range })
  say(trim(shown))
  local problem = M.unsigned(git, at.wt, range, #at.commits, at.cfg)
  if problem then
    say(
      "land-branch: not every commit has a good signature of a registered device; nothing pushed:"
    )
    say(problem)
    return M.EXIT_REFUSED
  end

  local target = ("%s/%s"):format(args.remote, args.branch)
  local _, list = git(at.wt, { "log", "--no-show-signature", "--oneline", "--no-decorate", range })
  say(("land-branch: %d commit(s) go to %s:"):format(#at.commits, target))
  say(trim(list))
  if not args.yes and not M.deps.confirm(("push %s to %s?"):format(head:sub(1, 7), target)) then
    say("land-branch: declined, nothing pushed")
    return M.EXIT_REFUSED
  end

  -- no force of any kind: a target that moved meanwhile makes git refuse
  local pc, _, pe =
    git(at.wt, { "push", args.remote, ("%s:refs/heads/%s"):format(head, args.branch) })
  -- the remote's answer counts, not the exit code of the push
  local fc, _, fe = git(at.root, { "fetch", "--quiet", args.remote, at.refspec })
  if fc == 0 and git(at.root, { "merge-base", "--is-ancestor", head, at.onto }) == 0 then
    say(("land-branch: pushed %s, it is on %s"):format(head:sub(1, 7), target))
    return M.EXIT_OK
  end
  if pc ~= 0 then
    say(("land-branch: the push to %s failed, not landed: %s"):format(target, trim(pe)))
    return M.EXIT_REFUSED
  end
  say(
    ("land-branch: git push reported no error, but %s is not seen on %s%s: not landed as far as known"):format(
      head:sub(1, 7),
      target,
      fc ~= 0 and (" (git fetch: " .. trim(fe) .. ")") or ""
    )
  )
  return M.EXIT_INFRA
end

---@param args Testing.Ci.LandBranch.Args
---@param say fun(s: string)
---@return integer
function M.run(args, say)
  local git = M.deps.git
  local tc, top = git(testing_paths.root(args.root), { "rev-parse", "--show-toplevel" })
  if tc ~= 0 or trim(top) == "" then
    say(("land-branch: %s is no git checkout"):format(args.root))
    return M.EXIT_USAGE
  end
  local root = testing_paths.norm(trim(top))
  for _, name in ipairs({ args.cloud, args.branch }) do
    if git(root, { "check-ref-format", "refs/heads/" .. name }) ~= 0 then
      say(("land-branch: not a branch name: %s"):format(name))
      return M.EXIT_USAGE
    end
  end

  -- the registry first: without one there is nothing a signature could be checked against
  local rg = require("testing.ci.runner_guard")
  local signers, note
  if args.signers then
    signers = testing_paths.root(args.signers)
    if vim.fn.filereadable(signers) ~= 1 then
      signers, note = nil, signers .. " cannot be read"
    end
  else
    signers, note = rg.signers_path(nil, rg.root(nil))
  end
  if not signers then
    say(
      ("land-branch: no device registry to check signatures against%s; set %s or pass --signers=<file>"):format(
        note and (" (" .. note .. ")") or "",
        rg.ENV_SIGNERS
      )
    )
    return M.EXIT_USAGE
  end

  local function tracking(name)
    return ("refs/remotes/%s/%s"):format(args.remote, name)
  end
  local function refspec(name)
    return ("+refs/heads/%s:%s"):format(name, tracking(name))
  end
  local fc, _, fe =
    git(root, { "fetch", "--quiet", args.remote, refspec(args.branch), refspec(args.cloud) })
  if fc ~= 0 then
    say(("land-branch: git fetch %s: %s"):format(args.remote, trim(fe)))
    return M.EXIT_INFRA
  end
  local onto, cloud = tracking(args.branch), tracking(args.cloud)
  local oc, onto_sha = git(root, { "rev-parse", "--verify", "--quiet", onto .. "^{commit}" })
  onto_sha = trim(onto_sha)
  if oc ~= 0 or onto_sha == "" then
    say(("land-branch: no commit at %s after the fetch"):format(onto))
    return M.EXIT_INFRA
  end

  -- the same reading as the pre-push guard (testing.ci.hook)
  local wc, workflow = git(root, { "show", onto_sha .. ":.github/workflows/ci.yml" })
  if wc == 0 and workflow:find('"ci/**"', 1, true) then
    say(
      ("land-branch: %s lands through the hosted CI (ci.workflow.land = true): nothing done, use testing ci land"):format(
        vim.fs.basename(root)
      )
    )
    return M.EXIT_USAGE
  end

  if git(root, { "merge-base", onto_sha, cloud }) ~= 0 then
    say(("land-branch: %s and %s have no common ancestor"):format(args.cloud, args.branch))
    return M.EXIT_REFUSED
  end
  local range = ("%s..%s"):format(onto_sha, cloud)
  local mc, merges = git(root, { "rev-list", "--merges", range })
  if mc ~= 0 or trim(merges) ~= "" then
    say(("land-branch: %s contains a merge; land it by hand"):format(args.cloud))
    return M.EXIT_REFUSED
  end
  -- without the commits whose change is on the target already (an earlier land of a part of the branch)
  local lc, list = git(root, {
    "rev-list",
    "--reverse",
    "--topo-order",
    "--right-only",
    "--cherry-pick",
    ("%s...%s"):format(onto_sha, cloud),
  })
  if lc ~= 0 then
    say(("land-branch: cannot list the commits of %s"):format(args.cloud))
    return M.EXIT_INFRA
  end
  local commits = vim.split(trim(list), "%s+", { trimempty = true })
  if #commits == 0 then
    say(("land-branch: %s has nothing that %s lacks"):format(args.cloud, args.branch))
    return M.EXIT_OK
  end

  local claude = root .. "/.claude"
  local parent = claude .. "/worktrees"
  vim.fn.mkdir(parent, "p")
  local wt = ("%s/land-branch-%s-%d"):format(parent, commits[#commits]:sub(1, 8), vim.uv.hrtime())
  local ac, _, ae = git(root, { "worktree", "add", "--detach", "--quiet", wt, onto_sha })
  local ok, code = true, M.EXIT_INFRA
  if ac ~= 0 then
    say("land-branch: git worktree add: " .. trim(ae))
  else
    ok, code = pcall(land_in, args, say, {
      root = root,
      wt = wt,
      onto = onto,
      onto_sha = onto_sha,
      commits = commits,
      cfg = { "-c", "gpg.ssh.allowedSignersFile=" .. signers },
      refspec = refspec(args.branch),
    })
  end
  -- its own worktree, also after an error; the two folders go only when they are empty
  require("testing.ci.land").drop_worktree(root, wt, git)
  vim.uv.fs_rmdir(parent)
  vim.uv.fs_rmdir(claude)
  if not ok then
    say("land-branch: " .. tostring(code))
    return M.EXIT_INFRA
  end
  return code
end

---`testing ci land-branch ...`
---@param argv string[]
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer
function M.main(argv, sv)
  local args, problem = M.parse(argv)
  if not args then
    sv.err("testing ci land-branch: " .. tostring(problem))
    sv.err(M.USAGE)
    return M.EXIT_USAGE
  end
  if args.help then
    sv.out(M.USAGE)
    return M.EXIT_OK
  end
  return M.run(args, sv.out)
end

return M
