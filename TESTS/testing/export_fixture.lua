-- TESTS/testing/export_fixture.lua -- the synthetic fleet behind the contract `testing-export/1`: three mini
-- repositories (green, red with a flaky and a stale file, without any result), a vault that is left out, their
-- state files, and the fakes the documents need to be byte-stable (clock, engine, key, head, git and GitHub of the
-- CI adapter). Never a real repository: everything below one temporary base directory.
--
-- Used by the export_*_spec files and by TESTS/golden/regenerate_export.lua.

---@diagnostic disable: duplicate-set-field, need-check-nil, param-type-mismatch

local M = {}

---The golden files of the export form (an export folder, byte for byte).
M.GOLDEN_DIR = vim.fs.normalize(
  vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))) .. "/golden/testing-export-1"
)

---The golden `hello` (`testing call hello`): beside the export folder, which must hold exactly the files of an export.
M.HELLO_GOLDEN = vim.fs.normalize(
  vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)))
    .. "/golden/testing-export-1-hello/hello.json"
)

---The golden `findings` (`testing call finding --params`, of the repository beta): beside it too.
M.FINDINGS_GOLDEN = vim.fs.normalize(
  vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)))
    .. "/golden/testing-export-1-findings/findings.json"
)

---The golden `cases` (`testing call cases`, of the repository beta with `M.CASE_CHANGES`): beside it too.
M.CASES_GOLDEN = vim.fs.normalize(
  vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)))
    .. "/golden/testing-export-1-cases/cases.json"
)

---The files of `TESTS/cases` the golden `cases` names: one of each state, one below a folder.
M.CASE_CHANGES = {
  { file = "flows/checkout.case.json", state = "new" },
  { file = "old.case.json", state = "deleted" },
  { file = "sign-in.case.json", state = "modified" },
}

---The last results of the cases the golden `cases` names (`testing sheets run`, `testing.sheet.results.cases`): one
---of each status, one below a folder.
M.CASE_RESULTS = {
  {
    file = "flows/checkout.case.json",
    id = "checkout",
    status = "fail",
    ts = "2026-10-31T11:58:00Z",
    message = "80x24 step 2: expected the total on screen",
    duration_ms = 1840,
  },
  {
    file = "search.case.json",
    id = "search",
    status = "skip",
    ts = "2026-10-31T11:57:00Z",
    message = "no chromium",
    duration_ms = 3,
  },
  {
    file = "sign-in.case.json",
    id = "sign-in",
    status = "pass",
    ts = "2026-10-31T11:59:00Z",
    duration_ms = 920,
  },
}

---The feature catalog the golden `cases` names, in its own order.
M.CASE_FEATURES = {
  { id = "sign-in", title = "Signs in with a known user" },
  { id = "checkout", title = "Pays what is in the basket" },
}

M.NOW_ISO = "2026-10-31T12:00:00Z"
M.ENGINE = { version = "0.1.0-dev", git = "fixture", nvim = "0.0.0" }
M.TS = 1793448000 -- 2026-10-31T12:00:00Z
M.MTIME = 1793440000 -- the mtime of every spec file of the fixture

local json = require("lib.nvim.json.canonical")

