-- TESTS/testing/kit_tmpdir_spec.lua -- `kit.tmpdir(tree)` (B1): a temporary folder with files from a table, its real
-- path with `/`, gone when the case (or the kit.scope) ends, also when it raised. Nothing is made for a tree it
-- refuses or when nothing would remove the folder.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/child_support.lua")
  local assert_mod = require("testing.core.assert")
  local kit = require("testing.kit")

  ---@param path string
  ---@return string|nil
  local function slurp(path)
    local f = io.open(path, "rb")
    if not f then
      return nil
    end
    local s = f:read("*a")
    f:close()
    return s
  end

  -- ── the tree ──
  local seen
  kit.scope(function()
    seen = kit.tmpdir({
      ["hist"] = { "2026-08-24|git status", "2026-08-24|ls -la" },
      ["raw.bin"] = "a\r\nb",
      ["a/b/c.txt"] = "deep",
      ["empty/"] = true,
      ["none"] = {},
    })
    ok(not seen:find("\\", 1, true), "the path uses / only: " .. seen)
    eq(seen, (vim.uv.fs_realpath(seen) or ""):gsub("\\", "/"), "the real path")
    eq(vim.fn.isdirectory(seen), 1)
    eq(
      slurp(seen .. "/hist"),
      "2026-08-24|git status\n2026-08-24|ls -la\n",
      "lines end with a newline"
    )
    eq(slurp(seen .. "/raw.bin"), "a\r\nb", "a string is written as it is")
    eq(slurp(seen .. "/a/b/c.txt"), "deep", "folders on the way are made")
    eq(vim.fn.isdirectory(seen .. "/empty"), 1, "a path ending in / is an empty folder")
    eq(#vim.fn.readdir(seen .. "/empty"), 0)
    eq(slurp(seen .. "/none"), "", "an empty list is an empty file")
    local bare = kit.tmpdir()
    eq(#vim.fn.readdir(bare), 0, "without a tree: an empty folder")
    ok(bare ~= seen, "each call its own folder")
  end)
  eq(vim.fn.isdirectory(seen), 0, "the scope ended: the folder is gone")

  -- ── also when the scope raised ──
  local raised_in
  local okr = pcall(kit.scope, function()
    raised_in = kit.tmpdir({ x = "y" })
    error("the case raises")
  end)
  ok(not okr)
  eq(vim.fn.isdirectory(raised_in), 0, "gone after an error too")

  -- ── on the case of the runner ──
  local a = assert_mod.new({ kit = true })
  a.begin_case({ file = "x", name = "tmpdir" })
  local in_case = kit.tmpdir({ f = "1" })
  eq(vim.fn.isdirectory(in_case), 1)
  a.end_case()
  eq(vim.fn.isdirectory(in_case), 0, "the case ended: the folder is gone")

  -- ── refused, and nothing made ──
  local before = #vim.fn.readdir(vim.fs.dirname(vim.fn.tempname()))
  for _, bad in ipairs({ "../out", "/abs", "C:/x", "a//b", "a/./b", "a\\b", "" }) do
    local okb, err = pcall(kit.tmpdir, { [bad] = "x" })
    ok(not okb, "refused: " .. bad)
    has(tostring(err), "testing.kit: tmpdir")
  end
  local okc, errc = pcall(kit.tmpdir, { file = true })
  ok(not okc and tostring(errc):find("string or a list of lines", 1, true), "a file needs content")
  ok(not pcall(kit.tmpdir, "x"), "the tree is a table")
  eq(
    #vim.fn.readdir(vim.fs.dirname(vim.fn.tempname())),
    before,
    "nothing was made for a refused tree"
  )

  -- ── in a spec through the runner, the case that raises too ──
  local root = S.new_root()
  local list = root .. "/dirs.txt"
  local spec = table.concat({
    'local kit = require("testing.kit")',
    "local function note(d) vim.fn.writefile({ d }, " .. ("%q"):format(list) .. ", 'a') end",
    'describe("tmpdir", function()',
    '  it("passes", function()',
    '    note(kit.tmpdir({ a = "1" }))',
    "    assert.is_true(true)",
    "  end)",
    '  it("raises", function()',
    '    note(kit.tmpdir({ b = "2" }))',
    '    error("boom")',
    "  end)",
    "end)",
  }, "\n")
  local files = S.project(root, { ["TESTS/t_spec.lua"] = spec }, { "TESTS/t_spec.lua" }, "busted")
  local report = require("testing.run.inproc").run({ root = root, files = files })
  local statuses = {}
  for _, c in ipairs(report.result.cases) do
    statuses[#statuses + 1] = c.name .. ":" .. c.status
  end
  eq(statuses, { "passes:pass", "raises:error" })
  local made = vim.fn.filereadable(list) == 1 and vim.fn.readfile(list) or {}
  eq(#made, 2, "both cases made a folder")
  for _, d in ipairs(made) do
    eq(vim.fn.isdirectory(d), 0, "gone after its case: " .. d)
  end

  -- ── without a runner and without a scope: refused before anything is made ──
  local script = root .. "/standalone.lua"
  S.write(
    script,
    table.concat({
      ("local repo = %q"):format(S.repo),
      'package.path = repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;" .. package.path',
      'local kit = require("testing.kit")',
      "local ok1, e1 = pcall(kit.tmpdir, { a = '1' })",
      'io.write(tostring(ok1), "|", tostring(e1):find("needs a case", 1, true) and "said" or tostring(e1), "\\n")',
    }, "\n")
  )
  local res = vim
    .system(
      { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", script },
      { text = true }
    )
    :wait()
  has(((res.stdout or "") .. (res.stderr or "")):gsub("\r", ""), "false|said\n")

  S.cleanup()
end
