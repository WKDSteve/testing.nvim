-- TESTS/testing/trust_git_same_spec.lua -- the switches of `testing.git_safe` decide nothing in the workspace trust: for
-- every kind of root the whole decision (`trusted`, `how`, `why`, `main`, `entry`, `notes`) is the one plain git leads
-- to. Asked twice per root, through the git of `testing.trust` and through the bare command line. Starts git.

---@diagnostic disable: missing-fields, need-check-nil

return function(H)
  local ok, eq = H.ok, H.eq
  if require("testing.platform").is_windows() then
    print("n/a: the git that does not answer is a shell script")
    return
  end
  local trust = require("testing.trust")
  local safe = require("testing.git_safe")

  local base = trust.key(vim.fs.dirname(vim.fn.tempname())) .. "/trust-same"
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
    local r = vim
      .system({
        "git",
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@example.com",
        "-c",
        "protocol.file.allow=always",
        ...,
      }, { cwd = cwd, text = true })
      :wait()
    eq(r.code, 0, table.concat({ ... }, " ") .. ": " .. (r.stderr or ""))
  end

  ---@param dir string
  ---@return string
  local function repo(dir)
    vim.fn.mkdir(dir, "p")
    git(dir, "init", "-q", "-b", "main")
    put(dir .. "/.testing.lua", "return {}\n")
    git(dir, "add", "-A")
    git(dir, "commit", "-q", "--no-gpg-sign", "-m", "a")
    return dir
  end

  ---@param main string
  ---@param name string
  ---@return string
  local function worktree(main, name)
    git(main, "worktree", "add", "-q", "--detach", base .. "/" .. name)
    return base .. "/" .. name
  end

  -- ── the roots ──
  local main = repo(base .. "/main")
  local linked = worktree(main, "linked")
  local edited = worktree(main, "edited")
  put(edited .. "/.testing.lua", "return { plugin = 'x' }\n")
  local other = repo(base .. "/other")
  local other_linked = worktree(other, "other-linked")
  worktree(main, "moved-away")
  assert(vim.uv.fs_rename(base .. "/moved-away", base .. "/moved"))
  local gone = worktree(main, "gone")
  vim.fn.delete(main .. "/.git/worktrees/gone", "rf")

  local super = repo(base .. "/super")
  git(super, "submodule", "--quiet", "add", other, "sub")
  local apart = base .. "/apart"
  vim.fn.mkdir(apart, "p")
  git(apart, "init", "-q", "-b", "main", "--separate-git-dir", base .. "/apart-git")

  local bare = base .. "/bare.git"
  vim.fn.mkdir(bare, "p")
  git(bare, "init", "-q", "--bare")
  local plain_dir = base .. "/plain"
  vim.fn.mkdir(plain_dir, "p")

  -- a trusted checkout whose configuration names programs, one that git cannot read, one with an include
  local program = base .. "/program"
  put(program, ('#!/bin/sh\necho x >> "%s/ran"\n'):format(base))
  vim.uv.fs_chmod(program, 493)
  local named = repo(base .. "/named")
  local named_linked = worktree(named, "named-linked")
  git(named, "config", "extensions.worktreeConfig", "true")
  git(named_linked, "config", "--worktree", "core.fsmonitor", program)
  for _, key in ipairs({ "core.fsmonitor", "gpg.program", "diff.external", "core.sshCommand" }) do
    git(named, "config", key, program)
  end
  git(named, "config", "log.showSignature", "true")
  local broken = repo(base .. "/broken")
  local broken_linked = worktree(broken, "broken-linked")
  put(broken .. "/.git/config", "[core\n")
  local included = repo(base .. "/included")
  local included_linked = worktree(included, "included-linked")
  git(included, "config", "include.path", "~nobody/x")

  for _, dir in ipairs({ main, super, named, broken, included, apart }) do
    local stored, why = trust.add(dir, { store = store })
    eq(stored, true, tostring(why))
  end

  local roots = {
    { "a trusted checkout", main, how = "store" },
    { "a checkout nobody trusts", other },
    { "a linked worktree", linked, how = "worktree", asks = true },
    {
      "a linked worktree with another .testing.lua",
      edited,
      why = "worktree_changed",
      asks = true,
    },
    { "a linked worktree of a checkout nobody trusts", other_linked },
    { "a worktree that was moved by hand", base .. "/moved" },
    { "a worktree git has forgotten", gone },
    { "a submodule", super .. "/sub" },
    { "a .git kept elsewhere", apart, how = "store" },
    { "a bare repository", bare },
    { "a folder without git", plain_dir },
    { "programs in the configuration", named, how = "store" },
    {
      "a worktree with programs in the configuration",
      named_linked,
      how = "worktree",
      asks = true,
    },
    { "a worktree of a checkout with a broken configuration", broken_linked, asks = true },
    {
      "a worktree of a checkout with an odd include",
      included_linked,
      how = "worktree",
      asks = true,
    },
  }

  -- ── the machines ──
  local late = base .. "/late"
  put(late .. "/git", "#!/bin/sh\nexec sleep 5\n")
  vim.uv.fs_chmod(late .. "/git", 493)
  vim.fn.mkdir(base .. "/no-git", "p")
  local machines = {
    { "git", {}, trusts = true },
    -- git's own switch for its tests: the folder belongs to somebody else
    { "a foreign owner", { GIT_TEST_ASSUME_DIFFERENT_OWNER = "1" }, note = "dubious ownership" },
    { "no git", { PATH = base .. "/no-git" }, note = "could not start" },
    { "a git that hangs", { PATH = late .. ":" .. vim.env.PATH }, note = "timed out", limit = 150 },
    { "git in German", { LANGUAGE = "de", LC_ALL = "de_DE.UTF-8" }, trusts = true },
  }

  local argv, limit = safe.argv, trust.GIT_TIMEOUT_MS
  local env, asked, given = {}, 0, {}
  for _, name in ipairs({ "GIT_TEST_ASSUME_DIFFERENT_OWNER", "PATH", "LANGUAGE", "LC_ALL" }) do
    env[name] = vim.env[name] or false
  end
  local function restore()
    safe.argv, trust.GIT_TIMEOUT_MS = argv, limit
    for name, value in pairs(env) do
      vim.env[name] = value or nil
    end
  end

  local done, err = pcall(function()
    for _, m in ipairs(machines) do
      for name, value in pairs(m[2]) do
        vim.env[name] = value
      end
      trust.GIT_TIMEOUT_MS = m.limit or limit
      for _, by in ipairs({ "store", "roots" }) do
        local ctx = { env = {}, store = store }
        if by == "roots" then
          ctx =
            { env = { TESTING_TRUST_ROOTS = main .. ":" .. named }, store = base .. "/none.json" }
        end
        for _, r in ipairs(roots) do
          local what = ("%s, %s, %s"):format(m[1], by, r[1])
          ---@diagnostic disable-next-line: duplicate-set-field
          safe.argv = function(args)
            return vim.list_extend({ "git" }, args)
          end
          local before = trust.decide(r[2], ctx)
          asked = 0
          ---@diagnostic disable-next-line: duplicate-set-field
          safe.argv = function(...)
            asked = asked + 1
            given = argv(...)
            return given
          end
          local after = trust.decide(r[2], ctx)
          eq(after, before, what)
          if by == "store" then
            eq(
              asked > 0,
              r.asks == true,
              what .. ": git is asked for a worktree of a trusted checkout only"
            )
            if asked > 0 then
              ok(vim.tbl_contains(given, "core.fsmonitor=false"), what .. ": with the switches")
            end
            if r.how ~= "worktree" or m.trusts then
              eq(after.how, r.how, what .. ": how")
            else
              eq(after.trusted, false, what .. ": refused")
              ok(table.concat(after.notes, "\n"):find(m.note, 1, true), what .. ": the note")
            end
            if m.trusts and r.why then
              eq(after.why, r.why, what .. ": why")
            end
          end
        end
      end
      restore()
    end
    eq(vim.uv.fs_stat(base .. "/ran"), nil, "no program of a repository ran")
  end)
  restore()
  vim.fn.delete(base, "rf")
  assert(done, err)
end
