-- TESTS/testing/ci_derive_spec.lua -- the pipeline of a Lua project without `ci` profiles: derived from what the
-- repository has (stylua.toml, .luacheckrc, spec files, the conformance gate), adjusted by `skip` and own `steps`,
-- and said where it came from (`ci list`, the document, the message of a missing tool).

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      msg .. " (missing " .. vim.inspect(needle) .. " in " .. tostring(haystack):sub(1, 1500) .. ")"
    )
  end

  local derive = require("testing.ci.derive")
  local schema = require("testing.ci.schema")
  local cli = require("testing.cli")

  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-ci-derive"
  vim.fn.mkdir(tmp, "p")

  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  ---A Lua project with the files named (`true` for an empty one) and a .testing.lua.
  ---@param name string
  ---@param files table<string, string|true>
  ---@param testing_lua? string The Lua text after `return`.
  ---@return string root
  local function project(name, files, testing_lua)
    local root = tmp .. "/" .. name
    write(root .. "/lua/proj/init.lua", "return {}\n")
    for rel, text in pairs(files) do
      write(root .. "/" .. rel, text == true and "" or text)
    end
    write(root .. "/.testing.lua", "return " .. (testing_lua or "{ plugin = 'proj' }") .. "\n")
    return root
  end

  local FULL = {
    ["stylua.toml"] = 'indent_type = "Spaces"\n',
    [".luacheckrc"] = 'std = "luajit"\n',
    ["TESTS/a_spec.lua"] = "return function(H) H.ok(true, 'a') end\n",
  }

  -- what is derived, and why
  do
    local root = project("full", FULL, "{ plugin = 'proj', conformance = { gate = true } }")
    local section, why = derive.section(root, { conformance = { gate = true } })
    eq(section.profiles.fast, { "stylua", "luacheck" }, "derive: fast is stylua and luacheck")
    eq(
      section.profiles.full,
      { "fast", "suite", "conformance" },
      "derive: full adds suite and conformance"
    )
    eq(section.default, "full", "derive: full is the default")
    eq(why.stylua, "stylua.toml", "derive: stylua because of stylua.toml")
    eq(why.luacheck, ".luacheckrc", "derive: luacheck because of .luacheckrc")
    has(why.suite, "TESTS/", "derive: the suite because of its spec files")
    eq(why.conformance, "conformance.gate = true", "derive: conformance because it is a gate")

    local no_gate = derive.section(root, {})
    eq(no_gate.profiles.full, { "fast", "suite" }, "derive: no conformance step without the gate")

    local dot = project("dot-stylua", { [".stylua.toml"] = "" })
    local _, dot_why = derive.section(dot, {})
    eq(dot_why.stylua, ".stylua.toml", "derive: .stylua.toml counts too")

    local roots = project("roots", { ["spec/x_spec.lua"] = "return 1\n" })
    eq(
      derive.section(roots, {}),
      nil,
      "derive: spec files outside the spec roots are not the suite"
    )
    local custom = derive.section(roots, { roots = { "spec" } })
    eq(custom.profiles.full, { "suite" }, "derive: ... unless `roots` names their folder")

    -- a spec_pattern is matched against the project-relative path, as `testing run` does
    local anchored = project("anchored", { ["TESTS/units.lua"] = "return 1\n" })
    eq(
      derive.section(anchored, { spec_pattern = { "^TESTS/[%w_]+%.lua$" } }).profiles.full,
      { "suite" },
      "derive: a path-anchored spec_pattern finds its specs"
    )
    eq(
      derive.section(anchored, {}),
      nil,
      "derive: ... and the default pattern does not take that file for a spec"
    )

    -- the spelling of the spec folder does not change the pipeline: `tests/` is found on every system.
    -- Limit of the call above: it only proves something on a case-SENSITIVE file system (Linux), where `TESTS/`
    -- and `tests/` are two folders. On Windows and macOS they are one folder, and `fs_realpath` (libuv, Windows)
    -- returns the on-disk spelling, so both spellings collapse by themselves: the case-folding of `discover`
    -- is never needed there. To exercise it anyway, the loop below feeds `discover` an identity `realpath` (the
    -- spelling stays as given, like on a mount that does not canonicalize) and checks the exact count:
    -- folded -> the spec once, not folded -> once per spelling (`TESTS/` and `tests/`). On a case-sensitive
    -- file system the folder `TESTS/` does not exist, so the spec is listed once either way.
    local lower = project("lowercase", { ["tests/x_spec.lua"] = "return 1\n" })
    eq(
      derive.section(lower, {}).profiles.full,
      { "suite" },
      "derive: specs in a lowercase tests/ give the suite on every system"
    )
    local insensitive_fs = require("testing.discover").is_case_insensitive(lower)
    for _, folded in ipairs({ true, false }) do
      local found = require("testing.discover").discover(lower, {
        case_insensitive = folded,
        realpath = function(p)
          return p
        end,
      })
      local count = 0
      for _, f in ipairs(found.files) do
        if f.rel:lower() == "tests/x_spec.lua" then
          count = count + 1
        end
      end
      local expected = (insensitive_fs and not folded) and 2 or 1
      eq(
        count,
        expected,
        ("derive: discovery lists a lowercase tests/ spec %d time(s) (case_insensitive=%s, file system %s)"):format(
          expected,
          tostring(folded),
          insensitive_fs and "case-insensitive" or "case-sensitive"
        )
      )
    end

    local not_lua = tmp .. "/not-lua"
    write(not_lua .. "/stylua.toml", "")
    local none, reason = derive.section(not_lua, {})
    eq(none, nil, "derive: nothing without a lua/ folder")
    has(reason, "not a Lua project", "derive: ... and says why")
    local empty = project("empty", {})
    local nothing, empty_reason = derive.section(empty, {})
    eq(nothing, nil, "derive: nothing to derive in a bare Lua project")
    has(empty_reason, "nothing to derive", "derive: ... and says so")
  end

  -- schema.load: no section derives; `skip` leaves out; own `steps` define anew or join `full`
  do
    local root = project("load", FULL)
    local p = schema.load(root)
    eq(p.profiles.full, { "stylua", "luacheck", "suite" }, "load: the derived pipeline, expanded")
    eq(p.derived.stylua, "stylua.toml", "load: what was derived is part of the pipeline")

    local skipped = project("skip", FULL, "{ plugin = 'proj', ci = { skip = { 'luacheck' } } }")
    p = schema.load(skipped)
    eq(p.profiles.fast, { "stylua" }, "skip: luacheck is out of fast")
    eq(p.profiles.full, { "stylua", "suite" }, "skip: ... and of full")
    eq(p.derived.luacheck, nil, "skip: ... and not called derived")

    local both =
      project("skip-both", FULL, "{ plugin = 'proj', ci = { skip = { 'stylua', 'luacheck' } } }")
    p = schema.load(both)
    eq(p.profiles.fast, nil, "skip: an empty fast profile is gone")
    eq(p.profiles.full, { "suite" }, "skip: full keeps the rest")

    local bad = project("skip-bad", FULL, "{ plugin = 'proj', ci = { skip = { 'docs' } } }")
    local none, problems = schema.load(bad)
    eq(none, nil, "skip: a name that is not derived is an error")
    has(table.concat(problems, "\n"), '"docs" is not a derived step', "skip: ... naming it")

    local all = project(
      "skip-all",
      { ["stylua.toml"] = "" },
      "{ plugin = 'proj', ci = { skip = { 'stylua' } } }"
    )
    none, problems = schema.load(all)
    eq(none, nil, "skip: leaving nothing is an error")
    has(table.concat(problems, "\n"), "leaves nothing to run", "skip: ... saying so")

    local own = project(
      "own-steps",
      FULL,
      "{ plugin = 'proj', ci = { steps = { docs = { run = { 'x' } }, luacheck = { preset = 'luacheck', args = { 'lua' } } } } }"
    )
    p = schema.load(own)
    eq(p.profiles.full, { "stylua", "luacheck", "suite", "docs" }, "steps: an own step joins full")
    eq(p.steps.luacheck.argv[#p.steps.luacheck.argv], "lua", "steps: a derived step defined anew")
    eq(p.derived.docs, nil, "steps: an own step is not derived")

    local written =
      project("written", FULL, "{ plugin = 'proj', ci = { profiles = { full = { 'stylua' } } } }")
    p = schema.load(written)
    eq(p.profiles.full, { "stylua" }, "written: a section with profiles is used as written")
    eq(p.derived, nil, "written: ... and nothing is derived")
    local mixed = project(
      "written-skip",
      FULL,
      "{ plugin = 'proj', ci = { profiles = { full = { 'stylua' } }, skip = { 'luacheck' } } }"
    )
    none, problems = schema.load(mixed)
    eq(none, nil, "written: skip with profiles is an error")
    has(
      table.concat(problems, "\n"),
      "only a section without `profiles`",
      "written: ... saying when skip applies"
    )

    local not_lua = tmp .. "/load-not-lua"
    write(not_lua .. "/.testing.lua", "return {}\n")
    none, problems = schema.load(not_lua)
    eq(none, nil, "load: not a Lua project and no section")
    has(
      table.concat(problems, "\n"),
      "no `ci` section",
      "load: ... the old message, with the reason"
    )
  end

  ---@param root string
  ---@param ... string
  local function run(root, ...)
    local out, err = {}, {}
    -- a subcommand (`list`) comes first, the root after it
    local rest = { ... }
    local argv = { "ci" }
    if rest[1] == "list" then
      argv[2] = table.remove(rest, 1)
    end
    argv[#argv + 1] = "--root=" .. root
    vim.list_extend(argv, rest)
    local code = cli.main(argv, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
      state_dir = tmp .. "/state",
      cache_dir = tmp .. "/cache",
      color = false,
      affected = { provider = false },
    })
    return { code = code, out = table.concat(out, "\n"), err = table.concat(err, "\n") }
  end

  -- what the user sees: `ci list` names where each step came from; a missing tool of a derived step says how to
  -- leave it out
  do
    local root = project("list", FULL)
    local res = run(root, "list")
    eq(res.code, 0, "list: a derived pipeline lists")
    has(res.out, "derived: stylua (stylua.toml)", "list: says where a step came from")
    has(res.out, "fast: stylua, luacheck", "list: the profiles")

    local missing = project(
      "missing-tool",
      { ["stylua.toml"] = "" },
      "{ plugin = 'proj', ci = { steps = { stylua = { run = { 'does-not-exist-tool-xyz' } } } } }"
    )
    res = run(missing)
    eq(res.code, 3, "missing tool: exit 3")
    has(res.err, "The step is derived (stylua.toml)", "missing tool: the step is called derived")
    has(res.err, 'skip = { "stylua" }', "missing tool: ... and how to leave it out")
  end

  -- the example `.testing.lua` of docs/WORKFLOW-CI.md, read from the page itself, in a project with stylua.toml and
  -- .luacheckrc: `skip = { "luacheck" }` really leaves luacheck out, the own step joins, stylua stays derived
  do
    local here = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
    local f = assert(io.open(here .. "/../../docs/WORKFLOW-CI.md", "rb"))
    local page = f:read("*a")
    f:close()
    local example = page:match("```lua\n(%-%- %.testing%.lua\n.-)```")
    ok(example ~= nil, "doc example: the page has a `.testing.lua` example")
    if example then
      local root = project("doc-example", FULL)
      write(root .. "/.testing.lua", example)
      local res = run(root, "list")
      eq(res.code, 0, "doc example: lists (" .. res.err .. ")")
      has(res.out, "derived: stylua (stylua.toml)", "doc example: stylua is still derived")
      ok(
        not res.out:find("luacheck", 1, true),
        "doc example: luacheck is not listed (" .. res.out .. ")"
      )
      has(res.out, "docs", "doc example: the repository's own step is listed")
    end
  end

  -- luacheck leaves `.deps/` (the dependencies the generated workflow checks out) alone; the project's own
  -- exclude_files still apply
  do
    local root = project("deps-lint", {
      [".luacheckrc"] = 'std = "luajit"\nexclude_files = { "skip.lua" }\n',
      [".deps/dep.nvim/lua/dep/init.lua"] = "leaked_global = 1\n",
      [".luarocks/share/lua/5.4/rock.lua"] = "rock_global = 1\n",
      -- a worktree of another session inside the checkout (the desktop app's `.claude/worktrees/<name>`)
      [".claude/worktrees/other/lua/proj/init.lua"] = "worktree_global = 1\n",
      ["skip.lua"] = "excluded_global = 1\n",
    })
    local p = schema.load(root)
    local argv = table.concat(p.steps.luacheck.argv, " ")
    has(
      argv,
      "--exclude-files .deps/** .luarocks/** .claude/**",
      "deps lint: the argv leaves .deps, .luarocks and .claude out"
    )
    if vim.fn.executable("luacheck") == 1 then
      local res = run(root, "--step=luacheck")
      eq(
        res.code,
        0,
        "deps lint: green with a bad file in .deps and .claude (" .. res.out .. res.err .. ")"
      )
      write(root .. "/lua/proj/bad.lua", "own_global = 1\n")
      res = run(root, "--step=luacheck")
      eq(res.code, 1, "deps lint: the project's own file is still checked")
      ok(
        not (res.out .. res.err):find("excluded_global", 1, true),
        "deps lint: ... and .luacheckrc's exclude_files still apply"
      )
    end
  end

  -- the surface gate: derived when the specs track the surface and there is a baseline, on Linux only (the baseline
  -- comes from a Linux run), and fed the Result-IR of the suite of the same run
  do
    local tracked = "{ plugin = 'proj', surface = { track = true } }"
    local files = vim.tbl_extend("force", FULL, { ["surface.baseline.json"] = "{}\n" })
    local root = project("surface", files, tracked)
    local section, why = derive.section(root, { surface = { track = true } })
    eq(section.profiles.full, { "fast", "suite", "surface" }, "surface: derived after the suite")
    has(why.surface, "surface.baseline.json", "surface: because of the baseline")
    eq(section.steps.surface.when, { os = { "linux" } }, "surface: on Linux only")
    eq(
      section.steps.surface.args,
      { "--baseline", "surface.baseline.json", "--require-signed-baseline" },
      "surface: the gate the hand-written workflows ran"
    )
    eq(
      derive.section(root, {}).profiles.full,
      { "fast", "suite" },
      "surface: not without surface.track"
    )
    local no_base = project("surface-no-baseline", FULL, tracked)
    eq(
      derive.section(no_base, { surface = { track = true } }).profiles.full,
      { "fast", "suite" },
      "surface: not without a baseline"
    )

    local p = schema.load(root)
    eq(p.steps.surface.os, { linux = true }, "surface load: the derived definition is used")
    eq(p.steps.surface.inprocess, "surface", "surface load: the in-process preset")
    local own = project(
      "surface-own",
      files,
      "{ plugin = 'proj', surface = { track = true }, ci = { steps = { surface = { preset = 'surface', args = { '--baseline', 'surface.baseline.json' } } } } }"
    )
    p = schema.load(own)
    eq(p.steps.surface.os, nil, "surface load: the project's own definition wins")
    eq(p.derived.surface ~= nil, true, "surface load: ... and the step is still derived")

    -- the wiring: the surface step gets `--from <the suite's Result-IR>`, which exists while it runs and is gone after
    -- the run; the step itself is replaced (reading the surface needs a child editor with the plugin)
    local seen = {}
    local real = cli.main
    local function fake_main(argv, sv)
      if argv[1] == "surface" then
        local from
        for i, a in ipairs(argv) do
          if a == "--from" then
            from = argv[i + 1]
          end
        end
        seen[#seen + 1] = {
          argv = argv,
          from = from,
          existed = from ~= nil and vim.uv.fs_stat(from) ~= nil,
        }
        return 0
      end
      return real(argv, sv)
    end
    cli.main = fake_main
    local ran_ok, res = pcall(run, own, "--step=suite,surface")
    local only_ok, only = pcall(run, own, "--step=surface")
    local caller_ir = tmp .. "/surface-caller-ir.json"
    local caller_ok, with_json =
      pcall(run, own, "--step=suite,surface", "--", "--json=" .. caller_ir)
    cli.main = real
    ok(ran_ok, "surface run: no error (" .. tostring(not ran_ok and res or "") .. ")")
    ok(only_ok and caller_ok, "surface run: the other runs raised nothing")
    if ran_ok then
      eq(res.code, 0, "surface run: green (" .. res.out .. res.err .. ")")
      eq(#seen >= 1, true, "surface run: the surface step ran")
      local first = seen[1] or {}
      ok(first.from ~= nil, "surface run: the step got --from")
      eq(first.existed, true, "surface run: ... a Result-IR that existed while the step ran")
      eq(
        first.from and vim.uv.fs_stat(first.from) or nil,
        nil,
        "surface run: ... and is gone after the run"
      )
      has(
        table.concat(first.argv or {}, " "),
        "--baseline surface.baseline.json",
        "surface run: ... with its own args"
      )
    end
    if only_ok then
      eq(only.code, 2, "surface alone: an error, not a green gate without hits")
      has(
        only.out .. only.err,
        "no Result-IR of a suite in this run",
        "surface alone: ... saying why"
      )
    end
    if caller_ok then
      eq(with_json.code, 0, "surface with --json: green")
      local last = seen[#seen] or {}
      eq(
        last.from and vim.fs.normalize(last.from) or nil,
        vim.fs.normalize(vim.fn.fnamemodify(caller_ir, ":p")),
        "surface with --json: the caller's Result-IR is the one read"
      )
      ok(vim.uv.fs_stat(caller_ir) ~= nil, "surface with --json: ... and the caller's file is kept")
    end
  end
end
