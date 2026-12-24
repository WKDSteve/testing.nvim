-- TESTS/testing/ci_workflow_previous_spec.lua -- `testing init --workflow=public --check` takes the form of the workflow
-- before the change of the template (testing.ci.workflow_previous), and nothing else that differs.

---@diagnostic disable: need-check-nil

return function(H)
  local ok = H.ok
  local read = require("lib.nvim.fs.read")
  local workflow = require("testing.ci.workflow")
  local previous = require("testing.ci.workflow_previous")

  local root = vim.fs.normalize(vim.fn.tempname()) .. "-ci-workflow-previous"
  local path = root .. "/" .. workflow.PATH
  local function write(file, text)
    vim.fn.mkdir(vim.fs.dirname(file), "p")
    local fd = assert(io.open(file, "wb"))
    fd:write(text)
    fd:close()
  end
  local function check(text)
    write(path, text)
    local out = {}
    local function say(s)
      out[#out + 1] = s
    end
    local code = workflow.run(root, "check", { out = say, err = say })
    return code, table.concat(out, "\n")
  end

  write(
    root .. "/.testing.lua",
    [[return { ci = { profiles = { fast = { "suite" } }, workflow = { name = "p.nvim", layout = "hosted", platform = { "suite" }, land = true } } }]]
  )
  local rendered, problems = workflow.render(root)
  local text = assert(rendered, vim.inspect(problems))

  local function swap(from, old, new)
    local at, to = from:find(old, 1, true)
    ok(at, "the workflow has " .. vim.inspect(old))
    return from:sub(1, at - 1) .. new .. from:sub(to + 1)
  end
  local before = assert(previous.before(text, workflow.ACTIONS.setup_vim))
  -- the lines around the setup step as every repository has them today
  ok(
    before:find(
      previous.SHIM
        .. "      # The tools every leg needs, at the versions of the table in testing.nvim (testing.ci.workflow).\n"
        .. "      - uses: rhysd/action-setup-vim@febef33995d6649302e9d88dda81e071b68f16a7 # v1\n"
        .. "        if: matrix.hosted\n        with:\n          neovim: true\n          version: v"
        .. workflow.TOOLS.nvim
        .. "\n"
        .. previous.SHIM_GONE
        .. "      # The action installs stylua on PATH;",
      1,
      true
    ),
    "the form before has the shim around the old action"
  )
  ok(
    before:find(
      "        if: success() && github.event_name == 'push' && github.ref == 'refs/heads/main'\n",
      1,
      true
    ),
    "the form before saves its cache after a green run only"
  )
  ok(not before:find("id: pipeline", 1, true), "the form before names no pipeline step")

  local code, out = check(before)
  ok(code == 0, "the form before: exit 0, got " .. tostring(code) .. ": " .. out)
  ok(out:find("form before", 1, true), "... and the check says it is old: " .. out)
  code, out = check(text)
  ok(code == 0 and out:find("workflow in sync", 1, true), "today's form is in sync: " .. out)

  for name, other in pairs({
    ["a hand edit of the form before"] = swap(before, "timeout-minutes: 30", "timeout-minutes: 99"),
    ["today's form with the old pin"] = swap(text, workflow.ACTIONS.setup_vim, previous.SETUP_VIM),
    ["the new pin with the shim left in"] = swap(
      before,
      previous.SETUP_VIM,
      workflow.ACTIONS.setup_vim
    ),
    ["the form before with today's save"] = swap(
      before,
      "if: success() &&",
      "if: (success() || (cancelled() && steps.pipeline.outcome == 'cancelled')) &&"
    ),
    ["a changed shim"] = swap(before, "'@echo off',", "'@echo on',"),
    -- 2026-12-11: the shim was not removed again
    ["the form before that one"] = swap(before, previous.SHIM_GONE, ""),
    -- 2026-12-10: no shim at all
    ["a still older form"] = swap(swap(before, previous.SHIM_GONE, ""), previous.SHIM, ""),
  }) do
    code, out = check(other)
    ok(code == 1, name .. ": exit 1, got " .. tostring(code))
    ok(out:find("out of sync", 1, true), name .. ": out of sync")
  end

  -- `--force` writes today's form
  write(path, before)
  local quiet = function() end
  ok(workflow.run(root, "force", { out = quiet, err = quiet }) == 0, "--force: exit 0")
  ok(read(path) == text, "--force: today's form")

  vim.fn.delete(root, "rf")
end
