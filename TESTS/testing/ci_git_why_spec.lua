-- TESTS/testing/ci_git_why_spec.lua -- a proof document without commit and tree says why git named none: in a
-- repository that has no answer (here: one without a commit), not in a folder that is no repository.

return function(H)
  local eq, ok = H.eq, H.ok
  local git_facts = require("testing.ci").internal.git_facts

  local base = vim.fn.tempname()
  local plain, empty = base .. "/plain", base .. "/empty"
  vim.fn.mkdir(plain, "p")
  vim.fn.mkdir(empty, "p")
  local init = vim.system({ "git", "init", "-q" }, { cwd = empty, text = true }):wait(20000)
  eq(init.code, 0, "git init")

  -- the temp folder may lie inside a repository: git must not look above `base`
  local ceiling = vim.uv.os_getenv("GIT_CEILING_DIRECTORIES")
  vim.uv.os_setenv("GIT_CEILING_DIRECTORIES", (vim.uv.fs_realpath(base) or base))
  local facts_empty, facts_plain = git_facts(empty), git_facts(plain)
  if ceiling then
    vim.uv.os_setenv("GIT_CEILING_DIRECTORIES", ceiling)
  else
    vim.uv.os_unsetenv("GIT_CEILING_DIRECTORIES")
  end
  vim.fn.delete(base, "rf")

  eq({ facts_empty.commit, facts_empty.tree }, {}, "no commit yet: nothing to name")
  ok(type(facts_empty.why) == "string" and #facts_empty.why > 0, "... and git's reason is kept")
  eq({ facts_plain.commit, facts_plain.why }, {}, "no repository: no reason to report")
end