---@param path string
---@param text string
function M.write(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

---@param path string
---@return string|nil
function M.read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local t = f:read("*a")
  f:close()
  return t
end

---A spec file with a fixed mtime, and its `files` entry of last.json.
---@param dir string
---@param rel string
---@param run string
---@return table
local function spec_file(dir, rel, run)
  local path = dir .. "/" .. rel
  M.write(path, "return function(H) end\n")
  assert(vim.uv.fs_utime(path, M.MTIME, M.MTIME))
  local st = require("testing.state").stat(dir, rel)
  return { mtime_ns = st.mtime_ns, size = st.size, run = run, ts = M.TS }
end

---The text of an `areas.json` (schema 1) that gives each repository (by directory name) a class; an area per repository,
---named like it, with `repo` set.
---@param classes table<string, string>
---@return string
function M.areas(classes)
  local areas = {}
  for repo, class in pairs(classes) do
    areas[repo] = { class = class, repo = repo }
  end
  return json.encode({ schema = 1, areas = areas })
end

---Build the fleet below `base`.
---@param base string
---@return { metrics: string, areas: string, root: string, state: string, alpha: string, beta: string, gamma: string, vault: string, home_file: string }
function M.build(base)
  local root = base .. "/fleet"
  local state = base .. "/state"
  local home = vim.fs.normalize(vim.uv.os_homedir())
  local function repo(name, workflows)
    local dir = root .. "/" .. name
    M.write(dir .. "/.testing.lua", "return { plugin = 'proj', minit = false }\n")
    if workflows then
      M.write(dir .. "/.github/workflows/ci.yml", "name: CI\n")
    end
    return dir
  end
  local alpha = repo("alpha.nvim", true)
  local beta = repo("beta.nvim", true)
  local gamma = repo("gamma.nvim", false)
  local vault = repo("notes-vault", true)
  local sdir = function(dir)
    return require("testing.history").dir(dir, { state_dir = state })
  end

  -- beta: its log: a whole run that was red and one that was green at the same commit (a flaky case), a selection
  M.write(sdir(beta) .. "/runlog.jsonl", table.concat({
    json.encode({
      v = 1,
      ts = M.TS - 7200,
      run = "2026-10-31T10:00:00Z-b001",
      kind = "run",
      scope = "full",
      verdict = "red",
      ms = 2000,
      sha = string.rep("2", 40),
      dirty = false,
      red = { "TESTS/x_spec.lua::x::reads a file" },
      slowest = {
        { id = "TESTS/x_spec.lua::x::reads a file", ms = 1200 },
        { id = "TESTS/x_spec.lua::x::writes a file", ms = 300 },
      },
      skips = { ["no tmux here"] = 2, other = 1 },
    }),
    json.encode({
      v = 1,
      ts = M.TS - 3600,
      run = "2026-10-31T11:00:00Z-b002",
      kind = "run",
      scope = "full",
      verdict = "green",
      ms = 1000,
      sha = string.rep("2", 40),
      dirty = false,
      red = {},
    }),
    json.encode({
      v = 1,
      ts = M.TS - 1800,
      run = "2026-10-31T11:30:00Z-bbbb",
      kind = "run",
      scope = "partial",
      verdict = "red",
      ms = 500,
      red = { "TESTS/x_spec.lua::x::reads a file" },
    }),
  }, "\n") .. "\n")

  -- alpha: green, the last green run is this run (its commit is known); the record of b_spec is one of an older engine
  local run_a = "2026-10-31T11:00:00Z-aaaa"
  local proven = spec_file(alpha, "TESTS/a_spec.lua", run_a)
  proven.started, proven.ok, proven.cases = M.TS - 3700, true, 2
  M.write(
    sdir(alpha) .. "/last.json",
    json.encode({
      v = 1,
      run = run_a,
      ts = M.TS - 3600,
      partial = false,
      files = {
        ["TESTS/a_spec.lua"] = proven,
        ["TESTS/b_spec.lua"] = spec_file(alpha, "TESTS/b_spec.lua", run_a),
      },
      cases = {
        {
          id = "TESTS/a_spec.lua::one",
          file = "TESTS/a_spec.lua",
          line = 3,
          status = "pass",
          duration_ms = 1.5,
          name = "one",
        },
        {
          id = "TESTS/a_spec.lua::two",
          file = "TESTS/a_spec.lua",
          line = 7,
          status = "pass",
          duration_ms = 2,
          name = "two",
        },
        {
          id = "TESTS/b_spec.lua",
          file = "TESTS/b_spec.lua",
          status = "pass",
          duration_ms = 10,
        },
      },
    })
  )
  M.write(
    sdir(alpha) .. "/last_green.json",
    json.encode({
      v = 1,
      ts = M.TS - 3600,
      run = run_a,
      sha = "a1b2c3d",
      dirty = json.object({}),
    })
  )
  M.write(
    sdir(alpha) .. "/ci.json",
    json.encode({
      schema = "testing-ci/1",
      repo = "alpha.nvim",
      commit = string.rep("a", 40),
      tree = string.rep("b", 40),
      dirty = false,
      profile = "full",
      partial = false,
      verdict = "green",
      first_red = vim.NIL,
      time = "2026-10-31T10:00:00Z",
      steps = {},
    })
  )

  -- alpha: what `ci commit` kept (`ci-commit/`) and the proofs of its trees (`ci-proofs/`). The youngest by the time
  -- the file was written wins (set here, so the choice is the same on every run): a quick check brought back from
  -- WSL2 is younger than a full clean one; a red record of a tree (`.red.json`) is younger still but no proof
  local function kept(path, doc, mtime)
    M.write(path, json.encode(doc))
    vim.uv.fs_utime(path, mtime, mtime)
  end
  local alpha_sha, alpha_base = string.rep("a", 40), string.rep("9", 40)
  kept(sdir(alpha) .. "/ci-commit/" .. alpha_base .. "-000000000001.json", {
    sha = alpha_base,
    verdict = "regression",
    profile = "full",
    head = { os = "windows", time = "2026-10-30T09:00:00Z" },
  }, M.TS - 90000)
  kept(sdir(alpha) .. "/ci-commit/" .. alpha_sha .. "-000000000002.json", {
    sha = alpha_sha,
    base = alpha_base,
    verdict = "clean",
    quick = true,
    profile = "full",
    from_wsl = true,
    head = { os = "linux", time = "2026-10-31T09:50:00Z" },
  }, M.TS - 4000)
  kept(sdir(alpha) .. "/ci-commit/" .. alpha_sha .. "-000000000003.json", {
    sha = alpha_sha,
    verdict = "error",
  }, M.TS - 100)
  kept(sdir(alpha) .. "/ci-proofs/" .. string.rep("b", 20) .. "-full.json", {
    schema = "testing-ci/1",
    commit = alpha_sha,
    tree = string.rep("b", 40),
    profile = "full",
    os = "windows",
    snapshot = true,
    partial = false,
    verdict = "green",
    time = "2026-10-31T09:55:00Z",
  }, M.TS - 3700)
  kept(sdir(alpha) .. "/ci-proofs/" .. string.rep("e", 20) .. "-full.red.json", {
    schema = "testing-ci/1",
    tree = string.rep("e", 40),
    profile = "full",
    verdict = "red",
    time = "2026-10-31T10:30:00Z",
  }, M.TS - 200)

  -- beta: red; the messages name the repository and a file below the home directory; a flaky pass; one file of
  -- the result is gone (stale)
  local run_b = "2026-10-31T11:30:00Z-bbbb"
  local home_file = home .. "/secret-notes/beta.txt"
  M.write(
    sdir(beta) .. "/last.json",
    json.encode({
      v = 1,
      run = run_b,
      ts = M.TS - 1800,
      partial = false,
      files = {
        ["TESTS/x_spec.lua"] = spec_file(beta, "TESTS/x_spec.lua", run_b),
        ["TESTS/gone_spec.lua"] = { mtime_ns = "1", size = 1, run = run_b, ts = M.TS },
      },
      cases = {
        {
          id = "TESTS/x_spec.lua::parser::reads a file",
          file = "TESTS/x_spec.lua",
          line = 12,
          status = "fail",
          duration_ms = 4,
          describe = { "parser" },
          name = "reads a file",
          message = beta .. "/lua/beta/parser.lua:40: cannot open " .. home_file,
          expected = "line one\nline two",
          actual = "line one\nline 2",
          fails = {
            { line = 14, msg = "expected 'b' got 'c' in " .. beta .. "/lua/beta/parser.lua" },
          },
        },
        {
          id = "TESTS/x_spec.lua::parser::times out",
          file = "TESTS/x_spec.lua",
          line = 30,
          status = "timeout",
          duration_ms = 5000,
          describe = { "parser" },
          name = "times out",
          message = "the case ran longer than 5000 ms",
        },
        {
          id = "TESTS/x_spec.lua::parser::flaky",
          file = "TESTS/x_spec.lua",
          line = 50,
          status = "pass",
          duration_ms = 3,
          flaky = true,
          describe = { "parser" },
          name = "flaky",
        },
        {
          id = "TESTS/gone_spec.lua",
          file = "TESTS/gone_spec.lua",
          status = "skip",
          duration_ms = 0,
          message = "skipped",
        },
      },
    })
  )
  M.write(
    sdir(beta) .. "/ci.json",
    json.encode({
      schema = "testing-ci/1",
      repo = "beta.nvim",
      commit = string.rep("c", 40),
      tree = string.rep("d", 40),
      dirty = true,
      profile = "fast",
      partial = true,
      verdict = "red",
      first_red = "suite",
      time = "2026-10-31T11:40:00Z",
      steps = {},
    })
  )
  -- the vault has a state too: it must not show up anywhere
  M.write(sdir(vault) .. "/ci.json", json.encode({ schema = "testing-ci/1", verdict = "red" }))
  -- the data classes of the fixture's "device" (never the real areas.json): every repository may leave
  local areas = base .. "/config/areas.json"
  M.write(
    areas,
    M.areas({ ["alpha.nvim"] = "public", ["beta.nvim"] = "internal", ["gamma.nvim"] = "internal" })
  )
  -- the metrics of the heavy runs (testing.metrics), never the user's file: beta has runs, gamma one, alpha none,
  -- and elsewhere.nvim (no repository of the export) one that the fleet must not count
  local metrics = base .. "/metrics/metrics.jsonl"
  M.write(metrics, table.concat({
    json.encode({
      v = 1,
      ts = "2026-10-29T09:00:00Z",
      kind = "ci-commit",
      repo = "beta.nvim",
      host = "fixture-host",
      os = "linux",
      duration_s = 600,
      verdict = "clean",
      note = "backfilled: a measurement",
    }),
    json.encode({
      v = 1,
      ts = "2026-10-31T10:00:00Z",
      kind = "suite",
      repo = "beta.nvim",
      host = "fixture-host",
      os = "linux",
      duration_ms = 90000,
      wait_ms = 30000,
      verdict = "green",
      files = { selected = 40, cached = 30, ran = 10 },
    }),
    json.encode({
      v = 1,
      ts = "2026-10-31T10:30:00Z",
      kind = "suite-partial",
      repo = "beta.nvim",
      host = "fixture-host",
      os = "linux",
      duration_ms = 30000,
      verdict = "green-partial",
      files = { selected = 10, cached = 10, ran = 0 },
    }),
    json.encode({
      v = 1,
      ts = "2026-10-30T08:00:00Z",
      kind = "suite",
      repo = "gamma.nvim",
      host = "fixture-host",
      os = "linux",
      duration_ms = 120000,
      verdict = "green",
      files = { selected = 20, cached = 5, ran = 15 },
    }),
    json.encode({
      v = 1,
      ts = "2026-10-30T09:00:00Z",
      kind = "suite",
      repo = "elsewhere.nvim",
      host = "fixture-host",
      os = "linux",
      duration_ms = 999000,
      verdict = "green",
    }),
    json.encode({
      v = 1,
      ts = "2026-10-31T11:00:00Z",
      kind = "land",
      repo = "beta.nvim",
      host = "fixture-host",
      os = "linux",
      duration_ms = 300000,
      verdict = "landed",
    }),
    -- a kind and a verdict this version does not know: counted, never named
    json.encode({
      v = 1,
      ts = "2026-10-31T11:10:00Z",
      kind = "C:/Users/someone/odd",
      repo = "beta.nvim",
      host = "fixture-host",
      os = "linux",
      duration_ms = 1000,
      verdict = "Not A Word",
    }),
    -- another repository, and the vault: never in a document of beta
    json.encode({
      v = 1,
      ts = "2026-10-31T11:20:00Z",
      kind = "suite",
      repo = "notes-vault",
      host = "fixture-host",
      os = "linux",
      duration_ms = 5000,
      verdict = "green",
    }),
    "not json",
  }, "\n") .. "\n")
  return {
    metrics = metrics,
    areas = areas,
    root = root,
    state = state,
    alpha = alpha,
    beta = beta,
    gamma = gamma,
    vault = vault,
    home_file = home_file,
  }
end

---How many findings beta has: two red cases, a flaky one, a red pipeline. An export folder with beta holds a file for
---each, and `links.json`.
M.BETA_FINDINGS = 4

---Whether a file of an export folder keeps its contract: a finding `testing-finding/1`, any other `testing-export/1`.
---@param path string Relative to the folder.
---@param doc string|table
---@return boolean ok
---@return string[] problems
function M.validate(path, doc)
  local export = require("testing.export")
  if not require("testing.export.findings").fp_of(path) then
    return export.validate(doc)
  end
  local schema = require("testing.export.schema")
  local rules =
    schema.load(export.PLUGIN_ROOT .. "/schemas/testing-finding/1/testing-finding.schema.json")
  return schema.validate(
    rules,
    vim.json.decode(type(doc) == "string" and doc or export.encode(doc))
  )
end

---The finding of beta the fixture's vault knows: its red case "reads a file".
---@return string fp
function M.known_fp()
  return require("testing.finding").fingerprint(
    "case",
    "beta.nvim",
    "TESTS/x_spec.lua::parser::reads a file"
  )
end

---The fixture's task vault (`tasks call find`), never a real one: the red case of beta has a task in an area that is
---released, a finished one, and one in an area nobody released.
---@param refs string[]
---@return table
function M.find_tasks(refs)
  local matches = {}
  for _, ref in ipairs(refs) do
    if ref == "testing-finding:" .. M.known_fp() then
      local function task(id, status, location)
        matches[#matches + 1] = {
          ref = ref,
          id = id,
          area = id:match("^[^/]+"),
          status = status,
          location = location,
          kind = "task",
          title = "a title that never leaves",
        }
      end
      task("beta.nvim/the-parser-opens-the-file", "doing", "open")
      task("beta.nvim/an-older-one", "done", "done")
      task("customer-area/secret-slug", "open", "open")
    end
  end
  return { kind = "tasks.find", matches = matches }
end

---The GitHub answers of the CI adapter (`testing.ci.remote`), by API path.
local R = "/repos/fixture-owner/"
local function run_(id, status, conclusion)
  return {
    id = id,
    name = "CI",
    status = status,
    conclusion = conclusion,
    html_url = "https://github.com/fixture-owner/x/actions/runs/" .. id,
    created_at = "2026-10-31T11:00:00Z",
    updated_at = "2026-10-31T11:10:00Z",
    event = "push",
    run_attempt = 1,
    head_sha = string.rep("e", 40),
  }
end
local function job_(id, name, conclusion)
  return {
    id = id,
    name = name,
    status = "completed",
    conclusion = conclusion,
    html_url = "https://github.com/fixture-owner/x/actions/runs/1/job/" .. id,
    labels = {},
    created_at = "2026-10-31T11:00:00Z",
    started_at = "2026-10-31T11:01:00Z",
    completed_at = "2026-10-31T11:05:00Z",
  }
end
M.API = {
  [R .. "alpha.nvim/actions/runs"] = { workflow_runs = { run_(11, "completed", "success") } },
  [R .. "alpha.nvim/actions/runs/11/jobs"] = {
    jobs = {
      job_(111, "test (ubuntu-latest)", "success"),
      job_(112, "test (windows-latest)", "success"),
      job_(113, "test (macos-latest)", "success"),
    },
  },
  [R .. "beta.nvim/actions/runs"] = { workflow_runs = { run_(22, "completed", "failure") } },
  [R .. "beta.nvim/actions/runs/22/jobs"] = {
    jobs = {
      job_(221, "test (ubuntu-latest)", "success"),
      job_(222, "test (windows-latest)", "failure"),
    },
  },
}

---The fakes: a fixed clock and engine, a key that does not depend on where the fixture lives, a fixed head per
---repository, and the git and GitHub of the CI adapter. Returns the function that puts everything back.
---@param opts? { remote_fail?: string, no_clock?: boolean }
---@return fun() restore
function M.install(opts)
  opts = opts or {}
  local export = require("testing.export")
  local remote = require("testing.ci.remote")
  local saved = {
    clock = export.clock,
    engine_info = export.engine_info,
    key = export.deps.key,
    head = export.deps.head,
    pushes = export.deps.pushes,
    remote_deps = remote.deps,
  }
  if not opts.no_clock then
    export.clock = function()
      return M.NOW_ISO
    end
  end
  export.engine_info = function()
    return vim.deepcopy(M.ENGINE)
  end
  export.deps.key = function(dir)
    local name = vim.fs.basename(dir)
    return name .. "-" .. vim.fn.sha256("fixture:" .. name):sub(1, 12)
  end
  local HEADS = {
    ["alpha.nvim"] = { sha = string.rep("1", 40), branch = "main", dirty = false },
    ["beta.nvim"] = { sha = string.rep("2", 40), branch = "feature/x", dirty = true },
  }
  export.deps.head = function(dir)
    return vim.deepcopy(HEADS[vim.fs.basename(dir)])
  end
  -- beta was pushed twice: once before its first run (not counted), once after
  local PUSHES = { ["beta.nvim"] = { M.TS - 5 * 86400, M.TS - 600 } }
  export.deps.pushes = function(dir)
    return vim.deepcopy(PUSHES[vim.fs.basename(dir)] or {})
  end
  local function git(dir, args)
    local name = vim.fs.basename(dir)
    local res
    if args[1] == "remote" then
      if name == "gamma.nvim" then
        res = { code = 2, stdout = "", stderr = "no such remote" }
      else
        res = { code = 0, stdout = "https://github.com/fixture-owner/" .. name .. ".git\n" }
      end
    else
      res = { code = 0, stdout = string.rep("e", 40) .. "\nfixture commit\n" }
    end
    return {
      wait = function()
        return res
      end,
    }
  end
  local function transport(url, copts, done)
    if opts.remote_fail then
      return done(false, opts.remote_fail)
    end
    local path = url:gsub("^https://api%.github%.com", "")
    local body = M.API[path]
    if not body then
      return done(
        true,
        { status = 404, status_text = "Not Found", headers = {}, body = '{"message":"Not Found"}' }
      )
    end
    done(true, {
      status = 200,
      status_text = "OK",
      headers = { etag = '"' .. vim.fn.sha256(path):sub(1, 8) .. '"' },
      body = vim.json.encode(body),
    })
  end
  remote.deps = {
    git = git,
    transport = transport,
    now = function()
      return M.TS
    end,
    token = function()
      return "fixture-token", "env:" .. remote.TOKEN_ENV
    end,
  }
  return function()
    export.clock = saved.clock
    export.engine_info = saved.engine_info
    export.deps.key = saved.key
    export.deps.head = saved.head
    export.deps.pushes = saved.pushes
    remote.deps = saved.remote_deps
  end
end

---The export options of the fixture fleet.
---@param fx table What `build` returned.
---@param extra? table
---@return Testing.Export.Opts
function M.opts(fx, extra)
  return vim.tbl_extend("force", {
    find_tasks = M.find_tasks,
    repos_roots = { fx.root },
    state_dir = fx.state,
    metrics_file = fx.metrics,
    remote = true,
    classes = { path = fx.areas },
  }, extra or {})
end

---A fresh base directory.
---@param tag string
---@return string
function M.base(tag)
  local dir = vim.fs.normalize(vim.fn.tempname()) .. "-" .. tag
  vim.fn.mkdir(dir, "p")
  return dir
end

return M
