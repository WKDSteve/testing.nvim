-- TESTS/testing/module_path_spec.lua -- the scripts of `scripts/` load no module from the working directory: it can be
-- a repository nobody trusts, and Lua's own search starts there (`./?.lua`). Every script that loads a module takes the
-- relative entries out first; a trusted project gets `./?.lua` back (`testing.module_path`). The scripts run as real
-- processes in a throwaway repository with a lib.nvim that lacks a module; a file of that name in the repository only
-- leaves a mark. Starts nvim.

---@diagnostic disable: need-check-nil

return function(H)
  local ok, eq = H.ok, H.eq
  local paths = require("testing.paths")
  local repo = require("testing.deps").self_dir()
  local base = paths.norm(assert(vim.uv.fs_realpath(vim.fs.dirname(vim.fn.tempname()))))
    .. "/module-path"
  local marks = base .. "/marks"

  ---@param path string
  ---@param text string
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  ---@param path string
  ---@return string
  local function read(path)
    local f = assert(io.open(path, "rb"))
    local text = f:read("*a"):gsub("\r\n", "\n")
    f:close()
    return text
  end

  -- ── the lines in the scripts ──
  local first, last =
    "local search = { path = package.path", 'text:gsub("\1", "\\\\,")\n    end\n  end\nend\n'
  last = last:gsub("\1", "\\1")
  local block
  local scripts = {}
  for name in vim.fs.dir(repo .. "/scripts") do
    local text = name:find("%.lua$") and read(repo .. "/scripts/" .. name) or ""
    local loads = text:find("%f[%w]require%f[%W]")
    -- a comment names it before
    for line, at in text:gmatch("([^\n]*)()\n") do
      if not line:find("^%s*%-%-") and line:find("%f[%w]require%f[%W]") then
        loads = at
        break
      end
      loads = nil
    end
    if loads then
      scripts[#scripts + 1] = name
      local from = text:find(first, 1, true)
      local _, to = text:find(last, 1, true)
      ok(
        from and to and to < loads,
        name .. ": the search paths are cleared before the first require"
      )
      from, to = assert(from), assert(to)
      block = block or text:sub(from, to)
      eq(text:sub(from, to), block, name .. ": the same lines as in the others")
    end
  end
  table.sort(scripts)
  eq(scripts, { "bench-median.lua", "mcp.lua", "testing.lua" }, "the scripts that load modules")

  ---The search paths after the lines ran on `from`, read as Windows or not.
  local function cleared(windows, from)
    local fake = {
      package = {
        config = windows and "\\\n;\n?\n!\n-\n" or "/\n;\n?\n!\n-\n",
        path = from.path or "",
        cpath = from.cpath or "",
      },
      vim = { o = { runtimepath = from.rtp or "", packpath = from.pack or "" } },
    }
    local chunk = assert(loadstring(block))
    setfenv(chunk, setmetatable(fake, { __index = _G }))
    chunk()
    return {
      path = fake.package.path,
      cpath = fake.package.cpath,
      rtp = fake.vim.o.runtimepath,
      pack = fake.vim.o.packpath,
    }
  end

  eq(
    cleared(false, {
      path = ";;./?.lua;?.lua;;/usr/share/lua/5.1/?.lua;../x/?.lua;lua/?/init.lua;~/x/?.lua;;",
      cpath = "./?.so;/usr/lib/lua/5.1/?.so;?.so;loadall.so",
      rtp = "rel/nvim,/etc/xdg/nvim,.,/a\\,b/nvim,x\\,/y,./after,",
      pack = "/usr/share/nvim/site,rel",
    }),
    {
      path = "/usr/share/lua/5.1/?.lua",
      cpath = "/usr/lib/lua/5.1/?.so",
      rtp = "/etc/xdg/nvim,/a\\,b/nvim",
      pack = "/usr/share/nvim/site",
    },
    "relative and empty entries go, absolute ones stay in their order"
  )
  eq(
    cleared(true, {
      path = [[.\?.lua;C:\nvim\lua\?.lua;d:/lua/?.lua;C:lua\?.lua;\lua\?.lua;/lua/?.lua;\\srv\share\?.lua;//srv/share/?.lua;!\lua\?.lua;;]],
      cpath = [[.\?.dll;.\?.so;C:\nvim\bin\?.dll;?.dll;..\?.dll;\\?.dll;loadall.dll]],
      rtp = [[C:\Users\x\AppData\Local\nvim,rel\nvim,\\srv\share\nvim,C:nvim,\nvim,D:/a\,b]],
      pack = [[.]],
    }),
    {
      path = [[C:\nvim\lua\?.lua;d:/lua/?.lua;\\srv\share\?.lua;//srv/share/?.lua]],
      cpath = [[C:\nvim\bin\?.dll;\\?.dll]],
      rtp = [[C:\Users\x\AppData\Local\nvim,\\srv\share\nvim,D:/a\,b]],
      pack = "",
    },
    "Windows: a drive with its root or a share; not the root or the folder of the current drive"
  )
  eq(cleared(false, { path = "C:/x/?.lua;\\\\srv\\?.lua" }).path, "", "elsewhere those are names")
  eq(cleared(false, {}), { path = "", cpath = "", rtp = "", pack = "" }, "nothing to look at")

  -- ── what comes back ──
  local module_path = require("testing.module_path")
  local trust = require("testing.trust")
  local old_path, old_cpath, cwd = package.path, package.cpath, vim.uv.cwd()
  local inner = base .. "/trusted/sub"
  vim.fn.mkdir(inner, "p")
  vim.fn.mkdir(base .. "/trusted-not", "p")
  local wanted = { path = "./?.lua;" .. old_path, cpath = "./?.so;" .. old_cpath }

  ---@param dir string The working directory.
  ---@param fn fun(release: fun(root: string): boolean)
  ---@return string path
  local function released(dir, fn)
    vim.api.nvim_set_current_dir(dir)
    package.path, package.cpath = "/x/?.lua", "/x/?.so"
    local done, err = pcall(fn, module_path.releaser(wanted))
    local path = package.path
    eq(package.cpath, path == wanted.path and wanted.cpath or "/x/?.so", "both or none")
    package.path, package.cpath = old_path, old_cpath
    vim.api.nvim_set_current_dir(assert(cwd))
    assert(done, err)
    return path
  end

  local prev = trust.armed()
  local done, err = pcall(function()
    local root = base .. "/trusted"
    for _, c in ipairs({
      { root, true, "in the root" },
      { inner, true, "below the root" },
      { base, false, "above the root" },
      { base .. "/trusted-not", false, "beside it, with a name that starts the same" },
    }) do
      local path = released(c[1], function(release)
        eq(release(root), c[2], c[3])
      end)
      eq(path, c[2] and wanted.path or "/x/?.lua", c[3])
    end
    ok(released(root, function(release)
      eq(release(base .. "/gone"), false, "a root that is not there")
    end) == "/x/?.lua")

    -- the gate tells it, and only about a root it let through
    local ctx = { env = {}, store = base .. "/none.json" }
    local function gate(extra)
      local told = {}
      trust.arm(vim.tbl_extend("force", ctx, extra, {
        released = function(dir)
          told[#told + 1] = dir
          error("a problem of the listener")
        end,
      }))
      local refusal = trust.check(root)
      trust.arm(prev)
      return { refusal == nil, told }
    end
    eq(gate({}), { false, {} }, "a root nobody trusts: nothing comes back")
    eq(gate({ once = true }), { true, { root } }, "--trust-once")
    eq(gate({ env = { TESTING_TRUST = "1" } }), { true, { root } }, "TESTING_TRUST=1")
    eq(gate({ env = { TESTING_TRUST_ROOTS = base } }), { true, { root } }, "TESTING_TRUST_ROOTS")
    eq(gate({ save = true, store = base .. "/save.json" }), { true, { root } }, "--trust")

    -- ── the scripts in a repository nobody trusts ──
    local lib = base .. "/lib.nvim"
    vim.fn.mkdir(lib .. "/lua/lib/nvim", "p")
    for _, need in ipairs(require("testing.deps").LIB_REQUIRED) do
      put(lib .. "/lua/" .. need.module .. ".lua", "return {}\n")
    end

    put(base .. "/in.json", "{}\n") -- what bench-median.lua reads

    ---@param script string
    ---@param dir string
    ---@param args string[]
    ---@param env? table<string, string>
    ---@return { code: integer, out: string, ran: boolean }
    local function start(script, dir, args, env)
      os.remove(marks)
      local argv = { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l" }
      argv[#argv + 1] = repo .. "/scripts/" .. script
      local r = vim
        .system(vim.list_extend(argv, args), {
          cwd = dir,
          text = true,
          stdin = "",
          env = vim.tbl_extend("force", {
            LIB_NVIM_DIR = lib,
            CI = "",
            TESTING_TRUST = "",
            TESTING_TRUST_ROOTS = "",
            XDG_STATE_HOME = base .. "/state",
            NVIM = "",
          }, env or {}),
        })
        :wait(60000)
      return {
        code = r.code,
        out = (r.stdout or "") .. (r.stderr or ""),
        ran = vim.uv.fs_stat(marks) ~= nil,
      }
    end

    local mark = ("local f = assert(io.open(%q, 'ab'))\nf:write('ran')\nf:close()\nreturn {}\n"):format(
      marks
    )
    for i, script in ipairs(scripts) do
      local dir = ("%s/foreign-%d"):format(base, i)
      vim.fn.mkdir(dir, "p")
      local args = { base .. "/out.json", base .. "/in.json" }
      if script ~= "bench-median.lua" then
        args = script == "testing.lua" and { "trust", "list" } or {}
      end
      local r = start(script, dir, args)
      local missing = r.out:match("module '([%w_.]+)' not found")
      ok(missing, script .. ": it names the module this lib.nvim lacks: " .. r.out)
      local file = missing:gsub("%.", "/")

      put(dir .. "/" .. file .. ".lua", mark)
      put(dir .. "/" .. file .. "/init.lua", mark)
      put(dir .. "/any.lua", mark)
      put(dir .. "/rel/nvim/lua/" .. file .. ".lua", mark)
      for what, env in pairs({
        ["the search path of Lua"] = {},
        ["LUA_PATH"] = { LUA_PATH = "?/init.lua;any.lua;;" },
        ["a relative folder on the runtimepath"] = { XDG_CONFIG_DIRS = "rel" },
      }) do
        r = start(script, dir, args, env)
        eq(r.ran, false, ("%s, %s: no file of the repository ran"):format(script, what))
        ok(r.out:find(missing, 1, true), ("%s, %s: it is missing as before"):format(script, what))
      end
    end

    -- ── a trusted project still finds its helper at `./?.lua` ──
    local project = base .. "/project"
    put(project .. "/.testing.lua", "return { isolated = 'none' }\n")
    put(project .. "/helpers/answer.lua", "return 42\n")
    put(
      project .. "/TESTS/a_spec.lua",
      'describe("a", function()\n  it("finds it", function()\n    assert(require("helpers.answer") == 42)\n  end)\nend)\n'
    )
    local real_lib = vim.api.nvim_get_runtime_file("lua/lib/nvim/json/init.lua", false)[1]
    local env = { LIB_NVIM_DIR = (paths.norm(real_lib):gsub("/lua/lib/nvim/json/init%.lua$", "")) }
    local run = { "run", ".", "--no-cache" }
    local r = start("testing.lua", project, run, env)
    eq(r.code, 2, "nobody trusts it yet: " .. r.out)
    r = start("testing.lua", project, vim.list_extend({ "--trust-once" }, run), env)
    eq(r.code, 0, "trusted: " .. r.out)
  end)
  trust.arm(prev)
  vim.fn.delete(base, "rf")
  assert(done, err)
end
