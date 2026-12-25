-- TESTS/testing/linked_tmp_spec.lua -- `testing.child.linked_tmp` (`--linked-tmp`): the pair of folders, the spelling a
-- child's sandbox gets, the proof of a child and who is missed without one, the clean-up that never goes through the
-- link, and the switch in the arguments, the cache key and `stamp`.

---@diagnostic disable: need-check-nil

-- @cache-env TESTING_OUTER_LINKED_TMP TESTING_OUTER_LINKED_CHILD TMPDIR TEMP TMP
-- (the variables of a pair: set by `start`, put back by `close`)

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local uv = vim.uv
  local linked = require("testing.child.linked_tmp")
  local child = require("testing.child")
  local windows = require("testing.platform").is_windows()

  local base = vim.fs.normalize(vim.fn.tempname())
  vim.fn.mkdir(base, "p")
  local function write(path, text)
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local NAMES = { linked.ENV, linked.ENV_CHILD, "TMPDIR", "TEMP", "TMP" }
  local function env_now()
    local out = {}
    for _, name in ipairs(NAMES) do
      out[name] = uv.os_getenv(name) or false
    end
    return out
  end
  local before, current = env_now(), linked.current

  -- ---------------------------------------------------------------- no link, no run
  do
    local pair, why = linked.start({
      places = { base },
      symlink = function()
        return nil, "EPERM: operation not permitted"
      end,
    })
    eq(pair, nil, "a machine without the right to make a link: no pair")
    has(why, "EPERM", "the message carries the reason of the system")
    has(why, "does not let the runner make a link", "and says what it means")
    eq(vim.fn.readdir(base), {}, "nothing is left behind")
    eq(env_now(), before, "and the environment is as it was")
    pair, why = linked.start({
      places = { base },
      symlink = function()
        return true
      end,
    })
    eq(pair, nil, "a link that was reported and is not there: no pair either")
    has(why, "does not lead to", "the message says so")
  end

  -- ---------------------------------------------------------------- the pair and the clean-up
  local outside = base .. "/outside"
  vim.fn.mkdir(outside, "p")
  write(outside .. "/keep.txt", "keep")
  local made, why = linked.start({ places = { base } })
  if not made and windows then
    print("n/a  no junction on this machine: " .. tostring(why))
    return
  end
  ok(made, "the pair is made: " .. tostring(why))
  local pair = made --[[@as Testing.LinkedTmp.Pair]]
  local passed, err = pcall(function()
    eq(uv.fs_lstat(pair.link).type, "link", "one side is a link")
    eq(uv.fs_realpath(pair.link), uv.fs_realpath(pair.real), "that leads to the other")
    eq(uv.os_getenv(linked.ENV), pair.dir, "the children learn the pair from the environment")
    eq(linked.active().link, pair.link, "and so does `active`")
    vim.env[linked.ENV] = nil
    eq(linked.active().dir, pair.dir, "also when a spec in this editor cleared the variable")
    vim.env[linked.ENV] = pair.dir
    eq(linked.active({}), nil, "an environment without it is no such run")

    -- the spelling
    vim.fn.mkdir(pair.real .. "/box", "p")
    eq(
      linked.respell(pair, pair.real .. "/box"),
      pair.link .. "/box",
      "the real one gets the link's"
    )
    eq(linked.respell(pair, pair.link .. "/box"), pair.link .. "/box", "the link's stays")
    eq(linked.respell(pair, outside), outside, "a folder elsewhere stays")
    eq(
      linked.respell(pair, pair.real .. "x"),
      pair.real .. "x",
      "a name that only starts alike, too"
    )

    ok(linked.through(pair, pair.link .. "/box"), "a folder behind the link passes")
    local through, reason = linked.through(pair, pair.real .. "/box")
    eq(through, false, "the same folder by its real name does not")
    has(reason, "not below the link", "with the reason")

    -- the sandbox of a child
    local function sandbox_of(spec)
      return child.environment(spec)
    end
    local e = sandbox_of({ parent_env = {} })
    eq(
      e.sandbox:sub(1, #pair.link + 1),
      pair.link .. "/",
      "a child's sandbox lies behind the link, whatever environment its caller names"
    )
    eq(e.env[linked.ENV], pair.dir, "and the child knows the pair")
    e = sandbox_of({ parent_env = {}, isolate_home = true })
    eq(e.env[linked.ENV], pair.dir, "with an isolated home, too")
    e = sandbox_of({ base = pair.real .. "/box" })
    eq(
      e.sandbox:sub(1, #pair.link + 5),
      pair.link .. "/box/",
      "a base by its real name is respelled"
    )
    eq(
      linked.base(pair, nil, pair.link .. "/deep", function()
        return "/tmp"
      end),
      pair.link,
      "where the path is too long for a socket, the short place is the link and not /tmp"
    )
    eq(
      linked.base(pair, nil, pair.link .. "/testing-child-1-1/tmp/nvim.x/abc", function()
        return "/tmp"
      end),
      pair.link .. "/testing-child-1-1",
      "and for a child of a child its parent's sandbox"
    )
    eq(
      linked.base(pair, nil, outside, function(dir)
        return dir
      end),
      pair.link,
      "a runner whose own temp folder is elsewhere still puts its children behind the link"
    )

    -- the proof
    local missing, proven = pair:missing()
    eq({ #missing, proven }, { 0, 0 }, "no child yet: nobody is missed")
    local env = { [linked.ENV] = pair.dir }
    local good = assert(linked.expect(env, "TESTS/good_spec.lua"))
    write(pair.proofs .. "/" .. good .. ".have", '{"ok":true}')
    local silent = assert(linked.expect(env, "TESTS/silent_spec.lua"))
    vim.env[linked.ENV_CHILD] = silent
    local nested = assert(linked.expect(env, "an RPC editor"))
    vim.env[linked.ENV_CHILD] = nil
    write(pair.proofs .. "/" .. nested .. ".have", '{"ok":false,"why":"it is elsewhere"}')
    local never = assert(linked.expect(env, "TESTS/never_spec.lua"))
    linked.drop(env, never)
    missing, proven = pair:missing()
    eq(proven, 1, "the child with a good proof counts")
    eq(#missing, 2, "the others are missed, the one that never started is not")
    has(
      missing[2],
      "TESTS/silent_spec.lua: it never looked",
      "a child without a proof, by its name"
    )
    has(
      missing[1],
      "TESTS/silent_spec.lua > an RPC editor: it is elsewhere",
      "a child of a child, with the way to it"
    )
    -- killed: before it was up it ran nothing, afterwards it owes the proof like any other
    linked.drop(env, silent)
    linked.drop(env, nested)
    local function born(label, parent)
      vim.env[linked.ENV_CHILD] = parent
      local id = assert(linked.expect(env, label))
      vim.env[linked.ENV_CHILD] = nil
      return id
    end
    linked.killed(env, born("early"), { up = false, file = true })
    local cut = born("cut")
    linked.killed(env, cut, { up = true, file = true })
    write(pair.proofs .. "/" .. cut .. ".have", '{"ok":true}')
    born("orphan of a killed file", cut)
    local rpc = born("an RPC editor")
    linked.killed(env, rpc, { up = true, file = false })
    born("child of an RPC editor", rpc)
    local early
    missing, proven, early = pair:missing()
    eq(
      { proven, early },
      { 2, 2 },
      "killed early, and started by a file that was killed: let off, counted"
    )
    eq(#missing, 2, "the others are missed: " .. table.concat(missing, "; "))
    has(
      missing[1],
      "an RPC editor > child of an RPC editor",
      "ending an RPC editor excuses nobody below it"
    )
    has(missing[2], "an RPC editor: it never looked", "nor itself, once it was up")
    eq(linked.expect({}, "x"), nil, "outside such a run nobody owes a proof")

    local id, note_err = linked.expect({ [linked.ENV] = base .. "/gone" }, "x")
    eq(id, nil, "a proof that cannot be noted")
    ok(note_err, "is an error: the child must not start")

    -- what a run leaves behind: a link in the sandbox to a folder that is not the run's
    assert(uv.fs_symlink(outside, pair.real .. "/box/way-out", { dir = true, junction = true }))
    write(pair.real .. "/box/file.txt", "x")
  end)
  -- an editor that is not the one that made the pair removes nothing
  local pid = pair.pid
  pair.pid = pid + 1
  pair:close()
  local kept = uv.fs_lstat(pair.link) ~= nil
  pair.pid = pid
  pair:close()
  ok(passed, tostring(err))
  ok(kept, "only the process that made the pair removes it")
  eq(uv.fs_lstat(pair.dir), nil, "the pair is gone")
  eq(env_now(), before, "the environment is as it was")
  eq(vim.fn.readfile(outside .. "/keep.txt"), { "keep" }, "nothing was deleted through a link")
  ok(linked.current == current, "and no pair of this spec is current")

  -- a link somebody swapped in for the real folder is not followed either
  do
    local p = assert(linked.start({ places = { base } }))
    vim.fn.delete(p.real, "rf")
    assert(uv.fs_symlink(outside, p.real, { dir = true, junction = true }))
    p:close()
    eq(
      vim.fn.readfile(outside .. "/keep.txt"),
      { "keep" },
      "a real folder that became a link is left alone"
    )
  end

  -- two runs at once
  do
    local a = assert(linked.start({ places = { base } }))
    local b = assert(linked.start({ places = { base } }))
    local differ = a.dir ~= b.dir
    b:close()
    local a_there = uv.fs_lstat(a.link) ~= nil
    a:close()
    ok(differ and a_there, "every run has a pair of its own and removes only that one")
    eq(env_now(), before, "the environment is as it was")
  end

  -- ---------------------------------------------------------------- the switch
  local args_mod = require("testing.args")
  eq(assert(args_mod.parse({ "r" })).linked_tmp, false, "off by default")
  local args = assert(args_mod.parse({ "r", "--linked-tmp" }))
  eq(args.linked_tmp, true, "--linked-tmp")
  has(args_mod.usage(), "--linked-tmp", "the help names it")
  for _, other in ipairs({ "--watch", "--list", "--debug" }) do
    local parsed, problem = args_mod.parse({ "r", "--linked-tmp", other })
    eq(parsed, nil, "not with " .. other)
    has(problem, "--linked-tmp", "and the message names it")
  end
  has(require("testing.stamp.write").refuse(args), "--linked-tmp", "no stamp from such a run")

  local options = require("testing.run.options")
  eq(options.of({ args = args, project = {} }).linked_tmp, true, "the option of the run")
  local plain = options.of({ args = assert(args_mod.parse({ "r" })), project = {} })
  eq(plain.linked_tmp, nil, "no field without it: the options are part of every cache key")

  local cached = require("testing.run.cached")
  local ENVIRON = { PATH = "/usr/bin" }
  local normal = cached.child_env_lines(ENVIRON, {})
  ok(
    not vim.tbl_contains(normal, "#linked_tmp=true"),
    "without the switch the keys stay as they were"
  )
  local mode = cached.child_env_lines(ENVIRON, { linked_tmp = true })
  ok(vim.tbl_contains(mode, "#linked_tmp=true"), "with it they are others")
  local function in_pair(dir)
    return cached.child_env_lines({
      PATH = "/usr/bin",
      [linked.ENV] = dir,
      [linked.ENV_CHILD] = dir,
    }, { linked_tmp = true })
  end
  eq(
    in_pair("/tmp/tl-a"),
    mode,
    "the name of the pair is not in the key: the next run finds its results"
  )

  -- the command of the editor
  local flags = require("testing.bindings.usrcmds").child_flags({ ["linked-tmp"] = true })
  local argv = require("testing.bindings.child").build_argv("run", { root = "/x", flags = flags })
  ok(vim.tbl_contains(argv, "--linked-tmp"), ":Testing run --linked-tmp hands the switch on")

  vim.fn.delete(base, "rf")
end
