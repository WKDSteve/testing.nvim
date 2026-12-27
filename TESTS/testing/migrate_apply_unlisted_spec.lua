-- TESTS/testing/migrate_apply_unlisted_spec.lua -- `migrate apply` replaces and deletes no file git does not list
-- (ignored, although the tree counts as clean; untracked under `status.showUntrackedFiles=no`): its text is in no
-- commit. Nothing of the plan is written then. A `GIT_DIR` that names another repository is not
-- asked in place of the one of the plan. Starts git.

---@diagnostic disable: need-check-nil

return function(H)
  local eq, has = H.eq, H.has
  local migrate = require("testing.migrate")
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-apply-unlisted"
  local REL, mine = "scripts/test.sh", "my own script\n"

  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function slurp(path)
    local f = io.open(path, "rb")
    if not f then
      return nil
    end
    local text = f:read("*a")
    f:close()
    return text
  end

  local function repo(name)
    local root = base .. "/" .. name
    put(root .. "/README", "x\n")
    local function git(...)
      local argv = { "git", "-c", "user.name=t", "-c", "user.email=t@example.com", ... }
      local r = vim.system(argv, { cwd = root, text = true }):wait()
      eq(r.code, 0, table.concat({ ... }, " ") .. ": " .. (r.stderr or ""))
    end
    git("init", "-q", "-b", "main")
    git("add", "-A")
    git("commit", "-q", "--no-gpg-sign", "-m", "one")
    return root, git
  end

  ---`apply` of a plan that creates a file and then changes (or deletes) `scripts/test.sh`, after `setup`.
  local function case(name, action, setup, why)
    local root, git = repo(name)
    setup(root, git)
    put(root .. "/" .. REL, mine)
    local res = migrate.apply({
      root = root,
      ops = {
        { action = "create", path = "new.txt", after = "new\n" },
        {
          action = action,
          path = REL,
          before = mine,
          after = action == "modify" and "new\n" or nil,
        },
      },
    } --[[@as table]], { apply = true })
    eq(slurp(root .. "/" .. REL), mine, name .. ": the file is as it was")
    eq(slurp(root .. "/new.txt"), nil, name .. ": and nothing else was written")
    eq(res.applied, {}, name .. ": nothing applied")
    eq(res.deleted, {}, name .. ": nothing deleted")
    has(table.concat(res.errors, "\n"), REL, name .. ": the file is named")
    has(
      table.concat(res.errors, "\n"),
      why or "no commit has its text",
      name .. ": with the reason"
    )
  end

  local function ignore(root)
    put(root .. "/.git/info/exclude", "scripts/\n")
  end

  local outer = vim.uv.os_getenv("GIT_DIR")
  vim.uv.os_unsetenv("GIT_DIR")
  local done, err = pcall(function()
    case("ignored-modify", "modify", ignore)
    case("ignored-delete", "delete", ignore)
    case("no-untracked", "modify", function(_, git)
      git("config", "status.showUntrackedFiles", "no")
    end, "uncommitted changes")
    -- the other repository holds the text of the edited file: asked about it, the edited tree would look clean
    local other, ogit = repo("other")
    put(other .. "/" .. REL, mine)
    ogit("add", "-A")
    ogit("commit", "-q", "--no-gpg-sign", "-m", "two")
    case("foreign-git-dir", "modify", function(root, git)
      put(root .. "/" .. REL, "committed\n")
      git("add", "-A")
      git("commit", "-q", "--no-gpg-sign", "-m", "two")
      vim.uv.os_setenv("GIT_DIR", other .. "/.git")
    end, "uncommitted changes")
  end)
  if outer then
    vim.uv.os_setenv("GIT_DIR", outer)
  else
    vim.uv.os_unsetenv("GIT_DIR")
  end
  vim.fn.delete(base, "rf")
  assert(done, err)
end
