-- TESTS/testing/export_mirror_push_spec.lua -- `testing export --mirror=<clone>`, what a push meets: a clone with
-- `core.autocrlf` keeps the bytes the manifest lists (also after a rebase), and a commit the remote refused goes out with
-- the next run. Two machines with one name: the rebase is taken back, nothing is pushed. The workstation writes no local
-- result.
---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local export = require("testing.export")
  local m = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/export_mirror_fixture.lua"
  ).new("mirror-push")
  local must, bare, clone, mirror_to, commits = m.git, m.bare, m.clone, m.to, m.commits
  local origin = bare("mirror.git")
  local a = clone(origin, "a", "laptop")
  local b = clone(origin, "b", "desk")
  eq(mirror_to(a).code, 0, "the first machine")
  must(b, "pull", "-q", "origin", "main")

  -- ── a clone with core.autocrlf keeps the bytes the manifest lists, also after a rebase ──
  do
    must(b, "config", "core.autocrlf", "true")
    -- the remote moves on: the rebase writes the files of the folder anew
    must(a, "commit", "-q", "--allow-empty", "-m", "meanwhile")
    must(a, "push", "-q", "origin", "main")
    local r = mirror_to(b, { "--exclude=beta.nvim" })
    eq(r.code, 0, "with autocrlf: " .. r.err)
    ok(m.true_to_manifest(origin, "desk"))
    ok(
      not m.fixture.read(b .. "/desk/" .. export.MANIFEST):find("\r", 1, true),
      "no CRLF in the work tree"
    )
    must(b, "config", "core.autocrlf", "false")
  end

  -- ── a remote that refuses: committed, not pushed, sent by the next run ──
  do
    local before = commits(origin)
    local r = mirror_to(a, { "--exclude=beta.nvim" }, {
      system = function(real)
        return function(argv, opts)
          if vim.tbl_contains(argv, "push") then
            return { code = 1, stdout = "", stderr = "remote: no" }
          end
          return real(argv, opts)
        end
      end,
    })
    eq(r.code, 3, "a push that is refused")
    has(r.err, "committed, but not pushed", "says so")
    has(r.err, "remote: no", "with git's words")
    ok(not r.err:find("lost against", 1, true), "no retry when nobody was faster")
    eq(commits(origin), before, "nothing went out")
    r = mirror_to(a, { "--exclude=beta.nvim" })
    eq(r.code, 0, "the next run: " .. r.err)
    has(r.out, "mirror: laptop pushed", "sends it")
    eq(commits(origin), before + 1, "once")
  end

  -- ── two machines with one name: the rebase conflicts, is taken back, nothing is pushed ──
  do
    local d = clone(origin, "d", "laptop")
    m.fixture.write(d .. "/laptop/fleet.json", "{}\n")
    must(d, "commit", "-q", "-a", "-m", "the other laptop")
    must(d, "push", "-q", "origin", "main")
    local before = commits(origin)
    local r = mirror_to(a)
    eq(r.code, 3, "the second")
    has(r.err, "does another machine use the name laptop?", "says what it is")
    eq(commits(origin), before, "nothing is pushed")
    eq(must(a, "symbolic-ref", "--short", "HEAD"), "main", "the rebase is taken back")
  end

  -- ── the workstation: no local result ──
  do
    local w = clone(origin, "w", "office")
    local r = mirror_to(w, {}, { role = "workstation" })
    eq(r.code, 0, "the workstation: " .. r.err)
    local fleet = vim.json.decode(must(origin, "show", "main:office/fleet.json"))
    eq(fleet.local_read, false, "its fleet says that no local result was read")
    eq(mirror_to(w, {}, { role = "wrkstation" }).code, 2, "an unknown role is refused")
  end

  vim.fn.delete(m.base, "rf")
end
