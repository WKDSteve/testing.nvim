-- TESTS/testing/ci_workflow_linked_spec.lua -- `ci.workflow.linked_tmp` (testing.ci.workflow): the nightly run of the
-- suite with `--linked-tmp` is a file of its own that a repository switches on. Off is the default, `ci.yml` is the same
-- byte for byte with and without it, in every layout, and `testing init` writes, checks and names the second file.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local read = require("lib.nvim.fs.read")
  local workflow = require("testing.ci.workflow")
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-ci-linked"
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function project(name, wf)
    local root = tmp .. "/" .. name
    write(
      root .. "/.testing.lua",
      ("return { deps = { 'lib.nvim' }, ci = { default = 'full', profiles = { full = { 'suite', 'conformance' } }, workflow = %s } }\n"):format(
        wf
      )
    )
    return root
  end
  local function run(root, mode)
    local out, err = {}, {}
    local code = workflow.run(root, mode, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
    }, {
      system = function()
        return {
          wait = function()
            return { code = 1 }
          end,
        }
      end,
    })
    return code, table.concat(out, "\n"), table.concat(err, "\n")
  end

  for _, layout in ipairs({ "public", "private", "hosted" }) do
    local body = ([[{ name = "x.nvim", layout = %q, env = { X_KEY = "1" },
      packages = { { name = "ripgrep", why = "the scan" } },
      setup = { { run = { "bash", "scripts/prepare.sh" }, why = "the grammars" } } %%s }]]):format(
      layout
    )
    local off, problems, none = workflow.render(project(layout .. "-off", body:format("")))
    eq(problems, {}, layout .. ": no problem")
    eq(none, nil, layout .. ": no nightly file unless the repository asks for it")
    local on, _, linked =
      workflow.render(project(layout .. "-on", body:format(", linked_tmp = true")))
    ok(on == off, layout .. ": ci.yml is the same byte for byte with the switch")
    ok(not on:find("linked", 1, true), layout .. ": and knows nothing of it")
    has(linked, "run: scripts/test.sh --linked-tmp --no-cache --github", layout .. ": the run")
    has(linked, "  schedule:\n    - cron: ", layout .. ": at night")
    for _, never in ipairs({
      "\n  push:",
      "pull_request",
      "self-hosted",
      "TESTING_CACHE_HOME",
      "@@",
    }) do
      ok(
        not linked:gsub("Generated.-\nname:", "name:"):find(never, 1, true),
        ("%s: the nightly file has no %s"):format(layout, vim.trim(never))
      )
    end
    for _, same in ipairs({
      "repository: WKDSteve/lib.nvim",
      "path: .deps/testing.nvim",
      "sudo apt-get install -y ripgrep",
      "bash scripts/prepare.sh",
      'X_KEY: "1"',
      "XDG_RUNTIME_DIR: ${{ runner.temp }}",
      "permissions:\n  contents: read",
    }) do
      has(linked, same, layout .. ": the same preparation as the pipeline")
    end
    eq(
      linked:sub(1, #workflow.LINKED_MARK),
      workflow.LINKED_MARK,
      layout .. ": the mark of the file"
    )
  end

  -- the values
  local cfg, problems = workflow.validate({ name = "x.nvim", linked_tmp = "yes" })
  eq(cfg, nil, "a value that is no switch")
  has(table.concat(problems, "\n"), "ci.workflow.linked_tmp: true or false", "is named")
  eq(workflow.validate({ name = "x.nvim" }).linked_tmp, false, "off is the default")

  -- the files
  local ON = '{ name = "x.nvim", linked_tmp = true }'
  local root = project("files", ON)
  local code, out = run(root, "check")
  eq(code, 1, "--check: both are missing")
  has(out, "workflow missing: .github/workflows/linked-tmp.yml", "the nightly one is named")
  code, out = run(root, "create")
  eq(code, 0, "written: " .. out)
  has(out, "created: .github/workflows/linked-tmp.yml", "the nightly one as well")
  eq(run(root, "check"), 0, "--check: in sync")
  local path = root .. "/" .. workflow.LINKED_PATH
  write(path, (read(path):gsub("47 3", "0 0")))
  code, out = run(root, "check")
  eq(code, 1, "--check: a hand edit of the nightly file")
  has(out, "workflow out of sync: .github/workflows/linked-tmp.yml", "is named")
  eq(run(root, "force"), 0, "--force")
  eq(run(root, "check"), 0, "puts it back")

  project("files", '{ name = "x.nvim" }')
  code, out = run(root, "check")
  eq(code, 1, "the switch is taken back and the file still runs every night: --check is red")
  has(out, "left over: .github/workflows/linked-tmp.yml", "and names it")
  ok(run(root, "force") == 0 and read(path) ~= nil, "nothing deletes it")
  write(path, "name: my own\n")
  code, out = run(root, "check")
  eq(
    { code, out },
    { 0, "workflow in sync: .github/workflows/ci.yml" },
    "a file of the user's is not ours"
  )

  -- a file somebody wrote by hand, with the switch on: kept in every mode, a difference for --check
  project("files", ON)
  for _, own in ipairs({ "name: my own\n", "# Nightly run of my own\nname: my own\n" }) do
    write(path, own)
    for _, mode in ipairs({ "create", "force", "check" }) do
      code, out = run(root, mode)
      eq(code, mode == "check" and 1 or 0, mode .. ": the exit code")
      has(out, "workflow kept: .github/workflows/linked-tmp.yml was not generated", mode)
      eq(read(path), own, mode .. ": the file is as it was")
    end
  end

  vim.fn.delete(tmp, "rf")
end
