-- TESTS/testing/linked_tmp_run_spec.lua -- `testing run --linked-tmp` as a whole: real runs of a fixture project. Every
-- child of a green run was behind the link (a spec file, an RPC editor of a spec, a member of the warm pool), one child
-- that was not ends the run with exit 3 and its name and leaves nothing green anywhere, the cache keeps the two modes
-- apart, and a run that is stopped takes its pair along.

---@diagnostic disable: need-check-nil

-- @cache-env PATH XDG_RUNTIME_DIR

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local deps = require("testing.deps")
  local windows = require("testing.platform").is_windows()
  local repo = deps.self_dir()
  local lib = assert(deps.resolve("lib.nvim", repo)).dir

  local top = vim.fs.normalize(vim.fn.tempname())
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  vim.fn.mkdir(top .. "/run", "p")

  ---A fixture project of its own.
  local function project(name, files)
    local root = top .. "/" .. name
    write(root .. "/.testing.lua", 'return { roots = { "TESTS" }, isolated = "file" }\n')
    for file, body in pairs(files) do
      write(root .. "/TESTS/" .. file, "return function(H)\n" .. body .. "\nend\n")
    end
    write(
      root .. "/TESTS/harness.lua",
      table.concat(vim.fn.readfile(repo .. "/TESTS/harness.lua"), "\n")
    )
    return root
  end
  local function argv(root, ...)
    local list = {
      vim.v.progpath,
      "-n",
      "-i",
      "NONE",
      "--headless",
      "-u",
      "NONE",
      "-l",
      repo .. "/scripts/testing.lua",
      "run",
      root,
      "--state-dir",
      top .. "/state",
      "--cache-dir",
      top .. "/cache",
      "--reporter",
      "term",
    }
    return vim.list_extend(list, { ... })
  end
  local ENV = {
    TESTING_TRUST = "1",
    TESTING_QUEUE = "off",
    TESTING_METRICS = "off",
    LIB_NVIM_DIR = lib,
    NO_COLOR = "1",
    CI = "",
  }
  local function run(root, ...)
    local res = vim.system(argv(root, ...), { cwd = root, text = true, env = ENV }):wait(120000)
    return res.code, (res.stdout or "") .. (res.stderr or ""), res.stdout or ""
  end
  ---The pairs that are still there: a run makes its pair directly below the outermost sandbox (this spec runs in one),
  ---on Windows in its temp folder, which is the one of this spec.
  local outer = top:match("^(.-/testing%-child%-[^/]+)/")
  local function pairs_left()
    local found = {}
    local tmp = vim.uv.fs_realpath(vim.uv.os_tmpdir() or "")
    for _, dir in ipairs(outer and { outer, tmp } or {}) do
      vim.list_extend(found, vim.fn.glob(vim.fs.normalize(dir) .. "/tl-*", false, true))
    end
    return found
  end

  -- a temp folder is behind a link when its real name is another one below `/r/`
  local SEES = [[
    local dir = vim.fs.normalize(vim.fs.dirname(%s))
    H.ok(dir:find("/tl%%-[^/]+/l/") ~= nil, "behind the link: " .. dir)
    H.ok(vim.fs.normalize(vim.uv.fs_realpath(dir)):find("/tl%%-[^/]+/r/") ~= nil, "to the real folder")]]
  local own = SEES:format("vim.fn.tempname()")
  local rpc = [[
    local c = require("testing.rpc").spawn({ root = vim.fn.getcwd() })
    local name = c.lua("return vim.fn.tempname()")
]] .. SEES:format("name") .. "\n    c.kill()"

  -- ---------------------------------------------------------------- green, and really behind the link
  local good = project("good", { ["a_spec.lua"] = own, ["b_spec.lua"] = rpc })
  local code, all = run(good, "--linked-tmp", "--no-cache")
  if windows and code == 3 and all:find("make a link", 1, true) then
    print("n/a  no junction on this machine")
    return
  end
  if windows and code == 3 and all:find("this Neovim resolves the link", 1, true) then
    has(all, "3 of 3 child editor(s) without a proof", "no child passes for one behind the link")
    print("n/a  this Neovim resolves the link in its temp folder")
    return
  end
  eq(code, 0, "every child behind the link: green: " .. all)
  has(all, "3 child editor(s), every temp folder through the link", "the two files and the editor")
  eq(pairs_left(), {}, "the pair is gone")
  ok(
    not all:find("outside the allowed roots", 1, true),
    "the sandbox of the RPC editor stays in the one of its spec: " .. all
  )
  if not vim.uv.os_getenv("TESTING_OUTER_LINKED_TMP") then
    -- (this suite itself with --linked-tmp: there is no plain folder to see)
    code, all = run(good, "--no-cache")
    eq(code, 1, "without the switch the same specs see a plain folder: " .. all)
  end

  code, all = run(good, "--linked-tmp", "--no-cache", "--pool-reuse", "--jobs", "2")
  eq(code, 0, "the members of the warm pool as well: " .. all)
  has(all, "every temp folder through the link", "with their proofs")

  -- ---------------------------------------------------------------- one child without a proof
  local elsewhere = top .. "/elsewhere"
  vim.fn.mkdir(elsewhere, "p")
  local bad = project("bad", {
    ["a_spec.lua"] = 'H.ok(true, "fine")',
    ["b_spec.lua"] = ([[
      local c = require("testing.rpc").spawn({ root = vim.fn.getcwd(), base = %q })
      H.eq(c.lua("return 1"), 1, "the editor works")
      c.kill()]]):format(vim.fs.normalize(assert(vim.uv.fs_realpath(elsewhere)))),
  })
  local json = top .. "/bad.json"
  local stdout
  code, all, stdout = run(bad, "--linked-tmp", "--cached", "--json", json)
  eq(code, 3, "a child that was not behind the link: exit 3: " .. all)
  has(all, "1 of 3 child editor(s) without a proof", "the count")
  has(all, "TESTS/b_spec.lua > an RPC editor", "and the child by its name")
  ok(not stdout:find("TESTING_OK", 1, true), "no sentinel: " .. stdout)
  ok(not stdout:find("pass", 1, true), "no result on stdout: " .. stdout)
  eq(vim.uv.fs_stat(json), nil, "no report file")
  eq(pairs_left(), {}, "the pair is gone")
  code, all = run(bad, "--linked-tmp", "--cached", "--file", "a_spec")
  eq(code, 0, "the other file alone is green: " .. all)
  ok(
    all:find("%f[%d]0 of 1 spec file") ~= nil,
    "and had not been stored by the run without a result: " .. all
  )

  local agent_code, _, agent = run(bad, "--linked-tmp", "--no-cache", "--reporter", "agent")
  eq(agent_code, 3, "the agent reporter, too")
  has(agent, "INFRA | --linked-tmp", "has its one line")

  -- ---------------------------------------------------------------- the cache keeps the modes apart
  local plain = project("plain", { ["a_spec.lua"] = 'H.ok(true, "fine")' })
  local function hits(...)
    local c, text = run(plain, "--cached", ...)
    eq(c, 0, "green: " .. text)
    return tonumber(text:match("(%d+) of 1 spec file"))
  end
  eq(hits(), 0, "the normal run stores its result")
  eq(hits(), 1, "and finds it")
  eq(hits("--linked-tmp"), 0, "the linked run does not take it")
  eq(hits("--linked-tmp"), 1, "it has its own, whatever the pair is called")

  -- ---------------------------------------------------------------- files in the runner's own editor
  -- the sandbox this spec runs in has a short one; a socket below a long path fails, and Neovim falls back to its temp
  -- folder
  ENV.XDG_RUNTIME_DIR = outer and outer .. "/run" or vim.env.XDG_RUNTIME_DIR or top .. "/run"
  code, all = run(
    project("inside", { ["a_spec.lua"] = own }),
    "--linked-tmp",
    "--no-cache",
    "--isolated",
    "none"
  )
  if windows then
    ok(code == 0 or code == 3, "behind the link, or refused")
  elseif outer then
    eq(code, 0, "the runner's own temp folder is behind the link as well: " .. all)
    -- without a place for its socket Neovim makes the folder at the start: too late for the runner
    ENV.XDG_RUNTIME_DIR = ""
    code, all = run(good, "--linked-tmp", "--no-cache", "--isolated", "none")
    if code == 3 then
      has(all, "XDG_RUNTIME_DIR", "refused, with what helps")
      ok(not all:find("TESTING_OK", 1, true), "and nothing green")
    else
      ok(all:find("--linked-tmp: ", 1, true), "or proven: " .. all)
    end
  end
  ENV.XDG_RUNTIME_DIR = nil

  -- ---------------------------------------------------------------- a run that is stopped
  if not windows then
    local slow = project("slow", { ["a_spec.lua"] = "vim.wait(60000)" })
    local proc = vim.system(argv(slow, "--linked-tmp", "--no-cache"), { cwd = slow, env = ENV })
    local seen = vim.wait(20000, function()
      return #pairs_left() > 0 and #vim.fn.glob(pairs_left()[1] .. "/p/*.have", false, true) > 0
    end, 50)
    proc:kill("sigterm")
    local res = proc:wait(20000)
    if outer then
      ok(seen, "the run was up")
    end
    ok(res.code ~= 0, "a stopped run is not green")
    eq(pairs_left(), {}, "and takes its pair along")
  end
  vim.fn.delete(top, "rf")
end
