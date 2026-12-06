-- TESTS/testing/perf_lib_coverage_spec.lua -- `testing perf --all`: lib.nvim has no sheets of its own. Its start
-- sites count as reached when a run of any consumer had a frame on them (a consumer may run another checkout of the
-- library with the same content), and the report has a section lib.nvim: reached/static, the consumers per site, the
-- unreached sites as gaps. A run of a single repository stays as it was.

---@diagnostic disable: missing-fields

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local function has(text, part, msg)
    return ok(text:find(part, 1, true) ~= nil, ("%s: %q not in %s"):format(msg, part, text))
  end
  local scan = require("testing.perf.scan")
  local perf = require("testing.perf")

  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local LIB = table.concat({
    "local M = {}",
    "function M.run(cmd)",
    "  local r = vim.system(cmd):wait()",
    "  return r",
    "end",
    "function M.open(path)",
    '  local j = vim.fn.jobstart({ "open", path })',
    "  return j",
    "end",
    "function M.copy(text)",
    '  local h = io.popen("clip", "w")',
    "  return h, text",
    "end",
    "return M",
  }, "\n") .. "\n"

  local all = vim.fs.normalize(vim.fn.tempname()) .. "-perf-lib"
  local lib = all .. "/lib.nvim"
  write(lib .. "/lua/lib/nvim/proc.lua", LIB)
  -- consumer b runs its own checkout of the library (`.deps/lib.nvim`), the same content
  local copy = all .. "/b.nvim/.deps/lib.nvim"
  write(copy .. "/lua/lib/nvim/proc.lua", LIB)
  for _, name in ipairs({ "a.nvim", "b.nvim" }) do
    write(all .. "/" .. name .. "/.testing.lua", "return {}\n")
    write(all .. "/" .. name .. "/lua/x/init.lua", "return {}\n")
  end

  local sites = scan.sites(lib, scan.spawning_modules(lib))
  eq(
    vim.tbl_map(function(s)
      return ("%s:%d"):format(s.file, s.line)
    end, sites),
    { "lua/lib/nvim/proc.lua:3", "lua/lib/nvim/proc.lua:7", "lua/lib/nvim/proc.lua:11" },
    "the library's static sites"
  )

  local P = "/lua/lib/nvim/proc.lua:"
  ---A root run whose starts had these stacks.
  local function root_run(repo, stacks)
    local spawns = {}
    for _, st in ipairs(stacks) do
      spawns[#spawns + 1] =
        { argv = "rg x", site = st[1], origin = st[#st], stack = st, plugin = repo }
    end
    return {
      root = all .. "/" .. repo,
      repo = repo,
      sheets = { { id = repo .. ".x", status = "pass", ms = 1, steps = {}, spawns = spawns } },
      unloadable = {},
      sites = {},
      coverage = {},
    }
  end
  local runs = {
    ["a.nvim"] = root_run("a.nvim", {
      { lib .. P .. "3", all .. "/a.nvim/lua/x/init.lua:1" },
    }),
    ["b.nvim"] = root_run("b.nvim", {
      { copy .. P .. "3", all .. "/b.nvim/lua/x/init.lua:1" },
      { copy .. P .. "7", all .. "/b.nvim/lua/x/init.lua:1" },
    }),
  }

  -- the sum over the consumers
  local cov = scan.lib_coverage(lib, { runs["a.nvim"], runs["b.nvim"] }, false)
  eq(
    vim.tbl_map(function(s)
      return { s.line, s.consumers }
    end, cov.covered),
    { { 3, { "a.nvim", "b.nvim" } }, { 7, { "b.nvim" } } },
    "a site reached by both, one by b through its copy of the library"
  )
  eq(
    vim.tbl_map(function(s)
      return s.line
    end, cov.missing),
    { 11 },
    "the unreached site is a gap"
  )
  eq({ cov.sites, cov.consumers }, { 3, { "a.nvim", "b.nvim" } }, "static sites, consumers")
  local only_a = scan.lib_coverage(lib, { runs["a.nvim"] }, false)
  eq(#only_a.covered, 1, "one consumer alone reaches one site")

  -- a tail call in the library (`return vim.system(cmd)`) has no frame of its own at run time: the consumer's line
  -- that calls the function reaches it
  do
    local tlib = all .. "/tail/lib.nvim"
    write(
      tlib .. "/lua/lib/nvim/tail.lua",
      "local M = {}\nfunction M.go(cmd)\n  return vim.system(cmd)\nend\nreturn M\n"
    )
    local user = all .. "/tail/c.nvim/lua/c/init.lua"
    write(user, 'local t = require("lib.nvim.tail")\nt.go({ "x" })\nreturn {}\n')
    local tsites = scan.sites(tlib, scan.spawning_modules(tlib))
    eq(#tsites, 1, "one site in the library")
    eq(tsites[1].tail_fn, "go", "a tail call")
    local c = root_run("c.nvim", { { user .. ":2" } })
    local tcov = scan.lib_coverage(tlib, { c }, false, tsites)
    eq(#tcov.covered, 1, "the caller in the consumer reaches the tail-call site")
    eq(tcov.covered[1] and tcov.covered[1].consumers, { "c.nvim" }, "... named with the consumer")
    eq(
      #scan.coverage(tsites, c.sheets[1].spawns, tlib, false).covered,
      0,
      "without `outside` a frame outside the root reaches nothing (the run of one repository)"
    )
  end

  -- `testing perf --all <dir>`: the report has the section lib.nvim
  local lines, roots_ran = {}, {}
  local sv = {
    out = function(s)
      lines[#lines + 1] = s
    end,
    err = function(s)
      lines[#lines + 1] = "ERR " .. s
    end,
    trust_check = function()
      return nil
    end,
    run_root = function(root)
      local name = vim.fs.basename(root)
      roots_ran[#roots_ran + 1] = name
      return runs[name]
    end,
  }
  local json = all .. "/out.json"
  eq(perf.main({ "--all", all, "--json", json }, sv), 0, "--all ran")
  eq(roots_ran, { "a.nvim", "b.nvim" }, "lib.nvim is no root of its own (no .testing.lua)")
  local md = table.concat(lines, "\n")
  has(md, "## lib.nvim", "the section")
  has(md, "Erreicht 2/3, Konsumenten mit lib-Frames: a.nvim, b.nvim", "reached of static")
  has(md, "| `lua/lib/nvim/proc.lua:3` | vim.system | a.nvim, b.nvim |", "the consumers of a site")
  has(md, "| `lua/lib/nvim/proc.lua:7` | jobstart | b.nvim |", "a site of one consumer")
  has(md, "Nicht erreichte Startstellen (1, Lücke):", "the gap")
  has(md, "- `lua/lib/nvim/proc.lua:11` io.popen", "the unreached site")
  local f = assert(io.open(json, "rb"))
  local doc = vim.json.decode(f:read("*a"))
  f:close()
  eq(#doc.lib.covered, 2, "the JSON document has the lib coverage")

  -- a run of one repository: no lib section, the lib sites are no gap of the repository
  lines = {}
  eq(perf.main({ all .. "/a.nvim" }, sv), 0, "a single root ran")
  md = table.concat(lines, "\n")
  ok(not md:find("## lib.nvim", 1, true), "no lib section in a single run")
  ok(not md:find("proc.lua", 1, true), "no lib site in a single run")

  vim.fn.delete(all, "rf")
end
