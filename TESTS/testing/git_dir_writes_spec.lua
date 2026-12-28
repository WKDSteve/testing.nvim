-- TESTS/testing/git_dir_writes_spec.lua -- the two commands that write after asking git (`testing init --update --write`
-- and `--fleet --write`) ask about the directory they write to, also with a `GIT_DIR` in the environment that names
-- another repository (no `GIT_PREFIX`, so lib.nvim keeps it). Starts git.

---@diagnostic disable: need-check-nil

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local update = require("testing.scaffold.update")
  local fleet = require("testing.ci.workflow_fleet")
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-git-dir-writes"
  local REL, WORKFLOW = "scripts/test.sh", ".github/workflows/ci.yml"

  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function git(root, ...)
    local argv = { "git", "-C", root, "-c", "user.name=t", "-c", "user.email=t@example.com", ... }
    local r = vim.system(argv, { text = true }):wait()
    eq(r.code, 0, table.concat({ ... }, " ") .. ": " .. (r.stderr or ""))
    return vim.trim(r.stdout)
  end
  -- two repositories of the same template: the same paths with the same text
  local function repo(name)
    local root = base .. "/" .. name
    put(root .. "/" .. REL, "committed\n")
    put(root .. "/" .. WORKFLOW, "old\n")
    put(root .. "/.testing.lua", "return {}\n")
    git(root, "init", "-q", "-b", "main")
    git(root, "config", "user.name", "t")
    git(root, "config", "user.email", "t@example.com")
    git(root, "config", "commit.gpgsign", "false")
    git(root, "add", "-A")
    git(root, "commit", "-q", "-m", name)
    return root
  end

  local NAMES = {
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_PREFIX",
    "GIT_COMMON_DIR",
    "GIT_NAMESPACE",
  }
  local outer = {}
  for _, name in ipairs(NAMES) do
    outer[name] = vim.uv.os_getenv(name)
    vim.uv.os_unsetenv(name)
  end

  local done, err = pcall(function()
    local mine, other = repo("mine"), repo("other")

    -- `--update --write`: an uncommitted change of `mine` holds the file back, though `other` is clean
    put(mine .. "/" .. REL, "not committed\n")
    vim.uv.os_setenv("GIT_DIR", other .. "/.git")
    vim.uv.os_setenv("GIT_WORK_TREE", other)
    local plan = {
      root = mine,
      errors = {},
      files = {
        {
          rel = REL,
          before = "old",
          after = "new\n",
          changed = true,
          risks = {},
          lost_comments = {},
        },
      },
    }
    local written, errors, kept = update.apply(plan --[[@as table]])
    eq(errors, {}, "no error")
    eq(#written, 0, "nothing written")
    has(
      kept[1] and kept[1].why or "",
      "it has uncommitted changes",
      "held back for the change of `mine`"
    )
    eq(vim.uv.os_getenv("GIT_DIR"), other .. "/.git", "the variable is back")

    -- `--fleet --write`: the commit goes into the repository that was written
    vim.uv.os_unsetenv("GIT_WORK_TREE")
    eq(fleet.hold_reason(mine, vim.system), nil, "the workflow of `mine` is clean")
    local sha, why =
      fleet.write({ dir = mine, name = "mine", want = "generated\n", state = "drift" }, vim.system)
    ok(sha, tostring(why))
    vim.uv.os_unsetenv("GIT_DIR")
    eq(git(mine, "rev-list", "--count", "HEAD"), "2", "the commit is in `mine`")
    eq(git(other, "rev-list", "--count", "HEAD"), "1", "and none in `other`")
  end)
  for _, name in ipairs(NAMES) do
    if outer[name] then
      vim.uv.os_setenv(name, outer[name])
    else
      vim.uv.os_unsetenv(name)
    end
  end
  vim.fn.delete(base, "rf")
  assert(done, err)
end
