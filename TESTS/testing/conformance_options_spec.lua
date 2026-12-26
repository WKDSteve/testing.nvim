-- TESTS/testing/conformance_options_spec.lua -- K17: every option of `config/DEFAULTS.lua` is on the configuration
-- page: missing (in its table, not only by the last name), deviating defaults, unknown documented options, the page
-- setting, and that nothing of the repository runs. No child editor: K17 reads text.

---@diagnostic disable: need-check-nil -- the case body is the guard: a nil raises and fails the case
return function(H)
  local ok = H.ok
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/conformance/support.lua")
  local conformance = require("testing.conformance")

  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end

  local function probe()
    return nil, "no child editor in this spec"
  end

  local DEFAULTS = [==[
---@type Goodp.Config
local sizes = { width = 0.8, max = 1024 * 1024 }
local M = {
  engine = "auto",
  keymaps = {},
  native = sizes,
  smart = {
    limit = 2000,
    timeout = 3000,
    weights = { both = 25 },
  },
  exclude = nil,
  list = { "a", "b" },
}
M.added = true
return M
]==]

  local PAGE = [==[
# Configuration

```lua
require("goodp").setup({
  engine = "auto",
  keymaps = {},
  native = { width = 0.8, max = 1048576 },
  smart = {
    limit = 2000,
    timeout = 3000,
    weights = { both = 25 },
  },
  exclude = nil, -- extra globs
  list = { "a", "b" },
  added = true,
})
```
]==]

  local DEFAULTS_REL = "lua/goodp/config/DEFAULTS.lua"
  local PAGE_REL = "docs/configuration.md"

  ---A repository with the options above and their page.
  local function repo()
    local r = S.new_repo()
    S.write(r .. "/" .. DEFAULTS_REL, DEFAULTS)
    S.write(r .. "/" .. PAGE_REL, PAGE)
    return r
  end

  local function run(r, settings)
    local report = conformance.run(r, { only = { "K17" }, probe = probe, settings = settings })
    return S.check(report, "K17"), report
  end

  local function messages(res)
    return vim.tbl_map(function(f)
      return f.message
    end, res.findings)
  end

  S.run(function()
    -- ── the catalog ────────────────────────────────────────────────────────────────────────────────────
    local catalog = require("testing.conformance.catalog")
    eq(catalog.get("K17").id, "K17", "get finds K17")
    eq(catalog.get("K17").report_only, true, "K17 never fails a gate")

    -- ── nothing to find ────────────────────────────────────────────────────────────────────────────────
    local good = run(S.new_repo())
    eq(good.status, "pass", "the fixture plugin: " .. vim.inspect(messages(good)))

    local full = run(repo())
    eq(messages(full), {}, "a page that lists every option")
    eq(full.status, "pass", "no finding, pass")

    -- ── missing: the name in another place does not count ──────────────────────────────────────────────
    local r = repo()
    S.patch(r, PAGE_REL, "    timeout = 3000,\n", "")
    S.write(r .. "/" .. PAGE_REL, S.slurp(r .. "/" .. PAGE_REL) .. "\nA `timeout` of some kind.\n")
    local res = run(r)
    eq(
      messages(res),
      { "option smart.timeout is not documented in docs/configuration.md (in its table smart)" },
      "an option is looked for in its table"
    )
    eq(res.status, "warn", "a warning")
    eq(res.findings[1].level, "warn", "level")
    eq(res.findings[1].rule, "DOKU-08", "rule")
    eq(res.findings[1].file, PAGE_REL, "file")

    r = repo()
    S.patch(r, PAGE_REL, "    weights = { both = 25 },\n", "")
    eq(
      messages(run(r)),
      { "table smart.weights (1 option(s)) is not documented in docs/configuration.md" },
      "a missing table is one finding"
    )

    -- a commented line, a dotted suffix and a table row under the heading of the table name an option
    r = repo()
    S.patch(r, PAGE_REL, "    timeout = 3000,\n", "    -- timeout = 3000,\n")
    eq(messages(run(r)), {}, "a commented-out entry documents it")

    r = repo()
    S.patch(r, PAGE_REL, "    timeout = 3000,\n    weights = { both = 25 },\n", "")
    S.write(
      r .. "/" .. PAGE_REL,
      S.slurp(r .. "/" .. PAGE_REL)
        .. "\n`weights.both` is the bonus.\n\n## `smart`\n\n| Key | Default |\n| --- | --- |\n| `timeout` | 3000 |\n"
    )
    eq(messages(run(r)), {}, "a dotted suffix and a row under the heading of the table")

    -- ── deviating defaults ─────────────────────────────────────────────────────────────────────────────
    r = repo()
    S.patch(r, PAGE_REL, "limit = 2000", "limit = 500")
    res = run(r)
    eq(
      messages(res),
      { "default of smart.limit is 2000 in DEFAULTS.lua, the page says 500" },
      "a listing with another default"
    )
    eq(type(res.findings[1].line), "number", "with the line of the page")

    r = repo()
    S.patch(r, PAGE_REL, '  engine = "auto",\n', "")
    S.write(
      r .. "/" .. PAGE_REL,
      S.slurp(r .. "/" .. PAGE_REL) .. '\n```lua\nrequire("goodp").setup({ engine = "fzf" })\n```\n'
    )
    eq(messages(run(r)), {}, "an example that sets another value is no default")

    -- ── unknown documented options ─────────────────────────────────────────────────────────────────────
    r = repo()
    S.patch(r, PAGE_REL, "  added = true,\n", "  added = true,\n  old_switch = true,\n")
    S.patch(r, PAGE_REL, "    limit = 2000,\n", "    limit = 2000,\n    old_limit = 1,\n")
    eq(messages(run(r)), {
      "documented option smart.old_limit is unknown to the plugin",
      "documented option old_switch is unknown to the plugin",
    }, "keys of a setup() block that are no option")

    -- the word appears in the plugin's code: it may be taken without a default
    S.write(
      r .. "/lua/goodp/extra.lua",
      "return function(o)\n  return o.old_switch, o.old_limit\nend\n"
    )
    eq(messages(run(r)), {}, "a key the code still reads")

    r = repo()
    S.patch(r, PAGE_REL, "keymaps = {},", 'keymaps = { nonsense_key = "x" },')
    S.write(
      r .. "/" .. PAGE_REL,
      S.slurp(r .. "/" .. PAGE_REL)
        .. '\n```lua\nrequire("other").setup({ nonsense_key = 1 })\n```\n'
        .. '\n```lua\nreturn { "me/other.nvim", opts = { nonsense_key = 1 } }\n```\n'
    )
    eq(messages(run(r)), {}, "a data table and another plugin's options are left alone")

    r = repo()
    S.write(
      r .. "/" .. PAGE_REL,
      S.slurp(r .. "/" .. PAGE_REL)
        .. '\n```lua\nreturn { "me/goodp.nvim", opts = { nonsense_key = 1 } }\n```\n'
    )
    eq(
      messages(run(r)),
      { "documented option nonsense_key is unknown to the plugin" },
      "the opts of the plugin's own lazy.nvim spec"
    )

    r = repo()
    S.write(
      r .. "/" .. PAGE_REL,
      S.slurp(r .. "/" .. PAGE_REL)
        .. '\n```lua\nreturn { "me/goodp.nvim", config = function()\n'
        .. '  require("goodp").setup({ nonsense_key = 1 })\nend }\n```\n'
    )
    eq(
      messages(run(r)),
      { "documented option nonsense_key is unknown to the plugin" },
      "a setup() call in the config of the own spec"
    )

    -- ── the page ───────────────────────────────────────────────────────────────────────────────────────
    r = repo()
    S.remove(r, PAGE_REL)
    res = run(r)
    eq(res.status, "warn", "no page")
    eq(#res.findings, 1, "one finding")
    ok(
      res.findings[1].message:find("no configuration page for 13 option(s)", 1, true) ~= nil,
      res.findings[1].message
    )

    S.write(r .. "/docs/options.md", PAGE)
    eq(messages(run(r, { config_docs = { "docs/options.md" } })), {}, "the page .testing.lua names")
    local named = run(r, { config_docs = { "docs/options.md", "docs/gone.md" } })
    eq(
      messages(named),
      { "conformance.config_docs names docs/gone.md, which does not exist" },
      "a named page that is not there"
    )

    local settings = require("testing.conformance.settings")
    local ids = catalog.ids()
    local s, problems = settings.parse({ config_docs = "docs/options.md" }, ids)
    eq({ s.config_docs, problems }, { { "docs/options.md" }, {} }, "a text is a list of one")
    s, problems = settings.parse({ config_docs = { "../outside.md" } }, ids)
    eq({ s.config_docs, #problems }, { nil, 1 }, "a path that leaves the repository is refused")
    local project = require("testing.config.project")
    local _, pp = project.validate({ conformance = { config_docs = "docs/options.md" } })
    eq(pp, {}, "the project loader knows the key")

    -- ── DEFAULTS ───────────────────────────────────────────────────────────────────────────────────────
    r = repo()
    S.write(r .. "/" .. DEFAULTS_REL, 'error("executed")\nos.exit(7)\n' .. DEFAULTS)
    eq(run(r).status, "pass", "DEFAULTS.lua is read, never run")

    S.write(r .. "/" .. DEFAULTS_REL, 'return require("goodp.config.other")\n')
    eq(run(r).status, "n/a", "no table constructor")
    S.remove(r, DEFAULTS_REL)
    eq(run(r).status, "n/a", "no DEFAULTS.lua")

    -- broken input ends
    local lua_tables = require("testing.conformance.lua_tables")
    for _, src in ipairs({
      "return {",
      "return { a = (",
      'return { a = "x',
      "return { [", -- unfinished key
      "return { a = function( end ) } }",
      "return " .. ("{"):rep(500),
    }) do
      lua_tables.returned_table(src)
    end
    ok(true, "broken input does not hang or raise")

    -- a string that spells an operator is a value, the next statement is not part of it
    for _, text in ipairs({ "/", "-", "*", "and" }) do
      local root = lua_tables.returned_table(
        ('local M = {}\nM.sep = "%s"\nM.limit = 3\nreturn M'):format(text)
      )
      eq(root.entries[1].node.v, "s:" .. text, "the value of a string " .. text)
    end

    -- tables that hold themselves or each other end at a limit instead of running forever
    local k17 = require("testing.conformance.checks.k17_options")
    local cyclic = lua_tables.returned_table("local M = { a = 1 }\nM.again = M\nreturn M")
    ---@cast cyclic -nil
    ok(#k17.options(cyclic) <= 2 * lua_tables.MAX_DEPTH, "a table that holds itself")

    local shared = { "local a0 = { x = 1 }" }
    for i = 1, 14 do
      shared[#shared + 1] = ("local a%d = { p = a%d, q = a%d }"):format(i, i - 1, i - 1)
    end
    shared[#shared + 1] = "return a14"
    local twice = lua_tables.returned_table(table.concat(shared, "\n"))
    ---@cast twice -nil
    eq(#k17.options(twice), k17.MAX_OPTIONS, "shared locals are cut at the limit")

    -- ── pages as they are written in the fleet ─────────────────────────────────────────────────────────
    local function said(defaults, page)
      r = repo()
      S.write(r .. "/" .. DEFAULTS_REL, defaults)
      S.write(r .. "/" .. PAGE_REL, page)
      return messages(run(r))
    end
    local MAPS = 'return { verbs = { Closed = "close", Held = "hold" }, one = 1 }\n'
    eq(
      said(
        MAPS,
        '| `verbs` | `{ Closed = "close", Held = "hold" }` | words |\n| `one` | `1` | one |\n'
      ),
      {},
      "a row that names the table in its first cell names its keys"
    )
    eq(
      #said(MAPS, '| word | `{ Closed = "close" }` |\n| `verbs` | `one` |\n'),
      2,
      "a row without that name does not"
    )

    local LIST = 'return { picks = { "a", "b", "c" }, two = 2 }\n'
    for _, mark in ipairs({ "...", "\226\128\166" }) do
      eq(
        said(
          LIST,
          ('```lua\nsetup({\n  picks = { "a", --[[ %s ]] },\n  two = 2,\n})\n```\n'):format(mark)
        ),
        {},
        "an elided list is no other default"
      )
    end

    eq(
      said('return { mode = "a" }\n', '```lua\nsetup({ mode = "b" })\n```\n'),
      {},
      "one value alone is an example, not a listing"
    )

    for _, wrapped in ipairs({
      "local M = {}\nM.DEFAULTS = { one = 1 }\nreturn M\n",
      "local M = {}\nM.options = { one = 1 }\nreturn M.options\n",
    }) do
      eq(said(wrapped, "`one`\n"), {}, "the options are inside a field of the module")
    end

    eq(
      said(
        "return { draw = { on = true, size = 2 } }\n",
        "```lua\nsetup({\n  -- draw = {\n  --   on = true, -- a comment\n  --   size = 2,\n  -- },\n})\n```\n"
      ),
      {},
      "a commented-out table names its keys"
    )

    eq(
      said(
        "return { rows = { dex = { file = 1, root = 2 } }, map = { a = { x = 1 } } }\n",
        "| `rows` | `{ dex = { file, root } }` |\n| `map` | `table<string, table>` |\n"
      ),
      {},
      "a row names nested keys, and a table typed `table<..>` needs none"
    )

    eq(
      said(
        "return { project = { guards = { fs = 1, state = 2 } } }\n",
        "### Keys (`project`)\n\n| `guards` | table `{ fs, state }` |\n"
      ),
      {},
      "a row below a heading names its table without the parent"
    )

    eq(
      said(
        "local f = function() end\nreturn { dirs = { home = function() end, up = function() end }, one = 1 }\n",
        "`one` `dirs`\n\n```lua\nsetup({ dirs = { work = f }, one = 1 })\n```\n"
      ),
      {},
      "a table of functions takes the user's own names"
    )

    eq(
      said(
        "return { file = { jobs = 1, host = 2, roots = 3 } }\n",
        "```lua\nreturn {\n  jobs = 1,\n  host = 2,\n  roots = 3,\n}\n```\n"
      ),
      {},
      "a listing of one sub-table is about that table"
    )
  end)
end
