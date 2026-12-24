-- TESTS/testing/cache_sheet_output_spec.lua -- what the test sheets write while the suite runs (`TESTS/sheets/out`:
-- the page they open, their screenshots) is no input of a cache key. In a fresh tree (`ci commit`, a snapshot, the WSL
-- mirror) the folder appears during the run; as part of a directory digest it changed the key of every spec that
-- reads files of TESTS/ or loads by ex command, and the run stored nothing ("an input changed while the run was going").

return function(H)
  local ok = H.ok
  local eq = H.eq
  local cache = require("testing.cache")
  local hash = require("testing.cache.hash")

  local root = vim.fs.normalize(vim.fn.tempname()) .. "-sheet-out"
  local function put(rel, text)
    vim.fn.mkdir(vim.fs.dirname(root .. "/" .. rel), "p")
    local fh = assert(io.open(root .. "/" .. rel, "wb"))
    fh:write(text)
    fh:close()
  end
  -- reads a file of the spec root: the spec root (TESTS/) is an input
  put(
    "TESTS/reader_spec.lua",
    'return function(H) local f = io.open("TESTS/data.txt") H.ok(f ~= nil, "x") end\n'
  )
  -- loads by ex command: the whole project is an input
  put(
    "TESTS/loader_spec.lua",
    'return function(H) vim.cmd.runtime("plugin/x.lua") H.ok(true, "x") end\n'
  )
  put("TESTS/data.txt", "one\n")

  local cdir = vim.fs.normalize(vim.fn.tempname())
  local function key_of(file, at)
    local k, why = cache.key({ file = file }, {
      root = at or root,
      cache_dir = cdir,
      dep_roots = {},
      runner_version = "runner-1",
      nvim = "0.12.0-test",
      config_digest = "cfg-1",
      dialect = "a",
      env_names = {},
      environ = function()
        return {}
      end,
      hasher = hash.new(),
    })
    ok(k ~= nil, file .. " has a key: " .. tostring(why))
    return k
  end

  -- reads files and looks at line endings (`fileformat`): its key comes from the raw pass (the bytes as they are)
  put(
    "TESTS/eol_spec.lua",
    'return function(H) local f = io.open("TESTS/data.txt") H.ok(vim.o.fileformat ~= "", "x") end\n'
  )

  local reader, loader = key_of("TESTS/reader_spec.lua"), key_of("TESTS/loader_spec.lua")
  local eol = key_of("TESTS/eol_spec.lua")

  -- a sheet writes its page and a screenshot during the run
  put("TESTS/sheets/out/keyword-page.html", "<html>page</html>\n")
  put("TESTS/sheets/out/card.shot.80x24.png", "png\n")
  ok(
    key_of("TESTS/reader_spec.lua") == reader,
    "TESTS/sheets/out is no input of a spec reading TESTS/"
  )
  ok(
    key_of("TESTS/loader_spec.lua") == loader,
    "... nor of a spec whose input is the whole project"
  )
  ok(
    key_of("TESTS/eol_spec.lua") == eol,
    "... nor in the raw pass (a spec that looks at line endings)"
  )

  -- anything else below TESTS/ still is: a sheet itself, data next to it
  put("TESTS/sheets/card.sheet.lua", "return {}\n")
  ok(key_of("TESTS/reader_spec.lua") ~= reader, "a sheet file is still an input")
  local with_sheet = key_of("TESTS/reader_spec.lua")
  put("TESTS/sheets/outline.txt", "a name that only starts like the folder\n")
  ok(
    key_of("TESTS/reader_spec.lua") ~= with_sheet,
    "TESTS/sheets/outline.txt is not the output folder"
  )

  -- a root named relatively (`testing explain` in the project: `.`) is the same project
  do
    local here = vim.fn.getcwd()
    vim.fn.chdir(root)
    local rel_before = key_of("TESTS/reader_spec.lua", ".")
    put("TESTS/sheets/out/second.png", "png\n")
    local rel_after = key_of("TESTS/reader_spec.lua", ".")
    vim.fn.chdir(here)
    ok(rel_before == rel_after, "a relative root: TESTS/sheets/out is no input either")
  end

  ok(cache.is_output("TESTS/sheets/out"), "is_output: the folder")
  ok(cache.is_output("TESTS/sheets/out/a/b.png"), "is_output: below it")
  ok(
    not cache.is_output("TESTS/sheets/outx/a.png"),
    "is_output: not a sibling with the same prefix"
  )
  ok(not cache.is_output("TESTS/sheets"), "is_output: not its parent")
  -- where the file system ignores case, `tests/sheets/OUT` is the same folder; elsewhere it is another one
  eq(
    cache.is_output("tests/Sheets/OUT/a.png"),
    require("testing.platform").is_case_insensitive(),
    "is_output: case only matters where the file system keeps it apart"
  )

  -- the help tags: a plugin that runs `:helptags` on load writes them while the run of a fresh clone is going
  do
    put("doc/x.txt", "*x*\n")
    put(
      "TESTS/doc_spec.lua",
      'return function(H) local f = io.open(vim.uv.cwd() .. "/doc" .. "/x.txt") H.ok(f ~= nil, "x") end\n'
    )
    put(
      "TESTS/tags_spec.lua",
      'return function(H) local f = io.open("doc/tags") H.ok(f ~= nil, "x") end\n'
    )
    local function keys()
      return { key_of("TESTS/doc_spec.lua"), key_of("TESTS/loader_spec.lua") }
    end
    local before, named = keys(), key_of("TESTS/tags_spec.lua")
    put("doc/tags", "x\tx.txt\t/*x*\n")
    put("doc/tags-de", "x\tx.dex\t/*x*\n")
    eq(keys(), before, "doc/tags is no input of a spec that reads doc/ or the whole project")
    ok(key_of("TESTS/tags_spec.lua") ~= named, "... but of one that names the file")
    put("doc/x.txt", "*x* changed\n")
    ok(key_of("TESTS/doc_spec.lua") ~= before[1], "the help file itself is an input")
    ok(cache.is_output("doc/tags"), "is_output: the help tags")
    ok(not cache.is_output("doc/tags.txt"), "is_output: not a help file called tags")
    ok(not cache.is_output("lua/doc/tags"), "is_output: only the doc/ of the project")
  end

  -- a sheet whose `out_dir` is elsewhere in the repository: `cache.outputs` of .testing.lua names that folder
  do
    local before = key_of("TESTS/loader_spec.lua")
    put("build/shots/one.png", "png\n")
    ok(
      key_of("TESTS/loader_spec.lua") ~= before,
      "without cache.outputs a folder a run writes is an input"
    )
    cache.extra_outputs = { "./build/shots/" }
    local configured = key_of("TESTS/loader_spec.lua")
    put("build/shots/two.png", "png\n")
    local after = key_of("TESTS/loader_spec.lua")
    ok(cache.is_output("build/shots/x.png"), "is_output: a folder of cache.outputs")
    cache.extra_outputs = nil
    ok(configured == after, "a folder of cache.outputs is no input")
  end
  local _, problems =
    require("testing.config.project").validate({ cache = { outputs = { "../x" } } })
  ok(#problems > 0, "cache.outputs: a folder outside the root is refused")
  local valid, none =
    require("testing.config.project").validate({ cache = { outputs = { "build/shots" } } })
  eq(
    { valid.cache.outputs, #none },
    { { "build/shots" }, 0 },
    "cache.outputs: a relative folder is taken"
  )

  vim.fn.delete(root, "rf")
  vim.fn.delete(cdir, "rf")
end
