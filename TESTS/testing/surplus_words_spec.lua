-- TESTS/testing/surplus_words_spec.lua -- a word a command does not know refuses it, and nothing is removed or changed:
-- every `:Testing` route of `usrcmds.NO_SURPLUS` through the composer's own dispatch, and the forms of the command line
-- that dropped words (`ci hook remove`, `ci trust`, `budget`, `--cache-clear`). The command line forms that refused
-- them already are pinned too. No action is real: the routes call stubs, `ci trust` calls a stub, the hook is a file in
-- a repository made here, and the trust store and runner folder named are temp ones.
-- It starts git (a fixture repository in the temp directory).
-- @cache-allow spawn

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields, duplicate-set-field

return function(H)
  local function eq(actual, expected, msg)
    return H.ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local ok, has = H.ok, H.has

  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-surplus"
  vim.fn.mkdir(tmp .. "/project/TESTS", "p")
  local project = tmp .. "/project"

  -- ------------------------------------------------------------------ the editor routes

  local usrcmds = require("testing.bindings.usrcmds")
  local tree = require("lib.nvim.bindings.usercmd.composer.tree")
  local parse = require("lib.nvim.bindings.usercmd.composer.parse")
  ok(usrcmds.register(), "the argument types are registered")

  local calls, errors = {}, {}
  local restore = {}
  local function stub(tbl, key, value)
    local old = rawget(tbl, key)
    restore[#restore + 1] = function()
      tbl[key] = old
    end
    tbl[key] = value or function()
      calls[#calls + 1] = key
      return true
    end
  end

  local ran, problem = pcall(function()
    for _, name in ipairs({
      "start_child",
      "ci_run",
      "ci_repos",
      "ci_capture",
      "hook_install",
      "export_run",
      "migrate",
      "sheet_step",
      "watch",
    }) do
      stub(usrcmds, name)
    end
    stub(usrcmds, "report_init", function() end)
    stub(require("testing.bindings.act"), "run")
    stub(require("testing.bindings.release"), "run")
    stub(require("testing.bindings.release"), "assistant")
    stub(require("testing.scaffold"), "init", function()
      calls[#calls + 1] = "init"
      return { created = {}, replaced = {}, skipped = {}, errors = {} }
    end)
    local notify = require("testing.notify")
    local quiet = function() end
    stub(notify, "get", function()
      return {
        info = quiet,
        warn = quiet,
        debug = quiet,
        error = function(msg)
          errors[#errors + 1] = msg
        end,
      }
    end)

    -- built after the stubs: `run = M.migrate` takes the function there is at this moment
    local routes = usrcmds.routes()
    local root = tree.build(routes)
    local function command(line)
      calls, errors = {}, {}
      local fargs = vim.split(line, " ", { trimempty = true })
      local function say(msg)
        errors[#errors + 1] = msg
      end
      parse.dispatch(
        "Testing",
        { routes = routes },
        root,
        { fargs = fargs, args = line, range = 0, bang = false },
        { error = say, info = function() end }
      )
    end

    ---A command of each route that is complete as it stands; one word more must refuse it.
    local cases = {
      ["act"] = { "act" },
      ["assistant"] = { "assistant" },
      ["budget"] = { "budget " .. project },
      ["cache clear"] = { "cache clear " .. project },
      ["ci"] = { "ci fast" },
      ["ci hook install"] = { "ci hook install" },
      ["ci hook remove"] = { "ci hook remove" },
      ["ci repos"] = { "ci repos" },
      ["export"] = { "export " .. project },
      ["init"] = { "init " .. project },
      ["migrate"] = { "migrate dry-run " .. project },
      ["release"] = { "release owner/name abcdef1" },
      ["sheet step"] = { "sheet step some-sheet" },
      ["watch"] = { "watch" },
      ["watch stop"] = { "watch stop" },
    }
    local names = vim.tbl_keys(cases)
    table.sort(names)
    local declared = vim.tbl_keys(usrcmds.NO_SURPLUS or {})
    table.sort(declared)
    eq(declared, names, "every route that refuses surplus words has a case here")

    for _, name in ipairs(names) do
      local line = cases[name][1]
      command(line)
      eq(#calls, 1, ":Testing " .. line .. " runs")
      eq(errors, {}, ":Testing " .. line .. " says no error")
      command(line .. " surplus")
      eq(calls, {}, ":Testing " .. line .. " surplus does nothing")
      has(errors[1], "unexpected argument surplus", ":Testing " .. line .. " surplus says why")
    end
    -- the reported case, and the spellings the composer hands over as words too
    for _, line in ipairs({
      "ci hook remove more words",
      "ci hook remove -x",
      "ci hook remove -- --all",
      "ci hok remove",
    }) do
      command(line)
      eq(calls, {}, ":Testing " .. line .. " does nothing")
      has(errors[1], "unexpected argument", ":Testing " .. line .. " says why")
    end
  end)
  for i = #restore, 1, -1 do
    restore[i]()
  end
  pcall(vim.api.nvim_del_user_command, "Testing")
  assert(ran, problem)

  -- ------------------------------------------------------------------ the command line

  local function sink()
    local o = { out = {}, err = {} }
    o.sv = {
      out = function(s)
        o.out[#o.out + 1] = s
      end,
      err = function(s)
        o.err[#o.err + 1] = s
      end,
      env = {},
    }
    return o
  end
  local ci = require("testing.ci")
  local cli = require("testing.cli")

  -- `ci hook`: a repository of this spec, without this machine's git configuration (a global `core.hooksPath`)
  local empty_config = tmp .. "/gitconfig"
  vim.fn.writefile({}, empty_config)
  local saved_git_env = { vim.env.GIT_CONFIG_GLOBAL, vim.env.GIT_CONFIG_NOSYSTEM }
  vim.env.GIT_CONFIG_GLOBAL = empty_config
  vim.env.GIT_CONFIG_NOSYSTEM = "1"
  local repo = tmp .. "/repo"
  vim.fn.mkdir(repo, "p")
  local git = vim.system({ "git", "init", "-q", repo }, { text = true }):wait(60000)
  eq(git.code, 0, "git init")
  local hook_path = repo .. "/.git/hooks/pre-push"
  local hook_mark = require("testing.ci.hook").MARK
  local function hook_command(words)
    vim.fn.mkdir(repo .. "/.git/hooks", "p")
    vim.fn.writefile({ "#!/bin/sh", hook_mark, "exit 0" }, hook_path)
    local o = sink()
    local argv = vim.list_extend({ "ci", "hook" }, words)
    argv[#argv + 1] = "--root=" .. repo
    return cli.main(argv, o.sv), table.concat(o.err, "\n")
  end
  for _, words in ipairs({
    -- these were accepted and dropped
    { "remove", "--run=fast" },
    { "remove", "--verify=full" },
    { "remove", "--auto-trust" },
    { "remove", "--snapshot" },
    { "remove", "--no-snapshot" },
    -- and these were refused already
    { "remove", "surplus" },
    { "remove", "surplus", "words" },
    { "remove", "--frobnicate" },
    { "remove", "--all", "--repos-root=" .. tmp },
    { "surplus", "remove" },
  }) do
    local label = "ci hook " .. table.concat(words, " ")
    local code, err = hook_command(words)
    eq(code, 2, label .. ": usage error")
    ok(vim.uv.fs_stat(hook_path) ~= nil, label .. ": the hook is still there\n" .. err)
  end
  eq((hook_command({ "remove" })), 0, "ci hook remove")
  eq(vim.uv.fs_stat(hook_path), nil, "ci hook remove: the hook is gone")
  vim.env.GIT_CONFIG_GLOBAL, vim.env.GIT_CONFIG_NOSYSTEM = saved_git_env[1], saved_git_env[2]

  -- `ci trust`: what reaches the list is stubbed out
  local rg = require("testing.ci.runner_guard")
  local real_trust_main = rg.trust_main
  local reached
  rg.trust_main = function(argv)
    reached = argv
    return 0
  end
  local trusted, trust_problem = pcall(function()
    local runners = "--runners=" .. tmp .. "/runners"
    local sha, other = "abcdef1", "abcdef2"
    for _, words in ipairs({
      { "a/b", "c/d" },
      { sha, other },
      { "--list", "a/b" },
      { "--list", sha },
      { "--pushed", "a/b" },
      { "--mode=off", sha },
      { "--list", "--revoke" },
      { "--show", "--revoke", "a/b" },
      { "--mode=off", "--revoke", "a/b" },
      { "--pushed", "--revoke" },
      { "--revoke", "a/b", "--note=why" },
      { "--mode=off", "a/b", "--note=why" },
      -- no repository and no commit id: the runner folder alone (or a note) would release the default branch tip of
      -- whatever repository the current folder names, which the bare `ci trust` refuses
      {},
      { "--note=why" },
    }) do
      local label = "ci trust " .. table.concat(words, " ")
      reached = nil
      local o = sink()
      local argv = vim.list_extend({ "trust" }, words)
      argv[#argv + 1] = runners
      local code = ci.main(argv, o.sv)
      eq(reached, nil, label .. ": nothing done")
      eq(code, 2, label .. ": usage error")
      has(table.concat(o.err, "\n"), "nothing done", label .. ": says so")
    end
    -- what `parse_trust` refuses itself stays its own matter
    for _, words in ipairs({
      { "a/b", "surplus" },
      { "a/b", "--frobnicate" },
      { "a/b", sha, other },
    }) do
      ok(rg.parse_trust(words) == nil, "ci trust " .. table.concat(words, " ") .. ": refused")
    end
    for _, words in ipairs({
      { "a/b" },
      { "a/b", sha },
      { sha, "a/b" },
      { "a/b", sha, "--note=why" },
      { "a/b", sha, "--show" },
      { "--list" },
      { "--revoke", "a/b", sha },
      { "--pushed" },
      { "--mode=off", "a/b" },
      { "--mode=solo", "--all" },
      { "--list", runners },
      { "--revoke", runners },
      { "--mode=off", runners },
      { "--pushed", runners },
      -- records nothing
      { "--show", runners },
      { "a/b", runners },
      { sha, runners },
    }) do
      reached = nil
      ci.main(vim.list_extend({ "trust" }, words), sink().sv)
      eq(reached, words, "ci trust " .. table.concat(words, " ") .. ": goes through")
    end
  end)
  rg.trust_main = real_trust_main
  assert(trusted, trust_problem)

  -- `budget` and `--cache-clear` read no paths
  local args_mod = require("testing.args")
  for _, argv in ipairs({
    { "budget", project, "surplus", "--update" },
    { "budget", project, "surplus" },
    { project, "surplus", "--cache-clear" },
  }) do
    local parsed, why = args_mod.parse(argv)
    local label = table.concat(argv, " ")
    eq(parsed, nil, label .. ": refused")
    has(why, "nothing done", label .. ": says so")
  end
  ok(args_mod.parse({ "budget", project, "--update" }), "budget <root> --update")
  ok(args_mod.parse({ project, "--cache-clear" }), "<root> --cache-clear")

  -- the other forms that remove or change something refused surplus words already; kept that way. The runner folder
  -- and the trust store named are temp ones, so even a form that went through would touch nothing of this machine
  local runners = "--runners=" .. tmp .. "/runners"
  for _, argv in ipairs({
    { "ci", "runner-guard", "install", "surplus", runners },
    { "ci", "runner-guard", "remove", "surplus", runners },
    { "ci", "runner-guard", "solo-ignore", "add", "someone", "surplus", runners },
    { "ci", "runner-guard", "solo-ignore", "remove", "someone", "surplus", runners },
  }) do
    local o = sink()
    local label = table.concat(argv, " ", 1, #argv - 1)
    eq(ci.main(vim.list_slice(argv, 2), o.sv), 2, label .. ": usage error")
    has(table.concat(o.err, "\n"), "unexpected argument surplus", label .. ": says why")
  end
  local trust = require("testing.trust")
  local store = tmp .. "/trust.json"
  for _, argv in ipairs({
    { "add", project, "surplus" },
    { "revoke", project, "surplus" },
  }) do
    local o = sink()
    eq(trust.main(argv, o.sv, { store = store }), 2, "trust " .. argv[1] .. " <root> surplus")
  end
  eq(vim.uv.fs_stat(store), nil, "trust: no store was written")

  vim.fn.delete(tmp, "rf")
end
