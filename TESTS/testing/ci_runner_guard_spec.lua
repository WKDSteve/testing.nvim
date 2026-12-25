-- TESTS/testing/ci_runner_guard_spec.lua -- `testing ci runner-guard` and `testing ci trust`: the protection of the
-- local self-hosted runner from foreign code. The decision (pull request, foreign actor, private/public, reviewed
-- commit), the hook entry through an injected environment and a fake `gh`, the list of reviewed commits (read as
-- untrusted data), `trust` (record, show, revoke, mode, flagged files) and the wiring in the `.env` of the runners
-- (idempotent, a foreign hook is left alone, remove restores). No network, no real runner.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      msg .. " (missing " .. vim.inspect(needle) .. " in " .. tostring(haystack):sub(1, 1500) .. ")"
    )
  end
  local function lacks(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) == nil,
      msg .. " (found " .. vim.inspect(needle) .. " in " .. tostring(haystack):sub(1, 1500) .. ")"
    )
  end

  local guard = require("testing.ci.runner_guard")
  local ci = require("testing.ci")

  local SHA = ("a"):rep(40)
  local SHA2 = ("b"):rep(40)

  local function sink()
    local o = { out = {}, err = {} }
    o.sv = {
      out = function(s)
        o.out[#o.out + 1] = s
      end,
      err = function(s)
        o.err[#o.err + 1] = s
      end,
    }
    return o
  end
  local function joined(o)
    return table.concat(o.out, "\n") .. "\n" .. table.concat(o.err, "\n")
  end
  local function tmp()
    local d = vim.fn.tempname()
    vim.fn.mkdir(d, "p")
    return (vim.fs.normalize(d))
  end
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function slurp(path)
    local f = io.open(path, "rb")
    if not f then
      return nil
    end
    local t = f:read("*a")
    f:close()
    return t
  end

  -- ------------------------------------------------------------------ the decision

  local function facts(over)
    return vim.tbl_extend("force", {
      event = "push",
      actor = "WKDSteve",
      triggering_actor = "WKDSteve",
      repo = "WKDSteve/tasks.nvim",
      owner = "WKDSteve",
      sha = SHA,
      is_private = false,
      entry = { mode = "auto", shas = {} },
    }, over or {})
  end
  do
    local run, why = guard.decide(facts())
    eq(run, false, "decide: a public repository with an unreviewed commit is refused")
    has(why, "not reviewed", "decide: ... and says why")
    -- the same in one word of the fixed set, for the line a program reads in the job's log
    local function word(over)
      local _, _, w = guard.decide(facts(over))
      return w
    end
    eq(word(), "unreviewed", "decide: the word of an unreviewed commit")
    eq(word({ event = "pull_request" }), "pull_request", "decide: the word of a pull request")
    eq(
      word({ event = "pull_request_target" }),
      "pull_request",
      "decide: ... and of its target form"
    )
    eq(word({ event = "issue_comment" }), "event", "decide: the word of an event not taken")
    eq(word({ actor = "mallory" }), "actor", "decide: the word of a foreign actor")
    eq(word({ triggering_actor = "mallory" }), "actor", "decide: ... and of a foreign re-run")
    eq(word({ sha = "" }), "no_facts", "decide: the word of a hook without facts")
    for _, over in ipairs({
      {},
      { event = "pull_request" },
      { event = "issue_comment" },
      { actor = "mallory" },
      { sha = "" },
    }) do
      ok(guard.WHY[word(over)], "decide: every word of a refusal is one of WHY")
    end

    run = guard.decide(facts({ entry = { mode = "auto", shas = { { sha = SHA, at = 1 } } } }))
    eq(run, true, "decide: a reviewed commit runs")

    run = guard.decide(facts({ entry = { mode = "auto", shas = { { sha = SHA2, at = 1 } } } }))
    eq(run, false, "decide: another commit on the list does not cover this one")

    run, why = guard.decide(facts({ event = "pull_request" }))
    eq(run, false, "decide: a pull request is refused")
    has(why, "pull request", "decide: ... named")
    run = guard.decide(facts({ event = "pull_request_target" }))
    eq(run, false, "decide: pull_request_target as well")
    run = guard.decide(facts({
      event = "pull_request",
      is_private = true,
      entry = { mode = "auto", shas = { { sha = SHA, at = 1 } } },
    }))
    eq(run, false, "decide: a reviewed commit does not let a pull request through")

    run, why = guard.decide(
      facts({ actor = "mallory", entry = { mode = "auto", shas = { { sha = SHA, at = 1 } } } })
    )
    eq(run, false, "decide: a foreign actor is refused even for a reviewed commit")
    has(why, "mallory", "decide: ... named")
    run = guard.decide(facts({
      triggering_actor = "mallory",
      is_private = true,
      entry = { mode = "auto", shas = { { sha = SHA, at = 1 } } },
    }))
    eq(run, false, "decide: a foreign triggering actor (re-run by someone else)")
    run = guard.decide(
      facts({ actor = "wkdsteve", entry = { mode = "auto", shas = { { sha = SHA, at = 1 } } } })
    )
    eq(run, true, "decide: the owner compares without regard to case")

    for _, ev in ipairs({
      "pull_request_review",
      "pull_request_review_comment",
      "issue_comment",
      "bogus",
    }) do
      run = guard.decide(facts({
        event = ev,
        is_private = true,
        entry = { mode = "auto", shas = { { sha = SHA, at = 1 } } },
      }))
      eq(run, false, "decide: event " .. ev .. " is not on the allowlist")
    end
    for _, ev in ipairs({ "push", "workflow_dispatch", "workflow_run", "schedule", "release" }) do
      run = guard.decide(facts({ event = ev, is_private = true }))
      eq(run, true, "decide: event " .. ev .. " runs for the maintainer")
    end
    run = guard.decide(facts({ is_private = true }))
    eq(run, true, "decide: a private repository runs for the maintainer")
    run = guard.decide(facts({ is_private = true, entry = { mode = "always", shas = {} } }))
    eq(run, false, "decide: mode always guards a private repository too")
    run = guard.decide(facts({ is_private = nil }))
    eq(run, false, "decide: unknown visibility counts as public")

    run = guard.decide(facts({ event = "pull_request", entry = { mode = "off", shas = {} } }))
    eq(run, true, "decide: mode off switches the guard off")

    for _, k in ipairs({ "event", "actor", "repo", "sha" }) do
      run = guard.decide(facts({
        [k] = "",
        is_private = true,
        entry = { mode = "auto", shas = { { sha = SHA, at = 1 } } },
      }))
      eq(run, false, "decide: no " .. k .. " in the environment refuses (fail closed)")
    end
  end

  eq({
    guard.repo_key("a/.."),
    guard.repo_key("a/."),
    guard.repo_key("../x"),
    guard.repo_key("a/b/c"),
  }, {}, "repo_key: no path segments")
  eq(guard.repo_key("A-b/C_d.e"), "a-b/c_d.e", "repo_key: a usual name, lower case")

  -- ------------------------------------------------------------------ the list is untrusted data

  do
    local root = tmp()
    local path = guard.store_path(root)
    local repos, note = guard.read(path)
    eq({ vim.tbl_count(repos), note }, { 0, nil }, "read: no file is an empty list without a note")

    write(path, "this is not json")
    repos, note = guard.read(path)
    eq(vim.tbl_count(repos), 0, "read: garbage trusts nothing")
    has(note, "nothing is trusted", "read: ... and says so")

    write(path, vim.json.encode({ v = 99, repos = {} }))
    local _, _, keep = guard.read(path)
    eq(keep, true, "read: a list of another version is kept (a writer must not replace it)")

    write(
      path,
      vim.json.encode({
        v = 1,
        repos = {
          ["WKDSteve/Tasks.nvim"] = {
            mode = "bogus",
            shas = {
              { sha = SHA, at = 5, note = "a\nb" },
              { sha = "short" },
              { sha = SHA:upper() },
              7,
            },
          },
          ["../evil"] = { shas = { { sha = SHA } } },
        },
      })
    )
    repos = guard.read(path)
    eq(
      vim.tbl_keys(repos),
      { "wkdsteve/tasks.nvim" },
      "read: keys are lower case, a bad key is dropped"
    )
    eq(repos["wkdsteve/tasks.nvim"].mode, "auto", "read: an unknown mode is auto")
    eq(#repos["wkdsteve/tasks.nvim"].shas, 1, "read: only a full lower-case commit id counts")
    eq(
      repos["wkdsteve/tasks.nvim"].shas[1].note,
      "a b",
      "read: control characters in a note become blanks"
    )
  end

  -- a list larger than the caps is kept as it is (a writer would drop the rest for good)
  do
    local root = tmp()
    local many = {}
    for i = 1, guard.MAX_SHAS + 1 do
      many[i] = { sha = ("%040x"):format(i), at = i }
    end
    write(guard.store_path(root), vim.json.encode({ v = 1, repos = { ["o/r"] = { shas = many } } }))
    local repos, note, keep = guard.read(guard.store_path(root))
    eq(#repos["o/r"].shas, guard.MAX_SHAS, "read: the cap holds")
    eq(keep, true, "read: ... and the file is kept")
    has(note, "ignored", "read: ... with a note")
    local o = sink()
    eq(
      guard.trust_main({ "o/r", ("a"):rep(40) }, o.sv, {
        root = root,
        gh = function()
          return ("a"):rep(40)
        end,
      }),
      3,
      "trust: a list over the cap is not rewritten"
    )
  end

  -- the review aid reads paths without regard to case and also looks at the old name of a rename
  eq(guard.flag("Scripts/Deploy.sh"), "scripts", "flag: case")
  eq(guard.flag("src/tool.PY"), "python", "flag: python")
  eq(guard.flag("Makefile"), "makefile", "flag: makefile")
  eq(guard.flag("sub/.testing.lua"), ".testing.lua", "flag: .testing.lua below the root too")
  eq(guard.flag("docs/a.md"), nil, "flag: an ordinary file")

  -- ------------------------------------------------------------------ the hook entry

  local function env(over)
    return vim.tbl_extend("force", {
      GITHUB_EVENT_NAME = "push",
      GITHUB_ACTOR = "WKDSteve",
      GITHUB_TRIGGERING_ACTOR = "WKDSteve",
      GITHUB_REPOSITORY = "WKDSteve/tasks.nvim",
      GITHUB_REPOSITORY_OWNER = "WKDSteve",
      GITHUB_SHA = SHA,
    }, over or {})
  end
  local function fake_gh(private)
    return function(args)
      if args[1] == "api" and args[2] == "repos/WKDSteve/tasks.nvim" and args[4] == ".private" then
        return private == nil and nil or tostring(private) .. "\n"
      end
      return nil, "unexpected " .. table.concat(args, " ")
    end
  end

  do
    local root = tmp()
    local nvim_path = "/x/nvim"
    local function run_check(e, private)
      local o = sink()
      local code = guard.main({ "check" }, o.sv, {
        env = e,
        root = root,
        gh = fake_gh(private),
        nvim = nvim_path,
        script = "/x/scripts/testing.lua",
      })
      return code, joined(o)
    end

    local code, text = run_check(env(), false)
    eq(code, 1, "check: an unreviewed commit of a public repository refuses the job")
    has(text, "JOB REFUSED", "check: ... loudly")
    has(text, guard.WHY_MARK .. "unreviewed", "check: ... and in one word for a program")
    has(
      text,
      "review and release it: testing ci release WKDSteve/tasks.nvim " .. SHA,
      "check: ... the short form"
    )
    has(
      text,
      "/x/nvim -n -i NONE --headless -u NONE -l /x/scripts/testing.lua ci release WKDSteve/tasks.nvim "
        .. SHA,
      "check: ... with the command to release it (the real call, `testing` is not on the PATH)"
    )

    nvim_path = "C:/Program Files/nvim/nvim.exe"
    local _, quoted_text = run_check(env(), false)
    has(
      quoted_text,
      '& "C:/Program Files/nvim/nvim.exe" -n',
      "check: a program path with a blank is quoted, `&` for PowerShell"
    )
    nvim_path = "/x/nvim"

    code = run_check(env(), true)
    eq(code, 0, "check: a private repository of the maintainer runs")

    code, text = run_check(env({ GITHUB_EVENT_NAME = "pull_request" }), true)
    eq(code, 1, "check: a pull request is refused")
    lacks(text, "testing ci trust", "check: ... and no trust is offered for it")

    code = run_check(env({ GITHUB_ACTOR = "mallory" }), true)
    eq(code, 1, "check: a foreign actor is refused")

    code = run_check({}, false)
    eq(code, 1, "check: an empty environment refuses")

    code = run_check(env(), nil)
    eq(code, 1, "check: gh without an answer counts as public")

    -- trust it, then it runs
    local o = sink()
    local tcode = guard.trust_main({ "WKDSteve/tasks.nvim", SHA }, o.sv, {
      root = root,
      now = 1700000000,
      gh = function(args)
        if args[2] == "repos/WKDSteve/tasks.nvim/commits/" .. SHA then
          return SHA .. "\n"
        end
        return nil, "unexpected " .. table.concat(args, " ")
      end,
    })
    eq(tcode, 0, "trust: records the commit")
    has(joined(o), "reviewed: wkdsteve/tasks.nvim " .. SHA, "trust: ... and says so")
    code = run_check(env(), false)
    eq(code, 0, "check: the reviewed commit runs")
    code = run_check(env({ GITHUB_SHA = SHA2 }), false)
    eq(code, 1, "check: the next commit does not")

    -- mode always / off
    o = sink()
    eq(
      guard.trust_main({ "--mode=off", "WKDSteve/tasks.nvim" }, o.sv, { root = root }),
      0,
      "mode: off"
    )
    code = run_check(env({ GITHUB_SHA = SHA2, GITHUB_EVENT_NAME = "pull_request" }), false)
    eq(code, 0, "check: mode off lets everything through")
    guard.trust_main({ "--mode=auto", "WKDSteve/tasks.nvim" }, sink().sv, { root = root })

    -- revoke
    o = sink()
    eq(guard.trust_main({ "--revoke", "WKDSteve/tasks.nvim" }, o.sv, { root = root }), 0, "revoke")
    code = run_check(env(), false)
    eq(code, 1, "check: after the revoke the commit is unreviewed again")
  end

  -- ------------------------------------------------------------------ trust: the review aid and the arguments

  do
    local root = tmp()
    local calls = {}
    local compare = vim.json.encode({
      status = "ahead",
      total_commits = 2,
      commits = {
        { sha = SHA2, commit = { message = "add feature\n\nbody", author = { name = "Mallory" } } },
        { sha = SHA, commit = { message = "tweak", author = { name = "Alice" } } },
      },
      files = {
        { filename = "lua/x.lua", status = "modified" },
        { filename = ".github/workflows/ci.yml", status = "modified" },
        { filename = "scripts/test.sh", status = "added" },
        { filename = "docs/a.md", status = "modified" },
        { filename = "package-lock.json", status = "modified" },
      },
    })
    local function gh(args)
      calls[#calls + 1] = table.concat(args, " ")
      local a = args[2]
      if a == "repos/o/r" then
        return "main\n"
      elseif a == "repos/o/r/commits/main" then
        return SHA2 .. "\n"
      elseif a == "repos/o/r/commits/" .. SHA and args[4] == ".sha" then
        return SHA .. "\n"
      elseif a == "repos/o/r/commits/" .. SHA2 then
        -- the files of one commit, as the jq filter leaves them
        return '[{"filename":"src/a.lua","previous_filename":".github/workflows/old.yml"},'
          .. '{"filename":"Cargo.lock","previous_filename":null},{"filename":"yarn/x","previous_filename":null}]'
      elseif a == ("repos/o/r/compare/%s...%s"):format(SHA, SHA2) then
        return compare
      end
      return nil, "unexpected " .. a
    end
    local ctx = { root = root, gh = gh, now = 1 }

    local o = sink()
    eq(guard.trust_main({ "o/r", SHA }, o.sv, ctx), 0, "trust: first release")
    has(joined(o), "review the whole tree", "trust: ... the first one has nothing to compare with")

    o = sink()
    eq(guard.trust_main({ "o/r", "--show" }, o.sv, ctx), 0, "trust --show: default branch head")
    local text = joined(o)
    has(text, "2 commit(s)", "show: counts the commits")
    has(text, "Mallory", "show: names the author")
    has(text, "add feature", "show: first line of the message")
    lacks(text, "body", "show: not the body")
    has(
      text,
      "add feature\n    NOT SIGNED; changes .github, lockfile\n",
      "show: below each commit its signature and what it touches, a renamed file by its old name too"
    )
    has(text, "tweak\n    NOT SIGNED; files not read (unexpected", "show: files not read: said")
    has(text, "2 of 2 commit(s) not shown to come from a registered device", "show: ... counted")
    has(text, "look closely [.github] .github/workflows/ci.yml", "show: flags the workflow")
    has(text, "look closely [scripts] scripts/test.sh", "show: flags a script")
    has(text, "[lockfile] package-lock.json", "show: flags a lock file")
    lacks(text, "docs/a.md", "show: does not list ordinary files")
    has(text, "nothing recorded", "show: records nothing")
    local repos = guard.read(guard.store_path(root))
    eq(#repos["o/r"].shas, 1, "show: the list is unchanged")

    o = sink()
    eq(guard.trust_main({ "o/r", SHA, "--show" }, o.sv, ctx), 0, "show: a released commit")
    text = joined(o)
    has(text, "already on the list of reviewed commits", "show: a released commit says so")
    lacks(text, "no earlier reviewed commit", "show: ... not the misleading 'no earlier' line")

    o = sink()
    eq(
      guard.trust_main({ "o/r", "--note=reviewed by me" }, o.sv, ctx),
      0,
      "trust: the default is the head"
    )
    repos = guard.read(guard.store_path(root))
    eq(#repos["o/r"].shas, 2, "trust: two commits on the list")
    eq(repos["o/r"].shas[2].note, "reviewed by me", "trust: the note is kept")

    o = sink()
    eq(guard.trust_main({ "--list" }, o.sv, ctx), 0, "list")
    has(
      joined(o),
      ("o/r  mode=%s  2 reviewed"):format(guard.DEFAULT_MODE),
      "list: shows the repository"
    )

    o = sink()
    eq(guard.trust_main({ "--revoke", "o/r", SHA:sub(1, 8) }, o.sv, ctx), 0, "revoke one by prefix")
    repos = guard.read(guard.store_path(root))
    eq(#repos["o/r"].shas, 1, "revoke: one left")
    eq(repos["o/r"].shas[1].sha, SHA2, "revoke: the right one")

    -- no arguments at all: this used to fall through to trusting the default branch tip of
    -- whatever repository the cwd happened to name, silently and without asking
    o = sink()
    local calls_before = #calls
    eq(guard.trust_main({}, o.sv, ctx), 2, "args: no arguments refuses instead of guessing")
    has(joined(o), "usage:", "args: ... and shows the usage")
    eq(#calls, calls_before, "args: ... without calling the GitHub API")
    repos = guard.read(guard.store_path(root))
    eq(#repos["o/r"].shas, 1, "args: ... and the list is unchanged")

    -- arguments
    o = sink()
    eq(guard.trust_main({ "--frobnicate" }, o.sv, ctx), 2, "args: unknown option")
    o = sink()
    eq(
      guard.trust_main({ "o/r", "nonsense!" }, o.sv, ctx),
      2,
      "args: neither repository nor commit"
    )
    o = sink()
    eq(guard.trust_main({ "--mode=weird", "o/r" }, o.sv, ctx), 2, "args: unknown mode")
    o = sink()
    eq(
      guard.trust_main({ "o/r", ("c"):rep(40) }, o.sv, {
        root = root,
        gh = function()
          return nil, "Not Found"
        end,
      }),
      3,
      "trust: a commit that GitHub does not know in this repository is refused"
    )
    has(joined(o), "Not Found", "trust: ... with the reason")
    -- gh answers with nothing (exit 0, empty output): the reason is named, never "nil" or an empty tail
    o = sink()
    local before = slurp(guard.store_path(root))
    eq(
      guard.trust_main({ "o/r", ("c"):rep(40) }, o.sv, {
        root = root,
        gh = function()
          return ""
        end,
      }),
      3,
      "trust: an empty answer of gh is refused"
    )
    has(joined(o), "at GitHub (gh api repos/o/r/commits/", "trust: ... names where it looked")
    has(joined(o), "gh gave an empty answer; nothing recorded", "trust: ... and why")
    lacks(joined(o), ": nil", "trust: ... never a bare nil")
    eq(slurp(guard.store_path(root)), before, "trust: ... and the list is unchanged")

    -- a list of another version is never overwritten
    local other = tmp()
    write(guard.store_path(other), vim.json.encode({ v = 99, repos = {} }))
    o = sink()
    eq(
      guard.trust_main({ "o/r", SHA }, o.sv, { root = other, gh = gh, now = 1 }),
      3,
      "trust: a list of another version is left as it is"
    )
    has(slurp(guard.store_path(other)), '"v":99', "trust: ... untouched")
  end

  -- ------------------------------------------------------------------ the wiring

  do
    local root = tmp()
    write(root .. "/tasks.nvim/run.cmd", "@echo off\r\n")
    write(root .. "/tasks.nvim/.env", "FOO=bar\r\n")
    write(root .. "/rules.nvim/run.cmd", "@echo off\r\n")
    write(root .. "/other.nvim/run.cmd", "@echo off\r\n")
    write(root .. "/other.nvim/.env", guard.HOOK_VAR .. "=C:\\mine\\hook.ps1\r\n")
    write(root .. "/_work/run.cmd", "must be ignored")
    local ctx = { root = root, nvim = "C:/n vim/nvim.exe", script = "E:/it's/testing.lua" }

    local o = sink()
    eq(guard.main({ "status" }, o.sv, ctx), 0, "status: before")
    has(joined(o), ("%-16s %s"):format("tasks.nvim", "not guarded"), "status: not guarded yet")
    has(
      joined(o),
      ("%-16s %s"):format("other.nvim", "foreign hook"),
      "status: a foreign hook is recognised"
    )
    lacks(joined(o), "_work", "status: only runner folders count")

    o = sink()
    local code = guard.main({ "install" }, o.sv, ctx)
    eq(code, 1, "install: exit 1 because one runner has a hook of its own")
    local hook = (root .. "/_guard/job-started.ps1")
    local script = slurp(hook)
    has(script, "$nvim = 'C:/n vim/nvim.exe'", "hook script: absolute nvim, quoted")
    has(script, "$script = 'E:/it''s/testing.lua'", "hook script: a quote is doubled")
    has(script, "ci runner-guard check", "hook script: calls the check")
    has(script, "exit 1", "hook script: a missing tool refuses the job")
    has(script, "exit $code", "hook script: hands the exit code on")
    has(script, "$null -ne $LASTEXITCODE", "hook script: no exit code is a refusal")
    local env_tasks = slurp(root .. "/tasks.nvim/.env")
    has(env_tasks, "FOO=bar", "install: other lines of .env stay")
    has(env_tasks, guard.HOOK_VAR .. "=" .. hook:gsub("/", "\\"), "install: the hook line is set")
    has(
      slurp(root .. "/rules.nvim/.env"),
      guard.HOOK_VAR .. "=",
      "install: a runner without .env gets one"
    )
    eq(
      slurp(root .. "/other.nvim/.env"),
      guard.HOOK_VAR .. "=C:\\mine\\hook.ps1\r\n",
      "install: a foreign hook is left alone"
    )
    has(joined(o), "has a hook of its own", "install: ... and reported")

    guard.main({ "install" }, sink().sv, ctx)
    local _, count = slurp(root .. "/tasks.nvim/.env"):gsub(guard.HOOK_VAR, "")
    eq(count, 1, "install: twice sets one line")

    o = sink()
    guard.main({ "status" }, o.sv, ctx)
    has(joined(o), ("%-16s %s"):format("tasks.nvim", "guarded"), "status: guarded")

    -- a commented line is no hook; a hook line in other case is a hook (Windows variables ignore case)
    write(root .. "/rules.nvim/.env", "#" .. guard.HOOK_VAR .. "=" .. hook .. "\r\n")
    o = sink()
    guard.main({ "status" }, o.sv, ctx)
    has(
      joined(o),
      ("%-16s %s"):format("rules.nvim", "not guarded"),
      "status: a comment is not a hook"
    )
    write(root .. "/rules.nvim/.env", guard.HOOK_VAR:lower() .. "=C:\\other.ps1\r\n")
    o = sink()
    guard.main({ "status" }, o.sv, ctx)
    has(
      joined(o),
      ("%-16s %s"):format("rules.nvim", "foreign hook"),
      "status: the name is read without case"
    )
    write(
      root .. "/rules.nvim/.env",
      "A=1\r\n"
        .. guard.HOOK_VAR
        .. "="
        .. hook:gsub("/", "\\")
        .. "\r\n"
        .. guard.HOOK_VAR
        .. "=x\r\n"
    )
    o = sink()
    guard.main({ "status" }, o.sv, ctx)
    has(
      joined(o),
      ("%-16s %s"):format("rules.nvim", "foreign hook"),
      "status: two hook lines are not guarded"
    )
    -- an .env that cannot be read is never replaced by one with the hook line alone
    vim.fn.delete(root .. "/rules.nvim/.env")
    vim.fn.mkdir(root .. "/rules.nvim/.env", "p")
    o = sink()
    eq(guard.main({ "install" }, o.sv, ctx) ~= 0, true, "install: an unreadable .env is an error")
    eq(vim.fn.isdirectory(root .. "/rules.nvim/.env"), 1, "install: ... and left as it was")
    vim.fn.delete(root .. "/rules.nvim/.env", "d")
    write(root .. "/rules.nvim/.env", "")
    o = sink()
    guard.main({ "remove" }, o.sv, ctx)
    eq(slurp(root .. "/tasks.nvim/.env"), "FOO=bar\r\n", "remove: only our line goes")
    eq(slurp(hook), nil, "remove: the hook script goes")
    eq(
      slurp(root .. "/other.nvim/.env"),
      guard.HOOK_VAR .. "=C:\\mine\\hook.ps1\r\n",
      "remove: a foreign hook stays"
    )

    o = sink()
    eq(
      guard.main({ "install", "--runners=" .. root .. "/nope" }, o.sv, ctx),
      2,
      "install: no such folder"
    )
    o = sink()
    eq(
      guard.main({ "install", "--runners=" .. tmp() }, o.sv, ctx),
      1,
      "install: no runner folder is no success"
    )
    o = sink()
    eq(guard.main({ "bogus" }, o.sv, ctx), 2, "main: unknown action")
    o = sink()
    eq(guard.main({ "check", "extra" }, o.sv, ctx), 2, "main: check takes no argument")
  end

  -- a reinstall without the variable keeps the registry the hook script names
  do
    local root = tmp()
    write(root .. "/r1/run.cmd", "@echo off\r\n")
    local registry = root .. "/it's signers"
    write(registry, "x\n")
    local hook_path = root .. "/_guard/job-started.ps1"
    local base = { root = root, nvim = "/x/nvim", script = "/x/testing.lua" }
    local o = sink()
    guard.main(
      { "install" },
      o.sv,
      vim.tbl_extend("force", base, { env = { TESTING_ALLOWED_SIGNERS = registry } })
    )
    eq(guard.hook_signers(slurp(hook_path) or ""), registry, "install: the hook names the registry")
    o = sink()
    eq(guard.main({ "install" }, o.sv, vim.tbl_extend("force", base, { env = {} })), 0, "reinstall")
    eq(
      guard.hook_signers(slurp(hook_path) or ""),
      registry,
      "reinstall without the variable: the registry is kept"
    )
    has(joined(o), "kept from the hook script", "reinstall: ... and says so")
    os.remove(registry)
    o = sink()
    guard.main({ "install" }, o.sv, vim.tbl_extend("force", base, { env = {} }))
    eq(guard.hook_signers(slurp(hook_path) or ""), nil, "a registry that is gone is not kept")
    eq(guard.hook_signers("$x = 1\r\n"), nil, "hook_signers: no line, nil")
  end

  -- ------------------------------------------------------------------ the hook script, run for real

  do
    if vim.fn.executable("pwsh") ~= 1 then
      print("n/a  hook script run: no pwsh on this machine")
    else
      local d = tmp()
      -- Windows starts a file with a shell-associated extension (`.txt`: the editor) or none or an
      -- unknown one (the "Open with" host) through the shell instead of failing; a `.dll` has no
      -- shell verb and CreateProcess rejects it, which is the "exists but cannot start" case
      local textfile = d .. "/not-a-program.dll"
      write(textfile, "x")
      local hook_file = d .. "/hook.ps1"
      -- a program that cannot be started must refuse the job (exit 0 here would let it run)
      write(hook_file, guard.hook_text(textfile, textfile))
      local r = vim
        .system({ "pwsh", "-NoProfile", "-Command", ". '" .. hook_file .. "'" }, { text = true })
        :wait()
      ok(
        r.code ~= 0,
        "hook script: nvim that cannot start refuses (exit " .. tostring(r.code) .. ")"
      )
      -- how pwsh reports a non-executable file differs per OS; the catch is only verified where it was
      if vim.fn.has("win32") == 1 then
        ok(
          (r.stderr or ""):find("the check could not run", 1, true) ~= nil,
          "hook script: the start failure is reported by the hook's own catch"
        )
      end
      write(hook_file, guard.hook_text(d .. "/missing.exe", textfile))
      r = vim
        .system({ "pwsh", "-NoProfile", "-Command", ". '" .. hook_file .. "'" }, { text = true })
        :wait()
      ok(r.code ~= 0, "hook script: a missing nvim refuses (exit " .. tostring(r.code) .. ")")
    end
  end

  -- ------------------------------------------------------------------ rule 6: signed by a registered device

  do
    local kg = vim.fn.exepath("ssh-keygen")
    if kg == "" then
      print("n/a  signed release: no ssh-keygen on this machine")
    else
      local keys = tmp()
      local function key(name)
        local r = vim
          .system({ kg, "-q", "-t", "ed25519", "-N", "", "-C", name, "-f", keys .. "/" .. name })
          :wait()
        ok(r.code == 0, "ssh-keygen: a key " .. name)
        return (slurp(keys .. "/" .. name .. ".pub") or ""):match("^(%S+ %S+)")
      end
      local function sign(name, payload)
        local p = keys .. "/payload"
        write(p, payload)
        os.remove(p .. ".sig")
        vim.system({ kg, "-Y", "sign", "-f", keys .. "/" .. name, "-n", "git", p }):wait()
        return slurp(p .. ".sig")
      end
      local mine, theirs = key("mine"), key("theirs")
      local SHA3 = ("c"):rep(40)
      local SHA4 = ("d"):rep(40)
      local function commit(sha, payload, signature)
        return {
          sha = sha,
          commit = { verification = { payload = payload, signature = signature } },
        }
      end
      local p3, p4 = "tree 1\n\nfirst\n", "tree 2\n\nsecond\n"
      local signed3, signed4 = sign("mine", p3), sign("mine", p4)

      local root
      local compare
      local function reset(shas)
        root = tmp()
        write(root .. "/allowed_signers", 'me@x,DEV1 namespaces="git" ' .. mine .. " DEV1\n")
        write(
          guard.store_path(root),
          vim.json.encode({
            v = 1,
            repos = {
              ["wkdsteve/tasks.nvim"] = { mode = "auto", shas = shas or { { sha = SHA, at = 1 } } },
            },
          })
        )
      end
      local compared
      local during
      local rate_asked = false
      local function check(e, private)
        compared = {}
        local o = sink()
        local code = guard.main({ "check" }, o.sv, {
          env = e or env({ GITHUB_SHA = SHA4 }),
          root = root,
          now = 5,
          nvim = "/x/nvim",
          script = "/x/scripts/testing.lua",
          gh = function(args)
            if args[4] == ".private" then
              return tostring(private == true) .. "\n"
            end
            if args[2] == "rate_limit" then
              rate_asked = true
              return "605\n"
            end
            local base = (args[2] or ""):match(
              "^repos/WKDSteve/tasks%.nvim/compare/(%x+)%.%.%.%x+$"
            )
            if base then
              compared[#compared + 1] = base
              if during then
                during()
              end
              local doc, cerr = compare(base)
              return doc and vim.json.encode(doc) or nil, doc and nil or (cerr or "HTTP 404")
            end
            return nil, "unexpected " .. table.concat(args, " ")
          end,
        })
        return code, joined(o)
      end
      local function ahead(list)
        return function(base)
          if base ~= SHA then
            return nil
          end
          return { status = "ahead", total_commits = #list, commits = list }
        end
      end

      reset()
      compare = ahead({ commit(SHA3, p3, signed3), commit(SHA4, p4, signed4) })
      local code, text = check()
      eq(code, 0, "signed: every new commit signed by a registered key runs")
      has(text, "signed by a registered device (me@x)", "signed: ... and names the signer")
      local stored = guard.read(guard.store_path(root))["wkdsteve/tasks.nvim"].shas
      eq(stored[#stored].sha, SHA4, "signed: the commit goes on the list")
      eq(stored[#stored].note, "signed: me@x", "signed: ... with a note")
      code = check()
      eq(code, 0, "signed: the next job of the run finds it on the list")
      eq(#compared, 0, "signed: ... without asking GitHub again")

      -- two jobs of one push (one per system) both get past the list before either wrote it: one entry
      reset()
      compare = ahead({ commit(SHA4, p4, signed4) })
      during = function()
        local rs = guard.read(guard.store_path(root))
        table.insert(rs["wkdsteve/tasks.nvim"].shas, { sha = SHA4, at = 4, note = "other job" })
        write(guard.store_path(root), vim.json.encode({ v = 1, repos = rs }))
      end
      eq(check(), 0, "signed: the second job releases it too")
      during = nil
      local twice = 0
      for _, s in ipairs(guard.read(guard.store_path(root))["wkdsteve/tasks.nvim"].shas) do
        twice = twice + (s.sha == SHA4 and 1 or 0)
      end
      eq(twice, 1, "signed: ... and the commit is on the list once")

      reset()
      eq(
        check(env({ GITHUB_SHA = "../../../users/x" })),
        1,
        "signed: a GITHUB_SHA that is no id refuses"
      )
      eq(#compared, 0, "signed: ... and is never put into an API path")

      reset()
      compare = ahead({ commit(SHA3, p3, nil), commit(SHA4, p4, signed4) })
      code, text = check()
      eq(code, 1, "signed: one unsigned commit in the range refuses")
      has(text, "commit " .. SHA3:sub(1, 12) .. " has no SSH signature", "signed: ... and names it")
      has(text, "ci release WKDSteve/tasks.nvim", "signed: ... and still offers the manual release")
      eq(
        #guard.read(guard.store_path(root))["wkdsteve/tasks.nvim"].shas,
        1,
        "signed: nothing recorded"
      )

      -- the comparison fails (an exhausted rate limit, the network): still refused, but said as what it is, with the
      -- restart of the job instead of a release (appkit, 2026-11-14: "none of the last 3 reviewed commits is an
      -- ancestor" while the direct parent was on the list)
      reset()
      compare = function()
        return nil, "gh: API rate limit exceeded for user ID 1. (HTTP 403)"
      end
      code, text = check(env({ GITHUB_SHA = SHA4, GITHUB_RUN_ID = "4242" }))
      eq(code, 1, "query failed: still refused")
      has(
        text,
        "the comparison with GitHub failed (gh: API rate limit exceeded",
        "query failed: names the error"
      )
      has(text, "the rate limit resets in 10 min", "query failed: ... and when the limit resets")
      ok(rate_asked, "query failed: the reset time comes from rate_limit")
      ok(not text:find("is an ancestor", 1, true), "query failed: no word of a rewritten history")
      has(
        text,
        "gh run rerun 4242 --failed -R WKDSteve/tasks.nvim",
        "query failed: restart the job"
      )
      ok(not text:find("ci release WKDSteve", 1, true), "query failed: no release offered")
      has(text, guard.WHY_MARK .. "no_answer", "query failed: the word says GitHub did not answer")
      ok(
        not text:find(guard.WHY_MARK .. "unreviewed", 1, true),
        "query failed: ... and not that a release is missing"
      )
      reset()
      compare = function()
        return nil, "error connecting to api.github.com"
      end
      code, text = check()
      eq(code, 1, "network: still refused")
      has(text, "failed (error connecting to api.github.com)", "network: names the error")
      ok(not text:find("rate limit resets", 1, true), "network: no rate-limit line")
      -- a 404 is GitHub's answer: no ancestor among the reviewed commits
      reset()
      compare = function()
        return nil
      end
      code, text = check()
      eq(code, 1, "404: refused")
      has(text, "is an ancestor of", "404: the history is the reason")
      has(text, "ci release WKDSteve/tasks.nvim", "404: ... and the release is offered")

      reset()
      compare = ahead({ commit(SHA4, p4, sign("theirs", p4)) })
      code, text = check()
      eq(code, 1, "signed: a key that is not in the registry refuses")
      has(text, "not signed by a key of the device registry", "signed: ... and says why")
      ok(theirs ~= mine, "signed: two different keys")

      reset()
      compare = ahead({ commit(SHA4, "tree 2\n\nsomething else\n", signed4) })
      eq(check(), 1, "signed: a signature over another payload refuses")

      reset()
      compare = ahead({
        commit(SHA4, p4, "-----BEGIN PGP SIGNATURE-----\nx\n-----END PGP SIGNATURE-----\n"),
      })
      code, text = check()
      eq(code, 1, "signed: a GPG signature (GitHub's web merges) is no device signature")
      has(text, "has no SSH signature", "signed: ... said so")

      reset()
      compare = function()
        return { status = "diverged", total_commits = 1, commits = { commit(SHA4, p4, signed4) } }
      end
      code, text = check()
      eq(code, 1, "signed: a range that does not start at a reviewed ancestor refuses")
      has(text, "is an ancestor", "signed: ... said so")

      reset({
        { sha = SHA, at = 1 },
        { sha = SHA2, at = 2 },
        { sha = SHA3, at = 3 },
        { sha = SHA2, at = 4 },
      })
      compare = ahead({ commit(SHA4, p4, signed4) })
      code = check()
      eq(code, 1, "signed: at most the last three reviewed commits are tried as the base")
      eq(#compared, 3, "signed: ... three compare calls")
      reset({ { sha = SHA, at = 1 }, { sha = SHA2, at = 2 } })
      eq(check(), 0, "signed: an older reviewed commit is a base too")

      reset({})
      compare = ahead({ commit(SHA4, p4, signed4) })
      code, text = check()
      eq(code, 1, "signed: without any reviewed commit there is no base")
      has(text, "no reviewed commit to start from", "signed: ... said so")

      reset()
      compare = function()
        return { status = "ahead", total_commits = 300, commits = { commit(SHA4, p4, signed4) } }
      end
      code, text = check()
      eq(code, 1, "signed: a range the API lists only in part refuses")
      has(text, "more than can be checked", "signed: ... said so")

      reset()
      compare = ahead({ commit(SHA4, p4, signed4) })
      code, text = check(env({ GITHUB_SHA = SHA4, TESTING_ALLOWED_SIGNERS = root .. "/nope" }))
      eq(code, 1, "signed: a named registry that is missing refuses")
      has(text, "device registry: " .. root .. "/nope does not exist", "signed: ... with a note")

      reset()
      os.remove(root .. "/allowed_signers")
      code, text = check()
      eq(code, 1, "signed: without a registry the old rule stands")
      lacks(text, "not released by signature", "signed: ... and nothing is said of signatures")
      eq(#compared, 0, "signed: ... and GitHub is not asked")

      reset()
      -- every commit is signed by a registered key: the signatures would release it, were they looked at
      compare = ahead({ commit(SHA4, p4, signed4) })
      code, text = check(env({ GITHUB_SHA = SHA4, GITHUB_EVENT_NAME = "pull_request" }))
      eq(code, 1, "signed: a pull request is refused, signed or not")
      eq(#compared, 0, "signed: ... before any signature is looked at")
      has(text, guard.WHY_MARK .. "pull_request", "signed: ... and the word is pull_request")
      lacks(text, "not released by signature", "signed: ... nothing is said of signatures")
      code, text = check(env({ GITHUB_SHA = SHA4, GITHUB_ACTOR = "mallory" }))
      eq(code, 1, "signed: so is a foreign actor")
      eq(#compared, 0, "signed: ... before any signature is looked at")
      has(text, guard.WHY_MARK .. "actor", "signed: ... and the word is actor")
      lacks(text, "not released by signature", "signed: ... nothing is said of signatures")
      code, text = check(env({ GITHUB_SHA = SHA4, GITHUB_TRIGGERING_ACTOR = "mallory" }))
      eq(code, 1, "signed: and a re-run by a foreign actor")
      eq(#compared, 0, "signed: ... before any signature is looked at")
      has(text, guard.WHY_MARK .. "actor", "signed: ... and the word is actor")
      -- the same commit pushed by the owner: now the signatures are looked at, and release it
      code = check()
      eq(code, 0, "signed: the owner's push of that commit runs")
      eq(#compared, 1, "signed: ... after the signatures were looked at")

      -- the review aid before a release: each commit with its signer and what it touches
      reset()
      local SHA5, SHA6 = ("e"):rep(40), ("f"):rep(40)
      local p5, p6 = "tree 3\n\nthird\n", "tree 4\n\nfourth\n"
      local asked
      local gone = false
      local function show(list, extra)
        asked = {}
        for i, c in ipairs(list) do
          c.commit.message, c.commit.author = "commit " .. i, { name = "me" }
        end
        local o = sink()
        local rc = guard.trust_main({ "o/r", SHA6, "--show" }, o.sv, {
          root = root,
          env = extra or {},
          gh = function(args)
            if args[4] == ".sha" then
              return SHA6 .. "\n"
            elseif args[2]:find("/compare/", 1, true) then
              return vim.json.encode({ status = "ahead", total_commits = #list, commits = list })
            end
            asked[#asked + 1] = args[2]:match("commits/(%x+)$")
            if gone then
              return nil, "no network"
            end
            return '[{"filename":"scripts/x.sh"},{"filename":"scripts/y.sh"}]'
          end,
        })
        eq(rc, 0, "aid: shown")
        return joined(o)
      end
      write(
        guard.store_path(root),
        vim.json.encode({
          v = 1,
          repos = { ["o/r"] = { mode = "auto", shas = { { sha = SHA, at = 1 } } } },
        })
      )
      local strange = commit(SHA5, p5, sign("theirs", p5))
      strange.commit.verification.verified = true
      local tampered = commit(SHA6, p6 .. "more", sign("mine", p6))
      local four = { commit(SHA3, p3, signed3), commit(SHA4, p4, nil), strange, tampered }
      text = show(four)
      has(
        text,
        "commit 1\n    signed by me@x; changes scripts\n",
        "aid: a registered device by name"
      )
      has(text, "commit 2\n    NOT SIGNED; changes scripts\n", "aid: no signature")
      has(
        text,
        "commit 3\n    signed, but by no registered device (GitHub knows the key); changes scripts\n",
        "aid: a key GitHub knows is still no device of the registry"
      )
      has(
        text,
        "commit 4\n    signed, but by no registered device; changes scripts\n",
        "aid: a signature over another text is none of mine"
      )
      has(text, "3 of 4 commit(s) not shown to come", "aid: the count")
      -- the foreign ones first, when not all are asked
      local most = guard.MAX_LISTED
      guard.MAX_LISTED = 2
      text = show(four)
      guard.MAX_LISTED = most
      eq(asked, { SHA4, SHA5 }, "aid: the commits without a registered signer are asked first")
      has(text, "signed by me@x; files not read (more than 2 commits)", "aid: the rest is said")
      gone = true
      text = show(four)
      eq(#asked, 1, "aid: a network that is gone costs one request")
      has(
        text,
        "commit 1\n    signed by me@x; files not read (no network)",
        "aid: ... said of each"
      )
      text = show(four, { TESTING_ALLOWED_SIGNERS = root .. "/nope" })
      has(
        text,
        "commit 1\n    signature not checked (no device registry)",
        "aid: no registry, no claim"
      )
      eq(#guard.read(guard.store_path(root))["o/r"].shas, 1, "aid: nothing recorded")

      -- the hook script carries the registry: a runner started before the variable was set does not see it
      local hook = guard.hook_text("/x/nvim", "/x/testing.lua", "E:/it's/allowed_signers")
      local lines = vim.split(hook, "\r\n", { plain = true })
      eq(
        lines[4],
        "$env:TESTING_ALLOWED_SIGNERS = 'E:/it''s/allowed_signers'",
        "hook: the registry"
      )
      eq(lines[3], "$script = '/x/testing.lua'", "hook: ... after the script")
      lacks(guard.hook_text("/x/nvim", "/x/testing.lua"), "ALLOWED_SIGNERS", "hook: none, no line")
    end
  end

  -- ------------------------------------------------------------------ `trust --pushed`: own commits only

  do
    local root = tmp()
    local function git(...)
      local r = vim.system({ "git", "-C", root, ... }, { text = true }):wait()
      ok(r.code == 0, "git " .. table.concat({ ... }, " ") .. ": " .. tostring(r.stderr))
      return vim.trim(r.stdout or "")
    end
    local function commit(msg)
      git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", msg)
      return git("rev-parse", "HEAD")
    end
    git("init", "-q")
    git("symbolic-ref", "HEAD", "refs/heads/main")
    git("remote", "add", "origin", "https://github.com/WKDSteve/pushed-spec.git")
    local base = commit("base")
    git("update-ref", "refs/remotes/origin/main", base)
    local zero = ("0"):rep(40)
    local store = tmp()
    local function push(lines, land, read_mark)
      local o = sink()
      o.sv.cwd = root
      o.sv.land_push = land or false
      o.sv.read_mark = read_mark
      local code = guard.trust_pushed(lines, o.sv, { root = store, now = 1000 })
      eq(code, 0, "pushed: never fails the push")
      return joined(o), (guard.read(guard.store_path(store)))
    end
    local function line(sha, remote)
      return ("refs/heads/main %s refs/heads/main %s\n"):format(sha, remote or base)
    end

    local mine = commit("mine")
    -- a push of `testing ci land`: its check branch releases nothing (nobody has checked the commits yet), nor
    -- does the variable without a mark; the push of main after green does
    local check_line = ("refs/heads/main %s refs/heads/ci/pushed-spec-x %s\n"):format(mine, zero)
    local land_marks = {
      check = { ref = "refs/heads/ci/pushed-spec-x", sha = mine },
      green = { ref = "refs/heads/main", sha = mine, main = true },
    }
    local function read_mark(_, value)
      return land_marks[value]
    end
    local out, repos = push(check_line, "check", read_mark)
    has(
      out,
      "not released: a push of testing ci land",
      "pushed: land's check branch releases nothing"
    )
    eq(repos["wkdsteve/pushed-spec"], nil, "pushed: ... nothing on the list")
    out, repos = push(line(mine), "1", read_mark)
    has(
      out,
      "not released: a push of testing ci land",
      "pushed: the variable without a mark releases nothing"
    )
    eq(repos["wkdsteve/pushed-spec"], nil, "pushed: ... nothing on the list")
    out, repos = push(line(mine), "check", read_mark)
    has(out, "not released", "pushed: the check branch's mark does not cover main")
    eq(repos["wkdsteve/pushed-spec"], nil, "pushed: ... nothing on the list")
    out, repos = push(line(mine), "green", read_mark)
    has(out, "released: ", "pushed: land's push of main after green releases")
    eq(repos["wkdsteve/pushed-spec"].shas[1].sha, mine, "pushed: ... the tip is on the list")
    store = tmp()

    out, repos = push(line(mine))
    has(out, "released", "pushed: a commit made here is released")
    eq(repos["wkdsteve/pushed-spec"].shas[1].sha, mine, "pushed: the tip is on the list")

    -- a foreign commit, fetched from another branch, then built upon: not released
    git("checkout", "-q", "-b", "other", base)
    local foreign = commit("foreign")
    git("update-ref", "refs/remotes/origin/other", foreign)
    git("checkout", "-q", "main")
    git("reset", "-q", "--hard", foreign)
    local on_foreign = commit("on top of the foreign one")
    store = tmp()
    out, repos = push(line(on_foreign))
    has(out, "came from a remote", "pushed: a fetched foreign commit is not released")
    has(out, "testing ci release", "pushed: ... the review is named")
    eq(repos["wkdsteve/pushed-spec"], nil, "pushed: ... and nothing is on the list")

    -- a merge commit: not released
    git("checkout", "-q", "-b", "side", base)
    commit("side work")
    git("checkout", "-q", "main")
    git("reset", "-q", "--hard", base)
    local m1 = commit("main work")
    git(
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@t",
      "merge",
      "-q",
      "--no-ff",
      "-m",
      "merge",
      "side"
    )
    local merged = git("rev-parse", "HEAD")
    out, repos = push(line(merged, base))
    has(out, "merge commit", "pushed: a merge is not released")
    eq(repos["wkdsteve/pushed-spec"], nil, "pushed: ... nothing on the list")
    ok(m1 ~= merged, "pushed: (setup)")

    -- a remote the checkout does not know, a deleted branch, a tag: nothing
    git("reset", "-q", "--hard", m1)
    out = push(line(m1, ("c"):rep(40)))
    has(out, "not known here", "pushed: a remote tip that was never fetched is not released")
    repos = select(2, push(("refs/heads/main %s refs/heads/main %s\n"):format(zero, base)))
    eq(repos["wkdsteve/pushed-spec"], nil, "pushed: a deletion releases nothing")
    repos = select(2, push(("refs/tags/v1 %s refs/tags/v1 %s\n"):format(m1, zero)))
    eq(repos["wkdsteve/pushed-spec"], nil, "pushed: a tag releases nothing")
    vim.fn.delete(root, "rf")
  end

  do
    local plain = require("testing.ci.hook").text({ run = "fast", driver_dir = "/x" })
    lacks(plain, "trust --pushed", "hook: no release unless asked for")
    local with =
      require("testing.ci.hook").text({ run = "fast", driver_dir = "/x", auto_trust = true })
    has(with, "trust --pushed", "hook: --auto-trust releases the pushed commits")
    has(with, 'refs="$(cat)"', "hook: ... reading git's lines once")
    has(with, "exit 0; }", "hook: ... also when the state was already proven")
    eq(
      require("testing.ci.hook").parse({ "install", "--auto-trust" }).auto_trust,
      true,
      "hook: the flag"
    )
  end

  -- ------------------------------------------------------------------ the entry through `testing ci`

  do
    local o = sink()
    local code = ci.main({ "trust", "--bogus" }, o.sv)
    eq(code, 2, "ci: trust is dispatched")
    has(joined(o), "unknown option", "ci: ... to this module")
    o = sink()
    code = ci.main({ "runner-guard" }, o.sv)
    eq(code, 2, "ci: runner-guard is dispatched")
    has(ci.USAGE, "runner-guard", "ci: the usage names it")
  end
end
