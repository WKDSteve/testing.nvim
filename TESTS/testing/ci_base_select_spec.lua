-- TESTS/testing/ci_base_select_spec.lua -- `testing ci commit` runs only the red Playwright tests of a step at the
-- base (`testing.ci.base_select`): which arguments the step gets, when it runs whole instead, and a fake Playwright
-- step through the whole run.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields

-- the fallback case replaces functions of `snapshot` and `commit` for one run
---@diagnostic disable: duplicate-set-field

return function(H)
  local S = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/ci_commit_support.lua"
  ).new(H, "ci-base-select")
  local eq, has, call = S.eq, S.has, S.call
  local select_ = require("testing.ci.base_select")
  local ci = require("testing.ci")

  -- the unit: which command takes Playwright arguments
  do
    local tree = S.tmp .. "/pkg"
    S.write(
      tree .. "/ui/package.json",
      vim.json.encode({
        scripts = {
          e2e = "playwright test",
          staged = "node stage.mjs && playwright test --project=a",
          tail = "playwright test && node report.mjs",
          either = "playwright test || true",
        },
      })
    )
    local function how(argv)
      local got, why = select_.playwright_command(argv, tree)
      return got or why
    end
    eq(how({ "pnpm", "--dir", "ui", "e2e" }), { dir = "ui", sep = {} }, "pnpm with --dir")
    eq(
      how({ "C:/x/pnpm.cmd", "--dir=./ui/", "run", "staged" }),
      { dir = "ui", sep = {} },
      "the shim, --dir=, run, a script that ends in playwright test"
    )
    eq(how({ "npm", "--prefix", "ui", "run", "e2e" }), { dir = "ui", sep = { "--" } }, "npm: --")
    eq(how({ "npx", "playwright", "test" }), { dir = "", sep = {} }, "playwright test named")
    has(how({ "pnpm", "--dir", "ui", "tail" }), "does not end in", "a command after playwright")
    has(how({ "pnpm", "--dir", "ui", "either" }), "does not end in", "a script with ||")
    has(how({ "pnpm", "--dir", "ui", "nothing" }), "not in package.json", "an unknown script")
    has(how({ "pnpm", "--filter", "ui", "e2e" }), "not known", "an option it does not know")
    has(how({ "python", "run.py" }), "not known to pass arguments", "another command")
  end

  -- the unit: the arguments, and the reasons to run whole
  do
    local base, head = S.tmp .. "/base", S.tmp .. "/head"
    local same, old, new = "same\n", "old\n", "old\nand a line\n"
    for _, t in ipairs({ base, head }) do
      S.write(t .. "/ui/package.json", vim.json.encode({ scripts = { e2e = "playwright test" } }))
      S.write(t .. "/ui/e2e/a.spec.ts", same)
    end
    S.write(base .. "/ui/e2e/b.spec.ts", old)
    S.write(head .. "/ui/e2e/b.spec.ts", new)
    S.write(head .. "/ui/e2e/c.spec.ts", same)
    local pipeline = {
      steps = {
        e2e = { argv = { "pnpm", "--dir", "ui", "e2e" } },
        other = { argv = { "python", "x.py" } },
        suite = { inprocess = "run", argv = {} },
      },
    }
    local function item(file, line, step)
      return { step = step or "e2e", file = file, line = line, col = 1, text = "t" }
    end
    local function plan(items, extra)
      local doc = { steps = { vim.tbl_extend("force", { name = "e2e" }, extra or {}) } }
      return select_.plan(items, doc, pipeline, head, base)
    end
    local args, _, whole =
      plan({ item("a.spec.ts", 3), item("b.spec.ts", 7), item("a.spec.ts", 3) })
    eq(
      args.e2e,
      { "ui/e2e/a.spec.ts:3", "ui/e2e/b.spec.ts", "--shard=1/1" },
      "a line only for an unchanged file, each test once, the shard overridden"
    )
    eq(whole, {}, "nothing runs whole")
    -- the tree is taken as it is named: a space, an umlaut, pattern characters
    for _, name in ipairs({ "my b\195\164se", "a`b`[c] $d'e" }) do
      local tree = S.tmp .. "/" .. name
      S.write(tree .. "/ui/package.json", '{"scripts":{"e2e":"playwright test"}}')
      S.write(tree .. "/ui/e2e/a.spec.ts", same)
      S.write(tree .. "/ui/node_modules/x/e2e/a.spec.ts", same)
      S.write(tree .. "/.cache/e2e/a.spec.ts", same)
      local doc = { steps = { { name = "e2e" } } }
      args = select_.plan({ item("a.spec.ts", 3) }, doc, pipeline, head, tree)
      eq(args.e2e, { "ui/e2e/a.spec.ts:3", "--shard=1/1" }, "the tree " .. name)
    end
    args, _, whole = plan({ item("a.spec.ts", 3), item("c.spec.ts", 1) })
    eq(args.e2e, nil, "a red file that is not at the base: not narrowed")
    has(whole[1] and whole[1].why, "c.spec.ts is not at the base", "... and why")
    args, _, whole = plan({ { step = "e2e", text = "red", whole = true } })
    eq(args.e2e, nil, "a red step without a finding is not narrowed")
    has(whole[1] and whole[1].why, "names no test", "... and why")
    args, _, whole = plan({ item("a.spec.ts", 3) }, { findings = { {} }, findings_total = 500 })
    eq(args.e2e, nil, "a cut list of findings is not narrowed")
    has(whole[1] and whole[1].why, "cut", "... and why")
    args, _, whole = plan({ item("a[id].spec.ts", 3) })
    eq(args.e2e, nil, "a name that is no plain word is not passed on")
    has(whole[1] and whole[1].why, "cannot be passed", "... and why")
    args, _, whole = select_.plan(
      { item("a.spec.ts", 3, "other") },
      { steps = { { name = "other" } } },
      pipeline,
      head,
      base
    )
    eq(args, {}, "a command that takes no arguments is not narrowed")
    has(whole[1] and whole[1].why, "python", "... and why")
  end

  -- --step-args: a JSON object of word lists, only for a selected process step
  do
    eq(
      ci.parse({ "--step=e2e", '--step-args={"e2e":["a:1"]}' }).step_args,
      { e2e = { "a:1" } },
      "ok"
    )
    for _, bad in ipairs({ "x", '{"e2e":"a"}', '{"e2e":[1]}' }) do
      local got, why = ci.parse({ "--step-args=" .. bad })
      eq(got, nil, "refused: " .. bad)
      has(why, "--step-args", "... naming the option")
    end
    local planned = { { step = { name = "e2e" }, argv = { "pnpm", "e2e" } } }
    eq(ci.append_step_args(planned, { e2e = { "a.spec.ts:1" } }), nil, "appended")
    eq(planned[1].argv, { "pnpm", "e2e", "a.spec.ts:1" }, "... at the end")
    has(ci.append_step_args(planned, { gone = {} }), "no selected process step", "unknown step")
    has(ci.append_step_args(planned, { e2e = { "a|b" } }), "cmd.exe", "a word cmd.exe would read")
  end

  -- the whole run: a fake Playwright whose tests are the lines of e2e/app.spec.ts (`ok <name>` or `fail <name>`); it
  -- takes <file>[:<line>] arguments and logs what it was given
  local nvim = vim.v.progpath
  local log = S.tmp .. "/args.log"
  local FAKE = table.concat({
    "local root = _G.arg[1]",
    "local given = {}",
    "for i = 4, #_G.arg do",
    "  if _G.arg[i]:sub(1, 2) ~= '--' then given[#given + 1] = _G.arg[i] end",
    "end",
    ("local l = assert(io.open(%q, 'ab'))"):format(log),
    "l:write(table.concat(vim.list_slice(_G.arg, 4), ' ') .. '\\n')",
    "l:close()",
    "if #given > 0 and vim.uv.fs_stat(root .. '/nosel.txt') then",
    "  io.stderr:write('no tests found\\n')",
    "  os.exit(1)",
    "end",
    "local failed = {}",
    "for _, path in ipairs(vim.fn.globpath(root .. '/e2e', '*.spec.ts', false, true)) do",
    "  local rel = 'e2e/' .. vim.fs.basename(path)",
    "  local n = 0",
    "  for line in io.lines(path) do",
    "    n = n + 1",
    "    local chosen = #given == 0",
    "    for _, g in ipairs(given) do",
    "      chosen = chosen or g == rel or g == rel .. ':' .. n",
    "    end",
    "    local name = line:match('^fail (%S+)')",
    "    if chosen and name then",
    "      local sep = ' \\226\\128\\186 '",
    "      failed[#failed + 1] = '    ' .. vim.fs.basename(path) .. ':' .. n .. ':1' .. sep .. name",
    "    end",
    "  end",
    "end",
    "if #failed > 0 then",
    "  io.stdout:write('  ' .. #failed .. ' failed\\n' .. table.concat(failed, '\\n') .. '\\n')",
    "  os.exit(1)",
    "end",
  }, "\n") .. "\n"
  local CFG = (
    "return { plugin = 'proj', minit = false, guards = { fs = 'off' }, ci = { default = 'app', "
    .. "profiles = { app = { 'e2e' } }, steps = { e2e = { run = { %q, '--headless', '-u', 'NONE', '-i', 'NONE', "
    .. "'-l', 'fake.lua', '${root}', 'playwright', 'test' } } } } }\n"
  ):format(nvim)
  local function args_of_runs()
    local out = {}
    for line in io.lines(log) do
      out[#out + 1] = line
    end
    os.remove(log)
    return out
  end

  local root = S.project("e2eproj", {
    [".testing.lua"] = CFG,
    ["fake.lua"] = FAKE,
    ["e2e/app.spec.ts"] = "ok alpha\nok beta\nok gamma\n",
  })
  -- without --agent: the lines that say what runs at the base are part of the output. Two checks of two runs each, so
  -- the file stays well below its time limit: the red test is at the base already, once in the same spec file and once
  -- in a changed one
  S.commit(root, { ["e2e/app.spec.ts"] = "ok alpha\nfail beta\nok gamma\n" }, "red beta")
  local c3 = S.commit(root, { ["lua/proj/x.lua"] = "return 1\n" }, "unrelated, beta stays red")
  local r3 = call(root, c3)
  has(r3.out, "KNOWN-RED 0 new, 1 known", "beta stays red: known")
  local runs = args_of_runs()
  eq(runs, { "", "e2e/app.spec.ts:2 --shard=1/1" }, "the base gets only the red test")
  has(r3.out, "runs only the red tests", "... and says so")

  local c4 = S.commit(
    root,
    { ["e2e/app.spec.ts"] = "ok alpha\nfail beta\nok gamma\nok more\n" },
    "the spec file grows"
  )
  local r4 = call(root, c4)
  has(r4.out, "KNOWN-RED 0 new, 1 known", "the same red test in a changed file: known")
  runs = args_of_runs()
  eq(runs, { "", "e2e/app.spec.ts --shard=1/1" }, "a changed spec file runs without a line")

  -- the narrowed run at the base says nothing (a fake `run_ci`): the steps run whole there
  do
    local commit = require("testing.ci.commit")
    local snapshot = require("testing.ci.snapshot")
    local tree = S.tmp .. "/fallback"
    S.write(tree .. "/.testing.lua", CFG)
    S.write(tree .. "/e2e/app.spec.ts", "fail beta\n")
    local saved = {
      create = snapshot.create,
      remove = snapshot.remove,
      parent = snapshot.parent,
      changed = snapshot.changed_files,
      run_ci = commit.run_ci,
      runner_key = commit.runner_key,
    }
    snapshot.parent = function()
      return ("b"):rep(40)
    end
    snapshot.changed_files = function()
      return { "lua/x.lua" }
    end
    snapshot.create = function(_, sha)
      return { root = tree, sha = sha, dir = tree, tree = tree, state = tree }
    end
    snapshot.remove = function()
      return true
    end
    commit.runner_key = function()
      return "runner-1"
    end
    local red = { file = "app.spec.ts", line = 1, col = 1, text = "beta" }
    local function doc(findings)
      return { profile = "app", steps = { { name = "e2e", state = "red", findings = findings } } }
    end
    local at_base = {}
    commit.run_ci = function(snap, _, extra)
      if snap.sha:sub(1, 1) == "a" then
        return 1, doc({ red }), ""
      end
      local narrowed = table.concat(extra, " "):find("--step-args=", 1, true) ~= nil
      at_base[#at_base + 1] = narrowed
      return 1, doc(narrowed and {} or { red }), ""
    end
    local args = commit.parse({ ("a"):rep(40), "--force" })
    args.state_dir = S.tmp .. "/fallback-state"
    local said = {}
    local r = commit.check(tree, ("a"):rep(40), args, function(text)
      said[#said + 1] = text
    end)
    snapshot.create, snapshot.remove = saved.create, saved.remove
    snapshot.parent, snapshot.changed_files = saved.parent, saved.changed
    commit.run_ci, commit.runner_key = saved.run_ci, saved.runner_key
    eq({ r.verdict, #r.new, #r.known }, { "known-red", 0, 1 }, "known, not new")
    eq(at_base, { true, false }, "the base runs the selection, then whole")
    has(table.concat(said, "\n"), "the steps run whole", "... and the fallback is said")
  end

  S.cleanup()
end
