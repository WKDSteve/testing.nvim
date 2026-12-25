-- TESTS/testing/export_mirror_spec.lua -- `testing export --mirror=<clone>`: the export folder of a machine in a mirror
-- repository. Two clones of a local bare repository are two machines: each writes, commits and pushes its own folder
-- only, a push that lost the race is rebased and sent again, an unchanged state makes no commit, the bytes in the
-- repository are those the manifest lists. What is refused: export_mirror_refused_spec.lua.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local export = require("testing.export")
  local mirror = require("testing.export.mirror")
  local m = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/export_mirror_fixture.lua"
  ).new("mirror")
  local must, bare, clone, mirror_to, commits = m.git, m.bare, m.clone, m.to, m.commits
  -- ── the first machine of an empty mirror ──
  local origin = bare("mirror.git")
  local a = clone(origin, "a", "laptop")
  do
    local none = clone(origin, "none", nil)
    local r = mirror_to(none)
    eq(r.code, 2, "no name: refused")
    has(r.err, "no name for this machine", "it says how to give one")
    eq(vim.fn.isdirectory(none .. "/bigbox"), 0, "never a folder named after the host")
    r = mirror_to(none, { "--machine=bigbox" })
    eq(r.code, 2, "the host name as the machine name: refused")
    ok(not r.err:lower():find("example.invalid", 1, true), "and the host name is not repeated")

    r = mirror_to(a)
    eq(r.code, 0, "the first export: " .. r.err)
    has(r.out, "mirror: laptop pushed", "it says what it did")
    eq(commits(origin), 1, "one commit")
    ok(m.true_to_manifest(origin, "laptop"))
    eq(must(origin, "ls-tree", "--name-only", "main"), "laptop", "nothing beside its folder")
    eq(
      must(a, "status", "--porcelain"),
      "",
      "the clone is clean, no lock and no temporary folder left"
    )
    r = mirror_to(a)
    eq(r.code, 0, "again: " .. r.err)
    has(r.out, "nothing to push", "an unchanged state")
    eq(commits(origin), 1, "makes no commit")
  end

  -- ── a second machine, from a clone made while the mirror was empty: its folder beside the other ──
  local b = clone(origin, "b", nil)
  do
    must(b, "update-ref", "-d", "refs/heads/main")
    must(b, "rm", "-r", "-q", "--cached", ".")
    vim.fn.delete(b .. "/laptop", "rf")
    local before = must(origin, "rev-parse", "main:laptop")
    local r = mirror_to(b, { "--machine=desk" })
    eq(r.code, 0, "the second machine: " .. r.err)
    eq(must(origin, "ls-tree", "--name-only", "main"), "desk\nlaptop", "two folders")
    eq(must(origin, "rev-parse", "main:laptop"), before, "the first is as it was")
    ok(m.true_to_manifest(origin, "desk"))
  end

  -- ── the race: the other machine pushes between this one's look at the remote and its push ──
  do
    must(b, "config", mirror.CONFIG_KEY, "desk")
    local other = clone(origin, "c", "attic")
    local raced = false
    vim.fn.writefile({ "x" }, a .. "/laptop/notes.txt")
    vim.fn.delete(a .. "/laptop/links.json")
    -- a changed state for the laptop: one repository less
    local r = mirror_to(a, { "--exclude=beta.nvim" }, {
      system = function(real)
        return function(argv, opts)
          if not raced and vim.tbl_contains(argv, "push") then
            raced = true
            vim.fn.mkdir(other .. "/attic", "p")
            vim.fn.writefile(
              vim.fn.readfile(b .. "/desk/" .. export.MANIFEST, "b"),
              other .. "/attic/" .. export.MANIFEST,
              "b"
            )
            must(other, "add", "attic")
            must(other, "commit", "-q", "-m", "race")
            must(other, "push", "-q", "origin", "main")
          end
          return real(argv, opts)
        end
      end,
    })
    ok(raced, "the race was run")
    eq(r.code, 0, "the push is sent again: " .. r.err)
    eq(
      must(origin, "ls-tree", "--name-only", "main"),
      "attic\ndesk\nlaptop",
      "nobody's folder is lost"
    )
    eq(must(origin, "rev-list", "--count", "--merges", "main"), "0", "rebased, not merged")
    ok(m.true_to_manifest(origin, "laptop"))
    has(
      r.err,
      "its history still has their documents",
      "a repository that left: a note on the history"
    )
    eq(
      must(a, "status", "--porcelain"),
      "?? laptop/notes.txt",
      "a file someone put into the folder is not committed"
    )
    vim.fn.delete(a .. "/laptop/notes.txt")
  end

  vim.fn.delete(m.base, "rf")
end
