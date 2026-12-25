-- TESTS/sheets/migrate-parallel.sheet.lua -- `:Testing migrate` (dry run) asks GitHub for the branch of every dependency
-- in the background and all at once: the command comes back while a stand-in for `git` still works on every question,
-- the editor takes typing meanwhile, and the plan comes when the answers are in. Nothing is written. The stand-in
-- (`fakes`) answers "no such branch" after four seconds, so the plan pins the dependencies to main: its answer was read.
return {
  id = "testing.migrate-parallel",
  feature = "testing.migrate",
  title = ":Testing migrate asks for all dependencies at once and the editor stays usable meanwhile",
  task = "testing.nvim/testblatt-bindings-checkliste",
  engine = "rpc",
  sizes = { { rows = 30, cols = 120 } },
  fakes = { git = { exit_code = 2, sleep_ms = 4000 } },
  steps = {
    {
      note = "a repository with an old runner whose code needs three plugins that lie beside it",
      lua = [==[
        local base = vim.fs.normalize(vim.fn.tempname()) .. "-migrate-sheet"
        local function write(rel, lines)
          vim.fn.mkdir(vim.fs.dirname(base .. "/" .. rel), "p")
          vim.fn.writefile(lines, base .. "/" .. rel)
        end
        for _, name in ipairs({ "one", "two", "three" }) do
          write(name .. ".nvim/lua/" .. name .. "/init.lua", { "return {}" })
        end
        write("demo.nvim/lua/demo/init.lua", {
          'local one, two, three = require("one"), require("two"), require("three")',
          "return { one, two, three }",
        })
        write("demo.nvim/TESTS/demo_spec.lua", { "return function(H)", "  H.ok(require('demo') ~= nil, 'loads')", "end" })
        write("demo.nvim/TESTS/run.lua", { "-- the old runner", "dofile('TESTS/demo_spec.lua')" })
        write("demo.nvim/.github/workflows/ci.yml", {
          "name: CI",
          "on: [push]",
          "jobs:",
          "  test:",
          "    runs-on: ubuntu-latest",
          "    steps:",
          "      - uses: actions/checkout@v4",
          "      - run: nvim -l TESTS/run.lua",
        })
        _G.base, _G.root = base, base .. "/demo.nvim"
        ---Every file of the repository with its content.
        function _G.tree()
          local out = {}
          for name, kind in vim.fs.dir(_G.root, { depth = 10 }) do
            if kind == "file" then
              out[name] = vim.fn.readfile(_G.root .. "/" .. name)
            end
          end
          return out
        end
        _G.before = _G.tree()
        _G.notes = {}
        vim.notify = function(msg)
          table.insert(_G.notes, tostring(msg))
        end
        ---The repositories the stand-in was asked for so far.
        function _G.asked()
          local out = {}
          for _, call in ipairs(require("testing.fake_programs").read(vim.env.TESTING_FAKES, "git")) do
            if call.argv[1] == "ls-remote" then
              out[#out + 1] = call.argv[4]:match("[^/]*$")
            end
          end
          table.sort(out)
          return table.concat(out, " ")
        end
        function _G.planned()
          return table.concat(_G.notes, "\n"):find("operation(s) planned (dry run, nothing written", 1, true) ~= nil
        end
        vim.cmd.cd(vim.fn.fnameescape(_G.root))
        vim.cmd.enew()
        _G.start_win = vim.api.nvim_get_current_win()
      ]==],
    },
    {
      lua = [[local t0 = vim.uv.hrtime()
        vim.cmd("Testing migrate dry-run " .. vim.fn.fnameescape(_G.root) .. " --fleet-root=" .. vim.fn.fnameescape(_G.base))
        _G.took_ms = (vim.uv.hrtime() - t0) / 1e6]],
      timeout = 30000,
      note = ":Testing migrate dry-run",
    },
    {
      wait = [[_G.asked() == "one.nvim testing.nvim three.nvim two.nvim" and not _G.planned()]],
      timeout = 3500,
      note = "all four questions (testing.nvim itself too) are out before the first one is answered",
    },
    { keys = "ityped while git works<Esc>", note = "type into the buffer" },
    {
      expect = [[vim.api.nvim_get_current_line() == "typed while git works" and not _G.planned()]],
      note = "the text is there, the plan is not yet: the editor did not wait",
    },
    {
      expect = [[_G.took_ms < 4000]],
      note = "the command itself came back before one answer could be there",
    },
    { wait = [[_G.planned()]], timeout = 30000, note = "the plan comes" },
    {
      expect = [[(function()
        for _, b in ipairs(vim.api.nvim_list_bufs()) do
          local text = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
          if text:find("dependency one.nvim has no ci-verified branch: pinned to main", 1, true) then
            return true
          end
        end
        return false
      end)()]],
      note = "it has read the answers",
    },
    {
      expect = [[_G.asked() == "one.nvim testing.nvim three.nvim two.nvim"]],
      note = "each was asked once",
    },
    {
      expect = [[vim.deep_equal(_G.tree(), _G.before)]],
      note = "a dry run: no file was written or changed",
    },
  },
}
