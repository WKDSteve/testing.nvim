-- TESTS/testing/ci_land_rebase_spec.lua -- `testing ci land` onto a main that moved: `land.rebase` with real git in a
-- temporary repository. A clean rebase gives a new tip on top of main and leaves the checkout (HEAD, working tree,
-- worktree list) as it was; a conflict names its files and leaves nothing behind; a merge in the range is refused; a
-- signed commit whose rebased one is not `G` fails the rebase.
-- It starts git (fixture repositories in the temp directory): the key holds git's version and configuration (reviewed
-- 2026-12-12).
-- @cache-allow spawn

---@diagnostic disable: need-check-nil, missing-fields

return function(H)
  local ok = H.ok
  local function eq(a, b, msg)
    return ok(
      vim.deep_equal(a, b),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(b), vim.inspect(a))
    )
  end

  local land = require("testing.ci.land")

  -- the fixture must not see this machine's git configuration (a device key that signs, a global hooks folder)
  local empty_config = vim.fn.tempname() .. "-gitconfig"
  vim.fn.writefile({}, empty_config)
  local names = {
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_NOSYSTEM",
    "GIT_AUTHOR_NAME",
    "GIT_AUTHOR_EMAIL",
    "GIT_COMMITTER_NAME",
    "GIT_COMMITTER_EMAIL",
  }
  local saved_env = {}
  for _, n in ipairs(names) do
    saved_env[n] = vim.env[n] or false
  end
  vim.env.GIT_CONFIG_GLOBAL = empty_config
  vim.env.GIT_CONFIG_NOSYSTEM = "1"
  vim.env.GIT_AUTHOR_NAME, vim.env.GIT_AUTHOR_EMAIL = "t", "t@t"
  vim.env.GIT_COMMITTER_NAME, vim.env.GIT_COMMITTER_EMAIL = "t", "t@t"

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-land-rebase-spec"
  local root = base .. "/repo"
  vim.fn.mkdir(root, "p")
  local git = land.deps.git
  local function g(...)
    local c, o, e = git(root, { ... })
    ok(c == 0, ("git %s: %s"):format(table.concat({ ... }, " "), e))
    return vim.trim(o)
  end
  local function write(name, text)
    vim.fn.writefile(vim.split(text, "\n"), root .. "/" .. name)
  end
  local function commit(name, text, msg)
    write(name, text)
    g("add", name)
    g("commit", "-q", "-m", msg)
    return g("rev-parse", "HEAD")
  end
  local function worktrees()
    return #vim.split(g("worktree", "list", "--porcelain"):gsub("\n\n", "\0"), "\0")
  end

  local fine, err = pcall(function()
    g("init", "-q", "-b", "main")
    commit("a.txt", "a", "a")
    local fork = commit("b.txt", "b", "b")
    -- the commits to land, on a branch of their own (the checkout's HEAD)
    g("checkout", "-q", "-b", "feat")
    commit("a.txt", "a feat", "feat 1")
    local feat = commit("c.txt", "c", "feat 2")
    -- another session landed meanwhile: main moved, in other files
    g("checkout", "-q", "main")
    local moved = commit("b.txt", "b main", "main moved")
    g("checkout", "-q", "feat")
    write("dirty.txt", "another session's edit")

    local done, failed = land.rebase(root, "main", feat, git)
    ok(done ~= nil, "clean: rebased (" .. vim.inspect(failed) .. ")")
    eq(done and done.count, 2, "clean: both commits")
    eq(done and done.fork, fork, "clean: the old merge-base")
    eq(g("rev-parse", done.sha .. "~2"), moved, "clean: the new tip sits on the main that moved")
    eq(g("show", done.sha .. ":a.txt"), "a feat", "clean: with the commits' change")
    eq(g("show", done.sha .. ":b.txt"), "b main", "clean: ... and main's")
    eq(g("rev-parse", "HEAD"), feat, "clean: the checkout's HEAD stays")
    eq(g("branch", "--show-current"), "feat", "clean: ... on its branch")
    eq(g("status", "--porcelain"), "?? dirty.txt", "clean: the working tree is untouched")
    eq(worktrees(), 1, "clean: the worktree of the rebase is gone")

    -- the tip is kept for a second land of the same commit onto the same main, and only for that
    local state = base .. "/state"
    eq(land.rebased_tip(root, state, feat, moved, git), nil, "kept: nothing before the first land")
    land.keep_rebased(state, feat, moved, done --[[@as table]])
    eq(land.rebased_tip(root, state, feat, moved, git), done, "kept: the same tip again")
    eq(land.rebased_tip(root, state, feat, fork, git), nil, "kept: another base is another rebase")
    land.keep_rebased(state, feat, moved, { sha = feat, fork = fork, count = 2 })
    eq(
      land.rebased_tip(root, state, feat, moved, git),
      nil,
      "kept: a tip not on that main is refused"
    )
    land.keep_rebased(state, feat, moved, { sha = ("0"):rep(40), fork = fork, count = 2 })
    eq(
      land.rebased_tip(root, state, feat, moved, git),
      nil,
      "kept: a commit that is gone is refused"
    )

    -- a conflict: the file is named, the rebase is aborted, nothing changed
    g("checkout", "-q", "-b", "clash", fork)
    local clash = commit("b.txt", "b clash", "clash")
    done, failed = land.rebase(root, "main", clash, git)
    eq(done, nil, "conflict: no tip")
    eq(failed and failed.conflict, { "b.txt" }, "conflict: names the file")
    eq(g("rev-parse", "HEAD"), clash, "conflict: HEAD stays")
    eq(g("status", "--porcelain"), "?? dirty.txt", "conflict: the working tree is untouched")
    eq(worktrees(), 1, "conflict: the worktree of the rebase is gone")

    -- a merge in the commits to land: not rebased (a rebase would drop it)
    g("checkout", "-q", "-b", "merged", fork)
    commit("d.txt", "d", "d")
    g("merge", "-q", "--no-ff", "-m", "merge feat", feat)
    local merged = g("rev-parse", "HEAD")
    done, failed = land.rebase(root, "main", merged, git)
    eq(done, nil, "merge: no tip")
    ok(
      failed and tostring(failed.problem):find("contain a merge", 1, true) ~= nil,
      "merge: says why: " .. vim.inspect(failed)
    )
    eq(worktrees(), 1, "merge: no worktree was made")

    -- signed commits must come out signed and good: git that signs nothing (no key here) fails the rebase
    local function signing_git(dir, args)
      if args[1] == "log" and args[2] == "--format=%G?" then
        local range = args[3]
        -- the commits as given carry a good signature, the rebased ones none
        local c, o = git(dir, { "rev-list", range })
        local n = #vim.split(vim.trim(o), "%s+", { trimempty = true })
        local mark = range:sub(-#feat) == feat and "G" or "N"
        return c, (mark .. "\n"):rep(n), ""
      end
      return git(dir, args)
    end
    done, failed = land.rebase(root, "main", feat, signing_git)
    eq(done, nil, "signed: a rebased commit without a good signature fails")
    ok(
      failed and tostring(failed.problem):find("not all signed", 1, true) ~= nil,
      "signed: says why: " .. vim.inspect(failed)
    )
    eq(worktrees(), 1, "signed: the worktree of the rebase is gone")
  end)
  for n, v in pairs(saved_env) do
    vim.env[n] = v or nil
  end
  vim.fn.delete(base, "rf")
  vim.fn.delete(empty_config)
  ok(fine, "rebase spec: " .. tostring(err))
end
