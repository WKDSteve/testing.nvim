-- TESTS/testing/export_git_dir_spec.lua -- an export and `testing call cases` answer for the repository they are given,
-- also with a `GIT_DIR` in the environment that names another one (no `GIT_PREFIX`, so lib.nvim keeps it). Starts git.

---@diagnostic disable: need-check-nil

return function(H)
  local eq, has = H.eq, H.has
  local export = require("testing.export")
  local call = require("testing.export.call")
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-export-git-dir"

  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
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
    local head = {}
    for _, name in ipairs({ "mine", "other" }) do
      local root = base .. "/" .. name
      put(root .. "/README", name .. "\n")
      local function git(...)
        local argv = { "git", "-c", "user.name=t", "-c", "user.email=t@example.com", ... }
        local r = vim.system(argv, { cwd = root, text = true }):wait()
        eq(r.code, 0, table.concat({ ... }, " ") .. ": " .. (r.stderr or ""))
        return vim.trim(r.stdout)
      end
      git("init", "-q", "-b", "main")
      git("add", "-A")
      git("commit", "-q", "--no-gpg-sign", "-m", name)
      head[name] = git("rev-parse", "HEAD")
    end
    local mine = base .. "/mine"
    -- a case of its own that is in no commit: `cases` must name it
    put(mine .. "/TESTS/cases/new.case.json", "{}\n")
    put(base .. "/areas.json", '{"schema":1,"areas":{"mine":{"class":"public","repo":"mine"}}}')
    local opts = {
      state_dir = base .. "/state",
      metrics_file = false,
      classes = { path = base .. "/areas.json" },
    }
    local clean = assert(export.repo(mine, opts))
    eq(clean.repo.head.sha, head.mine, "without GIT_DIR")

    local set = base .. "/other/.git"
    vim.uv.os_setenv("GIT_DIR", set)
    local doc = assert(export.repo(mine, opts))
    eq(doc.repo.head.sha, head.mine, "export: the head of the repository that was named")
    eq(doc.repo.key, clean.repo.key, "export: and its key")
    eq(vim.uv.os_getenv("GIT_DIR"), set, "the variable is back after the export")

    local out, said = {}, {}
    local code = call.main({ "cases", mine }, {
      state_dir = base .. "/state",
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        said[#said + 1] = s
      end,
    })
    eq(code, 0, table.concat(said, "\n"))
    has(
      table.concat(out),
      "new.case.json",
      "call cases: the changes of the repository that was named"
    )
    has(table.concat(out), clean.repo.key, "call cases: under its key")
    eq(vim.uv.os_getenv("GIT_DIR"), set, "the variable is back after the call")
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
