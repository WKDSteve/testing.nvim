-- TESTS/testing/git_safe_spec.lua -- the git calls that look at a repository without asking for the workspace trust
-- (`testing.git_safe`) start no program its configuration names: a throwaway repository names one for everything git
-- would run while it reads, and each of them only leaves its name in a file. The answers are those of plain git. Once
-- with the switches of lib.nvim, once with the fixed ones for a lib.nvim that has none. Starts git.

---@diagnostic disable: need-check-nil

return function(H)
  local ok, eq = H.ok, H.eq
  if require("testing.platform").is_windows() then
    print("n/a: the programs are shell scripts")
    return
  end

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-git-safe"
  local root, marks = base .. "/repo", base .. "/marks"
  vim.fn.mkdir(root .. "/lua", "p")
  vim.fn.mkdir(base .. "/hooks", "p")

  ---@param path string
  ---@param text string
  local function put(path, text)
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  ---@param args string[]
  ---@param stdin? string
  ---@return string
  local function git(args, stdin)
    local argv =
      vim.list_extend({ "git", "-c", "user.name=t", "-c", "user.email=t@example.com" }, args)
    local r = vim.system(argv, { cwd = root, text = true, stdin = stdin }):wait()
    eq(r.code, 0, table.concat(args, " ") .. ": " .. (r.stderr or ""))
    return vim.trim(r.stdout or "")
  end

  ---The programs that ran since the last call.
  ---@return string[]
  local function ran()
    local f = io.open(marks, "rb")
    local text = f and f:read("*a") or ""
    if f then
      f:close()
    end
    os.remove(marks)
    local seen = {}
    for name in text:gmatch("[^\n]+") do
      seen[name] = true
    end
    local out = vim.tbl_keys(seen)
    table.sort(out)
    return out
  end

  ---Without the switches, `ls-files` and `diff` look at the files again (and run the filter).
  local function touch()
    local t = os.time() + math.random(100, 100000)
    for _, name in ipairs({ "x", "y" }) do
      vim.uv.fs_utime(root .. "/lua/" .. name .. ".lua", t, t)
    end
  end

  git({ "init", "-q", "-b", "main" })
  put(root .. "/.gitattributes", "*.lua filter=spec diff=spec\n")
  put(root .. "/lua/x.lua", "local M = {}\nfunction M.gone() end\nreturn M\n")
  put(root .. "/lua/y.lua", "return {}\n")
  git({ "add", "-A" })
  git({ "commit", "-q", "--no-gpg-sign", "-m", "one" })
  local first = git({ "rev-parse", "HEAD" })
  put(root .. "/lua/x.lua", "local M = {}\nreturn M\n")
  git({ "add", "-A" })
  -- a commit with a signature nobody can check
  local signed = git(
    { "hash-object", "-t", "commit", "-w", "--stdin" },
    table.concat({
      "tree " .. git({ "write-tree" }),
      "parent " .. first,
      "author A <a@example.com> 1700000000 +0000",
      "committer A <a@example.com> 1700000000 +0000",
      "gpgsig -----BEGIN PGP SIGNATURE-----",
      " ",
      " none",
      " -----END PGP SIGNATURE-----",
      "",
      "two",
      "",
    }, "\n")
  )
  git({ "update-ref", "refs/heads/main", signed })
  git({ "update-ref", "refs/remotes/origin/main", first })
  git({
    "update-ref",
    "-m",
    "update by push",
    "--create-reflog",
    "refs/remotes/origin/main",
    signed,
  })
  put(root .. "/new.lua", "return 1\n")

  local settings = {
    ["core.fsmonitor"] = "fsmonitor",
    ["filter.spec.clean"] = "filter",
    ["diff.external"] = "external",
    ["diff.spec.textconv"] = "textconv",
    ["diff.spec.command"] = "command",
    ["gpg.program"] = "gpg",
    ["core.pager"] = "pager",
    ["core.sshCommand"] = "ssh",
  }
  local function program(path, name)
    put(
      path,
      ('#!/bin/sh\necho %s >> "%s"\n%s'):format(name, marks, name == "filter" and "cat\n" or "")
    )
    vim.uv.fs_chmod(path, 493)
  end
  for key, name in pairs(settings) do
    program(base .. "/" .. name, name)
    git({ "config", key, base .. "/" .. name })
  end
  program(base .. "/hooks/post-index-change", "hook")
  git({ "config", "core.hooksPath", base .. "/hooks" })
  git({ "config", "log.showSignature", "true" })

  local safe = require("testing.git_safe")
  local callers = require("testing.callers")
  local inventory = require("testing.inventory")
  local stats = require("testing.stats")
  local trust = require("testing.trust")
  local lint = require("testing.lint")
  local usrcmds = require("testing.bindings.usrcmds")

  local calls = {
    {
      "trust",
      function()
        return trust.io.git(root, { "ls-files", "-z", "--others", "--exclude-standard" })
      end,
    },
    {
      "inventory",
      function()
        return inventory.io.git(
          root,
          { "ls-files", "-z", "--cached", "--others", "--exclude-standard" }
        )
      end,
    },
    {
      "callers: the sources",
      function()
        return callers.sources({ root })
      end,
    },
    {
      "callers: what went away",
      function()
        return callers.removed(root, "HEAD~1")
      end,
    },
    {
      "stats: the pushes",
      function()
        -- git is asked where the reflog cannot be read from the file: a linked worktree, for one
        local real = vim.uv.fs_stat
        vim.uv.fs_stat = function(path, ...)
          if path == root .. "/.git/reftable" then
            return { type = "directory" }
          end
          return real(path, ...)
        end
        local done, list = pcall(stats.push_entries, root)
        vim.uv.fs_stat = real
        assert(done, list)
        return list
      end,
    },
    {
      "lint --changed",
      function()
        return (lint.scope_files(root, { scope = "changed" }))
      end,
    },
    {
      "the completion of commits",
      function()
        usrcmds.recent_reset()
        usrcmds.recent_commits(root)
        vim.wait(10000, function()
          return #usrcmds.recent_commits(root) > 1
        end, 20)
        return usrcmds.recent_commits(root)
      end,
    },
  }

  local plain = function(args)
    return vim.list_extend({ "git" }, args)
  end
  local argv, lib = safe.argv, package.loaded["lib.nvim.git.safe"]
  local preload = package.preload["lib.nvim.git.safe"]

  local done, err = pcall(function()
    ran()
    -- plain git: every call but none starts something, or this spec proves nothing
    local answers = {}
    safe.argv = plain
    for _, c in ipairs(calls) do
      touch()
      answers[c[1]] = c[2]()
      ok(#ran() > 0, c[1] .. ": plain git starts a program of the repository")
    end
    safe.argv = argv
    ok(#answers["callers: what went away"] == 1, "the function that went away is found")
    eq(#answers["stats: the pushes"], 1, "the push is found")

    for _, c in ipairs(calls) do
      git({
        "-c",
        "core.fsmonitor=false",
        "-c",
        "filter.spec.clean=",
        "update-index",
        "-q",
        "--refresh",
      })
      ran()
      eq(c[2](), answers[c[1]], c[1] .. ": the answer of plain git")
      eq(ran(), {}, c[1] .. ": no program of the repository ran")
      -- a file whose time changed is compared without the filter, so it may be listed
      if c[1] ~= "lint --changed" then
        touch()
        eq(c[2](), answers[c[1]], c[1] .. ": the same with files whose time changed")
        eq(ran(), {}, c[1] .. ": and nothing ran")
      end
    end

    -- a lib.nvim without the list: the fixed switches (a filter is not among them)
    package.loaded["lib.nvim.git.safe"] = nil
    package.preload["lib.nvim.git.safe"] = function()
      error("no such module")
    end
    for _, c in ipairs(calls) do
      eq(c[2](), answers[c[1]], "older lib.nvim, " .. c[1] .. ": the answer of plain git")
      eq(
        vim.tbl_filter(function(name)
          return name ~= "filter"
        end, ran()),
        {},
        "older lib.nvim, " .. c[1] .. ": no program but the filter"
      )
    end
    local rev = safe.args({ "-C", root, "rev-parse", "--git-path", "hooks" })
    eq(
      vim.tbl_contains(rev, "core.hooksPath=/dev/null"),
      false,
      "rev-parse may be asked for the hooks"
    )
  end)
  safe.argv = argv
  package.loaded["lib.nvim.git.safe"], package.preload["lib.nvim.git.safe"] = lib, preload
  usrcmds.recent_reset()
  vim.fn.delete(base, "rf")
  assert(done, err)
end
