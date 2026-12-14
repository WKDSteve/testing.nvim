-- TESTS/testing/ci_workflow_fleet_spec.lua -- `testing init --workflow=public --fleet` (testing.ci.workflow_fleet): which
-- repositories below a root the current workflow template changes. A difference two repositories share comes from the
-- template and `--write` regenerates and commits it there (only ci.yml); one only a single repository has is its own and
-- stays unless its signature is named; a repository with uncommitted changes is held; nothing is pushed.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok = H.ok
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      msg .. " (missing " .. vim.inspect(needle) .. " in " .. tostring(haystack):sub(1, 2000) .. ")"
    )
  end
  local read = require("lib.nvim.fs.read")
  local workflow = require("testing.ci.workflow")
  local fleet = require("testing.ci.workflow_fleet")
  local cli = require("testing.cli")

  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-ci-workflow-fleet"
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function git(dir, ...)
    local res = vim.system({ "git", "-C", dir, ... }, { text = true }):wait(30000)
    assert(res.code == 0, ("git %s: %s"):format(table.concat({ ... }, " "), res.stderr or ""))
    return vim.trim(res.stdout or "")
  end
  ---A repository `name` below the fleet root with `ci.workflow` and the generated workflow, committed. `edit` turns the
  ---committed ci.yml into an older or edited one.
  local function repo(name, edit)
    local root = tmp .. "/" .. name
    write(root .. "/lua/proj/init.lua", "return {}\n")
    write(
      root .. "/.testing.lua",
      ("return { plugin = 'proj', deps = { 'lib.nvim' }, ci = { default = 'full', profiles = { full = { 'suite' } }, workflow = { name = %q, platform = { 'suite' } } } }\n"):format(
        name
      )
    )
    local want, problems = workflow.render(root)
    assert(want, table.concat(problems or {}, "; "))
    write(root .. "/" .. workflow.PATH, edit and edit(want) or want)
    git(root, "init", "-q", "-b", "main")
    git(root, "config", "user.name", "t")
    git(root, "config", "user.email", "t@example.invalid")
    git(root, "config", "commit.gpgsign", "false")
    git(root, "add", "-A")
    git(root, "commit", "-q", "-m", "init")
    return root
  end
  -- the template change of 2026-12-14: the re-run part of the concurrency group was not there yet
  local function older(text)
    local out = text:gsub(
      "%${{ github.run_attempt != '1' && format%('%-rerun%-{0}', github.sha%) || '' }}",
      ""
    )
    return out
  end
  local function own(text)
    local out = text:gsub("timeout%-minutes: (%d+)", "timeout-minutes: 99", 1)
    return out
  end
  local function call(...)
    local out, err = {}, {}
    local code = cli.main(vim.list_extend({ "init", "--workflow=public", "--fleet" }, { ... }), {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
    })
    return code, table.concat(out, "\n"), table.concat(err, "\n")
  end
  local function line_of(out, name)
    return out:match("\n?(" .. vim.pesc(name) .. " [^\n]*)") or ""
  end

  local a = repo("alpha.nvim", older)
  repo("beta.nvim", older)
  local c = repo("gamma.nvim", own)
  local d = repo("delta.nvim", older)
  repo("epsilon.nvim")
  -- a session works in delta: its .testing.lua has uncommitted changes, so --write holds it back
  write(d .. "/.testing.lua", read(d .. "/.testing.lua") .. "-- wip\n")
  local head_a = git(a, "rev-parse", "HEAD")

  -- the list changes nothing
  local code, out = call("--repos-root=" .. tmp)
  ok(code == 1, "list: a difference is left, exit 1 (got " .. code .. ")\n" .. out)
  local sig = line_of(out, "alpha.nvim"):match("out of sync (%x+) %(template, 3 repositories%)")
  ok(
    sig ~= nil,
    "list: alpha shares its difference with beta and delta: " .. line_of(out, "alpha.nvim")
  )
  has(
    line_of(out, "beta.nvim"),
    "out of sync " .. tostring(sig) .. " (template",
    "list: beta has the same signature"
  )
  has(
    line_of(out, "gamma.nvim"),
    "(own: only this repository)",
    "list: an edit of one repository is its own"
  )
  has(line_of(out, "epsilon.nvim"), "in sync", "list: an untouched repository is in sync")
  has(out, "+  group: ci-", "list: the difference of a signature is shown")
  has(out, "5 repositories, 1 in sync, 3 template, 1 own", "list: the summary counts each kind")
  ok(git(a, "rev-parse", "HEAD") == head_a, "list: no commit")
  ok(read(a .. "/" .. workflow.PATH) ~= workflow.render(a), "list: no file written")

  -- --write: the template ones are regenerated and committed, delta is held, gamma stays
  -- another session's staged file in alpha must stay out of the commit
  write(a .. "/notes.txt", "staged by someone else\n")
  git(a, "add", "notes.txt")
  code, out = call("--repos-root=" .. tmp, "--write")
  ok(
    code == 1,
    "write: the own one and the held one are left, exit 1 (got " .. code .. ")\n" .. out
  )
  has(line_of(out, "alpha.nvim"), "; written ", "write: alpha is written")
  has(line_of(out, "beta.nvim"), "; written ", "write: beta is written")
  has(line_of(out, "delta.nvim"), "held: uncommitted changes", "write: delta is held")
  ok(not line_of(out, "gamma.nvim"):find("written", 1, true), "write: gamma (own) is not written")
  ok(
    read(a .. "/" .. workflow.PATH) == workflow.render(a),
    "write: alpha's ci.yml is the generated one"
  )
  ok(git(a, "rev-parse", "HEAD") ~= head_a, "write: alpha got a commit")
  ok(
    git(a, "show", "--name-only", "--format=", "HEAD") == workflow.PATH,
    "write: the commit has ci.yml only, not the staged file of another session"
  )
  ok(
    git(a, "diff", "--cached", "--name-only") == "notes.txt",
    "write: the staged file stays staged"
  )
  has(out, "2 written, 1 held (nothing pushed)", "write: the summary counts written and held")
  ok(read(d .. "/" .. workflow.PATH) ~= workflow.render(d), "write: delta's file is untouched")

  -- an own difference is written only when its signature is named
  local own_sig = line_of(out, "gamma.nvim"):match("out of sync (%x+)")
  out = select(2, call("--repos-root=" .. tmp, "--write", "--sig=" .. tostring(own_sig)))
  has(line_of(out, "gamma.nvim"), "; written ", "sig: the named own signature is written")
  ok(
    read(c .. "/" .. workflow.PATH) == workflow.render(c),
    "sig: gamma's ci.yml is the generated one"
  )

  -- usage
  ok(select(1, call("--repos-root=" .. tmp, "--sig=abc")) == 2, "usage: --sig without --write")
  ok(select(1, call("--repos-root=" .. tmp, "--check")) == 2, "usage: --fleet takes no --check")
  ok(
    select(
      1,
      cli.main({ "init", "--fleet", "--repos-root=" .. tmp }, { out = print, err = function() end })
    ) == 2,
    "usage: --fleet needs --workflow=public"
  )
  ok(select(1, call("--repos-root=" .. tmp .. "/nope")) == 2, "usage: a root that is no directory")

  -- the signature ignores where in the file a change sits
  ok(
    fleet.signature("@@ -1,2 +1,2 @@\n a\n-b\n+c\n")
      == fleet.signature("@@ -40,2 +40,2 @@\n x\n-b\n+c\n"),
    "signature: the same change at another position has the same signature"
  )

  vim.fn.delete(tmp, "rf")
end
