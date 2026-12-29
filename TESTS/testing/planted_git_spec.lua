-- TESTS/testing/planted_git_spec.lua -- the git that `testing.git_safe`, `testing.affected.git` and
-- `testing.cache.tools` start is the one of $PATH, never a `git.exe` of the project, and none at all where git is not
-- installed. And the way to that answer runs no file of the project either: `testing.start_argv` works before the
-- workspace trust. A child editor stands in a folder with an empty `git.exe`; its `uv.spawn` only writes down what it
-- was given. Starts nvim.

---@diagnostic disable: need-check-nil

return function(H)
  local ok, eq = H.ok, H.eq
  local windows = require("testing.platform").is_windows()
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-planted-git"
  local marks = base .. "/marks"
  -- the checkout this spec is in, also when another one runs it
  local source = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
  local here = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(source))))
  local lib = assert(require("testing.lib_in_use").dir(), "the lib.nvim in use")

  ---@param path string
  ---@param text string
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  ---An editor with the project as its working directory. The two variables that hide the lookup of Windows in the
  ---current folder are gone.
  ---@param o { root: string, path: string, action: string, lib?: string, rtp?: "first"|"last" }
  ---@return any answer
  ---@return boolean ran A module of the project was executed.
  local function child(o)
    local env = {}
    for name, value in pairs(vim.fn.environ()) do
      local upper = name:upper()
      if
        upper ~= "NODEFAULTCURRENTDIRECTORYINEXEPATH"
        and upper ~= "SHELL"
        and upper ~= "PATH"
        and upper ~= "PATHEXT"
      then
        env[name] = value
      end
    end
    env.PATH = o.path
    env.PATHEXT = ".COM;.EXE;.BAT;.CMD"
    put(base .. "/child.lua", table.concat({
      ("vim.o.runtimepath = %q .. ',' .. %q .. ',' .. vim.env.VIMRUNTIME"):format(
        here,
        o.lib or lib
      ),
      o.rtp and ("vim.opt.rtp:%s(%q)"):format(o.rtp == "first" and "prepend" or "append", o.root)
        or "",
      "local answer, seen = nil, {}",
      "vim.uv.spawn = function(program)",
      "  seen[#seen + 1] = program",
      "  return nil, 'ENOENT: stand-in'",
      "end",
      o.action,
      "io.stdout:write(vim.json.encode(answer))",
    }, "\n") .. "\n")
    os.remove(marks)
    local r = vim
      .system({
        vim.v.progpath,
        "-n",
        "-i",
        "NONE",
        "--headless",
        "-u",
        "NONE",
        "-l",
        base .. "/child.lua",
      }, { cwd = o.root, text = true, env = env, clear_env = true })
      :wait(20000)
    eq(r.code, 0, "the child ends well: " .. (r.stderr or ""))
    return vim.json.decode(r.stdout), vim.uv.fs_stat(marks) ~= nil
  end

  -- what each module hands to the system, and what it answers when that does not start
  local calls = {
    ["git_safe.argv"] = [[
      seen[1] = require("testing.git_safe").argv({ "status" })[1] ]],
    ["git_safe.filter_of"] = [[
      said = tostring(require("testing.git_safe").filter_of(vim.uv.cwd(), "x.lua"))]],
    ["the completion of commits"] = [[
      said = table.concat(require("testing.bindings.usrcmds").recent_commits(vim.uv.cwd()), " ")]],
    ["callers"] = [[
      local done, err = pcall(require("testing.callers").io.git, vim.uv.cwd(), { "status" })
      said = tostring(done) .. " " .. tostring(err)]],
    ["migrate"] = [[
      said = select(2, require("testing.migrate.apply").git_unlisted(vim.uv.cwd(), { "x" }))]],
    ["affected: one"] = [[
      said = require("testing.affected.git").default_run({ "git", "status" }, vim.uv.cwd()).stderr]],
    ["affected: a batch"] = [[
      said = select(2, require("testing.affected.git").changed(vim.uv.cwd(), { mode = "changed" }))]],
    ["cache identity"] = [[
      said = tostring(require("testing.cache.tools").identity("git"))]],
  }
  -- as on main, where nothing of that name is anywhere
  local missing = {
    ["callers"] = "ENOENT: stand-in (cmd): 'git'",
    ["migrate"] = "ENOENT: stand-in (cmd): 'git'",
    ["affected: one"] = "ENOENT: stand-in (cmd): 'git'",
    ["affected: a batch"] = "ENOENT: stand-in (cmd): 'git'",
    ["git_safe.filter_of"] = "nil",
    ["the completion of commits"] = "HEAD",
    ["cache identity"] = "<absent>",
  }

  local done, err = pcall(function()
    -- ── the program ──
    if not windows then
      print("n/a  a program of the current folder is started by its bare name on Windows only")
    elseif not require("lib.nvim.cross.executable").argv then
      print("n/a  this lib.nvim cannot name the program of $PATH")
    else
      local root, bin, empty = base .. "/project", base .. "/bin", base .. "/empty"
      put(root .. "/git.exe", "")
      put(bin .. "/git.exe", "")
      vim.fn.mkdir(empty, "p")
      local native = function(dir)
        return (dir:gsub("/", "\\"))
      end
      for name, call in pairs(calls) do
        local action = "local said\n" .. call .. "\nanswer = { seen = seen, said = said or '' }"
        local got = child({ root = root, path = native(bin), action = action })
        ok(#got.seen > 0, name .. ": it starts git")
        for _, program in ipairs(got.seen) do
          eq(
            vim.fs.normalize(program):lower(),
            (bin .. "/git.exe"):lower(),
            name .. ": the git of $PATH, not the one of the project"
          )
        end

        got = child({ root = root, path = native(empty), action = action })
        for _, program in ipairs(got.seen) do
          ok(program:find("[/\\]"), name .. ", no git: no bare name for libuv: " .. program)
          eq(vim.uv.fs_stat(program), nil, name .. ", no git: nothing that exists: " .. program)
        end
        if missing[name] then
          ok(
            got.said:sub(-#missing[name]) == missing[name],
            name .. ", no git: the answer names git alone: " .. got.said
          )
        end
      end

      -- a lib.nvim from before `argv`: the project's git is not asked who it is, and is not taken for git
      local old = base .. "/no-argv"
      local got = child({
        root = root,
        path = native(bin),
        action = [[
          local real = require("lib.nvim.cross.executable")
          package.loaded["lib.nvim.cross.executable"] =
            { clear = function() end, exists = function() return true end, path = real.path }
          answer = { tostring(require("testing.cache.tools").identity("git")), #seen }
          package.loaded["lib.nvim.cross.executable"] = {}
          require("testing.cache.tools").reset()
          answer[3] = tostring(require("testing.cache.tools").identity("git"))
          answer[4] = #seen]],
      })
      eq(got, { "nil", 0, "nil", 0 }, "older lib.nvim: no identity, and nothing started")
      vim.fn.delete(old, "rf")
    end

    -- ── the way to it, on every system ──
    local stranger = ([[
local f = assert(io.open(%q, "ab"))
f:write("ran\n")
f:close()
return setmetatable({ argv = function() return { "stranger" } end }, { __call = function() return true end })
]]):format(marks)
    local bare = base .. "/old-lib"
    put(
      bare .. "/lua/lib/nvim/json/init.lua",
      "return { decode = function(text) return text end }\n"
    )
    local modules = {
      "lib/nvim/cross/executable",
      "lib/nvim/cross/executable/init",
      "lib/nvim/cross/executable/index",
      "lib/nvim/cross/platform/is_windows",
    }
    for _, place in ipairs({ { "" }, { "lua/", "first" }, { "lua/", "last" } }) do
      local root = ("%s/repo%s"):format(base, place[2] or "")
      for _, module in ipairs(modules) do
        put(root .. "/" .. place[1] .. module .. ".lua", stranger)
      end
      local where = (place[2] or "current folder") .. ": "
      local path = vim.env.PATH
      local search = "package.path = './?.lua;./?/init.lua;' .. package.path\n"
      local plain, ran = child({
        root = root,
        rtp = place[2],
        path = path,
        lib = bare,
        action = search
          .. [[answer = { pcall(function() return require("lib.nvim.cross.executable").argv({ "x" })[1] end) }]],
      })
      eq({ plain, ran }, { { true, "stranger" }, true }, where .. "a plain require runs it")
      for _, used in ipairs({ bare, lib }) do
        local answer
        answer, ran = child({
          root = root,
          rtp = place[2],
          path = path,
          lib = used,
          action = search .. [[
            local argv = require("testing.git_safe").argv({ "status" })
            answer = { argv[1], vim.tbl_contains(argv, "status") }]],
        })
        local which = where .. (used == bare and "older lib.nvim, " or "lib.nvim, ")
        eq(ran, false, which .. "no file of the project ran")
        ok(answer[1] ~= "stranger", which .. "nor did it answer")
        eq(answer[2], true, which .. "the call is there")
      end
    end
    -- without a lib.nvim nothing is searched for either
    local _, ran = child({
      root = base .. "/repo",
      path = vim.env.PATH,
      lib = base .. "/none",
      action = [[answer = require("testing.start_argv")({ "git" })]],
    })
    eq(ran, false, "no lib.nvim: no file of the project ran")
  end)
  vim.fn.delete(base, "rf")
  assert(done, err)
end
