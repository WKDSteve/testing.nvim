-- TESTS/testing/trust_worktree_spec.lua -- a linked git worktree inherits the trust of its main checkout
-- (`testing.trust`, docs/CONFIG.md "Workspace trust", way `worktree`): only a worktree git and the back link confirm,
-- only from a main checkout trusted by TESTING_TRUST_ROOTS or the store, and through the store only with the
-- `.testing.lua` that checkout was trusted with; a plain subdirectory, a borrowed `.git` file, a worktree of an untrusted
-- repository and a git that does not answer stay refused (fail closed). Starts git.

---@diagnostic disable: missing-fields
-- the case body is the guard: an assertion before each use proves the value, and a nil raises and fails the case
---@diagnostic disable: need-check-nil

return function(H)
  local trust = require("testing.trust")
  local eq, ok = H.eq, H.ok

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-trust-wt"
  vim.fn.mkdir(base, "p")
  local store = base .. "/state/trust.json"

  ---@param path string
  ---@param text string
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  local function git(cwd, ...)
    return vim
      .system(
        { "git", "-c", "user.name=t", "-c", "user.email=t@example.com", ... },
        { cwd = cwd, text = true }
      )
      :wait()
  end

  ---A repository with a committed `.testing.lua` and a linked worktree of it.
  ---@param name string
  ---@return string main
  ---@return string wt
  local function repo(name)
    local main = base .. "/" .. name
    vim.fn.mkdir(main, "p")
    eq(git(main, "init", "-q").code, 0, name .. ": git init")
    -- the worktree's checkout must be byte-equal to the file written here (no CRLF conversion)
    git(main, "config", "core.autocrlf", "false")
    put(main .. "/.testing.lua", "return { plugin = '" .. name .. "' }\n")
    git(main, "add", ".testing.lua")
    eq(git(main, "commit", "-q", "--no-gpg-sign", "-m", "a").code, 0, name .. ": a commit")
    local wt = base .. "/" .. name .. "-wt"
    eq(git(main, "worktree", "add", "-q", "--detach", wt).code, 0, name .. ": git worktree add")
    return main, wt
  end

  ---@param extra? table
  ---@return Testing.Trust.Ctx
  local function ctx(extra)
    return vim.tbl_extend("force", { env = {}, store = store }, extra or {})
  end

  local saved_git = trust.io.git
  local ok_all, err = pcall(function()
    local main, wt = repo("main")

    -- a spy on the git seam: the gate starts git in a root only once its main checkout is trusted
    -- one fake for the whole spec (set once: LuaLS duplicate-set-field), its answer swapped by `git_answer`
    local git_calls, git_answer = 0, "real"
    trust.io.git = function(dir, args)
      git_calls = git_calls + 1
      if git_answer == "none" then
        return nil
      elseif git_answer == "timeout" then
        return nil, "timed out after 10000 ms"
      elseif git_answer == "slow-once" then
        git_answer = "real"
        return nil, "timed out after 10000 ms"
      elseif git_answer == "exit" then
        return nil, "exit 128: fatal: not a git repository"
      elseif git_answer == "empty" then
        return ""
      elseif git_answer == "raise" then
        error("boom")
      end
      return saved_git(dir, args)
    end

    -- --------------------------------------------------------------- an untrusted main checkout
    local d = trust.decide(wt, ctx())
    eq(d.trusted, false, "a worktree of an untrusted main checkout is refused")
    eq(d.why, "unknown", "untrusted main: unknown")
    eq(d.main, trust.key(main), "the main checkout is found through the link files")
    eq(git_calls, 0, "an untrusted main checkout: git never starts in the worktree")

    -- --------------------------------------------------------------- main trusted through the store
    eq((trust.add(main, ctx())), true, "trust the main checkout")
    d = trust.decide(wt, ctx())
    eq(d.trusted, true, "a worktree of a trusted main checkout is trusted")
    eq(d.how, "worktree", "how = worktree")
    eq(git_calls, 1, "a trusted main checkout: git confirms the link once")
    eq(d.main_how, "store", "its main checkout is trusted by the store")
    eq(d.entry and d.entry.root, trust.key(main), "the entry is that of the main checkout")
    eq(trust.decide(main, ctx()).how, "store", "the main checkout itself stays store")

    -- the worktree asked for through a symlink (macOS: `/var` is `/private/var`; Windows: a junction) is the same one
    local link = base .. "-link"
    eq(
      vim.uv.fs_symlink(base, link, { junction = true, dir = true }),
      true,
      "a symlink to the base"
    )
    local via = trust.decide(link .. "/main-wt", ctx())
    eq(via.how, "worktree", "through a symlink: the worktree still inherits")
    eq(via.main, trust.key(main), "through a symlink: the resolved main checkout")
    if not vim.uv.fs_unlink(link) then
      vim.uv.fs_rmdir(link)
    end

    -- the trust command names the way
    local out = {}
    local code = trust.main({ "check", wt }, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function() end,
    }, ctx())
    eq(code, 0, "trust check: a worktree of a trusted checkout exits 0")
    ok(
      table.concat(out, "\n"):find("worktree of", 1, true) ~= nil,
      "trust check names the main checkout (got " .. table.concat(out, "\n") .. ")"
    )

    -- --------------------------------------------------------------- a .testing.lua changed in the worktree
    put(wt .. "/.testing.lua", "return { plugin = 'changed' }\n")
    d = trust.decide(wt, ctx())
    eq(d.trusted, false, "a worktree whose .testing.lua differs is refused")
    eq(d.why, "worktree_changed", "changed in the worktree: worktree_changed")
    ok(
      trust.refusal(wt, d):find("worktree of", 1, true) ~= nil,
      "the refusal says it is a worktree whose file differs"
    )
    put(wt .. "/.testing.lua", "return { plugin = 'main' }\n")
    eq(trust.decide(wt, ctx()).trusted, true, "the original file trusts again")

    -- the commit gate holds the worktree to the file its main checkout was trusted with
    local prev = trust.arm(ctx())
    eq(
      trust.check_commit_file(wt, "return { plugin = 'main' }\n"),
      nil,
      "commit gate: the trusted file passes"
    )
    ok(
      (trust.check_commit_file(wt, "return { plugin = 'evil' }\n") or ""):find(
        trust.REFUSED,
        1,
        true
      ) ~= nil,
      "commit gate: another file in a worktree commit is refused"
    )
    eq(trust.check(wt), nil, "the armed gate lets the worktree run")
    trust.arm(prev)

    -- --------------------------------------------------------------- a plain subdirectory inherits nothing
    local sub = main .. "/sub"
    vim.fn.mkdir(sub, "p")
    d = trust.decide(sub, ctx())
    eq(d.trusted, false, "a subdirectory of a trusted checkout that is no worktree is refused")
    eq(d.main, nil, "a subdirectory has no main checkout")

    -- --------------------------------------------------------------- a borrowed .git file
    local fake = base .. "/fake"
    put(fake .. "/.git", "gitdir: " .. trust.key(main) .. "/.git/worktrees/main-wt\n")
    put(fake .. "/.testing.lua", "return { plugin = 'main' }\n")
    git_calls = 0
    d = trust.decide(fake, ctx())
    eq(d.trusted, false, "a .git file naming a trusted repository's worktree is refused")
    eq(git_calls, 0, "a borrowed .git file: git never starts")
    ok(
      table.concat(d.notes, "\n"):find("does not name it back", 1, true) ~= nil,
      "the borrowed link is named (got " .. table.concat(d.notes, " | ") .. ")"
    )

    -- --------------------------------------------------------------- a worktree of an untrusted repository
    local _, other_wt = repo("other")
    git_calls = 0
    d = trust.decide(other_wt, ctx())
    eq(d.trusted, false, "a worktree of another, untrusted repository is refused")
    eq(git_calls, 0, "a worktree of an untrusted repository: git never starts")

    -- --------------------------------------------------------------- main trusted through TESTING_TRUST_ROOTS
    eq(trust.revoke(main, ctx()), true, "revoke the main checkout")
    eq(trust.decide(wt, ctx()).trusted, false, "revoked main: the worktree is refused again")
    d = trust.decide(wt, ctx({ env = { TESTING_TRUST_ROOTS = main } }))
    eq(d.how, "worktree", "a main checkout below TESTING_TRUST_ROOTS: the worktree inherits")
    eq(d.main_how, "root", "main_how = root")
    eq(d.entry, nil, "no store entry to hold a commit to")

    -- --------------------------------------------------------------- git does not answer: fail closed
    git_answer = "none"
    d = trust.decide(wt, ctx({ env = { TESTING_TRUST_ROOTS = main } }))
    eq(d.trusted, false, "a git that does not answer trusts nothing")
    ok(
      table.concat(d.notes, "\n"):find("git rev-parse --git-common-dir failed", 1, true) ~= nil,
      "the note says git did not answer"
    )
    -- under load: a timeout is asked once more; two in a row say it is the machine, and name --trust-once
    git_answer, git_calls = "timeout", 0
    d = trust.decide(wt, ctx({ env = { TESTING_TRUST_ROOTS = main } }))
    eq(d.trusted, false, "a git that times out twice trusts nothing")
    eq(git_calls, 2, "a timeout is asked once more")
    local notes = table.concat(d.notes, "\n")
    ok(
      notes:find("timed out after 10000 ms twice", 1, true) ~= nil,
      "the note names the timeout: " .. notes
    )
    ok(notes:find("--trust-once", 1, true) ~= nil, "the note names --trust-once: " .. notes)
    git_answer = "slow-once"
    d = trust.decide(wt, ctx({ env = { TESTING_TRUST_ROOTS = main } }))
    eq(d.trusted, true, "one late git is no reason to refuse a worktree of a trusted checkout")
    git_answer = "exit"
    d = trust.decide(wt, ctx({ env = { TESTING_TRUST_ROOTS = main } }))
    ok(
      table.concat(d.notes, "\n"):find("exit 128: fatal: not a git repository", 1, true) ~= nil,
      "the note names the exit code and what git said"
    )
    git_answer = "empty"
    d = trust.decide(wt, ctx({ env = { TESTING_TRUST_ROOTS = main } }))
    ok(
      table.concat(d.notes, "\n"):find("printed 0 line(s)", 1, true) ~= nil,
      "the note says git printed nothing"
    )
    git_answer = "raise"
    eq(
      trust.decide(wt, ctx({ env = { TESTING_TRUST_ROOTS = main } })).trusted,
      false,
      "a git seam that raises trusts nothing"
    )
    git_answer = "real"

    git(main, "worktree", "remove", "--force", wt)
  end)
  trust.io.git = saved_git
  trust.arm(nil)
  vim.fn.delete(base, "rf")
  if not ok_all then
    error(err, 0)
  end
end
