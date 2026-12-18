-- TESTS/testing/trust_prompt_many_spec.lua -- `:Testing ci repos` asks once for all the repositories of the run that
-- are not trusted: yes stores each of them, no stores none and the run starts anyway, nothing is asked when all are
-- trusted or when there is no UI, and the repositories of the run are those `repos_args` names.

---@diagnostic disable: duplicate-set-field, missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local trust = require("testing.trust")
  local prompt = require("testing.bindings.trust_prompt")
  local editor = require("testing.ci.editor")

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-trust-many"
  local store = base .. "/state/trust.json"
  local function repo(name)
    local dir = base .. "/repos/" .. name
    vim.fn.mkdir(dir, "p")
    vim.fn.writefile({ "return { ci = { default = 'fast' } }" }, dir .. "/.testing.lua")
    return dir
  end
  local a, b, c = repo("a.nvim"), repo("b.nvim"), repo("c.nvim")
  local dirs = { a, b, c }

  local real = { select = vim.ui.select, interactive = prompt.interactive, ctx = prompt.ctx }
  prompt.ctx = { env = {}, store = store }
  local ui, answer, asked, shown = true, prompt.YES_ALL, 0, nil
  prompt.interactive = function()
    return ui
  end
  vim.ui.select = function(items, opts, cb)
    asked = asked + 1
    shown = opts.prompt
    eq(
      items,
      { prompt.NO, prompt.ONCE_ALL, prompt.YES_ALL },
      "select: no first, only this time, yes"
    )
    cb(answer)
  end
  local function decide(dir)
    return trust.decide(dir, { env = {}, store = store }).trusted
  end

  -- one is trusted already: the question is about the other two, asked once
  assert(trust.add(b, prompt.ctx))
  eq(prompt.untrusted(dirs), { a, c }, "the untrusted ones are found")
  local done = 0
  local stored
  prompt.ask_many(dirs, function(s)
    done = done + 1
    stored = s
  end)
  eq(asked, 1, "asked once for all of them")
  has(shown, "2 of the repositories", "the question counts them")
  has(shown, "a.nvim, c.nvim", "and names them")
  eq(done, 1, "the run goes on once")
  eq(stored, { a, c }, "both were stored")
  ok(decide(a) and decide(c), "they are trusted now")

  -- nothing left to ask
  asked = 0
  prompt.ask_many(dirs, function() end)
  eq(asked, 0, "all trusted: no question")

  -- no: nothing stored, the run goes on
  os.remove(store)
  asked, answer = 0, prompt.NO
  stored = "unset"
  prompt.ask_many(dirs, function(s)
    stored = s
  end)
  eq(asked, 1, "asked")
  eq(stored, nil, "no: nothing stored")
  ok(not decide(a), "and a stays untrusted")

  -- only this time: trusted for the next run of each repository, nothing stored, spent by that run
  os.remove(store)
  asked, answer = 0, prompt.ONCE_ALL
  prompt.ask_many(dirs, function() end)
  eq(asked, 1, "only this time: asked")
  ok(not decide(a) and not decide(c), "only this time: nothing stored")
  local rargv = require("testing.ci.repos").child_argv(a, { "--json" })
  ok(
    vim.tbl_contains(rargv, "--trust-once"),
    "only this time: the child of a repository gets --trust-once"
  )
  ok(
    not vim.tbl_contains(require("testing.ci.repos").child_argv(a, { "--json" }), "--trust-once"),
    "only this time: spent by that run"
  )
  ok(
    vim.tbl_contains(require("testing.ci.repos").child_argv(c, { "--json" }), "--trust-once"),
    "only this time: every repository of the question has its own"
  )
  -- the children of a multi-repository run start one after the other: a grant outlives the single question's 60 s
  local real_clock, now = prompt.clock, 100
  prompt.clock = function()
    return now
  end
  prompt.ask_many({ a }, function() end)
  now = now + prompt.ONCE_TTL_S + 600
  ok(prompt.take_once(a), "only this time: a repository later in the run still has its grant")
  prompt.clock = real_clock
  asked = 0
  prompt.ask_many(dirs, function() end)
  eq(asked, 1, "only this time: the next run asks again")
  require("testing.bindings.trust_prompt").take_once(a)
  require("testing.bindings.trust_prompt").take_once(c)

  -- no UI: no question, the run goes on
  asked, ui = 0, false
  local went = false
  prompt.ask_many(dirs, function()
    went = true
  end)
  eq(asked, 0, "headless: no question")
  ok(went, "headless: the run goes on")

  -- the repositories of the run are those the arguments name
  local listed = editor.repos_dirs({ "--repos-root=" .. base .. "/repos" })
  table.sort(listed)
  eq(
    vim.tbl_map(vim.fs.basename, listed),
    { "a.nvim", "b.nvim", "c.nvim" },
    "repos_dirs: the repositories below the root"
  )
  eq(
    editor.repos_dirs({ "--no-such-option" }),
    {},
    "repos_dirs: arguments that do not parse give none"
  )

  vim.ui.select, prompt.interactive, prompt.ctx = real.select, real.interactive, real.ctx
  vim.fn.delete(base, "rf")
end
