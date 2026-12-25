-- TESTS/testing/ci_commit_wsl_tools_spec.lua -- which commits of `ci commit --wsl` ask WSL2 for tools, and for which:
-- only what starts something there (not documentation only, an empty commit or a kept verdict), and by the pipeline the
-- commit carries, not that of the checkout. A real repository in the temp directory, WSL2 replaced by a recorder.

return function(H)
  local eq = H.eq
  local commit = require("testing.ci.commit")
  local wsl = require("testing.ci.wsl")
  local trust = require("testing.trust")
  local prev = trust.arm(nil)

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-wsl-tools"
  local root, state = base .. "/repo", base .. "/state"
  vim.fn.mkdir(root .. "/lua", "p")
  local function git(args)
    local res = vim.system(vim.list_extend({ "git", "-C", root }, args), { text = true }):wait()
    return vim.trim(res.stdout or "")
  end
  ---@param files table<string, string|false> false: removed
  local function commit_files(files)
    for rel, text in pairs(files) do
      if text then
        local f = assert(io.open(root .. "/" .. rel, "wb"))
        f:write(text)
        f:close()
      else
        os.remove(root .. "/" .. rel)
      end
    end
    git({ "add", "-A" })
    git({ "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "c" })
    return git({ "rev-parse", "HEAD" })
  end
  local own = [[return { ci = { default = "full", profiles = { full = { "a" } }, steps = {
    a = { run = { "%s", "x" } } } } }
]]
  git({ "init", "-q", "-b", "main" })
  local first = commit_files({ [".testing.lua"] = "return {}\n" })
  local docs = commit_files({ ["README.md"] = "text\n" })
  local empty = commit_files({})
  local cargo = commit_files({ [".testing.lua"] = own:format("cargo") })
  local cmake = commit_files({ [".testing.lua"] = own:format("cmake") })

  local function starts(shas, over)
    local args = { state_dir = state, suite_args = {} }
    return commit.starts_in_wsl(root, shas, vim.tbl_extend("force", args, over or {}))
  end
  eq(
    starts({ first, docs, empty, cargo }),
    { first, cargo },
    "documentation and nothing start nothing"
  )
  eq(starts({ docs }, { include_docs = true }), { docs }, "... unless --include-docs")
  eq(starts({ docs }, { base = first .. "^" }), { docs }, "a base that is none: the run says so")

  commit.keep_wsl_results(root, state, {
    { sha = cargo, base = empty, verdict = "clean", quick = false, suite_args = {} },
  })
  eq(starts({ cargo, cmake }), { cmake }, "a kept verdict starts nothing")
  for name, over in pairs({
    force = { force = true },
    quick = { quick = true },
    profile = { profile = "full" },
    base = { base = first },
    args = { suite_args = { "--cached" } },
  }) do
    eq(starts({ cargo }, over), { cargo }, "... of another kind of check it does: " .. name)
  end

  eq(commit.wsl_tools(root, nil, { cargo }), { "cargo", "git", "nvim" }, "the tools of the commit")
  eq(commit.wsl_tools(root, nil, { cargo, cmake }), { "cargo", "cmake", "git", "nvim" }, "of both")
  eq(commit.wsl_tools(root, nil), { "cmake", "git", "nvim" }, "without a commit: the checkout")

  -- `--wsl` itself
  local saved = { run = wsl.run, run_bash = wsl.run_bash, missing = commit.wsl_missing }
  local reached, asked = 0, nil
  local function fake()
    reached = reached + 1
    return nil, "fake WSL2"
  end
  rawset(wsl, "run", fake)
  rawset(wsl, "run_bash", fake)
  rawset(commit, "wsl_missing", function(tools)
    asked = tools
    return { "cargo" }
  end)
  local quiet = { out = function() end, err = function() end }
  commit.main({ docs, "--wsl", "--root=" .. root, "--state-dir=" .. state }, quiet)
  eq({ reached, asked }, { 1, nil }, "a commit of documentation goes on to its verdict")
  local code = commit.main({ docs, cargo, "--wsl", "--force", "--root=" .. root }, quiet)
  eq({ code, reached }, { 3, 1 }, "one that starts something ends it")
  eq(asked, { "cargo", "git", "nvim" }, "... asked by its own pipeline")
  rawset(wsl, "run", saved.run)
  rawset(wsl, "run_bash", saved.run_bash)
  rawset(commit, "wsl_missing", saved.missing)

  -- a derived pipeline: from the files of the commit, not from those on the disk
  local derived = commit_files({
    [".testing.lua"] = 'return { ci = { skip = { "suite" } } }\n',
    ["lua/x.lua"] = "return 1\n",
    ["stylua.toml"] = "",
  })
  commit_files({ ["stylua.toml"] = false, [".testing.lua"] = false })
  eq(commit.wsl_tools(root, nil, { derived }), { "git", "nvim", "stylua" }, "derived at the commit")
  eq(commit.wsl_tools(root, nil, { "HEAD" }), { "git", "nvim" }, "... and without the file")

  trust.arm(prev)
  vim.fn.delete(base, "rf")
end
