-- TESTS/testing/ci_land_spec.lua -- `testing ci land`: the commit goes to a check branch ci/<repo>-<sha>, the hosted CI
-- checks it, and main moves to it (a plain fast-forward push) only when the run is green; red leaves main alone, a
-- main that moved is rebased onto (never merged), a workflow without land is refused, a run that never appears or never ends gives up.
-- git, GitHub and the clock are fakes.

---@diagnostic disable: need-check-nil, missing-fields

return function(H)
  local ok = H.ok
  local function eq(a, b, msg)
    return ok(
      vim.deep_equal(a, b),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(b), vim.inspect(a))
    )
  end
  local function lacks(s, part, msg)
    return ok(
      type(s) == "string" and s:find(part, 1, true) == nil,
      ("%s: %s in %s"):format(msg, part, vim.inspect(s))
    )
  end
  local function has(s, part, msg)
    return ok(
      type(s) == "string" and s:find(part, 1, true) ~= nil,
      ("%s: %s not in %s"):format(msg, part, vim.inspect(s))
    )
  end

  local land = require("testing.ci.land")
  local SHA, BASE, OTHER = ("a"):rep(40), ("b"):rep(40), ("c"):rep(40)
  local saved = vim.deepcopy(land.deps)
  local real_local_verdict = land.deps.local_verdict

  ---One scenario: `o.states` are the answers of the remote, one per look; `o.base` main before, `o.moved_after` the
  ---main after a green run; `o.workflow` the text of the commit's workflow file.
  local real_git = land.deps.git
  local function scenario(o, argv)
    local w = { pushes = {}, fetches = 0, base = o.base or BASE, looks = 0, said = {} }
    w.checked, w.onto, w.moves = {}, {}, vim.deepcopy(o.moves or {})
    local clock = 1000
    w.push_env = {}
    -- the marks land leaves for the pre-push hook: one per push, written before and cleared after it
    w.marks, w.cleared = {}, 0
    land.deps.mark = {
      write = function(_, mark)
        w.marks[#w.marks + 1] = mark
        return "N" .. #w.marks
      end,
      clear = function(_, nonce)
        w.cleared = w.cleared + 1
        ok(nonce == "N" .. w.cleared, "land: each push clears its own mark: " .. tostring(nonce))
      end,
    }
    land.deps.git = function(_, args, env)
      local cmd = args[1]
      if cmd == "push" then
        w.push_env[#w.push_env + 1] = env and env.TESTING_LAND_PUSH or "-"
      end
      if cmd == "rev-list" and o.range then
        -- `o.range`: the commits of base..sha, oldest first (`--reverse`)
        return 0, table.concat(o.range, "\n") .. "\n", ""
      elseif cmd == "rev-parse" then
        local rev = args[#args]:gsub("%^{commit}$", "")
        if rev == "origin/main" then
          return 0, w.base .. "\n", ""
        end
        -- a full SHA (the green tip a later round lands) is itself
        return 0, (#rev == 40 and rev:match("^%x+$") and rev or SHA) .. "\n", ""
      elseif cmd == "fetch" then
        w.fetches = w.fetches + 1
        if o.moved_after and w.fetches >= 2 then
          w.base = o.moved_after
        end
        return 0, "", ""
      elseif cmd == "merge-base" then
        -- the rebased tip has the main it was rebased onto in its history
        if o.rebase and o.rebase[1] and args[3] == w.base and args[4] == o.rebase[1].sha then
          return 0, "", ""
        end
        -- a tip a rebase of this scenario made has the main it was made on in its history
        if w.onto[args[4]] and w.onto[args[4]] == args[3] then
          return 0, "", ""
        end
        -- `o.contains`: a tip on the remote that has the commit in its history (a branch moved on after our push)
        if o.contains and args[3] == SHA and args[4] == o.contains then
          return 0, "", ""
        end
        return args[3] == BASE and 0 or 1, "", ""
      elseif cmd == "diff" then
        return 0, table.concat(o.changed or { "lua/x.lua" }, "\0"), ""
      elseif cmd == "show" then
        return 0, o.workflow or 'on:\n  push:\n    branches: [main, "ci/**"]\n', ""
      elseif cmd == "push" then
        w.pushes[#w.pushes + 1] = table.concat(args, " ")
        -- the commit of a check branch: from now on the remote is asked about its run, not about the one before
        local pushed_sha = args[#args]:match("^(%x+):refs/heads/ci/")
        if pushed_sha then
          w.checked[pushed_sha] = true
        end
        -- `o.push_fail[branch]`: that push fails with { code, stderr }
        local target = args[#args]:match(":refs/heads/(.+)$")
        local f = o.push_fail and target and o.push_fail[target]
        -- `{ code, stderr, times = n }`: only the first n pushes of that branch fail
        if f and f.times then
          f.n = (f.n or 0) + 1
          f = f.n <= f.times and f or nil
        end
        if f then
          -- `o.moved_by_push`: main moved in the moment before the push of main, which is refused for it
          if target == "main" and o.moved_by_push then
            w.base = o.moved_by_push
          end
          return f[1], "", f[2]
        end
        return 0, "", ""
      elseif cmd == "ls-remote" then
        -- `o.remote_refs[branch]`: where the branch is on the remote
        local ref = args[#args]:gsub("^refs/heads/", "")
        -- `o.ci_branches[branch]`: the check branches the pattern ci/<repo>-* finds, and where they are
        if ref:sub(-1) == "*" then
          w.listed = ref
          local lines = {}
          for name, at in pairs(o.ci_branches or {}) do
            lines[#lines + 1] = at .. "\trefs/heads/" .. name
          end
          table.sort(lines)
          return 0, table.concat(lines, "\n") .. (#lines > 0 and "\n" or ""), ""
        end
        local at = o.remote_refs and o.remote_refs[ref]
        return 0, at and (at .. "\trefs/heads/" .. ref .. "\n") or "", ""
      end
      return 1, "", "unexpected git " .. table.concat(args, " ")
    end
    -- `o.also` the workflows of ci.workflow.land.also (or `o.also_err`), `o.also_states[name]` their answers
    w.wf_looks, w.asked_wf = {}, {}
    land.deps.also = function()
      if o.also_err then
        return nil, o.also_err
      end
      return o.also or {}
    end
    -- `o.before` (`o.before_also[name]`): the answer before the check branch is pushed, default no run
    w.before_looks = 0
    -- `o.left` (`o.left_also[name]`): the answers for the run of a check branch an earlier land left, one per look (the
    -- looks at that branch before this land pushed it; default no run)
    w.left_looks = {}
    -- `o.main_states`: the answers for the run of the branch itself, asked after a land with macOS open
    w.main_looks, w.cancels = 0, {}
    local function land_remote(_, sha, _, wf, branch)
      if branch == "main" then
        w.main_looks = w.main_looks + 1
        local list = o.main_states or { { overall = "no_run" } }
        return list[math.min(w.main_looks, #list)]
      end
      if branch and not w.checked[sha] then
        local list = wf and (o.left_also or {})[wf]
          or not wf and o.left
          or { { overall = "no_run" } }
        local n = (w.left_looks[wf or "ci"] or 0) + 1
        w.left_looks[wf or "ci"] = n
        return list[math.min(n, #list)]
      end
      if not w.checked[sha] then
        w.before_looks = w.before_looks + 1
        if wf then
          return o.before_also and o.before_also[wf] or { overall = "no_run" }
        end
        return o.before or { overall = "no_run" }
      end
      if wf then
        w.asked_wf[#w.asked_wf + 1] = wf
        w.wf_looks[wf] = (w.wf_looks[wf] or 0) + 1
        local list = assert(o.also_states and o.also_states[wf], "no states for " .. wf)
        return list[math.min(w.wf_looks[wf], #list)]
      end
      -- `o.check_after`: what the check run shows once the land has seen the branch's own run
      if o.check_after and w.main_looks > 0 then
        return o.check_after
      end
      w.looks = w.looks + 1
      w.asked = sha
      local state = o.states[math.min(w.looks, #o.states)]
      -- `o.moves`: the mains another session lands while a run goes, one per green run
      if state.overall == "success" and w.moves[1] then
        w.base = table.remove(w.moves, 1)
      end
      return state
    end
    land.deps.remote = land_remote
    -- the token each look is handed (`-` none), and the one a look used: the first look finds `tok-1`
    w.tokens = {}
    -- the branch each look is restricted to (`-` none): before the push every run of the commit, after it the check
    -- branch's only
    w.branches = {}
    local look = land.deps.remote
    local function token_remote(dir, sha, state_dir, wf, tok, branch)
      w.tokens[#w.tokens + 1] = tok or "-"
      w.branches[#w.branches + 1] = branch or "-"
      return look(dir, sha, state_dir, wf, branch), tok or "tok-1"
    end
    land.deps.remote = token_remote
    land.deps.sleep = function() end
    land.deps.now = function()
      clock = clock + 31
      return clock
    end
    -- macOS without a runner (`o.mac_later`: ci.workflow.land.mac_later; `o.rerun_fail`: the rerun is refused): the
    -- reruns the land asked for and the entries it wrote down
    w.reruns, w.mac_records = {}, {}
    land.deps.mac_later = function()
      return o.mac_later or false
    end
    land.deps.mac_wait = function()
      return o.mac_wait
    end
    -- `o.kept_rebase`: the tip an earlier land kept for this commit and base; what this one keeps
    w.kept = {}
    land.deps.rebased = {
      read = function(_, _, sha, onto)
        w.kept_read = sha .. " " .. onto
        if o.kept_rebase then
          w.onto[o.kept_rebase.sha] = onto
        end
        return o.kept_rebase
      end,
      write = function(_, sha, onto, done)
        w.kept[#w.kept + 1] = { sha, onto, done.sha }
      end,
    }
    land.deps.cancel = function(_, _, id)
      w.cancels[#w.cancels + 1] = id
      if o.cancel_fail then
        return 1, "HTTP 403"
      end
      return 0, ""
    end
    land.deps.rerun = function(_, _, id)
      w.reruns[#w.reruns + 1] = id
      if o.rerun_fail then
        return 1, "HTTP 403"
      end
      return 0, ""
    end
    -- the jobs of each attempt (`o.attempts[n]`; default: Linux and Windows green, macOS without a runner) and the
    -- attempts asked for (`o.attempts_err`: GitHub does not say)
    w.attempts_asked = {}
    land.deps.attempt_jobs = function(_, _, _, n)
      w.attempts_asked[#w.attempts_asked + 1] = n
      if o.attempts_err then
        return nil, "HTTP 500"
      end
      return o.attempts and o.attempts[n]
        or {
          { name = "ubuntu", status = "completed", conclusion = "success", labels = {} },
          { name = "windows", status = "completed", conclusion = "success", labels = {} },
          {
            name = "macos",
            status = "completed",
            conclusion = "cancelled",
            labels = {},
            no_runner = true,
          },
        }
    end
    land.deps.mac = {
      record = function(_, entry)
        -- `o.record_fail`: the entry cannot be written
        if o.record_fail then
          return false, "disk full"
        end
        w.mac_records[#w.mac_records + 1] = entry
        return true
      end,
      read = function()
        return vim.deepcopy(o.mac_entries or {})
      end,
      remove = function(_, entry)
        w.mac_removed = (w.mac_removed or 0) + 1
        w.mac_removed_sha = entry.sha
        return true
      end,
    }
    -- `o.quick`: what the quick steps on the commit give (`ci commit --before-land`; default nothing to check)
    w.quick_runs = {}
    land.deps.before_land = function(_, sha, base, opts, say)
      w.quick_runs[#w.quick_runs + 1] = { sha, base, opts.no_luals }
      if o.quick_says then
        say(o.quick_says)
      end
      return o.quick or { verdict = "empty" }
    end
    -- `o.luals_step` (`o.luals_why`): the pipeline's LuaLS step here; `o.luals`: what its run on the commit gives
    w.luals_runs = {}
    -- `o.luals_pinned`: the version the hosted luals stage installs; `o.luals_here`: the one on PATH here
    land.deps.luals_step = function()
      return o.luals_step, o.luals_why, o.luals_pinned
    end
    land.deps.luals_version = function()
      return o.luals_here
    end
    land.deps.luals_run = function(_, sha, step)
      w.luals_runs[#w.luals_runs + 1] = step .. " " .. sha
      return (o.luals or { 0, "" })[1], (o.luals or { 0, "" })[2]
    end
    -- `o.luals_kept`: a `ci commit` kept "LuaLS: nothing new" for this tree and base (the number of old findings)
    w.kept_asked = {}
    land.deps.luals_kept = function(_, sha, base)
      w.kept_asked[#w.kept_asked + 1] = sha .. " " .. base
      return o.luals_kept
    end
    -- `o.luals_base`: what the check of the base gives (default clean)
    w.luals_bases = {}
    land.deps.luals_base = function(_, base, step)
      w.luals_bases[#w.luals_bases + 1] = step .. " " .. base
      return (o.luals_base or { 0, "" })[1], (o.luals_base or { 0, "" })[2]
    end
    -- `o.rebase`: what the rebase onto a main that moved gives ({ done } or { nil, failed }); default it fails
    w.rebased = {}
    land.deps.rebase = function(_, onto, sha)
      w.rebased[#w.rebased + 1] = onto .. " " .. sha
      -- `o.rebases`: one answer per rebase (a land of several rounds), else `o.rebase` for each
      local r = o.rebases and o.rebases[#w.rebased] or o.rebase
      if r then
        if r[1] then
          w.onto[r[1].sha] = w.base
        end
        return r[1], r[2]
      end
      return nil, { problem = "no rebase in this scenario" }
    end
    -- `o.verdicts[sha]`: the newest local `ci commit` verdict of a commit (default none)
    w.verdicts_asked = {}
    land.deps.local_verdict = function(_, sha)
      w.verdicts_asked[#w.verdicts_asked + 1] = sha
      return o.verdicts and o.verdicts[sha] or nil
    end
    local args = assert(land.parse(argv or {}))
    w.code = land.run(args, function(s)
      w.said[#w.said + 1] = s
    end, "/state")
    w.text = table.concat(w.said, "\n")
    return w
  end
  local CHECK = "ci/"
    .. require("testing.metrics").repo_name(vim.fn.getcwd())
    .. "-"
    .. SHA:sub(1, 12)

  -- green: the check branch, the run, main moves, the check branch goes
  local w = scenario({
    states = {
      { overall = "no_run" },
      { overall = "running" },
      { overall = "success", run = { url = "https://x/run/1" } },
    },
  })
  eq(w.code, 0, "green: landed")
  eq(w.asked, SHA, "green: the remote is asked about exactly that commit")
  eq(
    w.branches,
    { "-", CHECK, CHECK, CHECK },
    "green: before the push any run of the commit, after it only the run of the check branch"
  )
  eq(w.pushes, {
    "push --quiet origin " .. SHA .. ":refs/heads/" .. CHECK,
    "push --quiet origin " .. SHA .. ":refs/heads/main",
    "push --quiet origin --delete refs/heads/" .. CHECK,
  }, "green: check branch, then main (no force), then the check branch is deleted")
  eq(
    w.push_env,
    { "N1", "N2", "N3" },
    "green: every push of land carries the nonce of its own mark (the pre-push hook trusts nothing else)"
  )
  eq(
    w.marks,
    {
      { ref = "refs/heads/" .. CHECK, sha = SHA },
      { ref = "refs/heads/main", sha = SHA, main = true },
      { ref = "refs/heads/" .. CHECK },
    },
    "green: the marks name each push: the check branch, main after green (main = true), the deletion"
  )
  eq(w.cleared, 3, "green: each mark is cleared after its push")
  has(w.text, "landed on main", "green: says so")
  has(w.text, "https://x/run/1", "green: ... with the run")
  has(w.text, ": running", "green: the states on the way")
  has(w.text, "CI-10:", "green: while the hosted CI runs, the line of rule CI-10")
  eq(w.tokens[1], "-", "token: the first look finds its own")
  ok(#w.tokens >= 3, "token: several looks")
  for i = 2, #w.tokens do
    eq(w.tokens[i], "tok-1", "token: look " .. i .. " is handed the token of the first")
  end

  -- no GitHub token: said once, early, with the variable and the command; exit 3 (not red), no wait, the check
  -- branch stays
  do
    local nt = scenario({
      states = {
        {
          overall = "unknown",
          owner = "o",
          repo = "r",
          error = "no GitHub token: $TESTING_GITHUB_TOKEN is not set (workstation: no gh auth token)",
          note = "could not ask: no GitHub token",
        },
      },
    })
    eq(nt.code, 3, "no token: no verdict, not red")
    eq(nt.looks, 1, "no token: one look after the push, no polling")
    eq(#nt.pushes, 1, "no token: only the check branch is pushed; main stays, the check branch too")
    has(nt.text, "set $TESTING_GITHUB_TOKEN (read-only)", "no token: names the variable")
    has(
      nt.text,
      "gh run list -R o/r --branch " .. CHECK,
      "no token: names the command that reads the run"
    )
    lacks(nt.text, "within 90 min", "no token: the deadline is not waited for")
    ok(
      require("testing.ci.land").no_token({ error = "no GitHub token: x" }),
      "no_token: the record of the adapter"
    )
    ok(
      not require("testing.ci.land").no_token({ error = "gh did not answer in time: exit 124" }),
      "no_token: a timed out lookup is waited for"
    )
  end

  -- a push that ran out of time (or failed) but arrived: land asks the remote and goes on
  do
    local green = {
      { overall = "no_run" },
      { overall = "success", run = { url = "https://x/run/9" } },
    }
    local TIMEOUT = "git push did not finish within 10 min"
    local late_main = scenario({
      states = green,
      push_fail = { main = { 124, TIMEOUT } },
      remote_refs = { main = SHA },
    })
    eq(late_main.code, 0, "late push of main, arrived: landed")
    has(late_main.text, "reported " .. TIMEOUT .. ", but", "late push of main: says what happened")
    has(late_main.text, "landed on main", "late push of main: ... and that it landed")
    local lost_main = scenario({ states = green, push_fail = { main = { 124, TIMEOUT } } })
    eq(lost_main.code, 1, "late push of main, not arrived: red")
    has(lost_main.text, "failed: " .. TIMEOUT, "late push of main: the time limit, not nil")
    eq(lost_main.text:find("nil", 1, true), nil, "late push of main: never 'nil'")
    local late_check = scenario({
      states = green,
      push_fail = { [CHECK] = { 1, "remote hung up" } },
      remote_refs = { [CHECK] = SHA },
    })
    eq(late_check.code, 0, "failed push of the check branch, arrived: goes on and lands")
    has(late_check.text, "but " .. SHA:sub(1, 7) .. " is there", "failed check push: says so")
    local other = scenario({
      states = green,
      push_fail = { [CHECK] = { 1, "remote hung up" } },
      remote_refs = { [CHECK] = ("f"):rep(40) },
    })
    eq(other.code, land.EXIT_INFRA, "failed check push, the branch on another commit: infra")
    -- main moved on past the commit before land looked (a parallel push on top of ours): landed, not red
    local MOVED_ON = ("d"):rep(40)
    local moved_on = scenario({
      states = green,
      push_fail = { main = { 1, "" } },
      remote_refs = { main = MOVED_ON },
      contains = MOVED_ON,
    })
    eq(moved_on.code, 0, "push of main failed, main moved on past the commit: landed")
    has(moved_on.text, "landed on main", "main moved on past the commit: says it landed")
    -- a push that ends non-zero without a word: the message names the exit code, never an empty reason or nil
    local silent = scenario({ states = green, push_fail = { main = { 128, "" } } })
    eq(silent.code, 1, "silent failed push of main: red")
    has(
      silent.text,
      "failed: exit 128 without a message",
      "silent failed push: names the exit code"
    )
  end

  -- the pre-push hook refused the mark of a push (a second land after a red one, 2026-12-07): once more with a new
  -- mark, saying why; refused twice, it gives up as before
  -- the check branch of an earlier land of the same commit is still there (2026-12-07): a push of it would change
  -- nothing, git hands the hook no refs and no new run starts; land deletes it first and pushes it anew
  do
    local left = scenario({
      states = {
        { overall = "no_run" },
        { overall = "success", run = { url = "https://x/run/8" } },
      },
      remote_refs = { [CHECK] = SHA },
    })
    eq(left.code, 0, "left check branch: landed")
    eq(left.pushes, {
      "push --quiet origin --delete refs/heads/" .. CHECK,
      "push --quiet origin " .. SHA .. ":refs/heads/" .. CHECK,
      "push --quiet origin " .. SHA .. ":refs/heads/main",
      "push --quiet origin --delete refs/heads/" .. CHECK,
    }, "left check branch: deleted, pushed anew (a new run), main, deleted")
    eq(
      left.marks[1],
      { ref = "refs/heads/" .. CHECK },
      "left check branch: the deletion has its own mark"
    )
    has(
      left.text,
      CHECK .. " is there already from an earlier land",
      "left check branch: says so in a line"
    )

    -- its run still goes (a job got no runner and was rerun, 2026-12-22): that run is the verdict, no second one starts
    local going = {
      overall = "running",
      run = { id = 47, status = "in_progress", created_at = "1970-01-01T00:00:00Z" },
    }
    local function ended(overall, os)
      return {
        overall = overall,
        os = os,
        run = {
          id = 47,
          status = "completed",
          created_at = "1970-01-01T00:00:00Z",
          url = "https://x/run/47",
        },
      }
    end
    local MAIN = "push --quiet origin " .. SHA .. ":refs/heads/main"
    local GONE = "push --quiet origin --delete refs/heads/" .. CHECK
    local ANEW = { GONE, "push --quiet origin " .. SHA .. ":refs/heads/" .. CHECK, MAIN, GONE }
    local there = { [CHECK] = SHA }
    local green = { { overall = "success", run = { id = 48, status = "completed" } } }
    local rerun = scenario({
      before = going,
      left = { going, going, ended("success") },
      states = green,
      remote_refs = there,
      luals_step = "luals",
    })
    eq(rerun.code, 0, "left run going: landed on its verdict")
    eq(rerun.pushes, { MAIN, GONE }, "left run going: no deletion before, no new push, no new run")
    eq(rerun.luals_runs, {}, "left run going: nothing goes out, so no LuaLS before it")
    has(rerun.text, "waiting for it, no new run", "left run going: says so")
    has(rerun.text, "https://x/run/47", "left run going: names the run it landed on")

    -- it ends red: that is the verdict of this land, at once (not `no run` after NO_RUN_S)
    local red = scenario({
      before = going,
      left = { going, going, ended("failure", { macos = { state = "failure" } }) },
      states = green,
      remote_refs = there,
    })
    eq(red.code, land.EXIT_RED, "left run going, then red: red")
    eq(red.pushes, { GONE }, "left run going, then red: main does not move, the check branch goes")

    -- again no runner: no verdict again, the check branch stays for the next rerun
    local idle = scenario({
      before = going,
      left = { going, going, ended("no_runner", { macos = { state = "no_runner" } }) },
      states = green,
      remote_refs = there,
    })
    eq(idle.code, land.EXIT_INFRA, "left run going, again no runner: no verdict")
    eq(idle.pushes, {}, "left run going, again no runner: the check branch stays")
    has(idle.text, "gh run rerun 47 --failed", "left run going, again no runner: names the rerun")
    has(
      idle.text,
      "it waits for that run while it goes and lands once it is green (without the rerun it starts a new run)",
      "no runner: the hint says what a second land does"
    )

    -- its check branch is gone (a land that gave up at its deadline once deleted it), the run still goes: the same
    local gone = scenario({ before = going, left = { going, ended("success") }, states = green })
    eq(
      { gone.code, gone.pushes },
      { 0, { MAIN } },
      "run going without its branch: waited for, no new push, nothing to delete"
    )
    has(gone.text, "the run of an earlier land on", "run going without its branch: says so")

    -- main moved: the tip an earlier land rebased is taken again (a new rebase is a new commit and would start a new
    -- run), a new one is kept for the next land
    local OLD, TIP = ("d"):rep(40), ("e"):rep(40)
    local kept = scenario({
      base = OLD,
      kept_rebase = { sha = TIP, fork = BASE, count = 1 },
      states = green,
    })
    eq({ kept.code, kept.rebased, kept.asked }, { 0, {}, TIP }, "kept rebase: its tip is landed")
    has(kept.text, "an earlier land rebased 1 commit(s)", "kept rebase: says so")
    local fresh = scenario({
      base = OLD,
      rebase = { { sha = TIP, fork = BASE, count = 1 } },
      states = green,
    })
    eq({ fresh.code, fresh.kept }, { 0, { { SHA, OLD, TIP } } }, "a new rebase is kept")
    -- a run of the commit on another branch is none of this check branch
    local on_other = scenario({ before = going, states = green })
    eq(#on_other.pushes, 3, "a run going elsewhere: the check branch is pushed")

    -- the run is completed and not green (no rerun was started): pushed anew, as with no run at all
    for _, state in ipairs({ "no_runner", "failure", "cancelled" }) do
      local over = scenario({
        before = ended(state),
        left = { ended(state) },
        states = green,
        remote_refs = there,
      })
      eq({ over.code, over.pushes }, { 0, ANEW }, "left run over (" .. state .. "): pushed anew")
    end

    -- another awaited workflow: waited for with it when each goes or is green there, else both start anew
    local both = scenario({
      also = { "native" },
      before = going,
      left = { going, going, ended("success") },
      left_also = { native = { ended("success") } },
      states = green,
      also_states = { native = green },
      remote_refs = there,
    })
    eq(
      { both.code, both.pushes },
      { 0, { MAIN, GONE } },
      "left run going, native green: waited for"
    )
    local half = scenario({
      also = { "native" },
      before = going,
      left = { going },
      left_also = { native = { ended("failure") } },
      states = green,
      also_states = { native = green },
      remote_refs = there,
    })
    eq({ half.code, half.pushes }, { 0, ANEW }, "left run going, native red: pushed anew")

    local elsewhere = scenario({
      states = { { overall = "success", run = { url = "https://x/run/8" } } },
      remote_refs = { [CHECK] = ("f"):rep(40) },
    })
    eq(
      elsewhere.pushes[1],
      "push --quiet origin " .. SHA .. ":refs/heads/" .. CHECK,
      "a check branch at another commit is not deleted by this step"
    )
  end
  do
    local green = {
      { overall = "no_run" },
      { overall = "success", run = { url = "https://x/run/7" } },
    }
    local REFUSED = table.concat({
      "pre-push: TESTING_LAND_PUSH is set, but this push is not the one testing ci land announced: refused.",
      "  why: no mark /g/testing-land-push-x.json (land writes it before its push and removes it after)",
    }, "\n")
    local again = scenario({
      states = green,
      push_fail = { [CHECK] = { 1, REFUSED, times = 1 } },
    })
    eq(again.code, 0, "hook refused the mark once: the second push with a new mark lands")
    eq(
      again.push_env,
      { "N1", "N2", "N3", "N4" },
      "hook refused the mark once: the second push carries a new nonce"
    )
    has(
      again.text,
      "refused the mark of this push (no mark /g/testing-land-push-x.json",
      "hook refused the mark once: says why"
    )
    local twice = scenario({
      states = green,
      push_fail = { [CHECK] = { 1, REFUSED, times = 2 } },
    })
    eq(twice.code, land.EXIT_INFRA, "hook refused the mark twice: no third try")
    eq(#twice.pushes, 2, "hook refused the mark twice: two pushes of the check branch")
  end

  -- the real git call: a wait that gives no result (a hook process kept the pipes after the kill) is a time limit
  do
    local saved_system = vim.system
    vim.system = function()
      return {
        wait = function()
          return nil
        end,
      }
    end
    local c, _, e = real_git("E:/x", { "push", "origin", "x" })
    vim.system = function()
      return {
        wait = function()
          return { code = 124, signal = 0, stdout = "", stderr = "" }
        end,
      }
    end
    local c2, _, e2 = real_git("E:/x", { "push", "origin", "x" })
    vim.system = saved_system
    eq(c, 124, "git: no result is the time limit (124)")
    has(e, "did not finish within 10 min", "git: ... said so, not nil")
    eq(c2, 124, "git: killed at the limit")
    has(e2, "git push did not finish", "git: ... said so too")
  end

  -- a run GitHub skipped by the marker in the commit text (no run, `skipped`): only documentation may land that way
  do
    local skipped = { overall = "skipped", note = "head commit has the skip marker" }
    local code_change = scenario({ states = { skipped }, changed = { "lua/x.lua", "README.md" } })
    eq(code_change.code, 1, "skipped + code: land stops")
    has(
      code_change.text,
      "skipped by marker in the commit text, but code changed",
      "skipped + code: says why"
    )
    has(code_change.text, "main stays", "skipped + code: ... and that main stays")
    eq(code_change.text:find("landed on", 1, true), nil, "skipped + code: never says landed")
    for _, p in ipairs(code_change.pushes) do
      eq(p:find(":refs/heads/main", 1, true), nil, "skipped + code: main is not pushed")
    end
    -- an empty diff (a commit that changes nothing against main) stops too, but no code changed
    local empty = scenario({ states = { skipped }, changed = {} })
    eq(empty.code, 1, "skipped + empty diff: land stops")
    has(
      empty.text,
      "skipped by marker in the commit text, and the commit changes no file: nothing to land",
      "skipped + empty diff: says so"
    )
    eq(empty.text:find("code changed", 1, true), nil, "skipped + empty diff: no code changed")
    has(empty.text, "main stays", "skipped + empty diff: ... and that main stays")
    for _, p in ipairs(empty.pushes) do
      eq(p:find(":refs/heads/main", 1, true), nil, "skipped + empty diff: main is not pushed")
    end
    local docs = scenario({ states = { skipped }, changed = { "README.md", "docs/CI.md" } })
    eq(docs.code, 0, "skipped + docs only: lands")
    has(
      docs.text,
      "landed on main WITHOUT a hosted run (docs only, skipped by marker)",
      "skipped + docs: says it lands without a hosted run"
    )
    eq(
      docs.text:find("green on the hosted CI", 1, true),
      nil,
      "skipped + docs: never claims a hosted run"
    )
    -- a real run whose jobs were all skipped is a run: lands as green
    local real = scenario({
      states = { { overall = "skipped", run = { url = "https://x/run/2" } } },
      changed = { "lua/x.lua" },
    })
    eq(real.code, 0, "skipped jobs of a real run: lands")
    has(real.text, "green on the hosted CI", "skipped jobs of a real run: as green")
  end

  -- the line of CI-10 can be turned off: in the environment and with vim.g
  do
    local saved_env, saved_g = vim.env.TESTING_CI_HINT, vim.g.testing_ci_hint
    vim.env.TESTING_CI_HINT = "0"
    local quiet = scenario({ states = { { overall = "success" } } })
    vim.env.TESTING_CI_HINT = saved_env
    vim.g.testing_ci_hint = false
    local quiet_g = scenario({ states = { { overall = "success" } } })
    vim.g.testing_ci_hint = saved_g
    eq(quiet.text:find("CI-10:", 1, true), nil, "TESTING_CI_HINT=0: no line of CI-10")
    eq(quiet_g.text:find("CI-10:", 1, true), nil, "vim.g.testing_ci_hint = false: no line of CI-10")
  end

  -- from a linked worktree the check branch carries the repository's name, not the folder's
  do
    local tmp = vim.fs.normalize(vim.fn.tempname())
    vim.fn.mkdir(tmp .. "/myrepo/.git/worktrees/myrepo-topic", "p")
    vim.fn.mkdir(tmp .. "/myrepo-topic", "p")
    local f = assert(io.open(tmp .. "/myrepo-topic/.git", "wb"))
    f:write("gitdir: " .. tmp .. "/myrepo/.git/worktrees/myrepo-topic\n")
    f:close()
    local wt = scenario(
      { states = { { overall = "success", run = { url = "https://x/run/2" } } } },
      { "--root=" .. tmp .. "/myrepo-topic" }
    )
    eq(wt.code, 0, "worktree: landed")
    eq(
      wt.pushes[1],
      "push --quiet origin " .. SHA .. ":refs/heads/ci/myrepo-" .. SHA:sub(1, 12),
      "worktree: the check branch is named after the repository"
    )
    vim.fn.delete(tmp, "rf")
  end

  -- the check branch is a valid ref for every folder name, and an ordinary name stays what it was
  do
    eq(land.check_repo("myrepo"), "myrepo", "check_repo: an ordinary name is unchanged")
    eq(
      land.check_repo("my.repo_x-1"),
      "my.repo_x-1",
      "check_repo: dots, underscores and dashes stay"
    )
    for _, name in ipairs({
      ".tmp-orch-w12-nvim",
      "..",
      "...",
      ".",
      "a..b",
      "x.lock",
      ".lock",
      "a b",
      "a~b^c:d",
      "a@{b",
      "a?b*c[d",
      "",
      "-",
      "é",
      "a\\b",
    }) do
      local branch = ("ci/%s-%s"):format(land.check_repo(name), SHA:sub(1, 12))
      local res = vim
        .system({ "git", "check-ref-format", "refs/heads/" .. branch }, { text = true })
        :wait()
      eq(res.code, 0, ("check_repo(%q): %s is a valid ref name"):format(name, branch))
    end

    local tmp = vim.fs.normalize(vim.fn.tempname())
    vim.fn.mkdir(tmp .. "/.tmp-clone", "p")
    local dot = scenario(
      { states = { { overall = "success", run = { url = "https://x/run/3" } } } },
      { "--root=" .. tmp .. "/.tmp-clone" }
    )
    eq(dot.code, 0, "a clone in a folder with a leading dot: landed")
    eq(
      dot.pushes[1],
      "push --quiet origin " .. SHA .. ":refs/heads/ci/tmp-clone-" .. SHA:sub(1, 12),
      "a clone in a folder with a leading dot: a valid check branch"
    )
    vim.fn.delete(tmp, "rf")
  end

  -- red: main stays, the systems are named
  w = scenario({
    states = {
      { overall = "running" },
      {
        overall = "failure",
        os = {
          ubuntu = { state = "success" },
          macos = { state = "failure", url = "https://x/job/9" },
        },
        run = { url = "https://x/run/2" },
      },
    },
  })
  eq(w.code, 1, "red: exit 1")
  eq(#w.pushes, 2, "red: the check branch and its deletion, no push to main")
  ok(not w.pushes[2]:find(":refs/heads/main", 1, true), "red: main does not move")
  has(w.text, "is red on the hosted CI", "red: says so")
  has(w.text, "macos    failure  https://x/job/9", "red: names the red system")

  -- a job without a runner is no verdict (decided 2026-12-07): exit 3, the check branch stays for the rerun and a
  -- second land, and the rerun command is named; with a real failure besides, it is red as before
  w = scenario({
    states = {
      { overall = "running" },
      {
        overall = "no_runner",
        os = {
          ubuntu = { state = "success" },
          macos = { state = "no_runner" },
        },
        run = { id = 47, url = "https://x/run/47" },
      },
    },
  })
  eq(w.code, land.EXIT_INFRA, "no runner: no verdict, exit 3 (not red)")
  eq(#w.pushes, 1, "no runner: the check branch stays (no deletion), main does not move")
  has(w.text, "no verdict for " .. SHA:sub(1, 7), "no runner: says no verdict")
  has(w.text, "no runner for macos, nothing failed", "no runner: ... names the system")
  has(w.text, "gh run rerun 47 --failed", "no runner: ... and the rerun")
  eq(w.text:find("is red", 1, true), nil, "no runner: never called red")
  w = scenario({
    states = {
      {
        overall = "failure",
        os = {
          ubuntu = { state = "failure", url = "https://x/job/1" },
          macos = { state = "no_runner" },
        },
        run = { url = "https://x/run/5" },
      },
    },
  })
  eq(w.code, 1, "no runner and a failure: red as before")

  -- red while another system still runs: the wait ends at the first red system, and the last line says so (the tail
  -- `windows running` / `run: ...` read like land giving up, m1-review 2026-11-13)
  w = scenario({
    states = {
      {
        overall = "failure",
        os = {
          ubuntu = { state = "failure", url = "https://x/job/1" },
          windows = { state = "running", url = "https://x/job/2" },
        },
        run = { url = "https://x/run/4" },
      },
    },
  })
  eq(w.code, 1, "red, one still running: exit 1")
  eq(
    w.said[#w.said],
    "land: red (ubuntu failure); origin/main does not move, nothing landed",
    "red, one still running: the last line is the verdict with the red system"
  )

  -- all jobs green while the run is still in progress is no verdict: a later job or the conclusion can still be red
  w = scenario({
    states = {
      { overall = "success", run = { status = "in_progress" } },
      { overall = "failure", run = { status = "completed", url = "https://x/run/3" } },
    },
  })
  eq(w.code, 1, "in progress: green jobs of an unfinished run do not land")
  ok(not (w.pushes[2] or ""):find(":refs/heads/main", 1, true), "in progress: main does not move")
  has(w.text, "the run is not completed yet", "in progress: says why it waits")
  w = scenario({
    states = {
      { overall = "success", run = { status = "in_progress" } },
      { overall = "success", run = { status = "completed" } },
    },
  })
  eq(w.code, 0, "in progress: lands once the run is completed")

  -- landing the same commit again (an earlier land was red): its old run is no answer until the new one exists
  local old_red = {
    overall = "failure",
    run = {
      id = 1,
      status = "completed",
      conclusion = "failure",
      url = "https://x/run/old",
      created_at = "1970-01-01T00:00:00Z",
    },
  }
  w = scenario({
    before = old_red,
    states = {
      old_red,
      { overall = "running", run = { id = 2, created_at = "1970-01-01T00:20:00Z" } },
      { overall = "success", run = { id = 2, created_at = "1970-01-01T00:20:00Z" } },
    },
  })
  eq(w.code, 0, "again: the old red run of the commit does not count")
  has(w.text, "only an older run of this commit so far", "again: says why it waits")

  -- no new run for the check branch, only the old red one: give up after NO_RUN_S, saying which run to rerun
  w = scenario({ before = old_red, states = { old_red } })
  eq(w.code, 3, "old red only: exit 3")
  has(w.text, "the only run of the commit is an older one", "old red only: says so")
  has(w.text, "gh run rerun 1", "old red only: ... and how to rerun it")

  -- the commit is green and completed already (an earlier land gave up, or its push of main failed): main moves at
  -- once, no check branch, no second hosted run (found 2026-11-26: only a second `ci land` landed)
  do
    local green = {
      overall = "success",
      run = {
        id = 3,
        status = "completed",
        conclusion = "success",
        branch = "ci/x-aaaa",
        url = "https://x/run/3",
      },
    }
    w = scenario({ before = green, states = { { overall = "no_run" } } })
    eq(w.code, 0, "green before: landed")
    eq(
      w.pushes,
      { "push --quiet origin " .. SHA .. ":refs/heads/main" },
      "green before: only main is pushed, no check branch"
    )
    has(w.text, "green already on the hosted CI on ci/x-aaaa", "green before: says so")
    has(w.text, "https://x/run/3", "green before: names the run")
    -- an also-workflow that is not green yet: the check branch goes up as before
    w = scenario({
      before = green,
      before_also = { native = { overall = "no_run" } },
      also = { "native" },
      states = { green },
      also_states = { native = { { overall = "success" } } },
    })
    eq(w.code, 0, "green before, native not: landed after the wait")
    eq(#w.pushes, 3, "green before, native not: check branch, main, deletion")
  end

  -- GitHub's clock and the machine's differ by minutes: the new run looks older than the push by created_at, but it is
  -- not the run from before (another id), so it is this push's run, not `no_run` until NO_RUN_S
  w = scenario({
    before = old_red,
    states = {
      {
        overall = "running",
        run = { id = 9, status = "in_progress", created_at = "1970-01-01T00:00:00Z" },
      },
      {
        overall = "success",
        run = { id = 9, status = "completed", created_at = "1970-01-01T00:00:00Z" },
      },
    },
  })
  eq(w.code, 0, "clock skew: the new run is told apart by its id")
  eq(w.text:find("only an older run", 1, true), nil, "clock skew: never called an older run")

  -- an earlier run of the commit still runs (pushed elsewhere a moment before): no `no_run` after NO_RUN_S, it is
  -- waited for, and its green completion is the verdict
  do
    local states = {}
    local going = {
      overall = "running",
      run = { id = 5, status = "in_progress", created_at = "1970-01-01T00:00:00Z" },
    }
    for _ = 1, 15 do -- 15 looks of 31 s each: past NO_RUN_S
      states[#states + 1] = going
    end
    states[#states + 1] = {
      overall = "success",
      run = { id = 5, status = "completed", created_at = "1970-01-01T00:00:00Z", branch = "ci/y" },
    }
    w = scenario({ before = going, states = states })
    eq(w.code, 0, "earlier run going: waited for past NO_RUN_S, then landed")
    has(w.text, "an earlier run of this commit still runs", "earlier run going: says so")
    has(
      w.text,
      "an earlier run of this commit on ci/y is green",
      "earlier run going: its green is the verdict"
    )
  end

  -- main moved before: nothing is pushed
  w = scenario({ base = OTHER, states = { { overall = "success" } } })
  eq(w.code, 1, "moved before: exit 1")
  eq(w.pushes, {}, "moved before: nothing pushed")
  has(
    w.text,
    "could not be rebased onto it: no rebase in this scenario",
    "moved before: the rebase failed"
  )
  has(w.text, "Rebase onto origin/main", "moved before: says what to do")

  -- main moved before, the rebase onto it is clean: the rebased tip lands, old and new SHA named; the local verdicts
  -- that hold a land are those of the commits as given (the rebased ones were never checked here)
  local NEW = ("d"):rep(40)
  local NEW_CHECK = CHECK:sub(1, -13) .. NEW:sub(1, 12)
  w = scenario({
    base = OTHER,
    rebase = { { sha = NEW, fork = BASE, count = 2 } },
    states = { { overall = "success" } },
  })
  eq(w.code, 0, "rebased: landed")
  eq(w.rebased, { "origin/main " .. SHA }, "rebased: the commit onto the fetched main")
  eq(w.asked, NEW, "rebased: the hosted CI is asked about the new tip")
  eq(w.pushes, {
    "push --quiet origin " .. NEW .. ":refs/heads/" .. NEW_CHECK,
    "push --quiet origin " .. NEW .. ":refs/heads/main",
    "push --quiet origin --delete refs/heads/" .. NEW_CHECK,
  }, "rebased: the new tip goes to its check branch, then to main")
  has(w.text, "rebased 2 commit(s) onto it, aaaaaaa -> ddddddd", "rebased: names old and new SHA")
  has(
    w.text,
    "git rebase origin/main",
    "rebased: ... and that the branch here is still the old one"
  )
  w = scenario({
    base = OTHER,
    rebase = { { sha = NEW, fork = BASE, count = 1 } },
    verdicts = { [SHA] = { verdict = "regression" } },
    states = { { overall = "success" } },
  })
  eq({ w.code, w.pushes }, { 1, {} }, "rebased: a red local verdict of the old commit holds it")
  eq(w.verdicts_asked, { SHA }, "rebased: ... the verdict of the commit as given")

  -- the rebase conflicts: nothing is pushed, the files are named
  w = scenario({
    base = OTHER,
    rebase = { nil, { conflict = { "lua/a.lua", "README.md" } } },
    states = { { overall = "success" } },
  })
  eq({ w.code, w.pushes }, { 1, {} }, "conflict: exit 1, nothing pushed")
  has(
    w.text,
    "conflicts in lua/a.lua, README.md; nothing changed here",
    "conflict: names the files"
  )

  -- --no-rebase: stops at a main that moved, as before
  w = scenario({ base = OTHER, states = { { overall = "success" } } }, { "--no-rebase" })
  eq(
    { w.code, w.pushes, w.rebased },
    { 1, {}, {} },
    "--no-rebase: exit 1, no rebase, nothing pushed"
  )
  has(w.text, "it moved meanwhile (--no-rebase)", "--no-rebase: says so")

  -- the quick steps before the check branch: a new finding holds, with nothing pushed and no LuaLS after it
  local FORMAT =
    { step = "stylua", file = "lua/x.lua", line = 3, col = vim.NIL, text = "not formatted" }
  w = scenario({
    luals_step = "luals",
    quick = { verdict = "regression", new = { FORMAT }, steps_head = {} },
    quick_says = "ci commit aaaaaaa: stylua, luacheck",
    states = { { overall = "success" } },
  })
  eq({ w.code, w.pushes, w.luals_runs }, { 1, {}, {} }, "quick new: exit 1, nothing pushed")
  eq(w.quick_runs, { { SHA, BASE, false } }, "quick new: the commit against the base")
  has(w.text, "land: ci commit aaaaaaa: stylua, luacheck", "quick new: says what runs")
  has(w.text, "[stylua] lua/x.lua:3: not formatted", "quick new: step, file and line")
  has(w.text, "--no-check lands anyway", "quick new: ... with the way past it")
  -- no result because of the time limit: held too
  w = scenario({
    quick = { verdict = "infra", late = true, problems = { "luacheck was ended" }, new = {} },
    states = { { overall = "success" } },
  })
  eq({ w.code, w.pushes }, { 3, {} }, "quick time limit: exit 3, nothing pushed")
  has(w.text, "luacheck was ended; nothing pushed", "quick time limit: says why")
  -- only what the base has already, or no verdict at all: the land goes on and says so
  w = scenario({
    quick = {
      verdict = "known-red",
      new = {},
      known = { FORMAT },
      kept_steps = { "luacheck" },
      steps_head = { { name = "stylua", state = "red" }, { name = "map", state = "skipped" } },
    },
    states = { { overall = "success" } },
  })
  eq({ w.code, #w.pushes }, { 0, 3 }, "quick old: landed")
  has(
    w.text,
    "nothing new in aaaaaaa (luacheck, stylua; 1 finding(s) origin/main has already)",
    "quick old: says so"
  )
  w = scenario({
    quick = { verdict = "infra", problems = { "no snapshot" }, new = {} },
    states = { { overall = "success" } },
  })
  eq(w.code, 0, "quick no verdict: landed")
  has(w.text, "the quick steps gave no verdict here (no snapshot)", "quick no verdict: says so")
  -- the switches
  w = scenario({
    luals_step = "luals",
    quick = { verdict = "regression", new = { FORMAT } },
    states = { { overall = "success" } },
  }, { "--no-check" })
  eq(
    { w.code, w.quick_runs, w.luals_runs },
    { 0, {}, {} },
    "--no-check: neither quick steps nor LuaLS"
  )
  has(w.text, "not checked here (--no-check)", "--no-check: says so")
  w = scenario({ luals_step = "luals", states = { { overall = "success" } } }, { "--no-luals" })
  eq(
    { w.code, w.quick_runs, w.luals_runs },
    { 0, { { SHA, BASE, true } }, {} },
    "--no-luals: the quick steps still run"
  )

  -- LuaLS kept by `ci commit` for this tree and base: land does not run it again
  w = scenario({ luals_step = "luals", luals_kept = 2, states = { { overall = "success" } } })
  eq({ w.code, w.luals_runs }, { 0, {} }, "luals kept: landed without a LuaLS run of its own")
  eq(w.kept_asked, { SHA .. " " .. BASE }, "luals kept: asked for the commit and the base")
  has(
    w.text,
    "LuaLS: ci commit found nothing new in this tree against bbbbbbb (kept), not run again",
    "luals kept: says so"
  )

  -- LuaLS before the check branch: a finding the base does not have stops the land, in any file, with nothing pushed
  local FINDING = "lua/x.lua:3:7: [Warning] Duplicate field `f`. (duplicate-set-field)"
  local ELSEWHERE =
    "lua/runlog.lua:309:5: [Warning] Cannot assign `string` to `integer`. (assign-type-mismatch)"
  w = scenario({
    luals_step = "luals",
    luals = { 1, "ci: running luals\n  " .. FINDING .. "\nRED" },
    states = { { overall = "success" } },
  })
  eq({ w.code, w.pushes }, { 1, {} }, "luals new: exit 1, nothing pushed")
  eq(w.luals_runs, { "luals " .. SHA }, "luals new: the step on exactly that commit")
  eq(w.luals_bases, { "luals " .. BASE }, "luals new: ... compared with the base")
  has(w.text, FINDING, "luals new: shown")
  has(w.text, "--no-luals lands anyway", "luals new: ... with the way past it")
  -- a new finding outside the files of the land holds it too (runlog.lua, 2026-12-07)
  w = scenario({
    luals_step = "luals",
    luals = { 1, "  " .. ELSEWHERE },
    states = { { overall = "success" } },
  })
  eq({ w.code, w.pushes }, { 1, {} }, "luals new elsewhere: held")
  has(w.text, ELSEWHERE, "luals new elsewhere: shown")
  -- a finding the base has already, also at another line: not new, the land goes on (a red main holds no land)
  w = scenario({
    luals_step = "luals",
    luals = { 1, "  " .. ELSEWHERE },
    luals_base = { 1, "  " .. ELSEWHERE:gsub(":309:5:", ":301:5:") },
    states = { { overall = "success" } },
  })
  eq({ w.code, #w.pushes }, { 0, 3 }, "luals old: landed")
  has(w.text, "no new finding in aaaaaaa; 1 on origin/main already", "luals old: counted")
  -- twice the same finding, once in the base: the second one is new
  w = scenario({
    luals_step = "luals",
    luals = { 1, "  " .. FINDING .. "\n  " .. FINDING:gsub(":3:7:", ":9:7:") },
    luals_base = { 1, "  " .. FINDING },
    states = { { overall = "success" } },
  })
  eq(w.code, 1, "luals twice: the second equal finding is new")
  -- the base could not be checked: every finding holds
  w = scenario({
    luals_step = "luals",
    luals = { 1, "  " .. ELSEWHERE },
    luals_base = { 3, "" },
    states = { { overall = "success" } },
  })
  eq(w.code, 1, "luals no base: held")
  has(
    w.text,
    "could not check the base bbbbbbb (exit 3): every finding counts",
    "luals no base: says so"
  )
  -- red without a finding it can read: held, with the end of the run
  w = scenario({
    luals_step = "luals",
    luals = { 1, "luals: something went wrong" },
    states = { { overall = "success" } },
  })
  eq({ w.code, w.pushes }, { 1, {} }, "luals unreadable red: held")
  has(w.text, "luals: something went wrong", "luals unreadable red: the end of the run shown")
  -- clean: the land goes on, the base is not asked
  w = scenario({ luals_step = "luals", luals = { 0, "" }, states = { { overall = "success" } } })
  eq({ w.code, #w.pushes, w.luals_bases }, { 0, 3, {} }, "luals clean: landed, no look at the base")
  has(w.text, "LuaLS clean on aaaaaaa", "luals clean: says so")
  -- where the check here differs from the hosted luals stage: the version, and always the worktree
  w = scenario({
    luals_step = "luals",
    luals_pinned = "3.18.2",
    luals_here = "3.19.1",
    luals = { 0, "" },
    states = { { overall = "success" } },
  })
  has(
    w.text,
    "land: LuaLS 3.19.1 here, 3.18.2 on the hosted luals stage, a worktree instead of its checkout",
    "luals conditions: another version is named"
  )
  eq(
    land
      .luals_conditions("3.18.2", "3.18.2")
      :match("^LuaLS 3.18.2 as on the hosted luals stage, a worktree") ~= nil,
    true,
    "luals conditions: the same version, the worktree still differs"
  )
  has(
    land.luals_conditions("3.18.2", nil),
    "of unknown version",
    "luals conditions: no version here"
  )
  eq(land.luals_conditions(nil, "3.19.1"), nil, "luals conditions: no luals stage, nothing to say")
  -- ended at its time limit: no result is not "nothing found", so nothing goes out
  w = scenario({ luals_step = "luals", luals = { 124, "" }, states = { { overall = "success" } } })
  eq({ w.code, w.pushes }, { 3, {} }, "luals time limit: exit 3, nothing pushed")
  has(w.text, "was ended at its time limit", "luals time limit: says why")
  has(w.text, "--no-luals lands without the check", "luals time limit: ... and the way past it")
  -- no verdict (a run that could not start): the hosted CI decides, the land goes on
  w = scenario({ luals_step = "luals", luals = { 3, "" }, states = { { overall = "success" } } })
  eq(w.code, 0, "luals no verdict: landed")
  has(w.text, "LuaLS could not check aaaaaaa here (exit 3)", "luals no verdict: says so")
  -- --no-luals: not run
  w = scenario(
    { luals_step = "luals", luals = { 1, FINDING }, states = { { overall = "success" } } },
    { "--no-luals" }
  )
  eq({ w.code, w.luals_runs }, { 0, {} }, "--no-luals: not run, landed")
  -- a luals stage, but nothing to run it with here: one line, the land goes on
  w = scenario({
    luals_why = "lua-language-server is not on PATH",
    states = { { overall = "success" } },
  })
  eq({ w.code, w.luals_runs }, { 0, {} }, "luals not here: landed without a run")
  has(
    w.text,
    "LuaLS not checked here (lua-language-server is not on PATH)",
    "luals not here: says so"
  )
  -- green on the hosted CI already: nothing to check before
  w = scenario({
    luals_step = "luals",
    luals = { 1, FINDING },
    before = { overall = "success", run = { status = "completed" } },
    states = { { overall = "success" } },
  })
  eq(w.luals_runs, {}, "luals: not run for a commit green on the hosted CI already")
  -- the base's check is kept per base commit: the second land on the same base runs LuaLS once, not twice
  do
    local state = vim.fn.tempname() .. "-land-luals"
    local runs, answer = 0, { 1, "  " .. ELSEWHERE }
    -- kept when the report stopped at 200 findings: not taken, the base is checked again
    vim.fn.mkdir(state .. "/testing/land-luals", "p")
    vim.fn.writefile(
      { vim.json.encode({ code = 1, out = "  ... 32 more" }) },
      ("%s/testing/land-luals/%s-luals.json"):format(state, BASE)
    )
    vim.fn.writefile(
      { vim.json.encode({ tree = SHA, base = BASE, step = "luals", old = 200 }) },
      ("%s/testing/land-luals/tree-%s-%s-luals.json"):format(state, SHA, BASE)
    )
    eq(land.luals_kept(state, SHA, BASE, "luals"), nil, "kept from a cut list: does not count")
    eq(land.luals_keep(state, SHA, BASE, "luals", 3), true, "kept now")
    eq(land.luals_kept(state, SHA, BASE, "luals"), 3, "... and read again")
    land.deps.luals_run = function()
      runs = runs + 1
      return answer[1], answer[2]
    end
    eq({ saved.luals_base("/r", BASE, "luals", state) }, { 1, "  " .. ELSEWHERE }, "base: checked")
    eq({ saved.luals_base("/r", BASE, "luals", state) }, { 1, "  " .. ELSEWHERE }, "base: kept")
    eq(runs, 1, "base: LuaLS ran once")
    answer = { 3, "" }
    saved.luals_base("/r", OTHER, "luals", state)
    saved.luals_base("/r", OTHER, "luals", state)
    eq(runs, 3, "base: a run without a verdict is not kept")
    vim.fn.delete(state, "rf")
  end
  -- the step of this repository: it has a luals stage and a step with the luals preset
  if vim.fn.executable("lua-language-server") == 1 then
    eq(saved.luals_step(vim.fn.getcwd()), "luals", "luals step: found in this pipeline")
    eq(
      select(3, saved.luals_step(vim.fn.getcwd())),
      "3.18.2",
      "luals step: the version the hosted stage pins"
    )
  end

  -- main moved while the run went: green, but no push to main; the green tip is rebased for a second round, and a
  -- rebase that fails ends it there
  w = scenario({ moved_after = OTHER, states = { { overall = "success" } } })
  eq(w.code, 1, "moved after: exit 1")
  eq(#w.pushes, 2, "moved after: no push to main")
  has(w.text, "moved meanwhile", "moved after: says so")
  has(w.text, "round 2 of 3", "moved after: a second round")
  eq(
    w.rebased,
    { "origin/main " .. SHA },
    "moved after: the green tip is rebased onto the new main"
  )
  has(w.text, "could not be rebased onto it", "moved after: the failed rebase ends it")

  -- main moved while the run went, the rebase is clean: the new state gets a hosted run of its own and lands on it,
  -- never on the green of the state before it
  do
    local NEW2 = ("e"):rep(40)
    local NEW2_CHECK = CHECK:sub(1, -13) .. NEW2:sub(1, 12)
    w = scenario({
      moves = { OTHER },
      rebases = { { { sha = NEW2, fork = BASE, count = 1 } } },
      verdicts = { [SHA] = { verdict = "clean" } },
      states = { { overall = "success" } },
    })
    eq(w.code, 0, "moved after, rebased: landed in round 2")
    eq(
      w.rebased,
      { "origin/main " .. SHA },
      "moved after, rebased: the green tip onto the new main"
    )
    eq(
      w.pushes,
      {
        "push --quiet origin " .. SHA .. ":refs/heads/" .. CHECK,
        "push --quiet origin --delete refs/heads/" .. CHECK,
        "push --quiet origin " .. NEW2 .. ":refs/heads/" .. NEW2_CHECK,
        "push --quiet origin " .. NEW2 .. ":refs/heads/main",
        "push --quiet origin --delete refs/heads/" .. NEW2_CHECK,
      },
      "moved after, rebased: the old check branch goes, the new state its own check branch, then main"
    )
    eq(w.asked, NEW2, "moved after, rebased: the hosted CI is asked about the rebased state")
    eq(w.looks, 2, "moved after, rebased: one hosted run per round")
    has(
      w.text,
      "aaaaaaa is green, but origin/main moved meanwhile (ccccccc): round 2 of 3, it is rebased onto it and checked anew",
      "moved after, rebased: says so"
    )
    has(w.text, "aaaaaaa -> eeeeeee", "moved after, rebased: old and new SHA")
    eq(
      w.verdicts_asked,
      { SHA },
      "moved after, rebased: the local verdicts held the first round only"
    )
  end

  -- main moved in the moment between the last look and the push of main (2578354, 2026-12-13): GitHub refuses the
  -- push with "cannot lock ref"; that is a main that moved, the next round, not a red end
  do
    local NEW3 = ("6"):rep(40)
    local NEW3_CHECK = CHECK:sub(1, -13) .. NEW3:sub(1, 12)
    local LOCK = "! [remote rejected] "
      .. SHA:sub(1, 7)
      .. " -> main (cannot lock ref 'refs/heads/main': is at "
      .. OTHER:sub(1, 7)
      .. " but expected "
      .. BASE:sub(1, 7)
      .. ")"
    w = scenario({
      moved_by_push = OTHER,
      push_fail = { main = { 1, LOCK, times = 1 } },
      rebases = { { { sha = NEW3, fork = BASE, count = 1 } } },
      states = { { overall = "success" } },
    })
    eq(w.code, 0, "push of main refused, main moved: landed in round 2")
    eq(w.rebased, { "origin/main " .. SHA }, "push refused, main moved: rebased onto the new main")
    eq(w.pushes, {
      "push --quiet origin " .. SHA .. ":refs/heads/" .. CHECK,
      "push --quiet origin " .. SHA .. ":refs/heads/main",
      "push --quiet origin --delete refs/heads/" .. CHECK,
      "push --quiet origin " .. NEW3 .. ":refs/heads/" .. NEW3_CHECK,
      "push --quiet origin " .. NEW3 .. ":refs/heads/main",
      "push --quiet origin --delete refs/heads/" .. NEW3_CHECK,
    }, "push refused, main moved: the rebased state gets its own check branch, then main")
    has(
      w.text,
      "the push to main was refused, origin/main moved meanwhile (ccccccc): " .. LOCK,
      "push refused, main moved: says why"
    )
    has(w.text, "round 2 of 3", "push refused, main moved: a second round")
    -- --no-rebase: stops there, red
    w = scenario({
      moved_by_push = OTHER,
      push_fail = { main = { 1, LOCK, times = 1 } },
      states = { { overall = "success" } },
    }, { "--no-rebase" })
    eq({ w.code, w.rebased }, { 1, {} }, "push refused, main moved, --no-rebase: exit 1, no rebase")
  end

  -- main moves during every run: three rounds, then it stops with main where it is
  do
    local M1, M2, M3 = ("1"):rep(40), ("2"):rep(40), ("3"):rep(40)
    local T1, T2 = ("4"):rep(40), ("5"):rep(40)
    w = scenario({
      moves = { M1, M2, M3 },
      rebases = { { { sha = T1, fork = BASE, count = 1 } }, { { sha = T2, fork = M1, count = 1 } } },
      states = { { overall = "success" } },
    })
    eq(w.code, 1, "moved every round: exit 1")
    eq(#w.rebased, 2, "moved every round: rebased twice (rounds 2 and 3)")
    eq(w.looks, 3, "moved every round: three hosted runs, no fourth")
    for _, p in ipairs(w.pushes) do
      ok(not p:find(":refs/heads/main", 1, true), "moved every round: no push to main: " .. p)
    end
    has(
      w.text,
      "moved meanwhile (3333333) again, after 3 rounds: origin/main does not hold still, nothing landed; land again when it does",
      "moved every round: says so"
    )
  end

  -- --no-rebase: a main that moved while the run went stops it after green, as before
  w = scenario({ moved_after = OTHER, states = { { overall = "success" } } }, { "--no-rebase" })
  eq(
    { w.code, #w.pushes, w.rebased },
    { 1, 2, {} },
    "moved after, --no-rebase: exit 1, no rebase, no main"
  )
  has(
    w.text,
    "moved meanwhile (ccccccc) (--no-rebase): rebase and land again",
    "moved after, --no-rebase: says so"
  )

  -- already there
  w = scenario({ base = SHA, states = { { overall = "success" } } })
  eq({ w.code, #w.pushes }, { 0, 0 }, "already on main: nothing to do")

  -- a workflow without land
  w = scenario({
    workflow = "on:\n  push:\n    branches: [main]\n",
    states = { { overall = "success" } },
  })
  eq({ w.code, #w.pushes }, { 2, 0 }, "no land in the workflow: refused before any push")
  has(w.text, "ci.workflow.land = true", "no land: says how to switch it on")

  -- no run appears: give up after NO_RUN_S, the check branch goes
  w = scenario({ states = { { overall = "no_run" } } })
  eq(w.code, 3, "no run: exit 3")
  has(w.text, "does the pushed workflow run on ci/**", "no run: says why")
  has(w.pushes[#w.pushes], "--delete", "no run: the check branch goes")

  -- a run that does not end: the deadline
  w = scenario({ states = { { overall = "running" } } }, { "--timeout=1" })
  eq(w.code, 3, "deadline: exit 3")
  has(w.text, "no verdict within 1 min", "deadline: says so")

  -- --keep leaves the check branch
  w = scenario({ states = { { overall = "success" } } }, { "--keep" })
  eq(#w.pushes, 2, "keep: no deletion")
  has(w.text, "stays (--keep)", "keep: says so")

  -- check branches an earlier land left behind: the one whose commit is on main goes, before anything else is pushed;
  -- one whose commit is not (a land still waiting, a red one) and one that is no check branch of a commit stay
  local PREFIX = CHECK:gsub("%x+$", "")
  local LANDED, WAITING, ODD = PREFIX .. "bbbbbbbbbbbb", PREFIX .. "cccccccccccc", PREFIX .. "notes"
  w = scenario({
    states = { { overall = "success" } },
    ci_branches = { [LANDED] = BASE, [WAITING] = OTHER, [ODD] = BASE },
  })
  eq(w.code, 0, "sweep: landed")
  eq(
    w.listed,
    PREFIX .. "*",
    "sweep: asks the remote for the check branches of this repository only"
  )
  eq(
    w.pushes[1],
    "push --quiet origin --delete refs/heads/" .. LANDED,
    "sweep: the landed one goes first"
  )
  eq(
    #w.pushes,
    4,
    "sweep: then check branch, main and its deletion; the waiting and the odd one stay"
  )
  has(w.text, LANDED .. " is on origin/main already", "sweep: names the branch it deletes")
  ok(not w.text:find(WAITING, 1, true), "sweep: says nothing of the waiting one")

  -- the commit is main already: the leftovers still go
  w = scenario({
    base = SHA,
    states = { { overall = "success" } },
    ci_branches = { [LANDED] = BASE },
  })
  eq(
    { w.code, w.pushes },
    { 0, { "push --quiet origin --delete refs/heads/" .. LANDED } },
    "sweep: also when there is nothing to land"
  )

  -- --keep leaves them too
  w = scenario(
    { states = { { overall = "success" } }, ci_branches = { [LANDED] = BASE } },
    { "--keep" }
  )
  eq({ w.listed, #w.pushes }, { nil, 2 }, "sweep: --keep does not even look")

  -- ci.workflow.land.also: main moves only when the other workflows of the commit are green too (mdview.nvim's
  -- native.yml beside the generated ci.yml: a red native run did not hold main)
  w = scenario({
    also = { "native" },
    states = { { overall = "success", run = { url = "https://x/run/ci" } } },
    also_states = {
      native = { { overall = "running" }, { overall = "success" } },
    },
  })
  eq(w.code, 0, "also green: landed")
  eq(w.wf_looks.native, 2, "also green: it waited for the other workflow")
  has(w.text, "on " .. CHECK .. " (native): running", "also: the other workflow's state, named")
  has(w.text, "https://x/run/ci", "also green: the run of CI is named")
  eq(
    w.pushes[2],
    "push --quiet origin " .. SHA .. ":refs/heads/main",
    "also green: main moves (the guard push)"
  )
  -- every push of land says so (check branch, main, the deletion): the pre-push hook of the checkout lets it through
  -- on that word (`ci verify` answers `landed`), the working tree of the checkout has no say
  eq(
    w.push_env,
    { "N1", "N2", "N3" },
    "also green: every push of land (check branch, main, deletion) carries the nonce of its mark"
  )

  w = scenario({
    also = { "native" },
    states = { { overall = "success" } },
    also_states = {
      native = {
        { overall = "running" },
        {
          overall = "failure",
          os = { macos = { state = "failure", url = "https://x/job/7" } },
          run = { url = "https://x/run/n" },
        },
      },
    },
  })
  eq(w.code, 1, "also red: exit 1 although CI is green")
  ok(not (w.pushes[2] or ""):find(":refs/heads/main", 1, true), "also red: main does not move")
  has(w.text, "is red in the workflow native", "also red: names the workflow")
  has(w.text, "macos    failure  https://x/job/7", "also red: names the red system")
  eq(
    w.said[#w.said],
    "land: red (native: macos failure); origin/main does not move, nothing landed",
    "also red: the last line names the workflow"
  )

  -- macOS without a runner (`ci.workflow.land.mac_later`, `--mac-later`): Linux and Windows green, the macOS job never
  -- got a runner in two attempts: the commit lands, the macOS check is made up later and written down
  do
    local function mac_run(attempt, mac, extra)
      return vim.tbl_extend("force", {
        overall = mac == "success" and "success" or mac,
        os = {
          ubuntu = { state = "success" },
          windows = { state = "success" },
          macos = { state = mac },
        },
        run = {
          id = 90,
          url = "https://x/run/90",
          status = "completed",
          attempt = attempt,
        },
        owner = "WKDSteve",
        repo = "x",
      }, extra or {})
    end
    -- the pure question: only a macOS job without a runner, Linux and Windows green
    ok(land.mac_only(mac_run(2, "no_runner")), "mac_only: the case")
    ok(not land.mac_only(mac_run(2, "failure")), "mac_only: a macOS job that ran and is red is not")
    ok(
      not land.mac_only(mac_run(2, "success")),
      "mac_only: a green macOS job is not (nothing to make up)"
    )
    local no_windows = mac_run(2, "no_runner")
    no_windows.os.windows = nil
    ok(not land.mac_only(no_windows), "mac_only: Windows missing: never")
    local no_linux = mac_run(2, "no_runner")
    no_linux.os.ubuntu = { state = "running" }
    ok(not land.mac_only(no_linux), "mac_only: Linux not green: never")
    local other_red = mac_run(2, "no_runner")
    other_red.os.other = { state = "failure" }
    ok(not land.mac_only(other_red), "mac_only: another red cell: never")

    -- off (the default): as before, no verdict, no rerun, main stays
    w = scenario({ states = { mac_run(2, "no_runner") } })
    eq(w.code, land.EXIT_INFRA, "mac off: no verdict")
    eq(w.reruns, {}, "mac off: nothing started again")
    eq(#w.pushes, 1, "mac off: the check branch stays, main does not move")

    -- on: the first attempt without a runner is started again, the second one lands it
    w = scenario({
      mac_later = true,
      states = { mac_run(1, "no_runner"), mac_run(2, "no_runner") },
    })
    eq(w.code, 0, "mac on: lands after the second vain attempt")
    eq(w.reruns, { 90 }, "mac on: land started the macOS job once more itself")
    has(w.text, "macOS OPEN", "mac on: says macOS is open")
    has(w.text, "run 90", "mac on: ... with the run")
    has(w.text, "`ci-verified` moves only when it is green too", "mac on: ... and what follows")
    ok(
      vim.tbl_contains(w.pushes, "push --quiet origin " .. SHA .. ":refs/heads/main"),
      "mac on: main moved"
    )
    eq(#w.mac_records, 1, "mac on: written down as open")
    eq(w.mac_records[1].sha, SHA, "mac on: the commit")
    eq(w.mac_records[1].run_id, 90, "mac on: ... and the run")

    -- the first attempt already was the second (somebody ran it again): no rerun of its own
    w = scenario({ mac_later = true, states = { mac_run(2, "no_runner") } })
    eq(w.code, 0, "mac on, attempt 2 at the first look: lands")
    eq(w.reruns, {}, "mac on, attempt 2: no rerun of its own")

    -- the flag does the same as the setting
    w = scenario({ states = { mac_run(2, "no_runner") } }, { "--mac-later" })
    eq(w.code, 0, "--mac-later: lands")

    -- the rerun brings a runner: an ordinary landing, nothing open
    w = scenario({
      mac_later = true,
      states = { mac_run(1, "no_runner"), mac_run(2, "success") },
    })
    eq(w.code, 0, "mac on, the rerun runs: lands")
    lacks(w.text, "OPEN", "mac on, the rerun runs: nothing is open")
    eq(#w.mac_records, 0, "mac on, the rerun runs: nothing written down")

    -- a macOS job that ran and is red holds the land, as always
    w = scenario({ mac_later = true, states = { mac_run(2, "failure") } })
    eq(w.code, land.EXIT_RED, "mac on, macOS red: red")
    eq(w.reruns, {}, "mac on, macOS red: no rerun")
    ok(
      not vim.tbl_contains(w.pushes, "push --quiet origin " .. SHA .. ":refs/heads/main"),
      "mac on, macOS red: main does not move"
    )

    -- Windows missing, or red: never
    local nw = mac_run(2, "no_runner")
    nw.os.windows = nil
    w = scenario({ mac_later = true, states = { nw } })
    eq(w.code, land.EXIT_INFRA, "mac on, no Windows cell: no verdict")
    eq(w.reruns, {}, "mac on, no Windows cell: no rerun")
    local wr = mac_run(2, "no_runner")
    wr.os.windows = { state = "failure" }
    wr.overall = "failure"
    w = scenario({ mac_later = true, states = { wr } })
    eq(w.code, land.EXIT_RED, "mac on, Windows red: red")

    -- another workflow (also) that is not green holds it
    w = scenario({
      mac_later = true,
      also = { "native" },
      states = { mac_run(2, "no_runner") },
      also_states = {
        native = { { overall = "failure", os = { windows = { state = "failure" } } } },
      },
    })
    eq(w.code, land.EXIT_RED, "mac on, another workflow red: red")

    -- the attempts decide, not the number (review 2026-12-23): macOS ran and was red in the first attempt, the second
    -- one got no runner: never
    local function jobs3(ubuntu, mac)
      return {
        { name = "ubuntu", status = "completed", conclusion = ubuntu, labels = {} },
        { name = "windows", status = "completed", conclusion = "success", labels = {} },
        mac,
      }
    end
    local mac_ran_red =
      { name = "macos", status = "completed", conclusion = "failure", labels = {} }
    local mac_none = {
      name = "macos",
      status = "completed",
      conclusion = "cancelled",
      labels = {},
      no_runner = true,
    }
    w = scenario({
      mac_later = true,
      states = { mac_run(2, "no_runner") },
      attempts = { jobs3("success", mac_ran_red), jobs3("success", mac_none) },
    })
    eq(w.code, land.EXIT_INFRA, "mac red first, no runner second: no verdict")
    has(w.text, "ran and was red in an earlier attempt", "mac red first: says why")
    eq(w.reruns, {}, "mac red first: no rerun")
    eq(#w.mac_records, 0, "mac red first: nothing written down")
    ok(
      not vim.tbl_contains(w.pushes, "push --quiet origin " .. SHA .. ":refs/heads/main"),
      "mac red first: main does not move"
    )
    -- Linux red in the first attempt (fail-fast cancelled macOS: that was no vain attempt), macOS without a runner in the
    -- second: one more attempt first, then it lands
    w = scenario({
      mac_later = true,
      states = { mac_run(2, "no_runner"), mac_run(3, "no_runner") },
      attempts = {
        jobs3("failure", mac_none),
        jobs3("success", mac_none),
        jobs3("success", mac_none),
      },
    })
    eq(w.code, 0, "linux red first: lands after one more vain attempt")
    eq(w.reruns, { 90 }, "linux red first: land started the job once more itself")
    eq(w.mac_records[1].attempt, 3, "linux red first: the third attempt")
    -- attempts that cannot be read: no verdict
    w = scenario({
      mac_later = true,
      states = { mac_run(2, "no_runner") },
      attempts_err = true,
    })
    eq(w.code, land.EXIT_INFRA, "attempts unreadable: no verdict")
    has(w.text, "cannot be read", "attempts unreadable: says so")
    eq(w.reruns, {}, "attempts unreadable: no rerun")

    -- the entry is written BEFORE main moves; without it nothing lands
    w = scenario({ mac_later = true, record_fail = true, states = { mac_run(2, "no_runner") } })
    eq(w.code, land.EXIT_INFRA, "no entry: no landing")
    has(w.text, "cannot be written down", "no entry: says why")
    ok(
      not vim.tbl_contains(w.pushes, "push --quiet origin " .. SHA .. ":refs/heads/main"),
      "no entry: main does not move"
    )
    -- the push of main fails: the entry goes again
    w = scenario({
      mac_later = true,
      states = { mac_run(2, "no_runner") },
      push_fail = { main = { 1, "denied" } },
    })
    eq(#w.mac_records, 1, "push fails: the entry was written first")
    eq(w.mac_removed, 1, "push fails: ... and is taken away again")
    ok(w.code ~= 0, "push fails: not landed")

    -- the rerun is refused: no verdict as without the setting
    w = scenario({ mac_later = true, rerun_fail = true, states = { mac_run(1, "no_runner") } })
    eq(w.code, land.EXIT_INFRA, "mac on, rerun refused: no verdict")
    has(w.text, "could not be started again", "mac on, rerun refused: says why")
    eq(#w.mac_records, 0, "mac on, rerun refused: nothing written down")

    -- the macOS job still waits for a runner (2026-12-24): after `mac_wait` minutes the land goes on without it. The
    -- clock of a scenario starts at 1000 s and each look at it takes 31 s
    local MAIN = "push --quiet origin " .. SHA .. ":refs/heads/main"
    local function going_run(mac, extra)
      local r = mac_run(1, mac, extra)
      r.run.status, r.overall = "in_progress", mac
      return r
    end
    local function waiting(created, status, conclusion, completed)
      return {
        name = "macos",
        status = status or "queued",
        conclusion = conclusion,
        labels = { "macos-latest" },
        created_at = created,
        completed_at = completed,
        no_runner = true,
      }
    end
    local AT_0, AT_900 = "1970-01-01T00:00:00Z", "1970-01-01T00:15:00Z"
    ok(land.mac_waits(going_run("queued")), "mac_waits: the case")
    ok(not land.mac_waits(going_run("running")), "mac_waits: a job with its runner is not")
    ok(not land.mac_waits(mac_run(1, "queued")), "mac_waits: a completed run is not")

    -- not yet 30 minutes (15 min before the start of the clock): waited for, up to the limit
    w = scenario({
      mac_later = true,
      states = { going_run("queued") },
      attempts = { jobs3("success", waiting(AT_900)) },
    }, { "--timeout=2" })
    eq(w.code, land.EXIT_INFRA, "mac wait, not yet: no landing")
    ok(not vim.tbl_contains(w.pushes, MAIN), "mac wait, not yet: main does not move")
    has(w.text, "without one the land goes on after 30 min", "mac wait, not yet: says the limit")
    eq(#w.attempts_asked, 1, "mac wait, not yet: the attempts are not asked at every look")
    eq(#w.pushes, 1, "mac wait, not yet: at the deadline the check branch stays, its run goes")
    has(w.text, "land " .. SHA:sub(1, 7) .. " again", "mac wait, not yet: ... and says what to do")

    -- over: it lands, written down as open, with nothing started again
    w = scenario({
      mac_later = true,
      states = { going_run("queued") },
      attempts = { jobs3("success", waiting(AT_900)) },
    })
    eq(w.code, 0, "mac wait over: landed")
    ok(vim.tbl_contains(w.pushes, MAIN), "mac wait over: main moved")
    has(w.text, "no runner in 30 min", "mac wait over: says how long")
    has(w.text, "macOS OPEN", "mac wait over: open")
    eq(#w.mac_records, 1, "mac wait over: written down")
    eq(w.reruns, {}, "mac wait over: no rerun")
    eq(w.cancels, {}, "mac wait over, the branch shows no run: nothing is cancelled")
    has(w.text, "has no run with a macOS job yet", "... and it says that the check run stays")

    -- the branch has its own run with a macOS job: the waiting rest of the check run is cancelled
    local function branch_run(mac)
      return {
        overall = "queued",
        os = { macos = { state = mac or "queued" } },
        run = { id = 91, url = "https://x/run/91", status = "queued" },
        owner = "WKDSteve",
        repo = "x",
      }
    end
    local over = {
      mac_later = true,
      states = { going_run("queued") },
      attempts = { jobs3("success", waiting(AT_900)) },
      main_states = { { overall = "no_run" }, branch_run("skipped"), branch_run() },
    }
    w = scenario(over)
    eq(w.code, 0, "branch run there: landed")
    eq(w.cancels, { 90 }, "branch run there: the check run is cancelled, once")
    eq(w.main_looks, 3, "... not before the branch shows a macOS job of its own")
    has(w.text, "the check run 90 is cancelled", "... and it is said")
    eq(w.mac_records[#w.mac_records].run_id, 91, "... the open entry names the run of the branch")

    w = scenario(vim.tbl_extend("force", over, { cancel_fail = true }))
    eq(w.code, 0, "cancel refused: still landed")
    has(w.text, "could not be cancelled", "... and it is said")
    eq(w.mac_records[#w.mac_records].run_id, 90, "... the entry keeps the run")

    -- the branch's macOS job was cancelled (a newer push overtook it): it makes nothing up, the check run stays
    w = scenario(vim.tbl_extend("force", over, { main_states = { branch_run("cancelled") } }))
    eq({ w.code, w.cancels }, { 0, {} }, "the branch's macOS job is cancelled: not cancelled here")

    -- the macOS job of the check run got its runner in between: it stays
    w = scenario(vim.tbl_extend("force", over, { check_after = going_run("running") }))
    eq({ w.code, w.cancels }, { 0, {} }, "a macOS job that runs is not cancelled")
    -- something besides macOS is open in the check run again: it stays
    local reopened = going_run("queued")
    reopened.os.ubuntu = { state = "running" }
    w = scenario(vim.tbl_extend("force", over, { check_after = reopened }))
    eq({ w.code, w.cancels }, { 0, {} }, "another open system: not cancelled")
    -- another run of the check branch than the one this land waited for: not its own, it stays
    local foreign = going_run("queued")
    foreign.run.id = 77
    w = scenario(vim.tbl_extend("force", over, { check_after = foreign }))
    eq({ w.code, w.cancels }, { 0, {} }, "a run this land did not wait for is not cancelled")

    local looks = 1
    w = scenario({
      mac_later = true,
      mac_wait = 60,
      states = { going_run("queued") },
      attempts = { jobs3("success", waiting(AT_900)) },
    })
    ok(w.code == 0 and w.looks > looks, "mac wait: the setting is a longer limit")
    w = scenario({
      mac_later = true,
      mac_wait = 60,
      states = { going_run("queued") },
      attempts = { jobs3("success", waiting(AT_0)) },
    }, { "--mac-wait=10" })
    eq({ w.code, w.looks }, { 0, 1 }, "mac wait: the flag wins over the setting")

    -- the job has its runner: waited for, and its verdict counts
    w = scenario({
      mac_later = true,
      states = { going_run("running"), going_run("running"), mac_run(1, "success") },
      attempts = { jobs3("success", waiting(AT_0)) },
    }, { "--mac-wait=1" })
    eq({ w.code, w.looks, #w.mac_records }, { 0, 3, 0 }, "mac runs: waited for, nothing open")
    w = scenario({
      mac_later = true,
      states = { going_run("queued"), mac_run(1, "failure") },
      -- the list of jobs is newer than the record: the job just got its runner
      attempts = { jobs3("success", { name = "macos", status = "in_progress", labels = {} }) },
    }, { "--mac-wait=1" })
    eq(w.code, land.EXIT_RED, "mac just started, then red: red")
    ok(not vim.tbl_contains(w.pushes, MAIN), "mac just started, then red: main does not move")

    -- the attempt before waited an hour in vain, the job of this one just got its runner, or is done already
    for _, status in ipairs({ "in_progress", "completed" }) do
      local second = going_run("queued")
      second.run.attempt = 2
      w = scenario({
        mac_later = true,
        states = { second, second, mac_run(2, "success") },
        attempts = {
          jobs3("success", waiting(AT_0, "completed", "cancelled", "1970-01-01T01:00:00Z")),
          jobs3("success", {
            name = "macos",
            status = status,
            conclusion = status == "completed" and "success" or nil,
            labels = {},
          }),
        },
      })
      eq(
        { w.code, w.looks, #w.mac_records },
        { 0, 3, 0 },
        "waited long before, now " .. status .. ": its verdict is waited for"
      )
    end

    -- Linux still runs, or another workflow does: never
    local linux_open = going_run("queued")
    linux_open.os.ubuntu = { state = "running" }
    w = scenario({
      mac_later = true,
      states = { linux_open },
      attempts = { jobs3("success", waiting(AT_0)) },
    }, { "--mac-wait=1", "--timeout=2" })
    eq({ w.code, #w.mac_records }, { land.EXIT_INFRA, 0 }, "mac wait over, Linux open: no landing")
    w = scenario({
      mac_later = true,
      also = { "native" },
      states = { going_run("queued") },
      also_states = { native = { { overall = "running" } } },
      attempts = { jobs3("success", waiting(AT_0)) },
    }, { "--mac-wait=1", "--timeout=2" })
    eq({ w.code, #w.mac_records }, { land.EXIT_INFRA, 0 }, "mac wait over, native open: no landing")

    -- macOS was red in the attempt before: never; and without mac_later the limit means nothing
    local again = going_run("queued")
    again.run.attempt = 2
    w = scenario({
      mac_later = true,
      states = { again },
      attempts = { jobs3("success", mac_ran_red), jobs3("success", waiting(AT_0)) },
    }, { "--mac-wait=1", "--timeout=2" })
    eq({ w.code, #w.mac_records }, { land.EXIT_INFRA, 0 }, "mac wait over, red before: no landing")
    w = scenario({
      states = { going_run("queued") },
      attempts = { jobs3("success", waiting(AT_0)) },
    }, { "--mac-wait=1", "--timeout=2" })
    eq({ w.code, #w.mac_records }, { land.EXIT_INFRA, 0 }, "no mac_later: no landing")
    has(w.text, "--mac-wait counts only with --mac-later", "no mac_later: says so")

    -- cancelled after it waited long enough: no second attempt is needed; `gh run cancel` takes the publish job with it,
    -- which never runs on a check branch (testing.nvim, run 51549810548)
    local cancelled = mac_run(1, "no_runner")
    cancelled.os.other = { state = "no_runner", job = land.PUBLISH_JOB }
    local function with(job, name)
      local list = jobs3("success", job)
      list[4] = {
        name = name,
        status = "completed",
        conclusion = "cancelled",
        labels = {},
        no_runner = true,
      }
      return list
    end
    local long = waiting(AT_0, "completed", "cancelled", "1970-01-01T00:30:00Z")
    w = scenario({
      mac_later = true,
      states = { cancelled },
      attempts = { with(long, land.PUBLISH_JOB) },
    })
    eq({ w.code, w.reruns }, { 0, {} }, "cancelled after 30 min: landed, no second attempt")
    -- a gate without a runner beside it: nothing checked what it checks
    w = scenario({
      mac_later = true,
      states = { cancelled },
      attempts = { with(long, "stylua") },
    })
    eq({ w.code, #w.mac_records }, { land.EXIT_INFRA, 0 }, "a gate without a runner: no landing")
    has(w.text, "the job stylua got no runner either", "a gate without a runner: named")
    local other_gate = mac_run(2, "no_runner")
    other_gate.os.other = { state = "no_runner", job = "stylua" }
    ok(not land.mac_only(other_gate), "mac_only: another job without a runner: never")
    -- the same with two vain attempts that say nothing about the time
    cancelled.run.attempt = 2
    w = scenario({
      mac_later = true,
      states = { cancelled },
      attempts = { jobs3("success", mac_none), with(mac_none, land.PUBLISH_JOB) },
    })
    eq({ w.code, #w.mac_records }, { 0, 1 }, "the publish job cancelled too: lands, macOS open")
    local publish =
      require("lib.nvim.fs.read")("lua/testing/scaffold/templates/ci_publish_job.yml.tpl")
    has(
      publish,
      "name: " .. land.PUBLISH_JOB .. "\n",
      "the publish job has the name of the template"
    )

    for _, bad in ipairs({ "0", "601", "1.5", "x" }) do
      ok(land.parse({ "--mac-wait=" .. bad }) == nil, "--mac-wait=" .. bad .. ": refused")
    end

    -- a commit whose run lacks macOS is never taken as green before the push (`all_green_before`)
    w = scenario({
      before = mac_run(2, "no_runner"),
      states = { mac_run(2, "success") },
    })
    eq(w.code, 0, "before: lands after its own run")
    ok(
      vim.tbl_contains(
        w.pushes,
        "push --quiet origin "
          .. SHA
          .. ":refs/heads/ci/"
          .. require("testing.metrics").repo_name(vim.fn.getcwd())
          .. "-"
          .. SHA:sub(1, 12)
      ),
      "before: a run without macOS is no verdict, the check branch is pushed"
    )

    -- --open-mac: what is open, asked again; green on every system closes the entry
    local entry = {
      repo = "x",
      sha = SHA,
      slug = "WKDSteve/x",
      branch = "main",
      remote = "origin",
      root = "/r",
      run_id = 90,
    }
    local lines
    local removed
    local function say_to(s)
      lines[#lines + 1] = s
    end
    local function open_with(remote, o)
      o = o or {}
      lines, removed = {}, false
      land.deps.mac = {
        read = function()
          return o.entries or { entry }
        end,
        remove = function()
          removed = true
          return true
        end,
      }
      land.deps.remote = remote
      land.deps.git = function(_, args)
        if args[1] == "rev-list" then
          return 0, o.descendants or "", ""
        end
        return 0, "", ""
      end
      land.deps.rerun = function(_, _, id)
        lines.rerun = id
        return 0, ""
      end
      local oargs = assert(land.parse(o.rerun and { "--open-mac", "--rerun" } or { "--open-mac" }))
      local code = land.open_mac(oargs, say_to, "/state")
      return code, table.concat(lines, "\n")
    end
    eq(assert(land.parse({ "--open-mac" })).open_mac, true, "--open-mac: parsed")
    ok(land.parse({ "--rerun" }) == nil, "--rerun alone is refused")

    local code, text = open_with(function()
      return mac_run(2, "no_runner")
    end)
    eq(code, 1, "--open-mac: still open: exit 1")
    has(text, "macOS is OPEN", "--open-mac: says it is open")
    ok(not removed, "--open-mac: an open entry stays")
    eq(lines.rerun, nil, "--open-mac: without --rerun nothing is started")

    code, text = open_with(function()
      return mac_run(2, "no_runner")
    end, { rerun = true })
    eq(code, 1, "--open-mac --rerun: still open: exit 1")
    eq(lines.rerun, 90, "--open-mac --rerun: the run with no runner is started again")
    has(text, "restarted", "--open-mac --rerun: says so")

    code, text = open_with(function()
      return mac_run(2, "failure")
    end, { rerun = true })
    eq(code, 1, "--open-mac: macOS ran and is red: exit 1")
    has(text, "macOS is RED", "--open-mac: red is RED, not OPEN")
    lacks(text, "OPEN", "--open-mac: ... not open")
    eq(lines.rerun, nil, "--open-mac: a red macOS job is never started again")

    -- cancelled with steps (overtaken): no finding, open, and --rerun starts it again
    code, text = open_with(function()
      return mac_run(2, "cancelled")
    end, { rerun = true })
    eq(code, 1, "--open-mac: macOS cancelled: still open")
    has(text, "macOS was cancelled", "--open-mac: cancelled is named")
    ok(not text:find("RED", 1, true), "--open-mac: cancelled is no RED")
    eq(lines.rerun, 90, "--open-mac --rerun: a cancelled run is started again")

    code, text = open_with(function()
      return mac_run(2, "success")
    end)
    eq(code, 0, "--open-mac: green now: exit 0")
    ok(removed, "--open-mac: ... and the entry is dropped")
    has(text, "closed", "--open-mac: says closed")

    -- the macOS job is green while the run as a whole still goes: open, not red; every line names owner/repo, also
    -- for an entry written from a linked worktree (`repo` is that folder's name)
    local worktree_entry = vim.tbl_extend("force", entry, { repo = "x-worktree" })
    for _, rerun in ipairs({ false, true }) do
      code, text = open_with(function()
        local rec = mac_run(2, "success")
        rec.overall = "running"
        return rec
      end, { entries = { worktree_entry }, rerun = rerun })
      eq(code, 1, "--open-mac: macOS green, run not finished: still open")
      has(text, "macOS is OPEN", "--open-mac: ... says open")
      has(text, "the macOS job is green", "--open-mac: ... and that macOS itself is green")
      lacks(text, "RED", "--open-mac: ... not red")
      has(text, "(WKDSteve/x, landed on main)", "--open-mac: the line names owner/repo")
      lacks(text, "x-worktree", "--open-mac: ... not the folder of the worktree")
      ok(not removed, "--open-mac: ... the entry stays")
      eq(lines.rerun, nil, "--open-mac: ... nothing is started again")
    end

    -- a descendant on the branch that is green on every system closes it (its own run was overtaken)
    local DESC = ("d"):rep(40)
    code, text = open_with(function(_, sha)
      return sha == DESC and mac_run(1, "success") or mac_run(2, "no_runner")
    end, { descendants = DESC .. "\n" .. ("c"):rep(40) .. "\n" })
    eq(code, 0, "--open-mac: a green descendant closes the entry")
    ok(removed, "--open-mac: ... the entry is dropped")
    has(text, "descendant ddddddd", "--open-mac: ... and names the descendant")
    -- a descendant that is not green leaves it open
    code = open_with(function()
      return mac_run(2, "no_runner")
    end, { descendants = DESC .. "\n" })
    eq(code, 1, "--open-mac: a descendant that is not green closes nothing")
    ok(not removed, "--open-mac: ... the entry stays")

    code, text = open_with(function()
      return mac_run(2, "no_runner")
    end, { entries = {} })
    eq(code, 0, "--open-mac: nothing open: exit 0")
    has(text, "no commit is open on macOS", "--open-mac: nothing open: says so")
  end

  -- a job without a runner in the first workflow does not hide a red later one: red wins (exit 1); no verdict (exit 3)
  -- only when nothing is red, and only once no workflow still runs (review-welle7b, 2026-12-08)
  local no_runner_ci = {
    overall = "no_runner",
    os = { ubuntu = { state = "success" }, macos = { state = "no_runner" } },
    run = { id = 47, url = "https://x/run/47", status = "completed" },
  }
  w = scenario({
    also = { "native" },
    states = { no_runner_ci },
    also_states = {
      native = {
        {
          overall = "failure",
          os = { windows = { state = "failure", url = "https://x/job/8" } },
          run = { url = "https://x/run/n" },
        },
      },
    },
  })
  eq(w.code, 1, "no runner in CI, native red: red wins, exit 1")
  has(
    w.text,
    "is red in the workflow native",
    "no runner in CI, native red: names the red workflow"
  )
  eq(
    w.text:find("nothing failed", 1, true),
    nil,
    "no runner in CI, native red: never 'nothing failed'"
  )
  eq(
    w.said[#w.said],
    "land: red (native: windows failure); origin/main does not move, nothing landed",
    "no runner in CI, native red: the last line names the red workflow"
  )

  w = scenario({
    also = { "native" },
    states = { no_runner_ci },
    also_states = { native = { { overall = "running" }, { overall = "success" } } },
  })
  eq(w.code, land.EXIT_INFRA, "no runner in CI, native green: no verdict, exit 3")
  eq(w.wf_looks.native, 2, "no runner in CI, native green: it waited for native to finish")
  eq(#w.pushes, 1, "no runner in CI, native green: the check branch stays, main does not move")
  has(
    w.text,
    "no runner for macos, nothing failed",
    "no runner in CI, native green: names the system"
  )

  w = scenario({
    also = { "native" },
    states = { no_runner_ci },
    also_states = {
      native = {
        { overall = "running" },
        { overall = "running" },
        {
          overall = "failure",
          os = { macos = { state = "failure", url = "https://x/job/9" } },
          run = { url = "https://x/run/n" },
        },
      },
    },
  })
  eq(w.code, 1, "no runner in CI, native running then red: it waits, then red")
  eq(w.wf_looks.native, 3, "no runner in CI, native running: waited for native")
  eq(
    w.text:find("nothing failed", 1, true),
    nil,
    "no runner in CI, native running: never 'nothing failed'"
  )

  -- the deadline while native still runs beside a job without a runner: no verdict, the check branch stays
  w = scenario({
    also = { "native" },
    states = { no_runner_ci },
    also_states = { native = { { overall = "running" } } },
  }, { "--timeout=1" })
  eq(w.code, land.EXIT_INFRA, "no runner in CI, native runs past the deadline: exit 3")
  eq(#w.pushes, 1, "no runner in CI, native runs past the deadline: the check branch stays")
  has(w.text, "no verdict within 1 min", "no runner in CI, native runs past the deadline: says so")

  -- the same inside one run: a job without a runner while other jobs of the run still go is no answer yet
  w = scenario({
    states = {
      {
        overall = "no_runner",
        os = { macos = { state = "no_runner" }, ubuntu = { state = "running" } },
        run = { id = 48, status = "in_progress" },
      },
      {
        overall = "failure",
        os = {
          macos = { state = "no_runner" },
          ubuntu = { state = "failure", url = "https://x/job/3" },
        },
        run = { id = 48, status = "completed" },
      },
    },
  })
  eq(w.code, 1, "no runner while the run goes on: waits, then red")
  eq(w.looks, 2, "no runner while the run goes on: looked again")
  eq(
    w.text:find("nothing failed", 1, true),
    nil,
    "no runner while the run goes on: never 'nothing failed'"
  )

  -- --also adds one; a workflow named twice is waited for once
  w = scenario({
    also = { "native" },
    states = { { overall = "success" } },
    also_states = { native = { { overall = "success" } }, release = { { overall = "success" } } },
  }, { "--also=Native,release" })
  eq(w.code, 0, "--also: landed")
  eq(w.asked_wf, { "native", "release" }, "--also: each workflow once, names without case")

  -- the other workflow never runs on ci/**: give up, naming it
  w = scenario({
    also = { "native" },
    states = { { overall = "success" } },
    also_states = { native = { { overall = "no_run" } } },
  })
  eq(w.code, 3, "also no run: exit 3")
  has(w.text, "no run of the workflow native", "also no run: names it")

  -- an unreadable .testing.lua: nothing is pushed (it must not land without the workflows it names)
  w = scenario({ also_err = "not trusted", states = { { overall = "success" } } })
  eq({ w.code, #w.pushes }, { 2, 0 }, "also unreadable: refused before any push")
  has(w.text, "not trusted", "also unreadable: says why")

  -- the real reader: ci.workflow.land.also of the checkout
  do
    local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-land-also"
    vim.fn.mkdir(tmp, "p")
    local f = assert(io.open(tmp .. "/.testing.lua", "wb"))
    f:write("return { ci = { workflow = { name = 'x.nvim', land = { also = { 'native' } } } } }\n")
    f:close()
    eq({ saved.also(tmp) }, { { "native" } }, "also: read from ci.workflow.land.also")
    f = assert(io.open(tmp .. "/.testing.lua", "wb"))
    f:write("return { ci = { workflow = { name = 'x.nvim', land = true } } }\n")
    f:close()
    eq({ saved.also(tmp) }, { {} }, "also: none with land = true")
    vim.fn.delete(tmp, "rf")
  end
  do
    local no_args, problem = land.parse({ "--also=a;b" })
    eq(no_args, nil, "args: --also takes workflow names only")
    has(problem, "--also", "args: ... names the option")
  end

  -- the arguments
  eq(land.parse({}).rev, "HEAD", "args: HEAD by default")
  eq(land.parse({ "abc", "--branch=dev" }).branch, "dev", "args: another branch")
  local none, why = land.parse({ "a", "b" })
  eq(none, nil, "args: two commits")
  has(why, "one commit at a time", "args: ... refused")
  none, why = land.parse({ "--timeout=0" })
  eq(none, nil, "args: a timeout below one minute")
  has(why, "--timeout", "args: ... names the option")
  none, why = land.parse({ "--branch=--x" })
  eq(none, nil, "args: an option is no branch")
  ok(why ~= nil, "args: ... and says why")

  land.deps = saved

  -- scripts/test.sh puts its --state-dir in front of the subcommand: land, remote and overview are still found, and
  -- the state directory goes with them (found 2026-11-16: `scripts/test.sh ci land` printed the usage of `testing ci`)
  for _, sub in ipairs({ "land", "remote", "overview" }) do
    local mod = require("testing.ci." .. sub)
    local real = mod.main
    local seen
    mod.main = function(argv)
      seen = argv
      return 0
    end
    local code1 = require("testing.ci").main({ "--state-dir", "/st", sub, "--keep" }, { env = {} })
    local got1 = seen
    seen = nil
    local code2 = require("testing.ci").main({ "--state-dir=/st", sub }, { env = {} })
    local got2 = seen
    mod.main = real
    eq(code1, 0, sub .. ": --state-dir <dir> in front: dispatched")
    eq(
      got1,
      { "--state-dir=/st", "--keep" },
      sub .. ": ... with the state directory and its own arguments"
    )
    eq(code2, 0, sub .. ": --state-dir=<dir> in front: dispatched")
    eq(got2, { "--state-dir=/st" }, sub .. ": ... with the state directory")
  end

  -- a red local verdict holds the land before anything is pushed (a pipe once hid the exit code of a red quick run)
  do
    local GREEN = { { overall = "success", run = { url = "https://x/run/1" } } }
    local red = scenario({
      states = GREEN,
      verdicts = { [SHA] = { verdict = "regression", quick = true, path = "/state/x.json" } },
    })
    eq(red.code, 1, "local red: held")
    eq(red.pushes, {}, "local red: nothing pushed")
    has(red.text, "REGRESSION quick", "local red: the verdict named")
    has(red.text, "--ignore-local", "local red: ... and the way past it")
    eq(red.verdicts_asked, { SHA }, "local red: the commit was asked about")

    local unc = scenario({ states = GREEN, verdicts = { [SHA] = { verdict = "unclassified" } } })
    eq(unc.code, 1, "local unclassified: held too")

    local forced = scenario({
      states = GREEN,
      verdicts = { [SHA] = { verdict = "regression", path = "/state/x.json" } },
    }, { "--ignore-local" })
    eq(forced.code, 0, "--ignore-local: landed")
    eq(forced.verdicts_asked, {}, "--ignore-local: no verdict read")

    for _, v in ipairs({ "clean", "known-red", "flaky" }) do
      local fine = scenario({ states = GREEN, verdicts = { [SHA] = { verdict = v } } })
      eq(fine.code, 0, v .. ": lands")
    end
    eq(scenario({ states = GREEN }).code, 0, "no local verdict: lands (the hosted CI checks it)")

    -- several commits, oldest first: a later clean commit is the fix of an earlier red one, a known-red one is not
    local A, B = ("d"):rep(40), ("e"):rep(40)
    local fixed = scenario({
      states = GREEN,
      range = { A, SHA },
      verdicts = { [A] = { verdict = "regression" }, [SHA] = { verdict = "clean" } },
    })
    eq(fixed.code, 0, "range: red, then a clean commit: lands")
    eq(fixed.verdicts_asked, { A, SHA }, "range: every commit was asked about")
    local still = scenario({
      states = GREEN,
      range = { A, B, SHA },
      verdicts = {
        [A] = { verdict = "regression", quick = true },
        [B] = { verdict = "known-red" },
      },
    })
    eq(still.code, 1, "range: red, then known-red and an unchecked tip: held")
    has(still.text, A:sub(1, 7) .. " REGRESSION quick", "range: ... naming the red commit")
    eq(still.pushes, {}, "range: ... nothing pushed")
  end

  -- the walk itself
  do
    local function red(list)
      local out = {}
      for _, it in ipairs(land.still_red(list)) do
        out[#out + 1] = it.sha
      end
      return out
    end
    local function v(sha, verdict)
      return { sha = sha, kept = verdict and { verdict = verdict } or nil }
    end
    eq(red({}), {}, "walk: nothing")
    eq(red({ v("a", "regression") }), { "a" }, "walk: one red")
    eq(red({ v("a", "regression"), v("b", "clean") }), {}, "walk: fixed by a clean one")
    eq(red({ v("a", "clean"), v("b", "unclassified") }), { "b" }, "walk: red after clean")
    eq(
      red({ v("a", "regression"), v("b", "flaky"), v("c"), v("d", "regression") }),
      { "a", "d" },
      "walk: flaky and unchecked leave it red, both red ones named"
    )
  end

  -- the newest kept result of a commit wins, from any project below the state directory (the real function: `saved`
  -- is `land.deps` itself since the `also` block, so the scenarios above replaced its copy)
  do
    land.deps.local_verdict = real_local_verdict
    local state = vim.fs.normalize(vim.fn.tempname()) .. "-land-verdicts"
    local function keep(project, name, verdict, mtime)
      local dir = state .. "/testing/" .. project .. "/ci-commit"
      vim.fn.mkdir(dir, "p")
      local path = dir .. "/" .. name
      local f = assert(io.open(path, "wb"))
      f:write(vim.json.encode({ sha = SHA, verdict = verdict, quick = true }))
      f:close()
      vim.uv.fs_utime(path, mtime, mtime)
      return path
    end
    local function newest()
      local v = land.deps.local_verdict(state, SHA)
      return v and v.verdict or "none"
    end
    eq(newest(), "none", "kept: none")
    keep("proj-111", SHA .. "-aaa.json", "regression", 1000)
    eq(newest(), "regression", "kept: the one red result")
    keep("proj-wt-222", SHA .. "-wslbbb.json", "clean", 2000)
    eq(
      newest(),
      "clean",
      "kept: a newer clean check of another project (a worktree, WSL2) lets it go"
    )
    keep("proj-111", SHA .. "-ccc.json", "regression", 3000)
    eq(newest(), "regression", "kept: ... until it is red again")
    keep("proj-111", OTHER .. "-ddd.json", "clean", 4000)
    eq(newest(), "regression", "kept: another commit is not read")
    vim.fn.delete(state, "rf")
    land.deps.local_verdict = real_local_verdict
  end
end
