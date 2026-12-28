-- TESTS/testing/usage_fixture.lua -- one small repository with telemetry of two machines, all of it invented, behind
-- `testing-usage/1`: used by usage_spec.lua and TESTS/golden/regenerate_usage.lua. Never the store of this machine.

local M = {}

local here = vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))

---The golden document (`testing call usage --telemetry`), its `root` written as `M.ROOT`.
M.GOLDEN = vim.fs.normalize(here .. "/../golden/testing-usage-1/usage.json")
M.ROOT = "/fixture/demo.nvim"
M.HOST = "fixture-here"
M.OTHER = "fixture-there"
---The calls only the export of another plugin has.
M.FOREIGN_CALLS = 7340033

---Noon in UTC: the same day in nearly every time zone.
local NOON = {
  ["2026-10-01"] = 1790856000,
  ["2026-10-31"] = 1793448000,
  ["2026-11-30"] = 1796040000,
  ["2026-12-10"] = 1796904000,
}

---@param path string
---@param text string
function M.write(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

---@param path string
---@param value table
local function write_json(path, value)
  M.write(path, vim.json.encode(value))
end

---Whether the two plugins the join needs are there; both are on the runtimepath afterwards.
---@return boolean
function M.ready()
  local deps = require("testing.deps")
  local repo = vim.fs.dirname(vim.fs.dirname(here))
  local names = { "docmap.nvim", "runtime-analysis.nvim" }
  for _, r in ipairs(deps.resolve_all(names, repo, { fallback = deps.self_dir() })) do
    deps.add_to_rtp(r.dir, true)
  end
  local ok, join = pcall(require, "docmap.core.telemetry_join")
  return ok
    and type(join.resolve) == "function"
    and pcall(require, "runtime-analysis.telemetry.store") == true
end

---@param calls integer
---@param timed? { [1]: integer, [2]: number, [3]: number } Timed calls, their total and the slowest, in ms.
---@return table
local function stats(calls, timed)
  return {
    calls = calls,
    timing = timed and { n = timed[1], total_ms = timed[2], max_ms = timed[3], min_ms = 0 } or nil,
    -- what a real store also holds and no document may show
    callers = { values = { ["secret/caller.lua:7"] = calls }, distinct = 1, other = 0 },
  }
end

---The store and the exports.
---@return table here, table there
local function telemetry()
  local modules = {
    ["math.add"] = "demo.math",
    ["add"] = "demo.math",
    ["math.sub"] = "demo.math",
    ["math.mul"] = "demo.math",
    ["math.helped"] = "demo.math",
    ["math.idle"] = "demo.math",
    ["math.twin"] = "demo.math",
    ["math.lost"] = "demo.math",
    ["gone.run"] = "demo.gone",
  }
  local mine = {
    version = 1,
    started_at = NOON["2026-10-01"],
    sessions = 4,
    functions = {
      -- two keys, one function
      ["math.add"] = stats(30, { 2, 10, 8 }),
      ["add"] = stats(10, { 2, 2, 1.5 }),
      ["math.sub"] = stats(6),
      ["math.mul"] = stats(100, { 4, 1, 0.5 }),
      ["math.helped"] = stats(2),
      ["math.twin"] = stats(5),
      ["math.lost"] = stats(3),
      ["gone.run"] = stats(9),
      ["loose"] = stats(7),
    },
    modules = modules,
    days = { ["2026-10-02"] = { ["math.mul"] = 1 }, ["2026-10-20"] = { ["math.mul"] = 9 } },
    since = { ["math.sub"] = "2026-10-10" },
  }
  local other = {
    version = 1,
    started_at = NOON["2026-10-31"],
    sessions = 2,
    functions = { ["math.sub"] = stats(80, { 1, 3, 3 }), ["math.idle"] = stats(1) },
    modules = { ["math.sub"] = "demo.math", ["math.idle"] = "demo.math" },
    days = { ["2026-11-29"] = { ["math.sub"] = 2 } },
  }
  return mine, other
end

---Build it below `base`.
---@param base string
---@return { root: string, state: string, telemetry: string, store: string }
function M.build(base)
  local root = base .. "/demo.nvim"
  M.write(
    root .. "/lua/demo/math.lua",
    table.concat({
      "---@module 'demo.math'",
      "local M = {}",
      "",
      "function M.add(a, b)",
      "  return a + b",
      "end",
      "",
      "function M.sub(a, b)",
      "  return a - b",
      "end",
      "",
      "function M.mul(a, b)",
      "  return a * b",
      "end",
      "",
      "function M.helped() end",
      "",
      "function M.idle() end",
      "",
      "local function twin() end",
      "",
      "function M.twin()",
      "  twin()",
      "end",
      "",
      "return M",
      "",
    }, "\n")
  )
  M.write(
    root .. "/TESTS/math_spec.lua",
    'local m = require("demo.math")\nreturn function(H) H.eq(m.add(1, 2), 3) end\n'
  )
  M.write(root .. "/TESTS/other_spec.lua", "return function() local sub = 1 return sub end\n")
  M.write(root .. "/TESTS/helper.lua", 'return function() require("demo.math").helped() end\n')

  local state = base .. "/state"
  local result = require("testing.core.result")
  local res = result.new({ root = root, id = "run-1" })
  local ran = {}
  for _, c in ipairs({ { "TESTS/math_spec.lua", "adds", true }, { "TESTS/other_spec.lua", "sub" } }) do
    local case = result.new_case({ file = c[1], name = c[2], line = 2 })
    case.status, case.duration_ms, case.flaky = "pass", 3, c[3]
    result.add_case(res, case)
    ran[c[1]] = true
  end
  result.finalize(res)
  require("testing.state").record(
    root,
    res,
    { ran_files = ran, known_files = ran, time = 1000 },
    { state_dir = state }
  )

  local mine, other = telemetry()
  local store = state .. "/runtime-analysis.nvim/telemetry/demo.nvim.json"
  write_json(store, { saved_at = NOON["2026-10-31"], data = mine })

  local tel = base .. "/telemetry"
  local function export(path, host, day, data, schema)
    write_json(tel .. "/" .. path .. "/demo.nvim.json", {
      schema = schema,
      host = host,
      exported_at = NOON[day],
      namespace = "demo.nvim",
      data = data,
    })
  end
  local older = vim.deepcopy(other)
  older.functions["math.sub"].calls = 1
  -- the older one has no `schema`, as exports from before it was written
  export("there/2026-10-31", M.OTHER, "2026-10-31", older)
  export("there/2026-11-30", M.OTHER, "2026-11-30", other, "runtime-telemetry-export/1")
  -- this machine again, under another spelling: its store wins
  export("here/2026-11-30", M.HOST:upper(), "2026-11-30", other, "runtime-telemetry-export/1")
  export("next/2026-11-30", "fixture-next", "2026-11-30", other, "runtime-telemetry-export/2")
  -- a newer export of the same machine, of another plugin: the same keys, numbers that are not this repository's
  local foreign = vim.deepcopy(other)
  foreign.functions["math.sub"].calls = M.FOREIGN_CALLS
  write_json(tel .. "/there/2026-12-10/other.nvim.json", {
    schema = "runtime-telemetry-export/1",
    host = M.OTHER,
    exported_at = NOON["2026-12-10"],
    namespace = "other.nvim",
    data = foreign,
  })
  write_json(tel .. "/there/raw/demo.nvim.json", { saved_at = 1, data = mine })
  return { root = root, state = state, telemetry = tel, store = store }
end

---The document of the fixture as the golden file holds it.
---@param doc table
---@return string
function M.golden_text(doc)
  local copy = vim.tbl_extend("force", doc, { root = M.ROOT })
  return assert(require("lib.nvim.json.canonical").encode(copy, { indent = 2 }))
end

return M
