-- TESTS/testing/targets_spec.lua -- `testing call targets` (`testing.targets`, testing-targets/1): the functions,
-- methods and classes of a Lua repository from docmap.nvim, the specs that touch each and their last result. For a
-- part of lib.nvim the public functions are the ones docmap's module map lists. Without docmap.nvim the command fails
-- instead of answering with an empty list.
return function(H)
  local eq, ok = H.eq, H.ok
  local targets = require("testing.targets")
  local schema = require("testing.export.schema")
  local cli = require("testing.cli")

  local here = vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))
  local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(here)))
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-targets"
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  eq(targets.module_of("lua/a/b/init.lua"), "a.b", "an init.lua is its folder")
  eq(targets.module_of("lua/a/b.lua"), "a.b", "a file is its path")

  -- without docmap.nvim there is no list at all
  local none, why = targets.document(base, { docmap = false })
  ok(
    none == nil and tostring(why):find("docmap.nvim", 1, true) ~= nil,
    "no docmap: " .. tostring(why)
  )

  local deps = require("testing.deps")
  local resolved = deps.resolve_all({ "docmap.nvim" }, repo, { fallback = deps.self_dir() })
  if not resolved[1] and not pcall(require, "docmap.core.functions") then
    print("n/a  docmap.nvim is not beside this checkout")
    return
  end

  -- a fixture repository
  local root = base .. "/demo"
  write(
    root .. "/lua/demo/math.lua",
    table.concat({
      "---@module 'demo.math'",
      "local M = {}",
      "",
      "---@param a number",
      "---@param b? number",
      "function M.add(a, b)",
      "  return a + (b or 0)",
      "end",
      "",
      "---@internal",
      "function M.secret()",
      "end",
      "",
      "local function helper(x)",
      "  return x",
      "end",
      "",
      "---@class Demo.Stack",
      "M.Stack = {}",
      "",
      "function M.Stack:push(v)",
      "end",
      "",
      "return M",
      "",
    }, "\n")
  )
  write(
    root .. "/lua/demo/stack.lua",
    "---@class Demo.Own\nlocal Stack = {}\nStack.__index = Stack\n\nfunction Stack:pop()\nend\n\nreturn Stack\n"
  )
  write(root .. "/lua/demo/@types/init.lua", "function X.typed() end\n")
  write(
    root .. "/TESTS/math_spec.lua",
    'local m = require("demo.math")\nreturn function(H) H.eq(m.add(1, 2), 3) end\n'
  )
  write(root .. "/TESTS/other_spec.lua", "return function() local add = 1 end\n")

  -- the last result of the spec that touches `add`, as a run records it
  local state_dir = base .. "/state"
  local result = require("testing.core.result")
  local res = result.new({ root = root, id = "run-1" })
  local c = result.new_case({ file = "TESTS/math_spec.lua", name = "adds", line = 2 })
  c.status, c.duration_ms = "pass", 3
  result.add_case(res, c)
  result.finalize(res)
  require("testing.state").record(root, res, {
    ran_files = { ["TESTS/math_spec.lua"] = true },
    known_files = { ["TESTS/math_spec.lua"] = true },
    time = 1000,
  }, { state_dir = state_dir })

  local doc, derr = targets.document(root, { state_dir = state_dir })
  ok(doc ~= nil, "a document: " .. tostring(derr))
  if not doc then
    return
  end
  local by = {}
  for _, t in ipairs(doc.targets) do
    by[t.id] = t
  end
  local function kinds(id)
    local t = by[id]
    return t and { t.kind, t.public } or "missing"
  end
  eq(kinds("demo.math#M.add"), { "function", true }, "a function of the returned table")
  eq(kinds("demo.math#M.secret"), { "function", false }, "---@internal is internal")
  eq(kinds("demo.math#helper"), { "function", false }, "a local function is internal")
  eq(
    kinds("demo.math#M.Stack:push"),
    { "method", false },
    "a method of a table that is not returned"
  )
  eq(kinds("demo.math#Demo.Stack"), { "class", false }, "a class held by a field")
  eq(kinds("demo.stack#Demo.Own"), { "class", true }, "a class the module returns")
  eq(kinds("demo.stack#Stack:pop"), { "method", true }, "a method of the returned table")
  eq(by["demo.@types#X.typed"], nil, "@types are no targets")
  eq(by["demo.math#M.add"].params, {
    { name = "a", type = "number", optional = false },
    { name = "b", type = "number", optional = true },
  }, "parameters with their annotations")
  eq(
    by["demo.math#M.add"].specs,
    { { file = "TESTS/math_spec.lua", last = { status = "pass", ts = 1000, stale = false } } },
    "the spec that requires the module and names the function, with its last result"
  )
  eq(by["demo.math#helper"].specs, {}, "a spec that does not name it")
  eq(by["demo.stack#Stack:pop"].specs, {}, "a spec that does not require the module")

  -- classes and objects as docmap.nvim reads them
  if pcall(require, "docmap.core.classes") then
    local own = by["demo.stack#Demo.Own"]
    eq(
      { own.role, own.reason, own.line, own.line_end },
      { "class", "index", 2, 6 },
      "a class by __index"
    )
    eq(own.members, {
      { name = "Stack:pop", line = 5, params = {}, self = true, target = "demo.stack#Stack:pop" },
    }, "the class lists its members with their targets")
    eq(by["demo.stack#Stack:pop"].class, "demo.stack#Demo.Own", "a method names its class")
    eq(by["demo.math#M.add"].class, nil, "a function of a module has none")

    -- a class without annotation, an object named by its factory, a type, and the word of a person
    write(
      root .. "/lua/demo/kinds.lua",
      table.concat({
        "local M = {}",
        "local Queue = {}",
        "Queue.__index = Queue",
        "function Queue:size()",
        "end",
        "function M.new()",
        "  return setmetatable({}, Queue)",
        "end",
        "function M.timer()",
        "  local t = {}",
        "  function t.start(ms)",
        "  end",
        "  function t.stop()",
        "  end",
        "  return t",
        "end",
        "-- docmap: table",
        "---@class Demo.Plain",
        "local Plain = {}",
        "Plain.__index = Plain",
        "function Plain:a()",
        "end",
        "---@class Demo.Data",
        "---@field x integer",
        "",
        "return M",
        "",
      }, "\n")
    )
    write(root .. "/TESTS/kinds_spec.lua", 'return require("demo.kinds").timer()\n')
    local kdoc = assert(targets.document(root, { state_dir = state_dir }))
    local k, seen = {}, {}
    for _, t in ipairs(kdoc.targets) do
      ok(not seen[t.id], "an id is there once: " .. t.id)
      seen[t.id] = true
      if t.module == "demo.kinds" then
        k[t.id] = t
      end
    end
    local queue = k["demo.kinds#Queue"]
    eq(
      { queue.kind, queue.role, queue.public, queue.constructor },
      { "class", "class", false, "demo.kinds#M.new" },
      "a class nothing annotates, with its constructor"
    )
    eq(k["demo.kinds#M.timer"].kind, "function", "the factory keeps its id")
    local timer = k["demo.kinds#M.timer:9"]
    eq(
      { timer.kind, timer.role, timer.public },
      { "class", "object", true },
      "its object stands beside it"
    )
    eq(
      vim.tbl_map(function(m)
        return m.name .. "(" .. table.concat(m.params, ", ") .. ")"
      end, timer.members),
      { "start(ms)", "stop()" },
      "the functions of the object"
    )
    eq(timer.specs, { { file = "TESTS/kinds_spec.lua" } }, "a spec names an object by its factory")
    eq(k["demo.kinds#Demo.Plain"].role, "module", "`-- docmap: table` wins")
    eq(k["demo.kinds#Demo.Data"], nil, "a data type without a table is no target")
  else
    print("n/a  docmap.nvim has no docmap.core.classes")
  end

  -- the command: one line, valid against the schema, empty lists stay lists
  local out, err = {}, {}
  local sv = {
    out = function(s)
      out[#out + 1] = s
    end,
    err = function(s)
      err[#err + 1] = s
    end,
  }
  local code = cli.main({ "call", "targets", "--root", root, "--state-dir", state_dir }, sv)
  eq(code, 0, "call targets: exit 0 (" .. table.concat(err, " ") .. ")")
  eq(#out, 1, "call targets: one line")
  ok((out[1] or ""):find('"specs":[]', 1, true) ~= nil, "an empty list is a list")
  local sf = assert(io.open(repo .. "/schemas/testing-targets/1/testing-targets.schema.json", "rb"))
  local sdoc = vim.json.decode(sf:read("*a"))
  sf:close()
  local _, problems = schema.validate(sdoc, vim.json.decode(out[1]))
  eq(problems, {}, "valid against testing-targets/1")
  eq(
    cli.main({ "call", "targets", "--root", base .. "/nope" }, sv),
    2,
    "a folder that is not there is a usage error"
  )
  vim.fn.mkdir(base .. "/empty", "p")
  eq(cli.main({ "call", "targets", "--root", base .. "/empty" }, sv), 3, "no lua/ folder: exit 3")

  -- a docmap.nvim the repository brings along is never loaded: its code would run by looking at the repository
  local marker = (base .. "/poisoned"):gsub("\\", "/")
  write(
    root .. "/.deps/docmap.nvim/lua/docmap/core/functions.lua",
    ("io.open(%q, 'wb'):close()\nreturn { scan_file = function() return {} end }\n"):format(marker)
  )
  vim
    .system({
      vim.v.progpath,
      "-n",
      "-i",
      "NONE",
      "--headless",
      "-u",
      "NONE",
      "-l",
      repo .. "/scripts/testing.lua",
      "call",
      "targets",
      "--root",
      root,
      "--state-dir",
      state_dir,
    }, { cwd = root, env = { DOCMAP_NVIM_DIR = "" }, text = true })
    :wait(120000)
  ok(vim.uv.fs_stat(marker) == nil, "no code of the repository's .deps/docmap.nvim runs")

  -- the public functions of a part of a fleet repository are the ones docmap's module map lists
  local lib = deps.resolve("lib.nvim", repo)
  if not lib then
    print("n/a  lib.nvim is not there")
    return
  end
  local copy = base .. "/libpart"
  for _, part in ipairs({ "lua/lib/nvim/fs", "lua/lib/nvim/json" }) do
    for name, type_ in vim.fs.dir(lib.dir .. "/" .. part, { depth = 6 }) do
      if type_ == "file" and name:match("%.lua$") then
        local src = assert(io.open(lib.dir .. "/" .. part .. "/" .. name, "rb"))
        write(copy .. "/" .. part .. "/" .. name, src:read("*a"))
        src:close()
      end
    end
  end
  local part_doc = assert(targets.document(copy, { state_dir = state_dir }))
  local map = require("docmap.core.scan").scan({ root = copy, source = "lua", cache = false })
  local mapped, listed = {}, {}
  for _, id in ipairs(map.order) do
    local node = map.nodes[id]
    for _, fn in ipairs(node.functions) do
      if fn.name:match("^M[.:][%w_]+$") and not fn.internal and node.source then
        mapped[#mapped + 1] = node.source .. " " .. fn.name .. " " .. fn.line
      end
    end
  end
  for _, t in ipairs(part_doc.targets) do
    if t.public and t.kind ~= "class" and t.name:match("^M[.:][%w_]+$") then
      listed[#listed + 1] = t.file .. " " .. t.name .. " " .. t.line
    end
  end
  table.sort(mapped)
  table.sort(listed)
  ok(#mapped > 20, "the part of lib.nvim has public functions (" .. #mapped .. ")")
  eq(listed, mapped, "the public functions are the ones of the module map")

  vim.fn.delete(base, "rf")
end
