-- TESTS/testing/ci_commit_wsl_trust_spec.lua -- `ci commit --wsl` checks the workspace trust on the Windows side,
-- before anything goes to WSL2, as `ci commit` without --wsl does: the mirror runs with TESTING_TRUST=1 and WSL2 is no
-- boundary. A real repository in the temp directory, the trust store of the spec, WSL2 replaced by a recorder.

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
      ("%s: %q not in %s"):format(msg, needle, tostring(haystack):sub(1, 400))
    )
  end

  local commit = require("testing.ci.commit")
  local wsl = require("testing.ci.wsl")
  local trust = require("testing.trust")

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-wsl-trust"
  local root = base .. "/repo"
  vim.fn.mkdir(root, "p")
  local function git(args)
    local res = vim.system(vim.list_extend({ "git", "-C", root }, args), { text = true }):wait()
    return vim.trim(res.stdout or "")
  end
  local function commit_file(text, msg)
    local f = assert(io.open(root .. "/.testing.lua", "wb"))
    f:write(text)
    f:close()
    git({ "add", ".testing.lua" })
    git({ "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", msg })
    return git({ "rev-parse", "HEAD" })
  end
  git({ "init", "-q", "-b", "main" })
  local c1 = commit_file("return {}\n", "one")

  -- WSL2 is never reached for a refused root: both ways in are recorded
  local saved_run, saved_bash = wsl.run, wsl.run_bash
  local reached = 0
  local function fake_run()
    reached = reached + 1
    return nil, "fake WSL2"
  end
  local function fake_bash()
    reached = reached + 1
    return 3, "", "fake"
  end
  wsl.run, wsl.run_bash = fake_run, fake_bash
  local saved_missing = commit.wsl_missing
  local lacks, asked = {}, 0
  local function fake_missing()
    asked = asked + 1
    return lacks, lacks == nil and "exit 124" or nil
  end
  commit.wsl_missing = fake_missing
  local function call(...)
    local out, err = {}, {}
    local code = commit.main({ ... }, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
      env = {},
    })
    return { code = code, out = table.concat(out, "\n"), err = table.concat(err, "\n") }
  end

  local store = base .. "/trust.json"
  local prev = trust.arm({ env = {}, store = store })

  -- an untrusted root: refused with the message of the gate, exit 2, before WSL2
  local r = call("HEAD", "--wsl", "--root=" .. root, "--agent")
  eq(r.code, 2, "an untrusted root with --wsl: exit 2")
  has(r.err, trust.REFUSED, "... with the refusal of the gate")
  has(r.out, "ci commit ERROR", "... and a verdict line for an agent")
  eq(reached, 0, "... and nothing went to WSL2")
  eq(asked, 0, "... nor was it asked for its tools (the pipeline of the root says which)")
  -- --quick goes to WSL2 by itself: the same gate
  r = call("HEAD", "--quick", "--wsl", "--root=" .. root)
  eq({ r.code, reached }, { 2, 0 }, "--quick --wsl: refused before WSL2 as well")

  -- --trust-once: this run goes on (to WSL2), nothing is stored
  trust.arm({ env = {}, store = store, once = true })
  r = call("HEAD", "--wsl", "--root=" .. root)
  ok(r.code ~= 2, "--trust-once with --wsl: not refused: " .. r.err)
  eq(reached, 1, "... and the check goes to WSL2")
  eq(vim.uv.fs_stat(store), nil, "... nothing stored")

  -- trusted through the store: a commit that carries another .testing.lua is refused, before WSL2
  trust.arm({ env = {}, store = store })
  ok(trust.add(root, { env = {}, store = store }), "the root is stored")
  local c2 = commit_file("return { changed = true }\n", "two")
  git({ "checkout", "-q", c1, "--", ".testing.lua" })
  git({ "reset", "-q" })
  reached = 0
  r = call(c2, "--wsl", "--root=" .. root)
  eq(r.code, 2, "a commit with another .testing.lua: exit 2 with --wsl")
  has(r.err, c2:sub(1, 12), "... naming the commit")
  eq(reached, 0, "... before WSL2")
  r = call(c1, "--wsl", "--root=" .. root)
  ok(r.code ~= 2, "the commit with the trusted file goes on: " .. r.err)
  eq(reached, 1, "... to WSL2")

  -- a tool the steps need is missing there: the end at once, with its name; WSL2 without an answer goes on
  reached, lacks = 0, { "cargo", "pnpm" }
  r = call(c1, "--wsl", "--root=" .. root, "--agent")
  eq({ r.code, reached }, { 3, 0 }, "a missing tool with --wsl: exit 3, nothing went to WSL2")
  has(r.err, "WSL2 lacks cargo, pnpm", "... it names the tools")
  has(r.out, "ci commit INFRA --wsl: WSL2 lacks cargo, pnpm", "... in the verdict line too")
  r = call(c1, "--quick", "--wsl", "--root=" .. root)
  eq({ r.code, reached }, { 3, 0 }, "... --quick --wsl as well")
  lacks = nil
  call(c1, "--wsl", "--root=" .. root)
  eq(reached, 1, "no answer is not a missing tool: the run goes on")
  lacks = {}

  -- the globs of ci_commit.docs_as_code come from the commit's .testing.lua: never run past the gate
  local c3 = commit_file(
    "_G.__docs_as_code_ran = true\nreturn { ci_commit = { docs_as_code = { 'notes/**' } } }\n",
    "three"
  )
  _G.__docs_as_code_ran = nil
  eq(
    commit.docs_as_code(root, c3),
    {},
    "docs_as_code of a commit with an untrusted .testing.lua: no glob"
  )
  eq(_G.__docs_as_code_ran, nil, "... and the file did not run")

  trust.arm(prev)
  if not prev then
    eq(
      commit.docs_as_code(root, c3),
      { "notes/**" },
      "without the gate the commit's globs are read"
    )
    eq(_G.__docs_as_code_ran, true, "... by running the file")
  end
  _G.__docs_as_code_ran = nil
  wsl.run, wsl.run_bash = saved_run, saved_bash
  commit.wsl_missing = saved_missing
  vim.fn.delete(base, "rf")
end
