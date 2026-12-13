-- TESTS/testing/ci_trust_origin_slow_spec.lua -- `testing ci trust --pushed` in a pre-push hook on a machine at 100 % CPU:
-- a `git remote get-url origin` that runs out of its first wait is asked once more with a longer one, and when git
-- still does not answer the hook says so instead of "no origin to name a repository". The same for `gh` in
-- `ci trust`/`ci release`: a call that runs out of its first wait is started once more with a longer one, and a
-- commit that is not found names why and where it was looked for (GitHub, never the local clone). Driven with a stubbed
-- `vim.system` (a timeout is what `SystemObj:wait` reports: code 124 after SIGTERM); nothing is released or written.

---@diagnostic disable: duplicate-set-field

-- @cache-allow spawn
-- (`vim.system` is replaced by a stub: no process starts)
return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local guard = require("testing.ci.runner_guard")
  local TIMEOUT = { code = 124, signal = 15, stdout = "", stderr = "" }
  local URL =
    { code = 0, signal = 0, stdout = "https://github.com/WKDSteve/docmap.nvim.git\n", stderr = "" }

  ---@param answers table[] The answer of the n-th start of git.
  local function stub(answers)
    local real = vim.system
    local waits = {}
    vim.system = function()
      local n = #waits + 1
      return {
        wait = function(_, ms)
          waits[#waits + 1] = ms
          return answers[n] or TIMEOUT
        end,
      }
    end
    return waits, function()
      vim.system = real
    end
  end

  -- ---- the first wait runs out, the longer one answers --------------------------------------------------------
  do
    local waits, restore = stub({ TIMEOUT, URL })
    local repo, why = guard.repo_of_cwd(nil, "/wt")
    restore()
    eq(repo, "WKDSteve/docmap.nvim", "the origin is found on the second, longer wait")
    eq(why, nil, "and there is nothing to explain")
    ok(#waits == 2 and waits[2] > waits[1], "the second wait is longer: " .. vim.inspect(waits))
  end

  -- ---- an answer at once: one start only --------------------------------------------------------------------
  do
    local waits, restore = stub({ URL })
    local repo = guard.repo_of_cwd(nil, "/wt")
    restore()
    eq(repo, "WKDSteve/docmap.nvim", "an answer at once")
    eq(#waits, 1, "starts git once")
  end

  -- ---- no origin at all is still "no origin", without a second start ----------------------------------------
  do
    local waits, restore =
      stub({ { code = 2, signal = 0, stdout = "", stderr = "error: No such remote" } })
    local repo, why = guard.repo_of_cwd(nil, "/wt")
    restore()
    ok(repo == nil and why == nil, "a missing origin is no timeout")
    eq(#waits, 1, "and is not asked twice")
  end

  -- ---- git never answers: the hook says so ------------------------------------------------------------------
  do
    local _, restore = stub({})
    local errs = {}
    local code = guard.trust_pushed("", {
      out = function() end,
      err = function(s)
        errs[#errs + 1] = s
      end,
      cwd = "/wt",
    })
    restore()
    eq(code, 0, "the hook never fails the push")
    local text = table.concat(errs, "\n")
    ok(text:find("did not answer in time", 1, true) ~= nil, "it says git did not answer: " .. text)
    ok(not text:find("no origin to name", 1, true), "and not that there is no origin")
  end

  -- ---- gh: the first wait runs out, the longer one answers ---------------------------------------------------
  local SHA = ("a"):rep(40)
  do
    local waits, restore =
      stub({ TIMEOUT, { code = 0, signal = 0, stdout = SHA .. "\n", stderr = "" } })
    local out, err = guard.call_gh(nil, { "api", "repos/o/r/commits/" .. SHA, "--jq", ".sha" })
    restore()
    eq(out, SHA .. "\n", "gh: the commit comes on the second, longer wait")
    eq(err, nil, "gh: ... without a problem")
    ok(#waits == 2 and waits[2] > waits[1], "gh: the second wait is longer: " .. vim.inspect(waits))
  end

  -- ---- gh: a refusal with a message is not asked again ------------------------------------------------------
  do
    local waits, restore =
      stub({ { code = 1, signal = 0, stdout = "", stderr = "HTTP 404: Not Found" } })
    local out, err = guard.call_gh(nil, { "api", "x" })
    restore()
    ok(out == nil and err == "HTTP 404: Not Found", "gh: a refusal keeps its message")
    eq(#waits, 1, "gh: ... and is asked once")
  end

  -- ---- gh never answers: `ci trust` says so, where it looked, and records nothing ---------------------------
  do
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    local waits, restore = stub({})
    local errs = {}
    local code = guard.trust_main({ "o/r", SHA }, {
      out = function() end,
      err = function(s)
        errs[#errs + 1] = s
      end,
    }, { root = root, now = 1 })
    restore()
    local text = table.concat(errs, "\n")
    eq(code, 3, "trust: a commit GitHub did not confirm fails")
    eq(#waits, 2, "trust: gh was started twice (first wait, longer wait)")
    ok(
      text:find("has no commit " .. SHA .. " at GitHub", 1, true) ~= nil,
      "trust: names GitHub: " .. text
    )
    ok(
      text:find("timed out after 30 s and again after 90 s", 1, true) ~= nil,
      "trust: names the timeout: " .. text
    )
    ok(text:find("nothing recorded", 1, true) ~= nil, "trust: says nothing was recorded: " .. text)
    ok(
      vim.uv.fs_stat(guard.store_path(root)) == nil,
      "trust: the list of reviewed commits is not written"
    )
  end

  -- ---- the local clone plays no part: with an answering gh no process starts (no git, no diverged main) ------
  do
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    local waits, restore = stub({})
    local code = guard.trust_main({ "o/r", SHA }, { out = function() end, err = function() end }, {
      root = root,
      now = 1,
      gh = function(args)
        if args[2] == "repos/o/r/commits/" .. SHA then
          return SHA .. "\n"
        end
        return nil, "unexpected " .. tostring(args[2])
      end,
    })
    restore()
    eq(code, 0, "trust: GitHub knows the commit, it is recorded")
    eq(#waits, 0, "trust: ... without starting git or anything else in a local checkout")
    eq(
      guard.read(guard.store_path(root))["o/r"].shas[1].sha,
      SHA,
      "trust: ... and it is on the list"
    )
  end
end
