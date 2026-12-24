-- TESTS/testing/ci_tag_check_spec.lua -- `testing ci tag-check <repo>@<tag>`: the tag is resolved to its commit, the
-- local verdict `ci commit` kept for it and the hosted runs on it (a fake `remote.collect`) decide the exit code:
-- 0 green on both sides, 1 red or missing, 2 an unknown tag or a usage error.

---@diagnostic disable: duplicate-set-field, missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local tag_check = require("testing.ci.tag_check")
  local remote = require("testing.ci.remote")

  local function git(dir, args)
    local res = vim.system(vim.list_extend({ "git", "-C", dir }, args), { text = true }):wait()
    ok(res.code == 0, "git " .. table.concat(args, " ") .. ": " .. tostring(res.stderr))
    return vim.trim(res.stdout or "")
  end

  local root = vim.fs.normalize(vim.fn.tempname())
  local repo = root .. "/proj"
  local state = root .. "/state"
  vim.fn.mkdir(repo, "p")
  git(repo, { "init", "-q" })
  git(repo, { "config", "user.email", "t@example.org" })
  git(repo, { "config", "user.name", "t" })
  git(repo, { "config", "commit.gpgsign", "false" })
  git(repo, { "config", "tag.gpgsign", "false" })
  vim.fn.writefile({ "a" }, repo .. "/a.txt")
  git(repo, { "add", "a.txt" })
  git(repo, { "commit", "-q", "-m", "one" })
  local first = git(repo, { "rev-parse", "HEAD" })
  git(repo, { "tag", "-a", "-m", "annotated", "v1" })
  vim.fn.writefile({ "b" }, repo .. "/a.txt")
  git(repo, { "commit", "-q", "-a", "-m", "two" })
  local second = git(repo, { "rev-parse", "HEAD" })
  git(repo, { "tag", "v2" })
  git(repo, { "branch", "v3" })

  -- ------------------------------------------------------------------ parse
  eq(tag_check.parse({ "proj@v1", "--json" }), nil, "an unknown option is refused")
  local parsed = tag_check.parse({ "proj@v1" })
  eq({ parsed.repo, parsed.tag }, { "proj", "v1" }, "parse: <repo>@<tag>")
  eq(tag_check.parse({ "v1" }), nil, "parse: no @")
  eq(tag_check.parse({ "@v1" }), nil, "parse: no repo")

  -- ------------------------------------------------------------------ resolve
  eq(tag_check.resolve_tag(repo, "v1"), first, "an annotated tag names the commit it points at")
  eq(tag_check.resolve_tag(repo, "v2"), second, "a lightweight tag names its commit")
  eq((tag_check.resolve_tag(repo, "v3")), nil, "a branch of that name is no tag")
  eq(tag_check.locate("proj", root), repo, "a name below the repos root is found")
  eq(tag_check.locate("nothere", root), nil, "an unknown checkout is not found")

  -- ------------------------------------------------------------------ local verdicts
  local function keep(sha, doc, key)
    local folder = require("testing.state").dir(repo, { state_dir = state }) .. "/ci-commit"
    vim.fn.mkdir(folder, "p")
    doc.sha = sha
    vim.fn.writefile({ vim.json.encode(doc) }, ("%s/%s-%s.json"):format(folder, sha, key))
  end
  eq(tag_check.local_verdict(repo, first, state).state, "none", "nothing kept")
  keep(first, { verdict = "clean", quick = true }, "quick")
  eq(tag_check.local_verdict(repo, first, state).state, "none", "a --quick verdict is no proof")
  keep(first, { verdict = "known-red" }, "red")
  eq(
    tag_check.local_verdict(repo, first, state),
    { state = "red", verdict = "known-red" },
    "known-red is red"
  )
  keep(first, { verdict = "clean" }, "full")
  eq(
    tag_check.local_verdict(repo, first, state),
    { state = "green", verdict = "clean" },
    "a full clean run"
  )
  -- the state folder is taken as it is named, whatever characters it has
  state = root .. "/a`b`[c] $d'e"
  keep(first, { verdict = "clean" }, "full")
  eq(tag_check.local_verdict(repo, first, state).state, "green", "a folder with pattern characters")
  state = root .. "/state"

  -- ------------------------------------------------------------------ main
  local real_collect = remote.collect
  local hosted
  local asked
  remote.collect = function(repos, opts)
    asked = { dir = repos[1].dir, sha = opts.sha }
    return {
      vim.tbl_extend(
        "force",
        { repo = "proj", dir = repos[1].dir, sha = opts.sha, os = {} },
        hosted
      ),
    }, {}
  end
  local function run(args)
    local out, err = {}, {}
    local code = tag_check.main(args, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
      state_dir = state,
    })
    return code, table.concat(out, "\n"), table.concat(err, "\n")
  end

  hosted = {
    overall = "success",
    os = { ubuntu = { state = "success" }, windows = { state = "success" } },
  }
  local code, out = run({ "proj@v1", "--repos-root=" .. root })
  eq(code, 0, "green locally and hosted: exit 0")
  has(out, first, "the output names the commit")
  eq(asked.sha, first, "the hosted answer is asked for the tag's commit, not for HEAD")

  code, out = run({ "proj@v2", "--repos-root=" .. root })
  eq(code, 1, "no kept local verdict for the commit: exit 1")
  has(out, "no kept full verdict", "it says why")

  hosted = { overall = "failure", os = { ubuntu = { state = "failure" } } }
  code = run({ "proj@v1", "--repos-root=" .. root })
  eq(code, 1, "a red hosted run: exit 1")

  hosted = { overall = "no_run", os = {} }
  code = run({ "proj@v1", "--repos-root=" .. root })
  eq(code, 1, "no hosted run: exit 1")

  local _, _, err = run({ "proj@nope", "--repos-root=" .. root })
  eq(select(1, run({ "proj@nope", "--repos-root=" .. root })), 2, "an unknown tag: exit 2")
  has(err, "nope", "it names the tag")
  eq((run({ "ghost@v1", "--repos-root=" .. root })), 2, "an unknown repository: exit 2")
  eq((run({})), 2, "no argument: exit 2")

  remote.collect = real_collect
  vim.fn.delete(root, "rf")
end
