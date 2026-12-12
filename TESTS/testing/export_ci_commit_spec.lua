-- TESTS/testing/export_ci_commit_spec.lua -- the verdicts of `testing ci commit` in the export (`ci_commit`, `ci_proof`
-- of a row): the youngest kept result of `ci-commit/` and the youngest proof of `ci-proofs/` by the time the file was
-- written, with where it was checked (snapshot, WSL2), the system and the time; a verdict that is not kept (`error`)
-- and a red record of a tree (`.red.json`) never count; null when nothing is kept and on the workstation (no local
-- result read); a new kept result changes the digest.

---@diagnostic disable: missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local ok, eq = H.ok, H.eq
  local export = require("testing.export")
  local fixture = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))) .. "/export_fixture.lua"
  )

  local base = fixture.base("ci-commit")
  local fx = fixture.build(base)
  local function fleet(extra)
    local restore = fixture.install()
    local okf, doc, err = pcall(export.fleet, fixture.opts(fx, extra))
    restore()
    ok(okf, "fleet raised: " .. tostring(doc))
    ok(doc, "fleet failed: " .. tostring(err))
    local rows = {}
    for _, row in ipairs(doc.repos) do
      rows[row.name] = row
    end
    return doc, rows
  end

  local doc, rows = fleet()
  ok(vim.tbl_contains(doc.capabilities, "ci_commit"), "the capability ci_commit is announced")
  local alpha = rows["alpha.nvim"]
  eq(alpha.ci_commit, {
    verdict = "clean",
    sha = string.rep("a", 40),
    base = string.rep("9", 40),
    quick = true,
    profile = "full",
    origin = "wsl",
    system = "linux",
    time = "2026-10-31T09:50:00Z",
  }, "ci_commit: the youngest kept result (an error is younger, but not kept)")
  eq(alpha.ci_proof, {
    tree = string.rep("b", 40),
    commit = string.rep("a", 40),
    profile = "full",
    origin = "snapshot",
    system = "windows",
    time = "2026-10-31T09:55:00Z",
  }, "ci_proof: the youngest proof (a red record of a tree is younger, but no proof)")
  eq(rows["beta.nvim"].ci_commit, vim.NIL, "nothing kept: ci_commit null")
  eq(rows["beta.nvim"].ci_proof, vim.NIL, "nothing kept: ci_proof null")

  -- the older result written again (a later check of that commit): it is the youngest now, and the digest changes
  local sdir = require("testing.history").dir(fx.alpha, { state_dir = fx.state })
  local older = sdir .. "/ci-commit/" .. string.rep("9", 40) .. "-000000000001.json"
  vim.uv.fs_utime(older, fixture.TS, fixture.TS)
  local doc2, rows2 = fleet()
  eq(rows2["alpha.nvim"].ci_commit.verdict, "regression", "the youngest file wins")
  eq(rows2["alpha.nvim"].ci_commit.origin, "snapshot", "... checked on this system")
  eq(rows2["alpha.nvim"].ci_commit.system, "windows", "... the system of its run")
  eq(rows2["alpha.nvim"].ci_commit.base, vim.NIL, "... no base named: null")
  ok(doc2.digest ~= doc.digest, "a new kept result: a new digest")

  -- the repository document carries the same row
  local restore = fixture.install()
  local rdoc = export.repo(fx.alpha, fixture.opts(fx))
  restore()
  eq(rdoc.repo.ci_commit, rows2["alpha.nvim"].ci_commit, "the repo document: the same ci_commit")

  -- the workstation reads no local result: both null
  local _, ws = fleet({ no_local = true })
  eq(ws["alpha.nvim"].ci_commit, vim.NIL, "workstation: ci_commit null")
  eq(ws["alpha.nvim"].ci_proof, vim.NIL, "workstation: ci_proof null")

  vim.fn.delete(base, "rf")
end
