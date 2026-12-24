---@module 'testing.ci.land_queue'
---@brief The line of the lands of one repository on this machine (`testing ci land`).
---@description
--- Two sessions that land on the same branch at the same time overtake each other: the first one's green run ends at
--- a `<remote>/<branch>` that the second moved meanwhile, and its rebased state needs a hosted run of its own (up to
--- `land.ROUNDS` rounds, 2026-12-16). Here every land of one repository and branch waits for the land before it, in a
--- lane of the queue of testing.nvim (`testing.queue`, `queue.lane`) of its own: `land-<hash>`.
---
--- - Only lands wait for each other: a `ci commit` (lanes `ci` and `quick`) never waits behind one, and lands of other
---   repositories or branches go side by side.
--- - The lane is the identity of the repository, not the name of a folder: the normalized URL of the remote plus the
---   branch, so worktrees and clones of one repository meet. A repository without that URL: its common git directory.
--- - The slot is taken before anything is pushed and kept through every round of the land (`land.run`), released on
---   landing, red, a conflict, exit 3 (a job without a runner too: whoever waits for a restart of the runner never
---   holds the others up), a thrown error. A killed land (Ctrl-C, kill) leaves a lock whose process is gone: the next
---   look frees it (`queue.alive`, a reused pid is told apart).
--- - The idle takeover of the queue is off for this lane: a land only waits for GitHub (no child process, no CPU) and
---   must not be overtaken for that. A holder that lives but hangs is taken over after `M.HOLD_S`.
--- - A waiting land says on whom it waits (what, pid, since when), counts that time nowhere against `--timeout` (the
---   wait for the run starts after the turn), and gives up after `--queue-wait=<min>` (default `M.WAIT_MIN`): exit 3,
---   nothing pushed. Its commit being on `<remote>/<branch>` already (another land took it) ends the wait with exit 0.
--- - A commit whose hosted run is green already lands in seconds and needs no run, but its push moves the branch and
---   so costs the holder a round: it cannot pass the queue unseen. It waits `M.GREEN_WAIT_S` at most, then lands
---   without a slot (the holder's three rounds absorb it) and says so.
--- - `--no-queue` (and `$TESTING_QUEUE=off`, a library call without a queue) lands without the line.

local testing_paths = require("testing.paths")
local queue = require("testing.queue")

local M = {}

---Minutes a land waits for the lands before it (`--queue-wait`).
M.WAIT_MIN = 240
---The longest `--queue-wait`: the queue removes the ticket of a wait older than `queue.MAX_WAIT_MS` and an hour (its
---slack), so a land that waited longer would lose its place without a word. Four and a half hours stay below that.
M.WAIT_MAX_MIN = 270
---A holder of the land lane that lives is taken over after this many seconds (3 rounds of 90 min and the pushes).
M.HOLD_S = 6 * 60 * 60
---Seconds a commit that is green already waits for its turn before it lands beside the holder.
M.GREEN_WAIT_S = 120
---Seconds between two fetches of the branch while a land waits (the wait for another land's commit to appear).
M.FETCH_EVERY_S = 60

---A remote URL without scheme, user, port, `.git` and case (`git@github.com:o/r.git` and `https://github.com/O/r`
---are one repository).
---@param url string
---@return string
function M.normalize_url(url)
  local u = vim.trim(url):lower()
  local scheme = u:match("^%a[%w+.-]*://") ~= nil
  u = u:gsub("^%a[%w+.-]*://", ""):gsub("^[^@/]+@", "")
  if scheme then
    u = u:gsub("^([^/:]+):%d+/", "%1/")
  else
    u = u:gsub(":", "/", 1)
  end
  u = u:gsub("\\", "/"):gsub("/+$", ""):gsub("%.git$", "")
  return u
end

---The lane of the lands of a repository and branch, and a name to show.
---@param root string
---@param remote string
---@param branch string
---@param git fun(dir: string, args: string[]): integer, string, string
---@return string lane `land-<10 hex>`
---@return string repo A short name for the messages.
function M.lane_name(root, remote, branch, git)
  local c, out = git(root, { "remote", "get-url", remote })
  local key = c == 0 and vim.trim(out or "") ~= "" and M.normalize_url(out) or nil
  if not key then
    local cc, common = git(root, { "rev-parse", "--path-format=absolute", "--git-common-dir" })
    key = cc == 0 and vim.trim(common or "") ~= "" and testing_paths.norm(vim.trim(common)):lower()
      or testing_paths.norm(root):lower()
  end
  local repo = (key:gsub("/%.git$", "")):match("([^/]+)$") or key
  return "land-" .. vim.fn.sha256(key .. "\n" .. branch):sub(1, 10), repo
end

---@class Testing.Land.Turn
---@field handle Testing.Queue.Handle|nil The slot (release it with `M.release`); nil when nothing is held.
---@field code? integer Set: the land ends here with this exit code (waited too long, or its commit is on the branch).
---@field lane? string

---@class Testing.Land.Ctx
---@field root string
---@field sha string The full SHA of the commit to land.
---@field git fun(dir: string, args: string[]): integer, string, string
---@field green fun(): boolean Is the commit green and completed on the hosted CI already (no run needed)?
---@field now fun(): number Seconds.

---Wait for the turn of this land. Says what it waits for (the queue's own lines: what, pid, since when).
---@param args table `queue`, `no_queue`, `queue_wait`, `queue_opts`, `remote`, `branch`.
---@param say fun(s: string)
---@param ctx Testing.Land.Ctx
---@return Testing.Land.Turn turn
function M.take(args, say, ctx)
  if args.no_queue or not args.queue or args.queue.off then
    return {}
  end
  local lane, repo = M.lane_name(ctx.root, args.remote, args.branch, ctx.git)
  local q = queue.lane(args.queue, lane) --[[@as Testing.Queue]]
  q.slots, q.idle_s, q.max_hold_s = 1, false, M.HOLD_S
  local upstream = args.remote .. "/" .. args.branch
  local short = ctx.sha:sub(1, 7)
  local green = ctx.green()
  local wait_ms = (green and M.GREEN_WAIT_S or (args.queue_wait or M.WAIT_MIN) * 60) * 1000
  local last_fetch = ctx.now()
  local opts = vim.tbl_extend("force", args.queue_opts or {}, {
    max_wait_ms = wait_ms,
    meta = {
      kind = "land",
      repo = repo,
      branch = args.branch,
      sha = ctx.sha,
      session = (os.getenv("CLAUDE_CODE_SESSION_ID") or ""):sub(1, 8),
    },
    give_up = function()
      -- a land of the same commit (or a push of somebody) may have put it on the branch: look now and then
      if ctx.now() - last_fetch >= M.FETCH_EVERY_S then
        last_fetch = ctx.now()
        ctx.git(ctx.root, { "fetch", "--quiet", args.remote, args.branch })
      end
      local c = ctx.git(ctx.root, { "merge-base", "--is-ancestor", ctx.sha, upstream })
      if c == 0 then
        return ("land: %s is on %s already (another land took it while this one waited): nothing to do"):format(
          short,
          upstream
        )
      end
    end,
  })
  local what = ("land %s on %s (%s)"):format(short, upstream, repo)
  local token_before = vim.env.TESTING_HEAVY_RUN
  local handle, problem, overtaken = queue.acquire(q, what, say, opts)
  if handle then
    -- the token of a holder lets its children skip the queue of heavy runs: this slot is the land lane's only, the
    -- pushes of the land (and the hook they run) keep waiting behind heavy runs of other sessions as before
    vim.env.TESTING_HEAVY_RUN = token_before
    return { handle = handle, lane = lane }
  end
  if overtaken then
    say(tostring(problem))
    return { code = 0 }
  end
  if green then
    say(
      ("land: %s is green already and waited %d s for its turn (%s): it lands beside the holder, whose next round it may cost"):format(
        short,
        M.GREEN_WAIT_S,
        tostring(problem)
      )
    )
    return {}
  end
  say(
    ("land: %s: nothing pushed. `--queue-wait=<min>` waits longer, `--no-queue` lands without the line of lands"):format(
      tostring(problem)
    )
  )
  return { code = 3 }
end

---Give the slot back (nothing when none is held).
---@param turn Testing.Land.Turn
function M.release(turn)
  if turn and turn.handle then
    queue.release(turn.handle)
  end
end

return M
