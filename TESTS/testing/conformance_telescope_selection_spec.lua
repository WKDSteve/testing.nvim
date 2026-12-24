-- TESTS/testing/conformance_telescope_selection_spec.lua -- the static rule PICK-01
-- (`testing.conformance.rules.telescope`): the selection all Telescope pickers share is found in files that load
-- Telescope, however the module is named there; a comment, a string, another library and an own function of that name
-- are left alone. K15 reports it as a warning.

return function(H)
  local eq = H.eq
  local rule = require("testing.conformance.rules.telescope")

  ---@param src string[]
  ---@return string[] hits `<line> <kind>`
  local function scan(src)
    return vim.tbl_map(function(h)
      return ("%d %s"):format(h.line, h.kind)
    end, rule.scan(table.concat(src, "\n")))
  end

  local STATE = 'local action_state = require("telescope.actions.state")'

  -- ── found ──────────────────────────────────────────────────────────────────────────────────────────
  local red = {
    { "a call", { STATE, "local e = action_state.get_selected_entry()" }, { "2 use" } },
    {
      "another name",
      { "local s = require 'telescope.actions.state'", "f(s.get_selected_entry())" },
      { "2 use" },
    },
    {
      "without a name",
      { 'local e = require("telescope.actions.state").get_selected_entry()' },
      { "1 use" },
    },
    {
      "loaded with pcall",
      {
        'local ok, st = pcall(require, "telescope.actions.state")',
        "return st.get_selected_entry()",
      },
      { "2 use" },
    },
    {
      "two names at once",
      {
        "local actions, st =",
        '  require("telescope.actions"), require("telescope.actions.state")',
        "st.get_selected_entry()",
      },
      { "3 use" },
    },
    {
      "declared first, assigned later",
      { "local st", 'st = require("telescope.actions.state")', "st.get_selected_entry()" },
      { "3 use" },
    },
    {
      "behind a loader of the plugin",
      {
        'local function load() return require("telescope"), require("telescope.actions.state") end',
        "local actions, action_state",
        "actions, action_state = load()",
        "action_state.get_selected_entry()",
      },
      { "4 use" },
    },
    {
      "a parameter",
      {
        'require("telescope")',
        "return function(action_state)",
        "  action_state.get_selected_entry()",
        "end",
      },
      { "3 use" },
    },
    {
      "a field",
      { 'local ok = pcall(require, "telescope")', "ts.action_state.get_selected_entry()" },
      { "2 use" },
    },
    {
      "an alias of the function",
      { STATE, "local get = action_state.get_selected_entry" },
      { "2 use" },
    },
    {
      "over several lines",
      { STATE, "local e = action_state", "  .get_selected_entry()" },
      { "3 use" },
    },
    {
      "an exemption without a reason",
      { STATE, "action_state.get_selected_entry() -- telescope-selection:" },
      { "2 unreasoned" },
    },
    {
      "an exemption further up",
      {
        STATE,
        "-- telescope-selection: shown",
        "local a = 1",
        "action_state.get_selected_entry()",
      },
      { "4 use" },
    },
  }
  for _, c in ipairs(red) do
    eq(scan(c[2]), c[3], c[1])
  end

  -- ── left alone ─────────────────────────────────────────────────────────────────────────────────────
  local green = {
    {
      "the picker's own selection",
      { STATE, "local e = action_state.get_current_picker(b):get_selection()" },
    },
    {
      "a comment",
      {
        STATE,
        "-- action_state.get_selected_entry()",
        "--[[ action_state.get_selected_entry() ]]",
      },
    },
    { "a string", { STATE, 'local s = "action_state.get_selected_entry()"' } },
    {
      "Telescope only in a comment and a string",
      {
        '-- like require("telescope.actions.state")',
        'local s = "telescope"',
        "action_state.get_selected_entry()",
      },
    },
    {
      "a file without Telescope",
      { "local action_state = {}", "action_state.get_selected_entry()" },
    },
    {
      "another library beside Telescope",
      { STATE, 'local state = require("other.state")', "state.get_selected_entry()" },
    },
    {
      "another library and an own table of the usual name",
      {
        'require("telescope")',
        'local action_state = require("other.state")',
        "action_state.get_selected_entry()",
        "action_state = { get_selected_entry = f }",
        "action_state.get_selected_entry()",
      },
    },
    {
      "an own function of that name",
      { STATE, "local function get_selected_entry() end", "get_selected_entry()" },
    },
    {
      "an own module with it",
      {
        STATE,
        "local M = {}",
        "function M.get_selected_entry() end",
        "M.get_selected_entry = M.get_selected_entry or f",
        "return M.get_selected_entry()",
      },
    },
    { "a method", { STATE, "picker:get_selected_entry()" } },
    { "a longer name", { STATE, "action_state.get_selected_entry_of(x)" } },
    {
      "an exemption",
      { STATE, "action_state.get_selected_entry() -- telescope-selection: what the default opens" },
    },
    {
      "an exemption above",
      {
        STATE,
        "-- telescope-selection: the default action opens this one,",
        "-- so this one is noted",
        "local e = action_state.get_selected_entry()",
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
    lua = { { "lua/a.lua", STATE .. "\nf(action_state.get_selected_entry())" } },
    plugin = {
      { "plugin/p.lua", STATE .. "\naction_state.get_selected_entry() -- telescope-selection:" },
    },
  })
  eq(#items, 2, "lua/ and plugin/ are read")
  eq({ items[1].file, items[1].line, items[1].level }, { "lua/a.lua", 2, "warn" }, "an item")
  H.has(items[1].message, ":get_selection()", "the message names the way out")
  H.has(items[2].message, "needs a reason", "the message asks for the reason")
  local many =
    run({ lua = { { "lua/a.lua", STATE .. ("\naction_state.get_selected_entry()"):rep(25) } } })
  eq(#many, 21, "a long list is cut")
  H.has(many[21].message, "and 5 more", "the rest is counted")

  local armed = require("testing.conformance.rules").index()["PICK-01"]
  H.ok(armed, "K15 runs the rule")
  eq(armed.severity, "recommended", "it fails no gate")
end
