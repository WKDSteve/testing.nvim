-- TESTS/sheets/export-unreadable.sheet.lua -- `:Testing export` over two released repositories, one of which has a
-- `.git` that git refuses to read (what WSL shows as "dubious ownership"; here a config git cannot parse): the export
-- goes on with the other one, warns with the name of the broken one, and writes no file and no entry for it. The areas
-- file is a throwaway one (`TASKS_DESKTOP_CONFIG_DIR`), never the one of the device; GitHub is not asked.
return {
  id = "testing.export-unreadable",
  feature = "testing.export",
  title = ":Testing export warns about a repository git cannot read and writes nothing for it",
  task = "testing.nvim/testblatt-bindings-checkliste",
  engine = "rpc",
  sizes = { { rows = 30, cols = 120 } },
  steps = {
    {
      note = "two repositories, alpha and broken, both released by a throwaway areas.json",
      timeout = 30000,
      lua = [==[
        local base = vim.fs.normalize(vim.fn.tempname()) .. "-export-unreadable"
        local areas = {}
        for _, name in ipairs({ "alpha", "broken" }) do
          local root = base .. "/repos/" .. name
          vim.fn.mkdir(root, "p")
          vim.fn.writefile({ "return {}" }, root .. "/.testing.lua")
          for _, args in ipairs({ { "init", "-q", "-b", "main" }, { "add", ".testing.lua" }, { "commit", "-q", "-m", name } }) do
            local argv = vim.list_extend({ "git", "-c", "user.name=sheet", "-c", "user.email=sheet@example.invalid",
              "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false", "-C", root }, args)
            local res = vim.system(argv, { text = true }):wait(20000)
            assert(res.code == 0, table.concat(argv, " ") .. ": " .. tostring(res.stderr))
          end
          areas[name] = { class = "internal", repo = name }
        end
        vim.fn.mkdir(base .. "/config", "p")
        vim.fn.writefile({ vim.json.encode({ schema = 1, areas = areas }) }, base .. "/config/areas.json")
        vim.env.TASKS_DESKTOP_CONFIG_DIR = base .. "/config"
        vim.env.TESTING_TRUST = "1"
        vim.cmd.cd(vim.fn.fnameescape(base .. "/repos/alpha"))
        _G.base = base
        _G.notes = {}
        vim.notify = function(msg)
          table.insert(_G.notes, tostring(msg))
        end
        ---`:Testing export` into the folder `name`.
        function _G.export(name)
          _G.notes = {}
          vim.fn.mkdir(base .. "/" .. name, "p")
          vim.cmd(("Testing export %s --repos-root=%s --remote=never"):format(
            vim.fn.fnameescape(base .. "/" .. name), vim.fn.fnameescape(base .. "/repos")))
        end
        ---Whether the summary says that `n` repositories were exported.
        function _G.exported(n)
          return table.concat(_G.notes, "\n"):find("export: " .. n .. " repositor", 1, true) ~= nil
        end
        ---The files of the export folder `name`: how many repository documents, and whether any file has `word`.
        function _G.folder(name, word)
          local docs, hit = 0, false
          for rel, kind in vim.fs.dir(base .. "/" .. name, { depth = 10 }) do
            if kind == "file" then
              docs = docs + (rel:find("^repo") and 1 or 0)
              local text = table.concat(vim.fn.readfile(base .. "/" .. name .. "/" .. rel), "\n")
              hit = hit or rel:find(word, 1, true) ~= nil or text:find(word, 1, true) ~= nil
            end
          end
          return docs, hit
        end
        ---The line of a loaded buffer that has `s`, nil when there is none.
        function _G.shown(s)
          for _, b in ipairs(vim.api.nvim_list_bufs()) do
            for _, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
              if l:find(s, 1, true) then
                return l
              end
            end
          end
          return nil
        end
      ]==],
    },
    { lua = [[_G.export("before")]], note = "both are fine" },
    { wait = [[_G.exported(2)]], timeout = 120000, note = "both are exported" },
    {
      expect = [[(function()
        _G.docs_before = _G.folder("before", "broken")
        local _, hit = _G.folder("before", "broken")
        return _G.docs_before > 0 and hit
      end)()]],
      note = "and the folder names the second one",
    },
    {
      lua = [[vim.fn.writefile({ "[this is no git config" }, _G.base .. "/repos/broken/.git/config")
        local res = vim.system({ "git", "-C", _G.base .. "/repos/broken", "rev-parse", "--git-dir" }, { text = true }):wait(20000)
        assert(res.code ~= 0, "git still reads it")
        _G.export("after")]],
      timeout = 30000,
      note = "git refuses the second one now; export into a new folder",
    },
    { wait = [[_G.exported(1)]], timeout = 120000, note = "one is exported" },
    {
      wait = [[(_G.shown("broken has a .git that git cannot read") or ""):find("left out of the export", 1, true) ~= nil]],
      timeout = 10000,
      note = "the warning names it and says that it is left out",
    },
    {
      expect = [[(function()
        local docs, hit = _G.folder("after", "broken")
        return docs == _G.docs_before - 1 and not hit or error(("%d documents (before %d), named: %s"):format(docs, _G.docs_before, tostring(hit)), 0)
      end)()]],
      note = "one document less, and no file names it",
    },
  },
}
