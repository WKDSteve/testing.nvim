-- TESTS/testing/release_editor_spec.lua -- `:Testing release` and `:Testing assistant`: the release of a commit for the
-- runner, guided in the editor. The steps are children `testing ci release ... --json`; here a fake child answers with
-- the documents `testing-ci-release/1` the real one prints for a fake gh (yes, no, Esc at every choice, no token, no UI),
-- and one real child (`--repos`, which asks no gh) shows the contract holds. Nothing is ever released for real: the
-- release step is the fake's, and the real child only lists.
-- @cache-allow spawn

---@diagnostic disable: duplicate-set-field, missing-fields, need-check-nil

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has

  local release = require("testing.bindings.release")
  local saved = {
    system = release.system,
    interactive = release.interactive,
    select = vim.ui.select,
    notify = require("testing.notify").get,
  }
  local SHA = ("c0ffee12"):rep(5)
  local PREV = ("abad1dea"):rep(5)
  local REPO = "owner/proj"

  -- the notifications
  local said = {}
  require("testing.notify").get = function()
    local function log(level)
      return function(msg)
        said[#said + 1] = level .. ": " .. msg
      end
    end
    return { info = log("info"), warn = log("warn"), error = log("error") }
  end

  -- the fake child: the step from argv, the answer from `answers`; every call is recorded
  local calls, answers = {}, {}
  release.system = function(argv, opts, cb)
    local args = {}
    local seen_release = false
    for _, a in ipairs(argv) do
      if seen_release then
        args[#args + 1] = a
      end
      seen_release = seen_release or a == "release"
    end
    local step = "release"
    for _, a in ipairs(args) do
      if a == "--repos" or a == "--commits" or a == "--show" then
        step = a:sub(3)
      end
    end
    calls[#calls + 1] = { step = step, args = args, timeout = opts.timeout }
    local doc = answers[step]
    vim.schedule(function()
      if doc == "crash" then
        return cb({ code = 1, stdout = "", stderr = "E5113: boom" })
      end
      cb({ code = doc and doc.exit or 0, stdout = doc and vim.json.encode(doc) or "", stderr = "" })
    end)
    return {}
  end

  -- the answers of the person, one per choice in order; nil = Esc
  local picks, prompts, asked = {}, {}, {}
  vim.ui.select = function(items, opts, on_choice)
    prompts[#prompts + 1] = opts.prompt
    asked[#asked + 1] = items
    local i = table.remove(picks, 1)
    vim.schedule(function()
      on_choice(i and items[i] or nil, i)
    end)
  end
  local ui = true
  release.interactive = function()
    return ui
  end

  local function doc(step, extra)
    return vim.tbl_extend(
      "force",
      { schema = "testing-ci-release/1", step = step, exit = 0 },
      extra or {}
    )
  end
  local function reset()
    calls, picks, prompts, said, ui = {}, {}, {}, {}, true
    answers = {
      repos = doc("repos", {
        repos = {
          { name = REPO, here = true, mode = "trusted", reviewed = 2 },
          { name = "owner/other", here = false, reviewed = 0 },
        },
      }),
      commits = doc("commits", {
        repo = REPO,
        commits = {
          {
            sha = SHA,
            title = "feat: a thing",
            author = "Stefan",
            date = "2026-12-07T10:00:00Z",
            released = false,
          },
        },
      }),
      show = doc("show", {
        repo = REPO,
        sha = SHA,
        show = {
          sha = SHA,
          already = false,
          prev = PREV,
          compared = true,
          status = "ahead",
          total_commits = 1,
          commits = { { sha = SHA, author = "Stefan", title = "feat: a thing" } },
          files = {
            { path = "lua/x.lua", status = "modified" },
            { path = ".github/workflows/ci.yml", status = "modified", flag = "workflow" },
          },
          files_total = 2,
          truncated = false,
        },
      }),
      release = doc("release", {
        repo = REPO,
        sha = SHA,
        release = {
          already = false,
          recorded = true,
          reruns = { { id = 42, name = "CI", was = "failure", ok = true } },
        },
      }),
    }
  end
  local function run(o)
    local state
    o.on_done = function(s)
      state = s
    end
    o.root = o.root or vim.fn.getcwd()
    release.run(o)
    vim.wait(5000, function()
      return state ~= nil
    end, 10)
    return state
  end
  local function steps()
    local out = {}
    for _, c in ipairs(calls) do
      out[#out + 1] = c.step
    end
    return out
  end
  local function close_buffers()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(b):find("testing://release", 1, true) then
        pcall(vim.api.nvim_buf_delete, b, { force = true })
      end
    end
  end

  -- the parts
  eq(
    release.repo_label({ name = REPO, here = true, mode = "trusted", reviewed = 2 }),
    "owner/proj  (this folder)  [trusted, 2 reviewed]",
    "repo_label"
  )
  has(
    release.commit_label({
      sha = SHA,
      title = "t",
      author = "a",
      date = "2026-12-07",
      released = true,
    }),
    "(released)",
    "commit_label marks a released commit"
  )

  -- yes: every step, the review buffer with the workflow file highlighted, the release, the re-run
  reset()
  picks = { 1, 1, 2 }
  local state = run({})
  eq(state, "released", "yes: released")
  eq(steps(), { "repos", "commits", "show", "release" }, "yes: every step, in order")
  eq(
    calls[4].args,
    { REPO, SHA, "--yes", "--json" },
    "yes: the release names repository and full commit"
  )
  ok(calls[1].timeout == release.TIMEOUT_MS, "yes: a step has its limit")
  local buf
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_get_name(b):find("testing://release/owner/proj/" .. SHA:sub(1, 12), 1, true)
    then
      buf = b
    end
  end
  ok(buf ~= nil, "yes: the review buffer is open")
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  has(text, "Since " .. PREV:sub(1, 12) .. ": 1 commit(s), status ahead", "yes: what changed")
  has(text, "Look closely (1):", "yes: the files to look at closely")
  has(text, "[workflow] .github/workflows/ci.yml", "yes: the workflow file")
  has(text, "re-run 42 CI (was failure)", "yes: the re-run in the buffer")
  local marks = vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })
  eq(#marks, 1, "yes: one line highlighted")
  eq(
    marks[1][4].line_hl_group,
    release.HL_FLAG,
    "yes: with the highlight of a file to look at closely"
  )
  has(said[#said], "released, 1 run(s) started again", "yes: notified")
  close_buffers()

  -- given repository and commit: no choice, straight to the review
  reset()
  picks = { 2 }
  eq(run({ repo = REPO, sha = SHA:sub(1, 10) }), "released", "given: released")
  eq(steps(), { "show", "release" }, "given: no choice of repository or commit")
  close_buffers()

  -- no: nothing released; "no" is the first answer offered, so an Enter on the first entry releases nothing
  reset()
  picks = { 1, 1, 1 }
  eq(run({}), "declined", "no: declined")
  eq(steps(), { "repos", "commits", "show" }, "no: no release step")
  eq(asked[#asked][1], release.NO, "no: the first answer offered is not to release")
  close_buffers()

  -- Esc at each choice: nothing released
  for n, why in ipairs({ "the repository", "the commit", "the question" }) do
    reset()
    picks = ({ {}, { 1 }, { 1, 1 } })[n]
    local s = run({})
    eq(s, n == 3 and "declined" or "cancelled", "Esc at " .. why .. ": nothing done")
    ok(not vim.tbl_contains(steps(), "release"), "Esc at " .. why .. ": no release step")
    close_buffers()
  end

  -- no token: the child says so (exit 3); notified, nothing released
  reset()
  answers.commits = doc("commits", {
    exit = 3,
    problem = "cannot list the commits of owner/proj: gh auth login required",
  })
  picks = { 1 }
  eq(run({}), "failed", "no token: failed")
  has(said[#said], "gh auth login required", "no token: the reason is notified")
  eq(steps(), { "repos", "commits" }, "no token: no release step")

  -- a child without a document (a crash)
  reset()
  answers.repos = "crash"
  eq(run({}), "failed", "crash: failed")
  has(said[#said], "E5113: boom", "crash: the stderr is notified")

  -- no UI: nobody can answer, nothing released
  reset()
  ui = false
  picks = {}
  eq(run({ repo = REPO, sha = SHA }), "no-ui", "no UI: nothing released")
  eq(steps(), { "show" }, "no UI: no release step")
  close_buffers()

  -- a release that fails: notified, said in the buffer
  reset()
  answers.release = doc("release", {
    exit = 1,
    problem = "the commit is not signed by a registered device",
    release = { recorded = false, reruns = {} },
  })
  picks = { 2 }
  eq(run({ repo = REPO, sha = SHA }), "failed", "refused release: failed")
  has(said[#said], "not signed", "refused release: the reason")
  close_buffers()

  -- usage: a word that is no repository, no commit id
  reset()
  eq(run({ repo = "nope" }), "usage", "usage: not owner/name")
  eq(run({ repo = REPO, sha = "xyz" }), "usage", "usage: not a commit id")
  eq(#calls, 0, "usage: no child")

  -- :Testing assistant: the menu starts the release
  reset()
  picks = { 1, 2 }
  local st
  release.assistant(vim.fn.getcwd(), function(s)
    st = s
  end)
  vim.wait(5000, function()
    return st ~= nil
  end, 10)
  eq(st, "cancelled", "assistant: the menu starts the release (Esc at the commit)")
  has(prompts[1], "which assistant", "assistant: the menu first")
  has(prompts[2], "which repository", "assistant: then the release")
  reset()
  picks = {}
  st = nil
  release.assistant(vim.fn.getcwd(), function(s)
    st = s
  end)
  vim.wait(5000, function()
    return st ~= nil
  end, 10)
  eq({ st, #calls }, { "cancelled", 0 }, "assistant: Esc starts nothing")

  -- one real child: `testing ci release --repos --json` (no gh, an empty list of reviewed commits)
  release.system = saved.system
  local runners = vim.fn.tempname() .. "-runners"
  vim.fn.mkdir(runners, "p")
  local env_saved = vim.env.TESTING_RUNNER_ROOT
  vim.env.TESTING_RUNNER_ROOT = runners
  local got, problem, done = nil, nil, false
  local here = vim.fn.tempname() .. "-here" -- not a git checkout: no repository of "this folder"
  vim.fn.mkdir(here, "p")
  release.step(here, { "--repos" }, function(d, p)
    got, problem, done = d, p, true
  end)
  vim.wait(60000, function()
    return done
  end, 20)
  vim.env.TESTING_RUNNER_ROOT = env_saved
  vim.fn.delete(runners, "rf")
  vim.fn.delete(here, "rf")
  eq(problem, nil, "real child: no problem")
  eq(got and got.step, "repos", "real child: the document of the step")
  eq(got and type(got.repos), "table", "real child: the list of repositories")

  release.interactive = saved.interactive
  vim.ui.select = saved.select
  require("testing.notify").get = saved.notify
end
