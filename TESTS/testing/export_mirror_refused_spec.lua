-- TESTS/testing/export_mirror_refused_spec.lua -- `testing export --mirror=<clone>`: the name is chosen, never the host's;
-- a repository that is no mirror, a dirty clone and unpushed commits on other paths are refused; a public mirror is
-- warned about.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local mirror = require("testing.export.mirror")
  local m = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/export_mirror_fixture.lua"
  ).new("mirror-refused")
  local must, bare, clone, mirror_to, commits = m.git, m.bare, m.clone, m.to, m.commits
  -- ── the name ──
  for name, good in pairs({
    laptop = true,
    ["desk-2"] = true,
    Laptop = false,
    ["../x"] = false,
    ["-x"] = false,
    [".git"] = false,
    con = false,
    com1 = false,
    [("a"):rep(33)] = false,
    bigbox = false,
    ["my-bigbox"] = false,
  }) do
    eq(mirror.check_name(name, "BIGBOX.example.invalid"), good, "the machine name " .. name)
  end
  eq(mirror.check_name("pc-1", "pc"), true, "a short host name inside a word gives nothing away")

  local origin = bare("mirror.git")
  local a = clone(origin, "a", "laptop")
  -- another machine's folder is there already
  local b = clone(origin, "b", "desk")
  m.fixture.write(b .. "/desk/testing-export.json", "{}\n")
  must(b, "add", "desk")
  must(b, "commit", "-q", "-m", "desk")
  must(b, "push", "-q", "origin", "main")
  eq(mirror_to(a).code, 0, "the first export")

  -- ── who can read the mirror: gh is asked, without a prompt ──
  do
    for url, slug in pairs({
      ["https://github.com/me/m.git"] = "me/m",
      ["https://x:secret@github.com/me/m"] = "me/m",
      ["git@github.com:me/m.git"] = "me/m",
      ["ssh://git@github.com/me/m.git"] = "me/m",
      ["https://github.com.evil.example/me/m"] = "none",
      ["https://github.com/me/m/../x"] = "none",
      ["https://example.invalid/me/m"] = "none",
    }) do
      eq(mirror.github_slug(url) or "none", slug, "the repository of " .. url)
    end
    ---What a run says whose remote seems to be on GitHub, with this answer of gh. It ends at the unknown machine role,
    ---right after the question: no export is needed.
    local function asked(answer)
      local env
      local r = mirror_to(a, {}, {
        role = "wrkstation",
        system = function(real)
          return function(argv, opts)
            if argv[1] == "gh" then
              env = opts.env
              return answer
            elseif vim.tbl_contains(argv, "get-url") then
              return { code = 0, stdout = "https://github.com/me/m.git\n", stderr = "" }
            end
            return real(argv, opts)
          end
        end,
      })
      eq(r.code, 2, "the unknown role ends it: " .. r.err)
      eq(env.GH_PROMPT_DISABLED, "1", "gh never asks back")
      return r.err
    end
    has(
      asked({ code = 0, stdout = "PUBLIC\n" }),
      "WARNING: the mirror repository me/m is PUBLIC",
      "public"
    )
    local private = asked({ code = 0, stdout = "PRIVATE\n" })
    ok(not private:find("mirror repository", 1, true), "private: nothing to say: " .. private)
    has(asked({ code = 4, stdout = "" }), "could not be checked (gh gave no answer)", "no login")
    has(asked({ code = 127, stdout = "" }), "could not be checked (no gh)", "no gh")
    has(
      mirror_to(a, {}, { role = "wrkstation" }).err,
      "could not be checked (no address on github.com)",
      "another host"
    )
  end

  -- ── what is refused, with nothing written, committed or pushed ──
  do
    local before = commits(origin)
    local head = must(a, "rev-parse", "HEAD")
    -- a commit on another path
    must(a, "rm", "-r", "-q", "desk")
    local r = mirror_to(a)
    eq(r.code, 2, "a dirty clone")
    has(r.err, "uncommitted changes outside laptop/", "names the reason")
    must(a, "commit", "-q", "-m", "not mine")
    r = mirror_to(a)
    eq(r.code, 3, "an unpushed commit on another machine's folder")
    has(r.err, "outside laptop/ (desk/", "names the path")
    must(a, "reset", "-q", "--hard", head)
    -- a folder inside the clone, both ways at once, an option nobody knows
    has(mirror_to(a .. "/desk").err, "not the root of a clone", "a folder inside a clone")
    eq(m.run({ "--mirror=" .. a, "--out", m.work .. "/x" }).code, 2, "--mirror with --out")
    eq(m.run({ "--machine=laptop", "--out", m.work .. "/x" }).code, 2, "--machine without --mirror")
    eq(mirror_to(a, { "--nope" }).code, 2, "an unknown option")
    eq(mirror_to(m.work .. "/gone").code, 2, "no such folder")
    must(a, "checkout", "-q", "--detach")
    has(mirror_to(a).err, "on no branch", "a detached HEAD")
    must(a, "checkout", "-q", "main")
    eq(commits(origin), before, "nothing reached the mirror")

    -- a code repository
    local code = bare("code.git")
    local c = clone(code, "code", "laptop")
    m.fixture.write(c .. "/lua/x.lua", "return 1\n")
    must(c, "add", "lua")
    must(c, "commit", "-q", "-m", "code")
    must(c, "push", "-q", "origin", "main")
    r = mirror_to(c)
    eq(r.code, 2, "a code repository")
    has(r.err, "is no mirror repository: its folder lua", "is no mirror")
    eq(vim.fn.isdirectory(c .. "/laptop"), 0, "nothing was written there")
    -- the same behind an empty clone: only the remote shows it
    must(c, "update-ref", "-d", "refs/heads/main")
    must(c, "rm", "-r", "-q", "--cached", ".")
    vim.fn.delete(c .. "/lua", "rf")
    r = mirror_to(c)
    eq(r.code, 3, "a code repository behind an empty clone")
    has(r.err, "the remote is no mirror repository", "is seen before the push")
    eq(commits(code), 1, "and gets nothing")
  end

  vim.fn.delete(m.base, "rf")
end
