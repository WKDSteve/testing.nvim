-- TESTS/sheets/_github_fixture.lua -- a GitHub that is not there, for the sheets of `testing ci release` and
-- `testing ci land` (loaded in the child editor with `dofile`): stand-ins for `gh` and `curl`, first on the PATH of the
-- child and so of every process below it, and a repository whose `origin` is `git@github.com:owner/proj.git` while the
-- "ssh" git starts for it runs git on a bare repository next to it. Nothing leaves the machine.
--
-- The stand-ins of the sheets (`fakes`) give one answer for every call; these look their answer up: the first entry of
-- `answers` whose `find` stands in the arguments. A call without one ends with exit 22 and says so, it is never handed
-- on to the real program. Every call is logged with its arguments (`calls()`), and every push the bare repository got
-- (`pushes()`). The list of reviewed commits and the state folder are in the same temp folder. Not a sheet, not a spec.
--
-- On Windows a stand-in is a `.cmd`, and cmd.exe cuts an address at its `&` before the `.cmd` runs. So an address must not
-- go through one: `testing_argv()` starts `scripts/testing.lua` below a driver that answers in the child, in Lua (the
-- `deps.transport` of `testing.ci.remote`), from the same answers and into the same log.
-- `calls()` fails, on every system, when a program was started with arguments a `.cmd` would not get as given.
return function()
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-github"
  local G = { base = base, root = base .. "/proj", bare = base .. "/hosted/owner/proj.git" }
  G.runner_root, G.state = base .. "/runners", base .. "/state"
  local bin = base .. "/bin"
  for _, dir in ipairs({ bin, G.root, G.bare, G.runner_root, G.state }) do
    vim.fn.mkdir(dir, "p")
  end
  local windows = vim.fn.has("win32") == 1

  local function write(path, lines)
    vim.fn.writefile(type(lines) == "table" and lines or { lines }, path)
  end

  -- the look-up behind the stand-ins and the driver: logs the call, returns the answer or nil and what is missing
  write(bin .. "/lookup.lua", {
    "return function(here, prog, args, via)",
    "  local line = table.concat(args, ' ')",
    "  local log = assert(io.open(here .. '/calls.log', 'ab'))",
    "  log:write(vim.json.encode({ prog = prog, argv = args, via = via }) .. '\\n')",
    "  log:close()",
    "  local fd = assert(io.open(here .. '/answers.json', 'rb'))",
    "  local answers = vim.json.decode(fd:read('*a'))",
    "  fd:close()",
    "  local pushes = io.open(here .. '/../pushes.log', 'rb')",
    "  local pushed = pushes and pushes:read('*a') or ''",
    "  if pushes then pushes:close() end",
    "  for _, a in ipairs(answers) do",
    "    if a.prog == prog and line:find(a.find, 1, true) and (not a.after or pushed:find(a.after, 1, true)) then",
    "      return a.out",
    "    end",
    "  end",
    "  return nil, 'stand-in: no answer for ' .. prog .. ' ' .. line",
    "end",
  })
  -- the program behind both stand-ins
  write(bin .. "/answer.lua", {
    "local here = vim.fs.dirname(vim.fs.normalize(arg[0]))",
    "local prog, args = arg[1], {}",
    "for i = 2, #arg do args[#args + 1] = arg[i] end",
    "local out, why = dofile(here .. '/lookup.lua')(here, prog, args, 'program')",
    "if not out then",
    "  io.stderr:write(why .. '\\n')",
    "  os.exit(22)",
    "end",
    "if prog == 'curl' then",
    "  io.stdout:write('HTTP/1.1 200 OK\\r\\ncontent-type: application/json\\r\\n\\r\\n')",
    "end",
    "io.stdout:write(out)",
    "os.exit(0)",
  })
  -- the entry of testing.nvim with the transport of the stand-in: the paths as the entry sets them, then the entry
  local repo = vim.fs.normalize(vim.fn.getcwd())
  write(bin .. "/driver.lua", {
    ("local here, repo = %q, %q"):format(bin, repo),
    "vim.opt.rtp:prepend(package.config:sub(1, 1) == '\\\\' and repo or (repo:gsub('%$', '\\\\$')))",
    "local lib = assert(require('testing.deps').resolve('lib.nvim', repo))",
    "vim.opt.rtp:append(require('testing.paths').rtp(lib.dir))",
    "local lookup = dofile(here .. '/lookup.lua')",
    "local function transport(url, _, done)",
    "  local out, why = lookup(here, 'curl', { url }, 'lua')",
    "  if not out then return done(false, why) end",
    "  done(true, { status = 200, status_text = 'OK', headers = { ['content-type'] = 'application/json' }, body = out })",
    "end",
    "require('testing.ci.remote').deps.transport = transport",
    "dofile(repo .. '/scripts/testing.lua')",
  })
  for _, prog in ipairs({ "gh", "curl" }) do
    if windows then
      write(bin .. "/" .. prog .. ".cmd", {
        "@echo off\r",
        ('@"%s" -n -i NONE --headless -u NONE -l "%s/answer.lua" %s %%*\r'):format(
          vim.v.progpath,
          bin,
          prog
        ),
      })
    else
      write(bin .. "/" .. prog, {
        "#!/bin/sh",
        ("exec '%s' -n -i NONE --headless -u NONE -l '%s/answer.lua' %s \"$@\""):format(
          vim.v.progpath,
          bin,
          prog
        ),
      })
      assert(vim.uv.fs_chmod(bin .. "/" .. prog, 493)) -- 0755
    end
  end
  vim.env.PATH = bin .. (windows and ";" or ":") .. vim.env.PATH
  -- a word that is no token: without one the adapter would ask `gh auth token`
  vim.env.TESTING_GITHUB_TOKEN = "not-a-token"
  vim.env.TESTING_RUNNER_ROOT = G.runner_root
  vim.env.TESTING_TRUST = "1"

  ---Which program the name `prog` starts: true when it is the stand-in.
  function G.is_stand_in(prog)
    return vim.fs.normalize(vim.fn.exepath(prog)):find(bin, 1, true) == 1
  end

  ---The command that runs `testing <args>` as a child whose GitHub answers come from the stand-in.
  ---@param args string[]
  ---@return string[]
  function G.testing_argv(args)
    return vim.list_extend({
      vim.v.progpath,
      "-n",
      "-i",
      "NONE",
      "--headless",
      "-u",
      "NONE",
      "-l",
      bin .. "/driver.lua",
    }, args)
  end

  ---The answers from now on: a list of `{ prog, find, out, after? }` (a table as `out` is sent as JSON; `after`: this
  ---answer only once the remote got a push that names it, as a run is there only after its push).
  function G.answer(list)
    for _, a in ipairs(list) do
      a.out = type(a.out) == "table" and vim.json.encode(a.out) or a.out
    end
    write(bin .. "/answers.json", vim.json.encode(list))
  end
  G.answer({})

  ---The arguments of every call of `prog` so far, one line per call. An error when a program (not the driver) was
  ---started with arguments cmd.exe would change: on Windows the stand-in answers something else then, or nothing.
  function G.calls(prog)
    local out = {}
    local cmd_problem = require("testing.fake_programs").cmd_problem
    local path = bin .. "/calls.log"
    for _, l in ipairs(vim.uv.fs_stat(path) and vim.fn.readfile(path) or {}) do
      local call = vim.json.decode(l)
      local why = call.via == "program" and cmd_problem(call.argv)
      if why then
        error(("the stand-in for %s is not safe on Windows: %s"):format(call.prog, why), 0)
      end
      if call.prog == prog then
        out[#out + 1] = table.concat(call.argv, " ")
      end
    end
    return out
  end

  function G.git(args, dir)
    local r =
      vim.system(vim.list_extend({ "git", "-C", dir or G.root }, args), { text = true }):wait(60000)
    assert(r.code == 0, ("git %s: %s"):format(table.concat(args, " "), r.stderr))
    return vim.trim(r.stdout or "")
  end

  ---The refs pushed to the bare repository so far, in order: "<ref> <new sha>" (a deletion has only zeros).
  function G.pushes()
    local path = base .. "/pushes.log"
    return vim.uv.fs_stat(path) and vim.fn.readfile(path) or {}
  end

  ---The branches of the bare repository: name -> sha.
  function G.remote()
    local out = {}
    for line in
      G.git({ "for-each-ref", "--format=%(refname:short) %(objectname)", "refs/heads" }, G.bare)
        :gmatch("[^\n]+")
    do
      local name, sha = line:match("^(%S+) (%x+)$")
      out[name] = sha
    end
    return out
  end

  ---Write `files` (path -> lines) and commit them.
  ---@return string sha
  function G.commit(message, files)
    for path, lines in pairs(files) do
      vim.fn.mkdir(vim.fs.dirname(G.root .. "/" .. path), "p")
      write(G.root .. "/" .. path, lines)
    end
    G.git({ "add", "-A" })
    G.git({
      "-c",
      "user.name=sheet",
      "-c",
      "user.email=sheet@example.invalid",
      "commit",
      "-q",
      "-m",
      message,
    })
    return G.git({ "rev-parse", "HEAD" })
  end

  G.git({ "init", "-q", "--bare", "-b", "main", "." }, G.bare)
  local hook = G.bare .. "/hooks/post-receive"
  vim.fn.mkdir(G.bare .. "/hooks", "p")
  write(hook, {
    "#!/bin/sh",
    ("while read -r old new ref; do echo \"$ref $new\" >> '%s/pushes.log'; done"):format(base),
  })
  if not windows then
    assert(vim.uv.fs_chmod(hook, 493)) -- 0755
  end
  G.git({ "init", "-q", "-b", "main", "." })
  G.git({ "config", "core.autocrlf", "false" })
  G.git({ "remote", "add", "origin", "git@github.com:owner/proj.git" })
  -- git calls its "ssh" with the host and one word, the command for the other side: `git-upload-pack 'owner/proj.git'`
  write(bin .. "/ssh.sh", {
    ("cd '%s/hosted' || exit 1"):format(base),
    'for last in "$@"; do :; done',
    'eval "$last"',
  })
  G.git({ "config", "core.sshCommand", ("sh '%s/ssh.sh'"):format(bin) })
  G.git({ "config", "ssh.variant", "simple" })
  return G
end
