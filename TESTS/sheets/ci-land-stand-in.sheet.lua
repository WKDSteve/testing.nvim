-- TESTS/sheets/ci-land-stand-in.sheet.lua -- `testing ci land` end to end on this machine, with a GitHub that is not
-- there (`_github_fixture.lua`: the answers of GitHub come from the fixture, in the child itself and not through a
-- `curl` on the PATH, because cmd.exe cuts an address at its `&`; the pushes go to a bare repository beside the project).
-- What a person checked at the real one: a macOS job that gets no runner is no verdict (exit 3, the system named, main
-- stays, the check branch waits for the rerun), and once the rerun is green a second land of the same commit moves main
-- at once, without a new check branch. The log of the stand-ins and the pushes the bare repository got are the proof.
-- Red and green runs of the real hosted CI are `testing.ci-land-also-live`; the rules in between have a spec
-- (`ci_land_spec`, `ci_land_mac_spec`).

return {
  id = "testing.ci-land-stand-in",
  feature = "testing.ci-land",
  title = "testing ci land: no runner is no verdict and names the system; a commit that is green already lands without a new check branch",
  task = "testing.nvim/ci-land-nach-gruen-gewandertes-main-rebasen",
  engine = "rpc",
  sizes = { { rows = 24, cols = 100 } },
  steps = {
    {
      note = "a repository on origin/main with one commit to land; the hosted run of that commit got no runner for macOS",
      lua = [==[
        local G = dofile(vim.fn.getcwd() .. "/TESTS/sheets/_github_fixture.lua")()
        _G.G = G
        _G.MAIN = G.commit("base", {
          [".testing.lua"] = { "return { ci = { workflow = { name = 'proj', land = true } } }" },
          [".github/workflows/ci.yml"] = { "name: CI", "on:", "  push:", '    branches: [main, "ci/**"]' },
          ["README.md"] = { "# proj" },
        })
        G.git({ "push", "-q", "origin", "main" })
        G.git({ "fetch", "-q", "origin" })
        _G.SHA = G.commit("the change", { ["lua/x.lua"] = { "return 1" } })
        _G.CHECK = "ci/proj-" .. _G.SHA:sub(1, 12)
        ---The hosted run of the commit on its check branch; `mac` is what became of its macOS job.
        function _G.hosted(mac, attempt)
          local function job(id, name, conclusion, steps)
            return {
              id = id,
              name = name,
              status = "completed",
              conclusion = conclusion,
              html_url = "https://github.com/owner/proj/actions/runs/47/job/" .. id,
              created_at = "2026-12-01T10:00:00Z",
              started_at = "2026-12-01T10:00:05Z",
              labels = { name },
              runner_name = steps and "hosted" or "",
              steps = steps and { { name = "suite", status = "completed", conclusion = conclusion, number = 1 } } or {},
            }
          end
          local run = {
            id = 47,
            name = "CI",
            path = ".github/workflows/ci.yml",
            status = "completed",
            conclusion = mac,
            event = "push",
            head_sha = _G.SHA,
            head_branch = _G.CHECK,
            run_attempt = attempt,
            created_at = "2026-12-01T10:00:00Z",
            updated_at = ("2026-12-01T1%d:00:00Z"):format(attempt),
            html_url = "https://github.com/owner/proj/actions/runs/47",
          }
          G.answer({
            {
              prog = "curl",
              find = "/actions/runs/47/",
              out = {
                total_count = 3,
                jobs = {
                  job(1, "ubuntu-latest", "success", true),
                  job(2, "windows-latest", "success", true),
                  job(3, "macos-latest", mac, mac == "success"),
                },
              },
            },
            {
              prog = "curl",
              find = "/repos/owner/proj/actions/",
              after = "refs/heads/" .. _G.CHECK,
              out = { total_count = 1, workflow_runs = { run } },
            },
            { prog = "curl", find = "/repos/owner/proj/actions/", out = '{"total_count":0,"workflow_runs":[]}' },
          })
        end
        ---`testing ci land` as a child in the project; what it said and its exit code land in `_G.LAND`.
        function _G.land()
          _G.LAND = nil
          vim.system(G.testing_argv({
            "ci", "land", "--root=" .. G.root, "--state-dir=" .. G.state, "--timeout=1", "--ignore-local",
          }), { cwd = G.root, text = true }, function(r)
            _G.LAND = { code = r.code, out = (r.stdout or "") .. (r.stderr or "") }
          end)
        end
        ---The check of the last land: its exit code, and `text` (plain) in what it said.
        function _G.landed(code, text)
          if _G.LAND.code ~= code or not _G.LAND.out:find(text, 1, true) then
            error(("exit %d, expected %d and %q in: %s"):format(_G.LAND.code, code, text, _G.LAND.out:sub(-900)), 0)
          end
          return true
        end
        ---The pushes of `ref` the remote got.
        function _G.pushed(ref)
          return vim.tbl_filter(function(l)
            return l:find("refs/heads/" .. ref .. " ", 1, true) == 1
          end, G.pushes())
        end
      ]==],
    },
    {
      expect = [[_G.G.is_stand_in("curl") and _G.G.is_stand_in("gh") and _G.G.remote().main == _G.MAIN]],
      note = "curl and gh are the stand-ins; main is on the remote",
    },
    { lua = [[_G.hosted("cancelled", 1) _G.land()]], note = "land; macOS gets no runner" },
    { wait = [[_G.LAND ~= nil]], timeout = 90000, note = "it ends" },
    {
      expect = [[_G.landed(3, "no runner for macos, nothing failed")]],
      note = "exit 3: no verdict, and it names macos",
    },
    {
      expect = [[_G.LAND.out:find("land: red", 1, true) == nil]],
      note = "it does not call it red",
    },
    {
      expect = [[_G.G.remote().main == _G.MAIN and _G.G.remote()[_G.CHECK] == _G.SHA]],
      note = "main did not move, the check branch waits for the rerun",
    },
    { expect = [[#_G.pushed(_G.CHECK) == 1]], note = "one push of the check branch" },
    {
      expect = [[#_G.G.calls("curl") > 0]],
      note = "the answer came from the stand-in, and no address went through a program",
    },
    {
      lua = [[_G.hosted("success", 2) _G.land()]],
      note = "the rerun is green; land the same commit again",
    },
    { wait = [[_G.LAND ~= nil]], timeout = 90000, note = "it ends" },
    { expect = [[_G.landed(0, "land: ")]], note = "exit 0" },
    { expect = [[_G.G.remote().main == _G.SHA]], note = "main is on the commit" },
    {
      expect = [[(function()
        -- a deletion pushes only zeros; the next land sweeps the branch when this one leaves it
        local made = vim.tbl_filter(function(l)
          return l:match(" 0+$") == nil
        end, _G.pushed(_G.CHECK))
        return #made == 1 or error(vim.inspect(_G.G.pushes()), 0)
      end)()]],
      note = "the check branch was pushed once, by the first land: no new one for the green commit",
    },
  },
}
