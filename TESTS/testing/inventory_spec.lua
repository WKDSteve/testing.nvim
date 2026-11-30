-- TESTS/testing/inventory_spec.lua -- `testing inventory`: the census of the tests of the fleet (specs, sheets, manual
-- sheets, playwright, js unit tests, rust, python), per repository, with files, cases, the dialect of a spec and the
-- engine of a sheet. The first step of the analysis of how tests are written across the repositories.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/cache/support.lua")
  local inv = require("testing.inventory")

  -- ── a path alone ──
  eq(inv.classify("TESTS/a_spec.lua"), "spec")
  eq(inv.classify("TESTS/sheets/b.sheet.lua"), "sheet")
  eq(inv.classify("e2e/app.spec.ts"), "js")
  eq(inv.classify("src/x.test.mjs"), "js")
  eq(inv.classify("src/x.test.tsx"), "js")
  eq(inv.classify("src/x.test.snap"), nil, "a snapshot is no test")
  eq(inv.classify("tests/engine.rs"), "rust-it")
  eq(inv.classify("crates/a/tests/it.rs"), "rust-it")
  eq(inv.classify("src/lib.rs"), "rust", "decided by its text")
  eq(inv.classify("scripts/test_tool.py"), "py")
  eq(inv.classify("scripts/tool_test.py"), "py")
  eq(inv.classify("scripts/tool.py"), nil)
  eq(inv.classify("TESTS/fixtures/proj/TESTS/a_spec.lua"), nil, "a spec in a fixture is test data")
  eq(inv.classify("x/__fixtures__/b.test.ts"), nil)
  eq(inv.classify("lua/plug/init.lua"), nil)

  -- ── a path and its text ──
  local f = inv.refine(
    "TESTS/a_spec.lua",
    'describe("a", function()\n  it("one", function() end)\n  it("two", function() end)\nend)\n'
  )
  eq({ f.kind, f.cases, f.dialect }, { "spec", 2, "busted" })
  f = inv.refine("TESTS/b_spec.lua", "-- head\nreturn function(H)\n  H.eq(1, 1)\nend\n")
  eq(
    { f.kind, f.cases, f.dialect },
    { "spec", 1, "harness" },
    "testing.nvim's own style: the file is the case"
  )
  f = inv.refine(
    "TESTS/e_spec.lua",
    "return function(H)\n  local function it(x) end\n  it('helper')\nend\n"
  )
  eq({ f.cases, f.dialect }, { 1, "harness" }, "a harness file with a helper named it")
  f = inv.refine("TESTS/c_spec.lua", "local x = 1\nassert(x == 1)\n")
  eq({ f.cases, f.dialect }, { 1, "script" }, "run from top to bottom: the file is the case")
  f = inv.refine("TESTS/d_spec.lua", '-- it("not a case")\nlocal s = "it(x)"\n')
  eq(f.dialect, "script", "a comment and a string in the middle of a line are no case")
  f = inv.refine("TESTS/f_spec.lua", "local t = {}\nfunction t.x()\n  return function() end\nend\n")
  eq(f.dialect, "script", "an indented return function is no harness")

  f = inv.refine("TESTS/sheets/a.sheet.lua", 'return { id = "a", steps = {} }\n')
  eq({ f.kind, f.engine }, { "sheet", "rpc" }, "no engine named: rpc")
  f = inv.refine("TESTS/sheets/b.sheet.lua", 'return {\n  engine = "browser",\n}\n')
  eq({ f.kind, f.engine }, { "sheet", "browser" })
  f = inv.refine(
    "TESTS/sheets/n.sheet.lua",
    'return {\n  setup = function()\n    require("x").setup({ picker = { engine = "select" } })\n  end,\n}\n'
  )
  eq(f.engine, "rpc", "an engine deeper inside is the plugin's, not the sheet's")
  f = inv.refine(
    "TESTS/sheets/w.sheet.lua",
    '-- head\nreturn {\n    -- the id\n    id = "w",\n    setup = function()\n        x({ engine = "fzf" })\n    end,\n    engine = "desktop",\n}\n'
  )
  eq(f.engine, "desktop", "a sheet indented by four columns")
  f = inv.refine(
    "TESTS/sheets/l.sheet.lua",
    'local OTHER = {\n  engine = "fzf",\n}\nlocal sheet = {\n  id = "l",\n  engine = "browser",\n}\nreturn sheet\n'
  )
  eq(f.engine, "browser", "a table built in a local and returned by name")
  f = inv.refine("TESTS/sheets/c.sheet.lua", "return { engine = 'manual', manual = { 'look' } }\n")
  eq({ f.kind, f.engine }, { "manual", "manual" }, "a guided walk for a person")

  f = inv.refine(
    "e2e/a.spec.ts",
    "import { test, expect } from '@playwright/test'\ntest('a', async () => {})\ntest.only('b', async () => {})\ntest.describe('c', () => {})\n"
  )
  eq({ f.kind, f.cases }, { "e2e", 2 }, "describe is no case")
  f = inv.refine(
    "src/a.test.ts",
    "import { it, describe } from 'vitest'\ndescribe('x', () => {\n  it('a', () => {})\n  it('b', () => {})\n})\n"
  )
  eq({ f.kind, f.cases }, { "js-unit", 2 })

  eq(inv.refine("src/lib.rs", "pub fn x() {}\n"), nil, "rust without tests")
  f = inv.refine(
    "src/lib.rs",
    "pub fn x() {}\n#[cfg(test)]\nmod tests {\n  #[test]\n  fn a() {}\n  #[tokio::test]\n  async fn b() {}\n  #[test_case(1)]\n  fn c(_: u8) {}\n}\n"
  )
  eq({ f.kind, f.cases }, { "rust-unit", 3 })
  f = inv.refine("tests/it.rs", "#[test]\nfn a() {}\n")
  eq({ f.kind, f.cases }, { "rust-it", 1 })
  f = inv.refine(
    "scripts/test_x.py",
    "def test_a():\n    pass\nasync def test_b():\n    pass\ndef helper():\n    pass\n"
  )
  eq({ f.kind, f.cases }, { "py", 2 })
  f = inv.refine("TESTS/big_spec.lua", nil)
  eq({ f.kind, f.cases }, { "spec", 1 }, "a file too large to read still counts")

  -- ── a fleet: a plain folder and a checkout ──
  local fleet = vim.fs.normalize(vim.fn.tempname())
  local plain = fleet .. "/plain.nvim"
  S.write(
    plain .. "/TESTS/a_spec.lua",
    'describe("a", function()\n  it("x", function() end)\nend)\n'
  )
  S.write(plain .. "/TESTS/sheets/s.sheet.lua", "return { steps = {} }\n")
  S.write(plain .. "/TESTS/sheets/m.sheet.lua", 'return { engine = "manual" }\n')
  S.write(plain .. "/TESTS/fixtures/p/TESTS/z_spec.lua", 'it("fixture", function() end)\n')
  S.write(plain .. "/node_modules/dep/x.test.js", "test('dep', () => {})\n")
  S.write(plain .. "/lua/plain.lua", "return {}\n")
  local app = fleet .. "/app"
  S.write(app .. "/e2e/a.spec.ts", "import { test } from '@playwright/test'\ntest('a', () => {})\n")
  S.write(
    app .. "/src/b.test.ts",
    "import { test } from 'vitest'\ntest('b', () => {})\ntest('c', () => {})\n"
  )
  S.write(app .. "/src-tauri/src/lib.rs", "#[cfg(test)]\nmod t {\n  #[test]\n  fn a() {}\n}\n")
  S.write(app .. "/src-tauri/tests/it.rs", "#[test]\nfn a() {}\n#[test]\nfn b() {}\n")
  S.write(app .. "/build/out.test.js", "test('ignored', () => {})\n")
  S.write(app .. "/.gitignore", "build/\n")
  local function git(cwd, ...)
    local r = vim
      .system(
        { "git", "-c", "user.name=t", "-c", "user.email=t@example.com", ... },
        { cwd = cwd, text = true }
      )
      :wait()
    ok(r.code == 0, "git " .. table.concat({ ... }, " ") .. ": " .. tostring(r.stderr))
    return r.stdout
  end
  git(app, "init", "-q")
  git(app, "add", "-A")
  git(app, "commit", "-q", "-m", "one")
  local sha = vim.trim(git(app, "rev-parse", "--short=12", "HEAD"))
  local empty = fleet .. "/empty"
  S.write(empty .. "/README.md", "nothing\n")

  local repos = inv.collect({ plain, app, empty })
  eq(#repos, 3)
  local p, a = repos[1], repos[2]
  eq(p.name, "plain.nvim")
  eq(p.sha, nil, "a plain folder has no revision")
  eq(p.kinds.spec, { files = 1, cases = 1 }, "the fixture spec is test data")
  eq(p.kinds.sheet, { files = 1, cases = 1 })
  eq(p.kinds.manual, { files = 1, cases = 1 })
  eq(p.kinds["js-unit"], nil, "node_modules is not walked")
  eq(p.dialects, { busted = 1 })
  eq(p.engines, { rpc = 1, manual = 1 })
  eq(a.sha, sha, "a checkout names its revision")
  eq(a.kinds.e2e, { files = 1, cases = 1 })
  eq(a.kinds["js-unit"], { files = 1, cases = 2 }, "an ignored build folder is not listed")
  eq(a.kinds["rust-unit"], { files = 1, cases = 1 })
  eq(a.kinds["rust-it"], { files = 1, cases = 2 })
  eq(#repos[3].files, 0)

  local lines = inv.render(repos)
  eq(lines[1], "INVENTORY | 2 of 3 repositories have tests | files/cases per kind")
  has(lines[2], "repo")
  has(lines[2], "rust-unit")
  has(table.concat(lines, "\n"), "plain.nvim")
  ok(not table.concat(lines, "\n"):find("empty", 1, true), "a repository without tests has no row")
  has(lines[#lines - 2], "TOTAL")
  eq(lines[#lines - 1], "spec dialects: busted 1")
  eq(lines[#lines], "sheet engines: manual 1, rpc 1")

  -- ── the command ──
  local function main(argv, env)
    local out = {}
    local code = inv.main(argv, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        out[#out + 1] = "ERR " .. s
      end,
      getenv = function(name)
        return env[name]
      end,
    })
    return code, table.concat(out, "\n")
  end

  local json = vim.fs.normalize(vim.fn.tempname()) .. ".json"
  local code, text = main({ "--roots=" .. plain .. "," .. app, "--json=" .. json }, {})
  eq(code, inv.EXIT_OK, text)
  has(text, "INVENTORY | 2 of 2 repositories")
  has(text, "json: " .. json)
  local doc = vim.json.decode(S.read(json))
  eq(#doc.repos, 2)
  eq(doc.repos[2].sha, sha)
  local paths = {}
  for _, file in ipairs(doc.repos[1].files) do
    paths[#paths + 1] = file.path .. " " .. file.kind
  end
  eq(
    paths,
    { "TESTS/a_spec.lua spec", "TESTS/sheets/m.sheet.lua manual", "TESTS/sheets/s.sheet.lua sheet" }
  )

  code, text = main({ "--roots=" .. app, "--kind=e2e,rust-it", "--json=" .. json }, {})
  eq(code, inv.EXIT_OK, text)
  local kinds = vim.tbl_keys(vim.json.decode(S.read(json)).repos[1].kinds)
  table.sort(kinds)
  eq(kinds, { "e2e", "rust-it" }, "--kind counts only the named kinds")

  -- the fleet: the checkouts below REPOS_DIR (a linked worktree is a copy) and the config, named nvim-config
  vim.fn.mkdir(plain .. "/.git", "p")
  vim.fn.mkdir(empty .. "/.git", "p")
  S.write(fleet .. "/copy/.git", "gitdir: elsewhere\n")
  S.write(fleet .. "/copy/TESTS/c_spec.lua", 'it("c", function() end)\n')
  local config = vim.fs.normalize(vim.fn.tempname())
  S.write(config .. "/TESTS/k_spec.lua", 'it("k", function() end)\n')
  code, text = main({}, { REPOS_DIR = fleet, NVIM_CONFIG_DIR = config })
  eq(code, inv.EXIT_OK, text)
  has(text, "INVENTORY | 3 of 4 repositories", "plain, app, empty and the config")
  has(text, "\nnvim-config ")
  ok(not text:find("\ncopy", 1, true), "a linked worktree is a copy")
  text = select(2, main({}, {}))
  has(text, "note: REPOS_DIR is not set")
  has(text, "note: NVIM_CONFIG_DIR is not set")

  code, text = main({ "--roots=" .. fleet .. "/no-such" }, {})
  eq(code, inv.EXIT_OK)
  has(text, "no-such is no directory")

  -- usage and failures
  eq(main({ "--bogus" }, {}), inv.EXIT_USAGE)
  eq(main({ "--kind=nope" }, {}), inv.EXIT_USAGE)
  eq(main({ "--roots=" .. app, "--json=" .. fleet .. "/no/such/dir/x.json" }, {}), inv.EXIT_FAILED)

  -- the command line hands it over
  local cli_out = {}
  local cli_code = require("testing.cli").main({ "inventory", "--help" }, {
    out = function(s)
      cli_out[#cli_out + 1] = s
    end,
    err = function(s)
      cli_out[#cli_out + 1] = s
    end,
  })
  eq(cli_code, 0)
  has(table.concat(cli_out, "\n"), "usage: testing inventory")

  S.remove(fleet)
  S.remove(config)
  os.remove(json)
end
