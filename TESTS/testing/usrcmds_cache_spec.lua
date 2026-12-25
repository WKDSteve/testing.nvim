-- TESTS/testing/usrcmds_cache_spec.lua -- `:Testing cache clear` empties the folder the runs of the project use:
-- `cache.project_key` of its `.testing.lua` names it, `TESTING_CACHE_HOME` moves it. The editor looked in the folder of
-- the checkout path below `stdpath('cache')`, said "0 entries removed" and left every entry where it was. The clear runs
-- in a child like a run: the editor does not wait, and a repository that is not trusted is not executed.
-- `:Testing cache stats` asks a child the same way; for a repository that is not trusted the editor counts, without a
-- question, and says when the project names its folder itself.
-- @cache off

---@diagnostic disable: duplicate-set-field
local ENV = {
  "CI",
  "TESTING_CACHE_HOME",
  "TESTING_TRUST",
  "TESTING_TRUST_ROOTS",
  "XDG_CACHE_HOME",
  "XDG_STATE_HOME",
}

return function(H)
  local eq, ok = H.eq, H.ok
  local usrcmds = require("testing.bindings.usrcmds")
  local prompt = require("testing.bindings.trust_prompt")
  local cache = require("testing.cache")
  local store = require("testing.cache.store")
  local base, root, saved, notes

  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  local function before()
    base = vim.fs.normalize(vim.fn.tempname()) .. "-cache-cmd"
    root = base .. "/proj"
    saved = {
      env = {},
      notify = vim.notify,
      interactive = prompt.interactive,
      key = store.project_key,
      select = vim.ui.select,
    }
    for _, name in ipairs(ENV) do
      saved.env[name] = vim.uv.os_getenv(name)
      vim.env[name] = nil
    end
    vim.env.XDG_CACHE_HOME = base .. "/cache"
    vim.env.XDG_STATE_HOME = base .. "/state"
    store.project_key = nil
    notes = {}
    vim.notify = function(msg, level)
      notes[#notes + 1] = { msg = tostring(msg), level = level }
    end
    prompt.interactive = function()
      return false
    end
    write(root .. "/TESTS/a_spec.lua", "return function(H)\n  H.ok(true, 'a')\nend\n")
  end

  local function after()
    vim.ui.select = saved.select
    for _, name in ipairs(ENV) do
      vim.env[name] = saved.env[name]
    end
    vim.notify, prompt.interactive, store.project_key = saved.notify, saved.interactive, saved.key
    vim.fn.delete(base, "rf")
  end

  ---One case with a project, an environment and an editor state of its own; `name` starts every message.
  local function case(name, fn)
    before()
    local passed, err = pcall(fn)
    after()
    ok(passed, name .. ": " .. tostring(err))
  end

  ---The `.testing.lua` of the project; it leaves a mark whenever it is executed.
  local function project(cache_table)
    write(
      root .. "/.testing.lua",
      ("io.open(%q, 'w'):close()\nreturn { plugin = 'proj', minit = false, guards = { fs = 'off' }, cache = %s }\n"):format(
        base .. "/executed",
        cache_table
      )
    )
  end
  local function executed()
    return vim.uv.fs_stat(base .. "/executed") ~= nil
  end

  ---Two entries in the folder a run would use.
  local function fill(cache_home, key)
    local dir = store.dir(root, { cache_dir = cache_home, project_key = key })
    for _, c in ipairs({ "a", "b" }) do
      write(dir .. "/entries/" .. c:rep(64) .. ".json", "{}")
    end
    return dir
  end
  local function left(dir)
    return #vim.fn.glob(dir .. "/entries/*.json", true, true)
  end

  local function route(name)
    for _, r in ipairs(usrcmds.routes()) do
      if vim.deep_equal(r.path, { "cache", name }) then
        return r.run
      end
    end
    error("no route cache " .. name)
  end
  ---Run the command and return the text of its message.
  local function command(name)
    notes = {}
    route(name)({ args = { root = root }, flags = {} })
    ok(
      vim.wait(60000, function()
        return notes[1] ~= nil
      end, 20),
      "no message of :Testing cache " .. name
    )
    return notes[1].msg, notes[1].level
  end
  local function has(text, part)
    ok(text:find(part, 1, true) ~= nil, ("%q is not in: %s"):format(part, text))
  end

  case("clear empties the folder cache.project_key names", function()
    vim.env.TESTING_TRUST = "1"
    project("{ project_key = 'demo-key' }")
    local dir = fill(nil, "demo-key")
    local msg = command("clear")
    eq(left(dir), 0, "entries left; it said: " .. msg)
    has(msg, "2 entries removed (" .. dir .. ")")
    has(command("clear"), "0 entries removed (" .. dir .. ")")
  end)

  case("clear empties the folder below TESTING_CACHE_HOME", function()
    vim.env.TESTING_TRUST = "1"
    vim.env.TESTING_CACHE_HOME = base .. "/elsewhere"
    project("{}")
    local dir = fill(base .. "/elsewhere")
    local msg = command("clear")
    eq(left(dir), 0, "entries left; it said: " .. msg)
    has(msg, "2 entries removed (" .. dir .. ")")
  end)

  case("a repository that is not trusted is not executed, and the message says so", function()
    project("{ project_key = 'demo-key' }")
    local dir = fill(nil, "demo-key")
    local msg, level = command("clear")
    ok(not executed(), "its .testing.lua was executed")
    eq(left(dir), 2, "both entries are still there")
    has(msg, "not cleared: the repository is not trusted")
    eq(level, vim.log.levels.ERROR, "it is an error")
  end)

  case("clear does not wait for the child, and the editor forgets its state after it", function()
    local real, forgot, on_done = usrcmds.start_child, {}, nil
    local forget = cache.forget
    usrcmds.start_child = function(sub, opts, cb)
      eq(sub, "cache-clear", "what the child does")
      eq(opts.root, root, "the project of the child")
      on_done = cb
      return true
    end
    cache.forget = function(opts)
      forgot[#forgot + 1] = opts.root or opts.dir
    end
    local passed, err = pcall(function()
      route("clear")({ args = { root = root }, flags = {} })
      eq(forgot, {}, "nothing is forgotten before the child says it is done")
      on_done({ level = "error", message = "no", items = {} })
      eq(forgot, {}, "nothing is forgotten before the child says it is done")
      on_done({ level = "info", message = "yes", items = {}, cache_dir = "/c/x" })
      eq(forgot, { root, "/c/x" }, "the state of both folders is forgotten")
    end)
    usrcmds.start_child, cache.forget = real, forget
    ok(passed, tostring(err))
  end)

  case("stats counts the folder cache.project_key names", function()
    vim.env.TESTING_TRUST = "1"
    project("{ project_key = 'demo-key' }")
    local dir = fill(nil, "demo-key")
    local msg, level = command("stats")
    has(msg, ("result cache of %s: 2 entries, 0.0 KB (%s)"):format(root, dir))
    eq(level, vim.log.levels.INFO, "it is no warning")
    eq(left(dir), 2, "both entries are still there")
  end)

  case("stats counts below TESTING_CACHE_HOME", function()
    vim.env.TESTING_CACHE_HOME = base .. "/elsewhere"
    project("{}")
    local dir = fill(base .. "/elsewhere")
    local msg = command("stats")
    has(msg, "2 entries, ")
    has(msg, "(" .. dir .. ")")
  end)

  case("stats of a repository that is not trusted asks nothing and executes nothing", function()
    local asked = 0
    prompt.interactive = function()
      return true
    end
    vim.ui.select = function()
      asked = asked + 1
    end
    project("{ project_key = 'demo-key' }")
    local msg = command("stats")
    has(msg, "0 entries")
    has(msg, "cache.project_key")
    ok(not executed(), "its .testing.lua was executed")
    write(root .. "/.testing.lua", "return {} -- no project_key here\n")
    ok(not command("stats"):find("project_key", 1, true), "a comment names no folder")
    eq(asked, 0, "questions asked")
  end)
end
