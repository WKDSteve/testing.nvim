-- TESTS/testing/ci_land_branch_spec.lua -- `testing ci land-branch <branch>`: real git, a throw-away bare remote and two
-- ssh test keys (one in the registry, one not). A clean land signs anew, runs the commit-msg hook, leaves a dirty
-- checkout alone and says "pushed" only when the remote has the commit; an unsigned commit, a key outside the registry,
-- a "no", a conflict, a moved target and a repository of the hosted CI land nothing; no push is ever forced.
-- It starts git and ssh-keygen on fixtures in the temp directory.
-- @cache-allow spawn

---@diagnostic disable: need-check-nil, missing-fields, duplicate-set-field

return function(H)
  local ok, eq = H.ok, H.eq
  local lb = require("testing.ci.land_branch")

  -- ---------------------------------------------------------------------------------------------- arguments
  local args = lb.parse({ "claude/x", "--yes", "--root=/r", "--remote=up" })
  ok(args and args.cloud == "claude/x" and args.yes and args.root == "/r", "parse: the arguments")
  eq(args and args.remote, "up", "parse: --remote")
  local none, problem = lb.parse({ "--yes" })
  ok(
    none == nil and problem:find("--yes only goes with", 1, true),
    "parse: --yes without the branch is refused"
  )
  ok(lb.parse({}) == nil, "parse: a branch is needed")
  ok(lb.parse({ "a", "b" }) == nil, "parse: one branch at a time")
  ok(lb.parse({ "main" }) == nil, "parse: the target cannot land on itself")
  ok(lb.parse({ "a", "--force" }) == nil, "parse: there is no --force")
  ok(lb.parse({ "a", "--remote=--upload-pack=x" }) == nil, "parse: an option is no remote")
  ok(lb.parse({ "a", "--signers" }) == nil, "parse: --signers needs a value")

  local kg = vim.fn.exepath("ssh-keygen")
  if kg == "" then
    print("n/a  ci land-branch: no ssh-keygen on this machine")
    return
  end

  -- ---------------------------------------------------------------------------------------------- fixture
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-land-branch-spec"
  local root, remote, hooks = base .. "/repo", base .. "/remote.git", base .. "/hooks"
  vim.fn.mkdir(root, "p")
  vim.fn.mkdir(hooks, "p")
  for _, name in ipairs({ "device", "stranger" }) do
    local r = vim
      .system({ kg, "-q", "-t", "ed25519", "-N", "", "-C", name, "-f", base .. "/" .. name })
      :wait()
    ok(r.code == 0, "ssh-keygen: a key " .. name)
  end
  local pub = vim.fn.readfile(base .. "/device.pub")[1]
  local signers = base .. "/allowed_signers"
  vim.fn.writefile({ 'd@d namespaces="git" ' .. pub }, signers)
  -- the global hook of the machines: takes the co-author line of the assistant out
  vim.fn.writefile({
    "#!/bin/sh",
    'grep -vi "^co-authored-by: claude" "$1" > "$1.new" && cat "$1.new" > "$1" && rm -f "$1.new"',
  }, hooks .. "/commit-msg")
  vim.uv.fs_chmod(hooks .. "/commit-msg", 493)
  vim.fn.writefile({
    "[user]",
    "  name = t",
    "  email = t@t",
    "  signingkey = " .. base .. "/device.pub",
    "[gpg]",
    "  format = ssh",
    "[core]",
    "  autocrlf = false",
    "  hooksPath = " .. hooks,
  }, base .. "/gitconfig")
  local saved = { env = {}, deps = lb.deps }
  for name, value in pairs({
    GIT_CONFIG_GLOBAL = base .. "/gitconfig",
    GIT_CONFIG_NOSYSTEM = "1",
    TESTING_ALLOWED_SIGNERS = signers,
  }) do
    saved.env[name] = vim.env[name] or false
    vim.env[name] = value
  end

  local real = lb.deps.git
  local function g(...)
    local c, o, e = real(root, { ... })
    ok(c == 0, ("git %s: %s"):format(table.concat({ ... }, " "), e))
    return vim.trim(o)
  end
  local function commit(name, text, msg)
    vim.fn.mkdir(vim.fs.dirname(root .. "/" .. name), "p")
    vim.fn.writefile({ text }, root .. "/" .. name)
    g("add", name)
    g("commit", "-q", "--no-verify", "-m", msg)
    return g("rev-parse", "HEAD")
  end
  ---A branch of a cloud session on the remote, unsigned, one commit per file.
  local function cloud(name, from, files)
    g("checkout", "-q", "-b", name, from)
    for _, f in ipairs(files) do
      commit(f[1], f[2], f[3])
    end
    g("push", "-q", "origin", name)
    g("checkout", "-q", "main")
  end
  local function on_remote()
    return vim.trim((select(2, real(remote, { "rev-parse", "refs/heads/main" }))))
  end
  local pushes = {}
  ---Run the command; `over(args)` may answer a git call instead of git, or change its arguments.
  local function land(argv, answer, over)
    local said, asked = {}, 0
    pushes = {}
    lb.deps = {
      git = function(dir, a)
        for _, word in ipairs(a) do
          if word == "push" then
            pushes[#pushes + 1] = a
          end
        end
        local c, o, e
        if over then
          c, o, e = over(a)
        end
        if c then
          return c, o or "", e or ""
        end
        return real(dir, a)
      end,
      confirm = function()
        asked = asked + 1
        return answer == true
      end,
    }
    local function out(s)
      said[#said + 1] = s
    end
    local code = lb.main(vim.list_extend({ "--root=" .. root }, argv), { out = out, err = out })
    lb.deps = saved.deps
    return code, table.concat(said, "\n"), asked
  end
  ---Nothing is left behind and nothing of the checkout changed.
  local function untouched(what)
    eq(g("status", "--porcelain"), "?? dirty.txt", what .. ": the working tree is as it was")
    eq(g("branch", "--show-current"), "main", what .. ": its branch too")
    eq(
      select(2, g("worktree", "list", "--porcelain"):gsub("worktree ", "")),
      1,
      what .. ": the worktree is gone"
    )
    ok(vim.uv.fs_stat(root .. "/.claude") == nil, what .. ": no folder is left")
  end

  local fine, err = pcall(function()
    ok(real(base, { "init", "-q", "--bare", "-b", "main", remote }) == 0, "a bare remote")
    g("init", "-q", "-b", "main")
    g("remote", "add", "origin", remote)
    local first = commit("a.txt", "a", "a")
    g("push", "-q", "origin", "main")
    vim.fn.writefile({ "another session's edit" }, root .. "/dirty.txt")

    -- two commits, the first with the trailer; main moved meanwhile
    cloud("claude/one", first, {
      { "b.txt", "b", "one\n\nbody\n\nCo-Authored-By: Claude <x@y>" },
      { "c.txt", "c", "two" },
    })
    local moved = commit("m.txt", "m", "main moved")
    g("push", "-q", "origin", "main")

    -- declined: asked once, nothing pushed
    local code, said, asked = land({ "claude/one" }, false)
    eq(code, lb.EXIT_REFUSED, "declined: exit 1: " .. said)
    eq(asked, 1, "declined: asked once")
    eq(#pushes, 0, "declined: no push")
    ok(said:find("2 commit(s) go to origin/main", 1, true), "declined: showed what goes out")
    untouched("declined")

    -- a commit that comes out unsigned stops before the question
    code, said = land({ "claude/one", "--yes" }, true, function(a)
      if vim.tbl_contains(a, "--amend") then
        local plain = vim.tbl_filter(function(x)
          return x ~= "-S"
        end, a)
        return real(
          vim.fn.glob(root .. "/.claude/worktrees/*", true, true)[1],
          vim.list_extend({ "-c", "commit.gpgsign=false" }, plain)
        )
      end
    end)
    eq(code, lb.EXIT_REFUSED, "unsigned: exit 1")
    ok(said:find("(%G? N) one", 1, true), "unsigned: names the commit: " .. said)
    eq(#pushes, 0, "unsigned: no push")
    eq(on_remote(), moved, "unsigned: main stays")
    untouched("unsigned")

    -- signed, but with a key the registry does not have
    g("config", "user.signingkey", base .. "/stranger.pub")
    code, said = land({ "claude/one", "--yes" })
    g("config", "--unset", "user.signingkey")
    eq(code, lb.EXIT_REFUSED, "a key outside the registry: exit 1")
    ok(said:find("not every commit has a good signature", 1, true), "stranger: says why: " .. said)
    eq(#pushes, 0, "stranger: no push")

    -- `G` of an OpenPGP keyring is no registered device
    local why = lb.unsigned(function()
      return 0, "abc1234|G|0123456789ABCDEF0123|pgp\n", ""
    end, root, "a..b", 1, {})
    ok(why and why:find("abc1234", 1, true), "an OpenPGP G does not count")
    ok(lb.unsigned(function()
      return 0, "abc1234|G|SHA256:x|ssh\n", ""
    end, root, "a..b", 2, {}) ~= nil, "a missing commit does not count as signed")

    -- git push says it worked, the remote has nothing: not "pushed"
    code, said = land({ "claude/one", "--yes" }, nil, function(a)
      if a[1] == "push" then
        return 0
      end
    end)
    eq(code, lb.EXIT_INFRA, "a push that did not land: exit 3")
    ok(not said:find("land-branch: pushed", 1, true), "a push that did not land is not reported so")

    -- main moves between the look and the push: git refuses, nothing is forced
    local raced = false
    code, said = land({ "claude/one", "--yes" }, nil, function(a)
      if a[1] == "push" and not raced then
        raced = true
        moved = commit("n.txt", "n", "raced")
        g("push", "-q", "origin", "main")
      end
    end)
    eq(code, lb.EXIT_REFUSED, "raced: exit 1: " .. said)
    eq(on_remote(), moved, "raced: the other commit stays")
    eq(#pushes, 1, "raced: one push")
    for _, a in ipairs(pushes) do
      local line = table.concat(a, " ")
      ok(not line:find("force", 1, true) and not line:find("+", 1, true), "no force: " .. line)
      ok(not vim.tbl_contains(a, "-f"), "no -f: " .. line)
    end

    -- the clean land
    g("config", "log.showSignature", "true")
    code, said, asked = land({ "claude/one" }, true)
    g("config", "--unset", "log.showSignature")
    eq(code, lb.EXIT_OK, "clean: exit 0: " .. said)
    eq(asked, 1, "clean: asked once")
    ok(said:find("land-branch: pushed", 1, true), "clean: says pushed")
    local tip = on_remote()
    eq(g("rev-parse", tip .. "~2"), moved, "clean: both commits, on the main that moved")
    eq(g("log", "-2", "--format=%s", tip), "two\none", "clean: in their order")
    eq(
      g("-c", "gpg.ssh.allowedSignersFile=" .. signers, "log", "-2", "--format=%G?", tip),
      "G\nG",
      "clean: both signed by the device"
    )
    eq(g("log", "-1", "--format=%b", tip .. "~1"), "body", "clean: the commit-msg hook ran")
    eq(g("rev-parse", "HEAD"), moved, "clean: the checkout's main does not move")
    untouched("clean")

    -- once more: its changes are there already
    code, said = land({ "claude/one", "--yes" })
    eq(code, lb.EXIT_OK, "again: exit 0")
    ok(said:find("nothing that main lacks", 1, true), "again: says so: " .. said)
    eq(#pushes, 0, "again: no push")

    -- a conflict, a merge, a branch that is not there
    cloud("claude/clash", first, { { "b.txt", "other", "clash" } })
    code, said = land({ "claude/clash", "--yes" })
    eq(code, lb.EXIT_REFUSED, "conflict: exit 1")
    ok(said:find("conflicts with", 1, true) and said:find("b.txt", 1, true), "conflict: " .. said)
    untouched("conflict")
    cloud("claude/side", first, { { "s.txt", "s", "side" } })
    g("checkout", "-q", "-b", "claude/merge", "claude/side")
    g("merge", "-q", "--no-ff", "-m", "merge", "main")
    g("push", "-q", "origin", "claude/merge")
    g("checkout", "-q", "main")
    code, said = land({ "claude/merge", "--yes" })
    eq(code, lb.EXIT_REFUSED, "merge: exit 1")
    ok(said:find("contains a merge", 1, true), "merge: says why: " .. said)
    eq(land({ "claude/none", "--yes" }), lb.EXIT_INFRA, "a branch the remote lacks: exit 3")
    eq(land({ "x:y", "--yes" }), lb.EXIT_USAGE, "a refspec is no branch name")
    eq(
      land({ "claude/side", "--yes", "--signers=" .. base .. "/none" }),
      lb.EXIT_USAGE,
      "no registry: exit 2"
    )
    eq(on_remote(), tip, "none of them moved main")

    -- a repository that lands through the hosted CI is refused, before anything is replayed
    g("reset", "-q", "--hard", tip)
    commit(".github/workflows/ci.yml", 'on: { push: { branches: [main, "ci/**"] } }', "workflow")
    g("push", "-q", "origin", "main")
    code, said = land({ "claude/side", "--yes" })
    eq(code, lb.EXIT_USAGE, "hosted: exit 2")
    ok(said:find("use testing ci land", 1, true), "hosted: names the way: " .. said)
    eq(#pushes, 0, "hosted: no push")
    untouched("hosted")
  end)
  lb.deps = saved.deps
  for name, value in pairs(saved.env) do
    vim.env[name] = value or nil
  end
  vim.fn.delete(base, "rf")
  ok(fine, "land-branch spec: " .. tostring(err))
end
