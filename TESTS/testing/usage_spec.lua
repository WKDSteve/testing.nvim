-- TESTS/testing/usage_spec.lua -- `testing call usage` (`testing.usage`, testing-usage/1): the calls of each function per
-- machine from an invented store and invented exports, joined with the specs that name it; what it says without
-- telemetry, that it only reads, the finding of one function, and that none of it reaches `testing export`.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local eq, ok, has = H.eq, H.ok, H.has
  local usage = require("testing.usage")
  local finding = require("testing.finding")
  local export = require("testing.export")
  local schema = require("testing.export.schema")
  local cli = require("testing.cli")
  local here = vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
  local repo = vim.fs.dirname(vim.fs.dirname(here))
  local fixture = dofile(here .. "/usage_fixture.lua")
  local fleet = dofile(here .. "/export_fixture.lua")

  local base = fleet.base("usage")
  local fx = fixture.build(base)

  -- without docmap.nvim there is no document at all
  local none, why = usage.document(fx.root, { docmap = false })
  eq(none, nil, "no docmap: no document")
  has(tostring(why), "docmap.nvim", "no docmap: says so")

  if not fixture.ready() then
    vim.fn.delete(base, "rf")
    print("n/a  docmap.nvim and runtime-analysis.nvim are not beside this checkout")
    return
  end

  local function read(path)
    local f = assert(io.open(path, "rb"))
    local text = f:read("*a")
    f:close()
    return text
  end
  local function valid(name, doc, label)
    local rules = vim.json.decode(read(("%s/schemas/%s/1/%s.schema.json"):format(repo, name, name)))
    local _, problems = schema.validate(rules, vim.json.decode(vim.json.encode(doc)))
    eq(problems, {}, label .. ": valid against " .. name .. "/1")
  end
  local function document(extra)
    local opts = { state_dir = fx.state, telemetry = fx.telemetry, host = fixture.HOST }
    return assert(usage.document(fx.root, vim.tbl_extend("force", opts, extra or {})))
  end
  local function ids(doc)
    return vim.tbl_map(function(f)
      return (f.id:gsub("^demo%.math#M%.", ""))
    end, doc.functions)
  end
  ---Every file below the fixture with its size and time.
  local function tree()
    local out = {}
    for name, kind in vim.fs.dir(base, { depth = 12 }) do
      local st = kind == "file" and vim.uv.fs_stat(base .. "/" .. name)
      out[name] = st and { st.size, st.mtime.sec, st.mtime.nsec } or kind
    end
    return out
  end

  -- ── the document ──
  local before = tree()
  local doc = document()
  eq(tree(), before, "looking changes no file")
  eq(
    fixture.golden_text(doc),
    (read(fixture.GOLDEN):gsub("\n$", "")),
    "the golden document (TESTS/golden/regenerate_usage.lua)"
  )
  local parsed = vim.json.decode(usage.encode(doc))
  valid("testing-usage", parsed, "the document")
  local by = {}
  for _, f in ipairs(doc.functions) do
    by[f.id:match("[%w_]+$")] = f
  end
  eq(ids(doc), { "sub", "mul", "add", "helped", "idle" }, "by calls per session, not by calls")
  eq(by.add.machines[1].calls, 40, "two keys of one function add up")
  eq(by.add.machines[1].mean_ms, 3, "the mean over the timed calls of both keys")
  eq(by.add.machines[1].max_ms, 8, "the slowest of both keys")
  eq(#by.sub.machines, 2, "one entry per machine, no sum")
  eq(by.sub.machines[2].calls, 80, "the newest export of the other machine")
  eq(by.sub.machines[1].from, "2026-10-10", "a function measured later has its own first day")
  eq(by.mul.machines[1].mean_ms, 0.25, "timed")
  eq(by.sub.machines[1].mean_ms, vim.NIL, "not timed is null, not 0")
  eq(#by.mul.machines, 1, "a machine that did not measure it is not there with 0")
  local idle = by.idle.machines[1]
  eq({ idle.calls, idle.from, idle.to }, { 0, "2026-10-01", "2026-10-20" }, "no call: in a period")
  eq({ by.add.specs[1].flaky, by.sub.specs[1].flaky }, { true, false }, "a flaky spec is marked")
  eq(by.add.specs[1].last.status, "pass", "the last result of the spec")

  local wide, strict = {}, {}
  for name, f in pairs(by) do
    wide[name], strict[name] = f.no_spec_names, f.no_spec_loads_and_names
  end
  eq(
    wide,
    { add = false, sub = false, mul = true, helped = false, idle = true },
    "no_spec_names: the name is nowhere below the spec folders, helpers included"
  )
  eq(
    strict,
    { add = false, sub = true, mul = true, helped = true, idle = true },
    "no_spec_loads_and_names: no spec requires the module and names it"
  )

  eq(#doc.machines, 2, "the store of this machine wins over an export of the same host")
  eq(doc.machines[1].source, "store", "this machine first")
  local reasons = {}
  for _, k in ipairs(doc.machines[1].unplaced.keys) do
    reasons[k.key] = k.reason
  end
  eq(reasons, {
    ["gone.run"] = "module-not-in-map",
    loose = "no-module",
    ["math.twin"] = "ambiguous",
    ["math.lost"] = "function-not-in-map",
  }, "a key without a place is named with its reason")
  eq(doc.machines[1].unplaced.calls, 24, "and counted")
  eq(#doc.skipped, 2, "a file that is no export, one of a later contract: named")
  ok(vim.uv.fs_stat(fx.telemetry .. "/there/2026-12-10/other.nvim.json") ~= nil, "it is there")
  eq(doc.machines[2].exported_at, 1796040000, "a newer export of another plugin is not taken")
  ok(not usage.encode(doc):find(tostring(fixture.FOREIGN_CALLS), 1, true), "nor are its numbers")
  for _, s in ipairs(doc.skipped) do
    ok(not s.file:find("other.nvim", 1, true), "nor is it named as skipped: " .. s.file)
  end
  ok(not usage.encode(doc):find("caller.lua", 1, true), "callers and arguments are not in it")

  -- the ids are those of testing-targets/1
  local targets = assert(require("testing.targets").document(fx.root, { state_dir = fx.state }))
  local known = {}
  for _, t in ipairs(targets.targets) do
    known[t.id] = t.line
  end
  for _, f in ipairs(doc.functions) do
    eq(known[f.id], f.line, f.id .. ": the target of the same id")
  end

  -- one module name for two files: the second has its line in the id, though only that one was measured
  local two = fixture.build(base .. "/two")
  for file, module in pairs({ ["two.lua"] = "demo.first", ["two/init.lua"] = "demo.two" }) do
    fixture.write(
      two.root .. "/lua/demo/" .. file,
      ("---@module '%s'\nlocal M = {}\nfunction M.go() end\nreturn M\n"):format(module)
    )
  end
  local twice = vim.json.decode(read(two.store))
  twice.data.functions = { ["two.go"] = { calls = 3 } }
  twice.data.modules = { ["two.go"] = "demo.two" }
  fixture.write(two.store, vim.json.encode(twice))
  local second = assert(usage.document(two.root, { state_dir = two.state }))
  eq(#second.functions, 1, "the second file is measured")
  for _, t in ipairs(assert(require("testing.targets").document(two.root)).targets) do
    if t.file == "lua/demo/two/init.lua" then
      eq(second.functions[1].id, "demo.two#M.go:3", "the line in the id")
      eq(second.functions[1].id, t.id, "its id is that of the target")
    end
  end

  -- a time no calendar has: that file is named, the others count
  twice.exported_at, twice.host, twice.data.started_at = 1796040000, "fixture-far", 1e300
  fixture.write(two.telemetry .. "/far/demo.nvim.json", vim.json.encode(twice))
  twice.exported_at, twice.data.started_at = 1e300, 1790856000
  fixture.write(two.telemetry .. "/far/late/demo.nvim.json", vim.json.encode(twice))
  local far = usage.document(two.root, { state_dir = two.state, telemetry = two.telemetry })
  eq(far and #far.skipped, 4, "an impossible time: the file is skipped")

  -- ── the filters: only what was called ──
  local unnamed = document({ only = "unnamed" })
  eq(ids(unnamed), { "mul", "idle" }, "unnamed")
  eq(unnamed.totals, doc.totals, "the totals count all functions, whatever is listed")
  eq(ids(document({ only = "unnamed-strict" })), { "sub", "mul", "helped", "idle" }, "strict")
  eq(
    ids(document({ only = "unnamed", telemetry = false })),
    { "mul" },
    "a function without a call in any period is no gap"
  )

  -- ── without telemetry ──
  local absent = document({ runtime = false })
  eq(absent.available, false, "no runtime-analysis.nvim: not available")
  has(absent.reason, "runtime-analysis.nvim", "and why")
  valid("testing-usage", absent, "not available")
  absent = document({ state_dir = base .. "/empty", telemetry = false })
  eq({ absent.available, absent.functions }, { false }, "no data: not available, no empty list")
  has(absent.reason, "demo.nvim", "no data: of which name")

  -- ── the name the repository is counted under ──
  fixture.write(fx.root .. "/.docmap.json", '{ "telemetry_namespace": "other" }\n')
  eq(document().namespace, "other", "as .docmap.json says")
  eq(document({ namespace = "demo.nvim" }).available, true, "unless it is asked for by name")
  vim.fn.delete(fx.root .. "/.docmap.json")

  -- a store that does not decode: named, and left as it is
  local store_text = read(fx.store)
  fixture.write(fx.store, "{ not json")
  local broken = document({ telemetry = false })
  eq(broken.available, false, "an unreadable store: not available")
  eq(broken.skipped[1].file, "demo.nvim.json", "and named")
  local beside = {}
  for name in vim.fs.dir(vim.fs.dirname(fx.store)) do
    beside[#beside + 1] = name
  end
  eq(beside, { "demo.nvim.json" }, "no backup beside it")
  fixture.write(fx.store, store_text)

  -- ── the command ──
  local function call(args, extra)
    local out, err = {}, {}
    local code = cli.main(
      vim.list_extend({ "call" }, args),
      vim.tbl_extend("force", {
        out = function(s)
          out[#out + 1] = s
        end,
        err = function(s)
          err[#err + 1] = s
        end,
      }, extra or {})
    )
    return code, out, table.concat(err, "\n")
  end
  local plain = { "usage", "--root", fx.root, "--state-dir", fx.state }
  local function with(...)
    return vim.list_extend(vim.list_slice(plain), { ... })
  end
  local code, out, err = call(with("--telemetry", fx.telemetry, "--only=unnamed-strict"))
  eq({ code, #out }, { 0, 1 }, "exit 0, one line " .. err)
  eq(vim.json.decode(out[1]).only, "unnamed-strict", "the filter is in the document")
  code, out = call({ "usage", "--root", fx.root, "--state-dir", base .. "/empty" })
  eq({ code, vim.json.decode(out[1]).available }, { 0, false }, "no data is an answer: exit 0")
  eq(call(with("--only=untested")), 2, "an unknown filter")
  eq(call(with("--telemetry", base .. "/nope")), 2, "a telemetry folder that is not there")
  eq(call(with("--export")), 2, "the numbers have no form for an export")
  eq(call({ "targets", "--root", fx.root, "--only=unnamed" }), 2, "no option of targets")
  vim.fn.mkdir(base .. "/bare", "p")
  eq(call({ "usage", "--root", base .. "/bare" }), 3, "no lua/ folder: exit 3")

  -- ── the finding of one function ──
  local areas = base .. "/areas.json"
  fixture.write(areas, fleet.areas({ ["demo.nvim"] = "internal" }))
  fixture.write(fx.root .. "/.testing.lua", "return {}\n")
  local function ask(id, classes)
    local request = {
      repo = export.deps.key(fx.root),
      state_dir = fx.state,
      telemetry = fx.telemetry,
      areas = classes or areas,
      finding = id,
    }
    return call({ "usage", "--params=-" }, {
      env = { TESTING_REPOS_ROOT = base },
      stdin = function()
        return vim.json.encode(request)
      end,
    })
  end
  code, out, err = ask("demo.math#M.mul")
  eq({ code, #out }, { 0, 1 }, "a finding: exit 0 " .. err)
  local f = vim.json.decode(out[1] or "{}")
  valid("testing-finding", f, "the finding")
  eq({ f.kind, f.class, f.where }, {
    "usage",
    "internal",
    { file = "lua/demo/math.lua", line = 12 },
  }, "of the kind usage, with its place")
  has(f.title, "no spec names it: demo.math#M.mul", "the title")
  for _, part in ipairs({ "100 calls", "2026-10-01 to 2026-10-20", "4 sessions", "max 0.5 ms" }) do
    has(f.excerpt, part, "the text has the number and its period")
  end
  -- the text bounds a name to 64 characters: the macOS runners of the hosted CI have longer ones
  local host = vim.uv.os_gethostname():gsub("[^%w._%-]", "_"):sub(1, 64)
  has(f.excerpt, host .. ", 2026-10-01", "and the machine by its name")
  local odd = vim.deepcopy(by.mul)
  odd.machines[1].host = "C:/Users/x y" .. string.rep("z", 100)
  local odd_text = finding.build(finding.from_usage(odd), {
    dir = fx.root,
    state_dir = fx.state,
    classes = { path = areas },
  }).excerpt
  has(odd_text, "C__Users_x_y", "a name from a file is no path in the text")
  ok(#odd_text < 250, "and is bounded")
  local more = vim.deepcopy(by.mul)
  more.machines[1].calls, more.line = 7, 99
  local ctx = { dir = fx.root, state_dir = fx.state, classes = { path = areas } }
  eq(finding.build(finding.from_usage(more), ctx).fp, f.fp, "other numbers, the same finding")
  fixture.write(base .. "/private.json", fleet.areas({ ["demo.nvim"] = "private" }))
  code, out = ask("demo.math#M.mul", base .. "/private.json")
  eq({ code, #out }, { 2, 0 }, "a private repository gives none")
  eq(call(with("--finding=demo.math#M.idle")), 2, "nor does a function that never ran here")
  eq(call(with("--finding=demo.math#M.nope")), 2, "nor an unknown one")

  -- ── nothing of it in an export folder ──
  local fe = fleet.build(base .. "/export")
  fixture.write(fe.beta .. "/lua/beta/core.lua", "local M = {}\nfunction M.busy() end\nreturn M\n")
  local data = vim.json.decode(store_text)
  data.data.functions = { ["core.busy"] = { calls = 48151623 } }
  data.data.modules = { ["core.busy"] = "lua/beta/core.lua" }
  fixture.write(
    fe.state .. "/runtime-analysis.nvim/telemetry/beta.nvim.json",
    vim.json.encode(data)
  )
  local text = usage.encode(assert(usage.document(fe.beta, { state_dir = fe.state })))
  has(text, "48151623", "the store of the exported repository has a number")
  local restore = fleet.install()
  local bundle, berr = export.export(fleet.opts(fe))
  restore()
  ok(bundle ~= nil, "an export: " .. tostring(berr))
  local beta = false
  for _, file in ipairs(bundle and bundle.files or {}) do
    beta = beta or file.path:find("beta.nvim", 1, true) ~= nil
    for _, word in ipairs({ "48151623", "M.busy", "usage", vim.uv.os_gethostname() }) do
      ok(not file.text:find(word, 1, true), ("%s: no %q"):format(file.path, word))
    end
  end
  ok(beta, "the repository with the telemetry is in the export")

  -- ── a plugin the repository brings along is never loaded ──
  local marker = base .. "/poisoned"
  local poison = ("io.open(%q, 'wb'):close()\nreturn {}\n"):format(marker)
  fixture.write(fx.root .. "/runtime-analysis/telemetry/store.lua", poison)
  fixture.write(
    fx.root .. "/.deps/runtime-analysis.nvim/lua/runtime-analysis/telemetry/store.lua",
    poison
  )
  local deps = require("testing.deps")
  local child = { XDG_DATA_HOME = base .. "/data" }
  for _, name in ipairs({ "lib.nvim", "docmap.nvim" }) do
    child[deps.env_name(name)] =
      deps.resolve_all({ name }, repo, { fallback = deps.self_dir() })[1].dir
  end
  local cmd = { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l" }
  vim.list_extend(cmd, { repo .. "/scripts/testing.lua", "call" })
  -- found or not (an override that names nothing decides alone): neither may end in the repository's own
  for _, dir in ipairs({ "", base .. "/nowhere" }) do
    child.RUNTIME_ANALYSIS_NVIM_DIR = dir
    local ran = vim
      .system(vim.list_extend(vim.list_slice(cmd), plain), { cwd = fx.root, env = child, text = true })
      :wait(60000)
    eq(ran.code, 0, "the command in the repository: " .. tostring(ran.stderr))
  end
  eq(vim.uv.fs_stat(marker), nil, "no code of the repository runs")

  vim.fn.delete(base, "rf")
end
