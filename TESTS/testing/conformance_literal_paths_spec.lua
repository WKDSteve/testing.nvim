-- TESTS/testing/conformance_literal_paths_spec.lua -- the static rule PATH-01 (`testing.conformance.rules.paths`): a call
-- that resolves `$NAME` and `~` in a real path is found, through an alias, over several lines and as a value, and is
-- left alone when it says what it means. K15 reports it as a warning; this repository has no hit at all.
-- @cache-inputs lua/ plugin/ scripts/

return function(H)
  local eq, ok = H.eq, H.ok
  local rule = require("testing.conformance.rules.paths")

  ---@param src string[]
  ---@return string[] hits `<line> <function> <kind>`
  local function scan(src)
    return vim.tbl_map(function(h)
      return ("%d %s %s"):format(h.line, h.fn, h.kind)
    end, rule.scan(table.concat(src, "\n")))
  end

  -- ── found ──────────────────────────────────────────────────────────────────────────────────────────
  local red = {
    { "a call", { "local a = 1", "local p = vim.fs.normalize(x)" }, { "2 normalize call" } },
    {
      "the four without a switch",
      {
        "vim.fs.dir(d, { depth = 2 })",
        "vim.fs.find(n, o)",
        "vim.fs.root(p, m)",
        "vim.fs.relpath(a, b)",
      },
      { "1 dir call", "2 find call", "3 root call", "4 relpath call" },
    },
    {
      "options without the key",
      { "vim.fs.normalize(x, { win = true })" },
      { "1 normalize call" },
    },
    {
      "over several lines",
      {
        "local root =",
        "  vim.fs",
        "    .normalize(",
        "      vim.fn.fnamemodify(x, ':p')",
        "    )",
      },
      { "2 normalize call" },
    },
    {
      "expand_env of a call inside the call",
      { "vim.fs.normalize(f(x, { expand_env = false }))" },
      { "1 normalize call" },
    },
    {
      "expand_env in a comment",
      { "vim.fs.normalize(x --[[, { expand_env = false }]])" },
      { "1 normalize call" },
    },
    {
      "behind a concatenation",
      { 'local p = "a" .. vim.fs.normalize(x)' },
      { "1 normalize call" },
    },
    { "a string call", { 'vim.fs.normalize "x"' }, { "1 normalize call" } },
    {
      "an alias",
      { "local normalize = vim.fs.normalize", "local p = normalize(x)" },
      { "2 normalize call" },
    },
    {
      "an alias of vim.fs",
      { "local fs = vim.fs", "for n in fs.dir(d) do end", "fs.basename(x)" },
      { "2 dir call" },
    },
    {
      "aliases in a list, behind a local without a value",
      {
        "local x",
        "local base, norm = vim.fs.basename, vim.fs.normalize",
        "norm(",
        "  base(x)",
        ")",
      },
      { "3 normalize call" },
    },
    { "a value", { "local ok, it = pcall(vim.fs.dir, d)" }, { "1 dir value" } },
    { "a value for map", { "return vim.tbl_map(vim.fs.normalize, l)" }, { "1 normalize value" } },
    {
      "an alias as a value",
      { "local n = vim.fs.normalize", "M.norm = n" },
      { "2 normalize value" },
    },
    {
      "an exemption without a reason",
      { "vim.fs.normalize(x) -- literal-paths:" },
      { "1 normalize unreasoned" },
    },
    {
      "an exemption further up",
      { "-- literal-paths: typed", "local a = 1", "vim.fs.normalize(x)" },
      { "3 normalize call" },
    },
  }
  for _, c in ipairs(red) do
    eq(scan(c[2]), c[3], c[1])
  end

  -- ── left alone ─────────────────────────────────────────────────────────────────────────────────────
  local green = {
    { "a real name", { "vim.fs.normalize(x, { expand_env = false })" } },
    { "a typed one", { "vim.fs.normalize(x, { expand_env = true })" } },
    {
      "options over several lines",
      { "vim.fs.normalize(", "  f(x, y),", "  { win = w, expand_env = false }", ")" },
    },
    {
      "options with a name",
      { "local LITERAL = { expand_env = false }", "vim.fs.normalize(x, LITERAL)" },
    },
    { "a value with options", { "pcall(vim.fs.normalize, x, { expand_env = false })" } },
    { "an alias with options", { "local n = vim.fs.normalize", "n(x, { expand_env = false })" } },
    { "functions that do not resolve", { "vim.fs.joinpath(a, b)", "vim.fs.dirname(a)" } },
    { "comments and strings", { "-- vim.fs.normalize(x)", 'local s = "vim.fs.dir(x)"' } },
    { "something else", { "self.vim.fs.normalize(x)", "vim.fs.normalized(x)" } },
    { "a question", { "if vim.fs.root then f() end", "local r = vim.fs.root and 1" } },
    {
      "a method and a later local of the alias' name",
      {
        "local norm = vim.fs.normalize",
        "x:norm(y); x.norm(y)",
        "local function norm(p) return p end",
        "norm(x)",
      },
    },
    {
      "the result of a call is no alias",
      { "local p = vim.fs.normalize(x, { expand_env = true })", "f(p)" },
    },
    { "an exemption", { "vim.fs.normalize(x) -- literal-paths: the user typed it" } },
    {
      "an exemption above the statement",
      {
        "-- literal-paths: the option is typed,",
        "-- once",
        "local root =",
        "  vim.fs.normalize(x)",
      },
    },
  }
  for _, c in ipairs(green) do
    eq(scan(c[2]), {}, c[1])
  end

  -- ── the rule ───────────────────────────────────────────────────────────────────────────────────────
  local function run(files)
    ---@type any (the part of the context that the rule reads)
    local ctx = {
      sources = function(dir)
        return vim.tbl_map(function(f)
          return { rel = f[1], text = f[2], lines = vim.split(f[2], "\n", { plain = true }) }
        end, files[dir] or {})
      end,
    }
    return assert(rule.rules[1].run(ctx))
  end
  local items = run({
    lua = { { "lua/a.lua", "local a\nvim.fs.dir(b)" } },
    scripts = { { "scripts/s.lua", "vim.fs.normalize(b) -- literal-paths:" } },
  })
  eq(#items, 2, "lua/ and scripts/ are read")
  eq({ items[1].file, items[1].line, items[1].level }, { "lua/a.lua", 2, "warn" }, "an item")
  H.has(items[1].message, "vim.fs.dir resolves", "the message names the function")
  H.has(items[2].message, "needs a reason", "the message asks for the reason")
  local many = run({ lua = { { "lua/a.lua", ("vim.fs.dir(b)\n"):rep(25) } } })
  eq(#many, 21, "a long list is cut")
  H.has(many[21].message, "and 5 more", "the rest is counted")

  -- ── armed: a warning elsewhere, an error here ──────────────────────────────────────────────────────
  local armed = require("testing.conformance.rules").index()["PATH-01"]
  ok(armed, "K15 runs the rule")
  eq(armed.severity, "recommended", "it fails no gate of another repository")

  local root = require("testing.deps").self_dir()
  local hits, files = {}, 0
  for _, dir in ipairs({ "lua", "plugin", "scripts" }) do
    for name, kind in require("testing.paths").dir(root .. "/" .. dir, { depth = 20 }) do
      if kind == "file" and name:sub(-4) == ".lua" then
        files = files + 1
        local f = assert(io.open(root .. "/" .. dir .. "/" .. name, "rb"))
        local text = f:read("*a"):gsub("\r", "")
        f:close()
        for _, h in ipairs(rule.scan(text)) do
          hits[#hits + 1] = ("%s/%s:%d vim.fs.%s"):format(dir, name, h.line, h.fn)
        end
      end
    end
  end
  ok(files > 100, "the sources were read")
  eq(hits, {}, "no path of this repository is resolved without saying so")
end
