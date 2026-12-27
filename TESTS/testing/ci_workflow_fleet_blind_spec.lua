-- TESTS/testing/ci_workflow_fleet_blind_spec.lua -- `--fleet --write` leaves a repository alone whose workflow git does
-- not list by default (untracked under `status.showUntrackedFiles=no`, or ignored): writing would lose it. Starts git.

---@diagnostic disable: need-check-nil

return function(H)
  local eq, has = H.eq, H.has
  local fleet = require("testing.ci.workflow_fleet")
  local PATH = require("testing.ci.workflow").PATH
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-fleet-blind"

  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  local function reason(name, setup)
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
    put(root .. "/" .. PATH, "name: mine\n")
    return fleet.hold_reason(root, vim.system) or ""
  end

  local done, err = pcall(function()
    local why = reason("no-untracked", function(_, git)
      git("config", "status.showUntrackedFiles", "no")
    end)
    has(why, "uncommitted changes", "an untracked workflow is held")
    why = reason("ignored", function(root)
      put(root .. "/.git/info/exclude", ".github/\n")
    end)
    has(why, "uncommitted changes", "an ignored workflow is held")
  end)
  vim.fn.delete(base, "rf")
  assert(done, err)
end
