-- TESTS/testing/scaffold_update_git_spec.lua -- `testing init --update --write` asks git whether a file has uncommitted
-- changes, in a root nobody was asked to trust: no program the repository names runs for that, and a file that is held
-- back only because its filter was off says so. The programs here leave their name in a file. Starts git.

---@diagnostic disable: need-check-nil

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  if require("testing.platform").is_windows() then
    print("n/a: the programs are shell scripts")
    return
  end
  local update = require("testing.scaffold.update")
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-update-git"
  local root, marks = base .. "/repo", base .. "/marks"
  local REL = "scripts/test.sh"

  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function git(...)
    local argv = { "git", "-c", "user.name=t", "-c", "user.email=t@example.com", ... }
    local r = vim.system(argv, { cwd = root, text = true }):wait()
    eq(r.code, 0, table.concat({ ... }, " ") .. ": " .. (r.stderr or ""))
  end
  local function program(name, body)
    put(base .. "/" .. name, ('#!/bin/sh\necho %s >> "%s"\n%s\n'):format(name, marks, body))
    vim.uv.fs_chmod(base .. "/" .. name, 493)
    return base .. "/" .. name
  end

  ---Write the file of the plan and return why it was held back.
  local function held()
    local plan = {
      root = root,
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
    os.remove(marks)
    local written, errors, kept = update.apply(plan --[[@as table]])
    eq(errors, {}, "no error")
    eq(vim.uv.fs_stat(marks), nil, "no program of the repository ran")
    eq(#written + #kept, 1, "written or held")
    return kept[1] and kept[1].why
  end

  local done, err = pcall(function()
    put(root .. "/" .. REL, "a word\n")
    git("init", "-q", "-b", "main")
    git("config", "filter.words.clean", program("filter", "sed s/word/WORD/"))
    git("config", "core.fsmonitor", program("fsmonitor", "exit 0"))
    put(root .. "/.gitattributes", "*.sh filter=words\n")
    git("add", "-A")
    git("commit", "-q", "--no-gpg-sign", "-m", "one")

    -- the file is as committed, only its time is new: with the filter git sees that
    local later = os.time() + 100
    vim.uv.fs_utime(root .. "/" .. REL, later, later)
    local why = held()
    ok(why, "held back: without the filter the file looks changed")
    has(why, "the filter words", "it names the filter")
    has(why, "can be wrong", "it does not claim a change")
    has(why, "--force", "it says how to go on")

    put(root .. "/.gitattributes", "*.sh -filter\n")
    why = held()
    has(why, "it has uncommitted changes", "no filter: a change is a change")

    put(root .. "/.gitattributes", "")
    git("add", "-A")
    git("commit", "-q", "--no-gpg-sign", "-m", "two")
    vim.uv.fs_utime(root .. "/" .. REL, later + 100, later + 100)
    eq(held(), nil, "no filter, only the time is new: written")
    has(held(), "it has uncommitted changes", "and changed now")
  end)
  vim.fn.delete(base, "rf")
  assert(done, err)
end
