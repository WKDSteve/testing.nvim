-- TESTS/testing/behind_spec.lua -- a local run says in one line that a dependency checkout lies behind what the hosted
-- CI takes (`origin/ci-verified`, else `origin/main`), and nothing on CI, for a current one or one of its own.
-- It starts git (fixture repositories in the temp directory) and the runner in this editor.
-- @cache-allow spawn

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields

return function(H)
  local ok, eq = H.ok, H.eq
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      msg .. " (missing " .. vim.inspect(needle) .. " in " .. tostring(haystack):sub(1, 1500) .. ")"
    )
  end
  local behind = require("testing.behind")

  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-behind"
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function git(dir, ...)
    local cmd = { "git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.invalid" }
    vim.list_extend(cmd, { "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false" })
    local res = vim.system(vim.list_extend(cmd, { ... }), { text = true }):wait(30000)
    ok(res.code == 0, "git " .. table.concat({ ... }, " ") .. ": " .. tostring(res.stderr))
    return vim.trim(res.stdout or "")
  end
  local function none(name)
    return nil
  end

  local dep = tmp .. "/dep.nvim"
  write(dep .. "/lua/dep/init.lua", "return {}\n")
  git(dep, "init", "-q", "-b", "main")
  git(dep, "add", "-A")
  git(dep, "commit", "-q", "-m", "one")
  local one = git(dep, "rev-parse", "HEAD")
  git(dep, "commit", "-q", "--allow-empty", "-m", "two")
  git(dep, "commit", "-q", "--allow-empty", "-m", "three")
  local three = git(dep, "rev-parse", "HEAD")

  -- no ref of a remote: nothing to compare with
  eq(behind.note({ ["dep.nvim"] = dep }, none), nil, "no remote ref, no note")

  git(dep, "update-ref", "refs/remotes/origin/main", three)
  git(dep, "reset", "-q", "--hard", one)
  local note = behind.note({ ["dep.nvim"] = dep }, none)
  has(
    note,
    "dep.nvim 2 commit(s) behind origin/main",
    "a branch behind origin/main, with the count"
  )
  has(note, "git -C " .. dep .. " pull", "... and the command")

  git(dep, "update-ref", "refs/remotes/origin/ci-verified", one)
  eq(behind.note({ ["dep.nvim"] = dep }, none), nil, "ci-verified goes first: on it, no note")
  git(dep, "update-ref", "refs/remotes/origin/ci-verified", three)

  -- packed refs, a detached HEAD and a linked worktree are read from the files too
  git(dep, "pack-refs", "--all")
  git(dep, "checkout", "-q", "--detach", one)
  has(behind.note({ ["dep.nvim"] = dep }, none), "2 commit(s) behind origin/ci-verified", "packed")
  local linked = tmp .. "/linked"
  git(dep, "worktree", "add", "-q", "--detach", linked, one)
  has(behind.note({ ["dep.nvim"] = linked }, none), "2 commit(s) behind", "a linked worktree")

  -- silent on CI and when the parent run has said it
  for name, value in pairs({ CI = "true", TESTING_BEHIND = "off" }) do
    eq(
      behind.note({ ["dep.nvim"] = dep }, function(n)
        return n == name and value or nil
      end),
      nil,
      name .. " silences the note"
    )
  end

  -- a run of a project that depends on it says the line once, and stays green
  local root = tmp .. "/proj"
  write(root .. "/TESTS/a_spec.lua", "return function(H)\n  H.ok(true, 'a')\nend\n")
  write(
    root .. "/.testing.lua",
    "return { plugin = 'proj', deps = { 'dep.nvim' }, minit = false, guards = { fs = 'off' } }\n"
  )
  local function run()
    local out = {}
    local function sink(s)
      out[#out + 1] = s
    end
    local code = require("testing.cli").main({ "--root=" .. root, "--trust-once" }, {
      out = sink,
      err = sink,
      color = false,
      getenv = none,
      behind = true,
      state_dir = tmp .. "/state",
      affected = { provider = false, getenv = function() end },
      stamp = { getenv = function() end },
    })
    return code, table.concat(out, "\n")
  end
  local code, out = run()
  eq(code, 0, "the run is green: " .. out:sub(-800))
  has(out, "old dependency checkout: dep.nvim 2 commit(s) behind", "the run says it")
  eq(select(2, out:gsub("old dependency checkout", "")), 1, "once")
  -- a library call of `cli.main` (a spec that runs it) is not armed: it says nothing and starts no git
  local quiet = {}
  require("testing.cli").main({ "--root=" .. root, "--trust-once" }, {
    out = function(s)
      quiet[#quiet + 1] = s
    end,
    err = function(s)
      quiet[#quiet + 1] = s
    end,
    color = false,
    getenv = none,
    state_dir = tmp .. "/state",
    affected = { provider = false, getenv = function() end },
    stamp = { getenv = function() end },
  })
  ok(
    not table.concat(quiet, "\n"):find("old dependency checkout", 1, true),
    "a library call is silent"
  )

  -- `ci commit` says it once for all its runs, and silences them
  git(root, "init", "-q")
  git(root, "add", "-A")
  git(root, "commit", "-q", "-m", "init")
  local commit = require("testing.ci.commit")
  local saved = commit.run_ci
  rawset(commit, "run_ci", function()
    return 0, { profile = "full", steps = { { name = "suite", state = "green" } } }, ""
  end)
  local said = {}
  local function sink(s)
    said[#said + 1] = s
  end
  local snapshots = vim.uv.os_getenv("TESTING_SNAPSHOT_DIR")
  vim.env.TESTING_SNAPSHOT_DIR = tmp .. "/snap"
  local passed, why = pcall(commit.main, {
    "HEAD",
    "--force",
    "--root=" .. root,
    "--state-dir=" .. tmp .. "/commit-state",
  }, { out = sink, err = sink, env = {}, getenv = none, behind = true })
  rawset(commit, "run_ci", saved)
  vim.env.TESTING_SNAPSHOT_DIR = snapshots
  ok(passed, tostring(why))
  has(table.concat(said, "\n"), "dep.nvim 2 commit(s) behind", "ci commit says it")
  eq(commit.child_env(root, root)[behind.ENV], "off", "its runs are silenced")

  git(dep, "checkout", "-q", "main")
  git(dep, "reset", "-q", "--hard", three)
  eq(behind.note({ ["dep.nvim"] = dep }, none), nil, "a current checkout: no note")
  git(dep, "commit", "-q", "--allow-empty", "-m", "four")
  eq(behind.note({ ["dep.nvim"] = dep }, none), nil, "commits of its own: not judged")

  vim.fn.delete(tmp, "rf")
end
