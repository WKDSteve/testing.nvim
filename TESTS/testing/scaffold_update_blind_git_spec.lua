-- TESTS/testing/scaffold_update_blind_git_spec.lua -- `testing init --update --write` holds back a file git would not
-- list by default: untracked under `status.showUntrackedFiles=no`, or ignored. Its text is in no commit. Starts git.

---@diagnostic disable: need-check-nil

return function(H)
  local eq, has = H.eq, H.has
  local update = require("testing.scaffold.update")
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-update-blind"
  local REL = "scripts/test.sh"

  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  ---A repository whose `scripts/test.sh` git does not have, after `setup`; then `apply` on it.
  local function case(name, setup)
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
    setup(root, git)
    put(root .. "/" .. REL, "my own script\n")
    local written, errors, held = update.apply({
      root = root,
      errors = {},
      files = {
        {
          rel = REL,
          before = "my own script\n",
          after = "new\n",
          changed = true,
          risks = {},
          lost_comments = {},
        },
      },
    } --[[@as table]])
    eq(errors, {}, name .. ": no error")
    eq(written, {}, name .. ": nothing written")
    local f = assert(io.open(root .. "/" .. REL, "rb"))
    eq(f:read("*a"), "my own script\n", name .. ": the file is as it was")
    f:close()
    return held[1] and held[1].why or ""
  end

  local done, err = pcall(function()
    local why = case("no-untracked", function(_, git)
      git("config", "status.showUntrackedFiles", "no")
    end)
    has(why, "uncommitted changes", "untracked is a change, whatever the configuration lists")

    why = case("ignored", function(root)
      put(root .. "/.git/info/exclude", "scripts/\n")
    end)
    has(why, "git ignores it", "an ignored file is in no commit either")
    has(why, "--force", "and how to write it anyway")
  end)
  vim.fn.delete(base, "rf")
  assert(done, err)
end
