-- TESTS/testing/ci_train_spec.lua -- `testing ci train add|approve|revoke|status`: the slip, who may approve what, a
-- revocation, files that cannot be read, the document and its schema. Real git and ssh-keygen in the temp directory;
-- the list lies there too, and a git call that pushes or fetches ends the spec.
-- @cache-allow spawn

---@diagnostic disable: need-check-nil, missing-fields, duplicate-set-field

return function(H)
  local ok, eq = H.ok, H.eq
  local train = require("testing.ci.train")
  local store = require("testing.ci.train_store")

  local function has(text, part, msg)
    ok((text or ""):find(part, 1, true) ~= nil, ("%s: %s"):format(msg, tostring(text)))
  end

  local A = "aaaaaaaa-0000-4000-8000-000000000001" -- the author
  local B = "bbbbbbbb-0000-4000-8000-000000000002"
  local C = "cccccccc-0000-4000-8000-000000000003"
  local O = "dddddddd-0000-4000-8000-000000000004" -- the orchestrator
  local SHA = ("ab"):rep(20)

  -- ── the slip ──
  local slip, problem = store.parse_slip(table.concat({
    "```",
    "repo:       x.nvim",
    "commit:     " .. SHA:upper() .. "          base: " .. ("cd"):rep(20),
    "task:       x.nvim/a-slug",
    "needs:      lib.nvim@1234567, ui.nvim@" .. SHA,
    "tested:     Linux 0.12.2, 12:30:45",
    "not_tested: macOS",
    "reviewed:   ja",
    "risk:       niedrig",
    "note:       two",
    "            lines",
    "```",
  }, "\r\n"))
  ok(slip, "a slip: " .. tostring(problem))
  eq(
    { slip.repo, slip.commit, slip.base },
    { "x.nvim", SHA, ("cd"):rep(20) },
    "its commit and base"
  )
  eq(
    slip.needs,
    { { repo = "lib.nvim", sha = "1234567" }, { repo = "ui.nvim", sha = SHA } },
    "what it needs"
  )
  eq({ slip.risk, slip.note }, { "low", "two lines" }, "its risk, and a line that goes on")
  eq(slip.tested, "Linux 0.12.2, 12:30:45", "a version and a time are no address")
  for _, fine in ipairs({ "log 2026-12-25-10-30-45", "0.12.2.1", "std::decay", "a::b", "e2e::x9" }) do
    eq(store.private(fine), nil, fine .. " is no address")
  end

  local function risk_of(repo, risk)
    local s = store.parse_slip(("repo: %s\ncommit: %s\nrisk: %s"):format(repo, SHA, risk))
    return s and s.risk
  end
  eq(risk_of("x.nvim", ""), "high", "without a risk it is high")
  for _, repo in ipairs({ "lib.nvim", "appkit", "testing.nvim", "Appkit", "LIB.nvim" }) do
    eq(risk_of(repo, "niedrig"), "high", repo .. " is always high")
  end

  local head = ("repo: x.nvim\ncommit: %s\n"):format(SHA)
  for what, text in pairs({
    ["a short SHA"] = "repo: x.nvim\ncommit: abc1234",
    ["no repository"] = "commit: " .. SHA,
    ["a path as repository"] = "repo: ../x\ncommit: " .. SHA,
    ["a dot as repository"] = "repo: ..\ncommit: " .. SHA,
    ["an unknown field"] = head .. "approved: yes",
    ["a field twice"] = head .. "commit: " .. SHA,
    ["an unknown risk"] = head .. "risk: none",
    ["a need without a SHA"] = head .. "needs: lib.nvim",
    ["prose"] = "please land this",
    ["a long note"] = head .. "note: " .. ("x"):rep(store.MAX_TEXT + 1),
  }) do
    ok(store.parse_slip(text) == nil, what .. " is refused")
  end
  for what, text in pairs({
    ["an IP address"] = "ran on 192.0.2.10",
    ["an IP address v6"] = "ran on 2001:db8:0:0:1",
    ["an IP address v6, short"] = "ran on 2001:db8::1",
    ["a path of an account"] = "log in C:\\Users\\somebody\\x.log",
    ["a home"] = "log in /home/somebody/x.log",
    ["a MAC address"] = "02:00:00:00:00:01",
    ["a Tailnet name"] = "box.tail1234.ts.net",
    ["an e-mail address"] = "ask a@example.com",
    ["a link"] = "see https://example.com/x",
  }) do
    local s, why = store.parse_slip(head .. "note: " .. text)
    ok(s == nil, what .. " does not get into the list")
    has(why, "does not belong in the list", what)
  end

  -- ── the arguments ──
  for what, argv in pairs({
    ["no verb"] = {},
    ["an unknown verb"] = { "push" },
    ["add without a slip"] = { "add" },
    ["approve without an entry"] = { "approve" },
    ["two entries"] = { "revoke", "a", "b" },
    ["a flag of another verb"] = { "approve", "a", "--reason=x" },
    ["an author by name"] = { "add", "--slip=-", "--author=somebody" },
    ["an address as name"] = { "approve", "a", "--by=a@example.com" },
    ["a remote that is an option"] = { "add", "--slip=-", "--remote=--upload-pack=x" },
  }) do
    ok(train.parse(argv) == nil, what .. " is refused")
  end

  -- ── who has to approve ──
  local function entry(risk, marks)
    local s = {
      v = 1,
      id = "x.nvim-" .. SHA:sub(1, 12) .. "-012345",
      lane = "0123456789",
      repo = "x.nvim",
      branch = "main",
      commit = SHA,
      base = ("cd"):rep(20),
      risk = risk,
      needs = {},
      author = A,
      added = { at = "2026-01-01T00:00:00Z", by = "a" },
    }
    local e = { dir = "", slip = s, marks = {} }
    for _, m in ipairs(marks) do
      e.marks[#e.marks + 1] = {
        orchestrator = m[1] == O,
        kind = m[2] or "approve",
        commit = m[3] or SHA,
        session = m[1],
        by = m[1]:sub(1, 1),
        at = "2026-01-01T00:00:00Z",
      }
    end
    return e
  end
  for _, c in ipairs({
    -- risk, marks, orchestrator, approved?
    { "low", {}, O, false },
    { "low", { { A } }, O, true },
    { "normal", { { A } }, O, false },
    { "normal", { { B } }, O, true },
    { "normal", { { B } }, nil, true },
    { "high", { { B } }, O, false },
    { "high", { { B }, { C } }, O, false },
    { "high", { { O } }, O, false },
    { "high", { { O }, { O } }, O, false },
    { "high", { { O }, { A } }, O, false },
    { "high", { { O }, { B } }, O, true },
    { "high", { { O }, { B } }, nil, false },
    { "high", { { A }, { B } }, A, false },
    -- another commit, a revocation, and an approval after it
    { "low", { { B, "approve", ("ef"):rep(20) } }, O, false },
    { "low", { { B }, { C, "revoke" } }, O, false },
    { "low", { { B }, { C, "revoke" }, { B } }, O, true },
    { "high", { { O }, { B, "revoke" }, { B } }, O, false },
  }) do
    local e = entry(c[1], c[2])
    local state = store.state(e, { orchestrator = c[3] })
    eq(state == "approved", c[4], ("%s: %s"):format(state, vim.inspect({ c[1], c[2], c[3] })))
  end
  -- an approval given before its session was the orchestrator does not count as the orchestrator's
  local early = entry("high", { { O }, { B } })
  early.marks[1].orchestrator = false
  eq(store.state(early, { orchestrator = O }), "waiting", "approved before being named")
  early.marks[1].orchestrator = nil
  eq(store.state(early, { orchestrator = O }), "waiting", "... and a mark that says nothing")
  local _, why = store.state(entry("high", { { O }, { B } }), {})
  has(why, "orchestrator named on this machine", "without an orchestrator it says why")

  local function alive()
    return true
  end
  local function dead()
    return false
  end
  -- a revocation of the orchestrator is lifted by the orchestrator alone (POOL-05)
  for what, c in pairs({
    ["another's approval"] = { { { B }, { O, "revoke" }, { B } }, "revoked" },
    ["another's after another's revocation"] = {
      { { O, "revoke" }, { C, "revoke" }, { B } },
      "revoked",
    },
    ["the orchestrator's approval"] = { { { O, "revoke" }, { O } }, "approved" },
    ["a revocation of somebody else"] = { { { C, "revoke" }, { B } }, "approved" },
  }) do
    local held = entry("normal", c[1])
    eq(store.state(held, { orchestrator = O }), c[2], "revocation: " .. what)
  end
  do
    local later = entry("normal", { { O, "revoke" }, { C, "revoke" } })
    local _, holds = store.standing(later, O)
    eq(holds and holds.session, O, "the orchestrator's revocation is the one that holds")
    -- what the giver was is written with the revocation: a configuration changed since then lifts nothing
    local noted = entry("normal", { { O, "revoke" }, { B } })
    noted.marks[1].orchestrator = true
    local old = entry("normal", { { C, "revoke" }, { B } })
    old.marks[1].orchestrator = nil
    eq(store.state(old, { orchestrator = O }), "revoked", "a mark that says nothing holds")
    eq(store.state(old, {}), "revoked", "... whatever the configuration says")
    -- an approval of somebody who is named the orchestrator only now lifts nothing
    local renamed = entry("normal", { { O, "revoke" }, { B } })
    eq(store.state(renamed, { orchestrator = B }), "revoked", "another orchestrator since then")
    eq(store.state(noted, { orchestrator = C }), "revoked", "noted as the orchestrator's")
    eq(store.state(noted, {}), "revoked", "... also with no orchestrator named")
  end

  local going = entry("low", { { A }, { B, "revoke" } })
  going.run = { v = 1, state = "pushing", pid = 1 }
  eq(
    { store.state(going, { alive = alive }) },
    { "running", "revoked too late: the push runs" },
    ""
  )
  eq(store.state(going, { alive = dead }), "revoked", "a dead push does not hide the revocation")
  going.run.state = "landed"
  eq(store.state(going, {}), "landed", "what landed is landed")

  -- ── the voluntary fields of a hand-over slip (POOL-03) ──
  do
    local s, refused = store.parse_slip(
      ("repo: x.nvim\ncommit: %s\nmachine: the big one\nagent: w17\nmodel: sonnet"):format(SHA)
    )
    ok(s ~= nil, "machine, agent and model are fields: " .. tostring(refused))
    eq(
      { s and s.machine, s and s.agent, s and s.model },
      { "the big one", "w17", "sonnet" },
      "kept"
    )
  end

  -- ── the order of arrival, also within one second ──
  do
    local home = vim.fn.tempname()
    local lane = "0123456789"
    local function arrived(commit)
      local s = entry("low", {}).slip
      s.commit, s.lane = commit, lane
      s.id = store.id(s)
      return s
    end
    local one, two = arrived(("12"):rep(20)), arrived(("34"):rep(20))
    -- the one that came first has the id that sorts last, so the id cannot stand in for the arrival
    if one.id < two.id then
      one, two = two, one
    end
    one.added.order, two.added.order = 1, 2
    local dir = store.dir(home, one.repo, lane)
    ok(store.add(dir, two), "the later one is written first")
    ok(store.add(dir, one), "... then the earlier one")
    local ids = {}
    for _, e in ipairs(store.all(home)) do
      ids[#ids + 1] = e.slip.id
    end
    eq(ids, { one.id, two.id }, "the list is in the order of arrival")
    vim.fn.delete(home, "rf")
  end

  -- ── the command, on real git ──
  local kg = vim.fn.exepath("ssh-keygen")
  if kg == "" then
    print("n/a  ci train: no ssh-keygen on this machine")
    return
  end
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-train-spec"
  local root, home, conf = base .. "/x.nvim", base .. "/state", base .. "/config"
  vim.fn.mkdir(root, "p")
  vim.fn.mkdir(conf .. "/testing", "p")
  for _, name in ipairs({ "device", "stranger" }) do
    local key = base .. "/" .. name
    local r = vim.system({ kg, "-q", "-t", "ed25519", "-N", "", "-C", name, "-f", key }):wait()
    ok(r.code == 0, "ssh-keygen: a key " .. name)
  end
  vim.fn.writefile(
    { 'd@d namespaces="git" ' .. vim.fn.readfile(base .. "/device.pub")[1] },
    base .. "/allowed_signers"
  )
  local function gitconfig(key)
    vim.fn.writefile({
      "[user]",
      "  name = t",
      "  email = t@t",
      "  signingkey = " .. base .. "/" .. key .. ".pub",
      "[gpg]",
      "  format = ssh",
      "[core]",
      "  autocrlf = false",
    }, base .. "/gitconfig")
  end
  gitconfig("device")
  local saved = { env = {}, deps = train.deps }
  for name, value in pairs({
    GIT_CONFIG_GLOBAL = base .. "/gitconfig",
    GIT_CONFIG_NOSYSTEM = "1",
    TESTING_ALLOWED_SIGNERS = base .. "/allowed_signers",
  }) do
    saved.env[name] = vim.env[name] or false
    vim.env[name] = value
  end

  local real, calls = saved.deps.git, {}
  local who, role, stdin = A, "default", ""
  train.deps = {
    git = function(dir, a)
      calls[#calls + 1] = table.concat(a, " ")
      for _, word in ipairs(a) do
        assert(word ~= "push" and word ~= "fetch", "the list never talks to a remote")
      end
      return real(dir, a)
    end,
    home = function()
      return home
    end,
    getenv = function(name)
      return ({ CLAUDE_CODE_SESSION_ID = who, XDG_CONFIG_HOME = conf })[name]
    end,
    role = function()
      return role
    end,
    stdin = function()
      return stdin
    end,
  }
  local function call(session, argv)
    who = session
    local said = {}
    local function out(s)
      said[#said + 1] = s
    end
    return train.main(argv, { out = out, err = out }), table.concat(said, "\n")
  end

  local fine, err = pcall(function()
    local function g(...)
      local c, o, e = real(root, { ... })
      ok(c == 0, ("git %s: %s"):format(table.concat({ ... }, " "), e))
      return vim.trim(o)
    end
    local function commit(text)
      vim.fn.writefile({ text }, root .. "/a.txt")
      g("add", "a.txt")
      g("commit", "-q", "--no-verify", "-m", text)
      return g("rev-parse", "HEAD")
    end
    g("init", "-q", "-b", "main")
    g("remote", "add", "origin", "https://example.invalid/somebody/x.nvim.git")
    local first = commit("one")
    g("update-ref", "refs/remotes/origin/main", first)
    local second = commit("two")
    local third = commit("three")
    local fourth = commit("four")
    local before = g("for-each-ref") .. g("status", "--porcelain")

    local function add(session, sha, more, extra)
      stdin = ("repo: x.nvim\ncommit: %s\n%s"):format(sha, more or "")
      return call(session, vim.list_extend({ "add", "--slip=-", "--root=" .. root }, extra or {}))
    end
    local function lane_of(branch)
      local lane = require("testing.ci.land_queue").lane_name(root, "origin", branch, real)
      return (lane:gsub("^land%-", ""))
    end
    local lane = lane_of("main")
    local id = ("x.nvim-%s-%s"):format(second:sub(1, 12), lane:sub(1, 6))
    local list = store.dir(home, "x.nvim", lane)

    -- ── add ──
    local code, said = call(A, { "status" })
    eq(code, 0, "no list yet is an empty one: " .. said)
    code, said = add(A, first)
    eq(code, train.EXIT_REFUSED, "a commit that is on the target: " .. said)
    code, said = add(A, SHA)
    eq(code, train.EXIT_REFUSED, "a commit nobody has: " .. said)
    code, said = add(A, second, "base: " .. third)
    eq(code, train.EXIT_REFUSED, "a base that is not below it: " .. said)
    stdin = "repo: y.nvim\ncommit: " .. second
    code, said = call(A, { "add", "--slip=-", "--root=" .. root })
    eq(code, train.EXIT_REFUSED, "a slip of another repository")
    has(said, "this is a checkout of x.nvim", "... says so")
    code, said = add(A, second, "risk: normal\nneeds: lib.nvim@1234567\nnote: n")
    eq(code, 0, "add: " .. said)
    has(said, id .. " is on the list, risk normal", "add says the id")
    local file = list .. "/" .. id .. ".slip.json"
    local text = table.concat(vim.fn.readfile(file), "\n")
    eq(vim.json.decode(text).base, first, "the base is the common commit with the target")
    ok(
      type(vim.json.decode(text).added.order) == "number",
      "a slip says where it stands in its second"
    )
    code, said = add(B, second, "risk: low")
    eq(code, train.EXIT_REFUSED, "the same commit again: " .. said)
    eq(table.concat(vim.fn.readfile(file), "\n"), text, "... and the slip is as it was")

    stdin = "repo: X.Nvim\ncommit: " .. second
    code, said = call(B, { "add", "--slip=-", "--root=" .. root })
    eq(code, train.EXIT_REFUSED, "the same commit, the repository spelled another way: " .. said)
    has(said, id .. " is on the list already", "... is the same entry")

    -- ── approve ──
    code, said = call(A, { "approve", id, "--root=" .. root })
    eq(code, 0, "the author may say so: " .. said)
    has(said, "it still lacks: an approval of a session that is not the author's", "... but alone")
    role = "workstation"
    code = call(B, { "approve", id, "--root=" .. root })
    eq(code, train.EXIT_REFUSED, "not on the workstation")
    role = "default"
    gitconfig("stranger")
    code, said = call(B, { "approve", id, "--root=" .. root })
    eq(code, train.EXIT_REFUSED, "not with a key the registry lacks: " .. said)
    has(said, "not one of the registry", "... says why")
    gitconfig("device")
    eq(call(B, { "approve", "x.nvim-000000000000", "--root=" .. root }), train.EXIT_REFUSED, "none")
    eq(call(B, { "approve", second:sub(1, 6), "--root=" .. root }), train.EXIT_REFUSED, "too short")
    local function doc()
      local c, s = call(B, { "status", "--json" })
      return vim.json.decode(s), c, s
    end
    eq(doc().entries[1].state, "waiting", "none of these counted")
    code, said = call(B, { "approve", second:sub(1, 9), "--root=" .. root, "--by=B" })
    eq(code, 0, "approve: " .. said)
    has(said, second, "approve names the full SHA")
    has(said, "nothing is missing", "... and that it is enough")

    -- ── the document ──
    local d, dcode, dtext = doc()
    eq(dcode, 0, "status")
    local schema = require("testing.export.schema")
    local plugin = require("testing.export").PLUGIN_ROOT
    local rules =
      schema.load(plugin .. "/schemas/testing-land-train/1/testing-land-train.schema.json")
    local valid, problems = schema.validate(rules, d)
    ok(valid, "the document keeps its schema: " .. vim.inspect(problems))
    local e = d.entries[1]
    eq({ e.id, e.state, e.risk, e.commit }, { id, "approved", "normal", second }, "the entry")
    eq(e.needs, { { repo = "lib.nvim", sha = "1234567" } }, "... with what it needs")
    eq({ #e.approvals, e.approvals[2].by }, { 2, "B" }, "... and who approved")
    for _, secret in ipairs({ A, B, "example.invalid", "somebody", "://" }) do
      ok(not dtext:find(secret, 1, true), "the document has no " .. secret)
    end
    ok(dtext:find('"problems":[]', 1, true), "an empty list is one: " .. dtext)

    -- ── a new commit is a new entry ──
    code, said = add(A, third, "risk: high\nbase: " .. second)
    eq(code, 0, "a commit on top of an entry: " .. said)
    has(said, "an orchestrator named on this machine", "high needs an orchestrator")
    eq({ doc().entries[2].state, doc().orchestrator_named }, { "waiting", false }, "it waits")
    local config = conf .. "/testing/land-train.json"
    for what, bad in pairs({ ["no JSON"] = "{", ["no session"] = '{"orchestrator":"terminal"}' }) do
      vim.fn.writefile({ bad }, config)
      local c
      d, c = doc()
      eq({ c, d.orchestrator_named, #d.problems }, { train.EXIT_INFRA, false, 1 }, what)
    end
    -- a revocation written while the configuration cannot be read holds like the orchestrator's
    eq(call(C, { "revoke", third, "--reason=stop" }), 0, "revoked with a broken configuration")
    vim.fn.writefile({ ('{ "orchestrator": "%s" }'):format(O) }, config)
    do
      local state = doc().entries[2]
      eq(state.state, "revoked", "... it is revoked")
      local marks = vim.json.decode(
        table.concat(vim.fn.readfile(list .. "/" .. state.id .. ".approval.json"), "\n")
      ).marks
      eq(marks[#marks].kind, "revoke", "... the mark is the last one")
      eq(marks[#marks].orchestrator, nil, "... and does not say who it was")
    end
    eq(call(O, { "approve", third, "--root=" .. root }), 0, "the orchestrator approves")
    eq(doc().entries[2].state, "waiting", "... alone it is not enough")
    eq(call(B, { "approve", third, "--root=" .. root }), 0, "a second session")
    e = doc().entries[2]
    eq({ e.state, e.approvals[1].orchestrator, e.approvals[2].orchestrator }, {
      "approved",
      true,
      false,
    }, "now it is")

    -- an orchestrator that adds without --author is the author, and only the same add with --author corrects that
    code, said = add(O, fourth, "risk: high\nbase: " .. third)
    eq(code, 0, "added by the orchestrator: " .. said)
    has(said, "an author who is not the orchestrator", "... it says what to do")
    code, said = add(O, fourth, "risk: high\nbase: " .. third)
    eq(code, train.EXIT_REFUSED, "without --author it stays as it is: " .. said)
    code, said = add(C, fourth, "risk: high\nbase: " .. third, { "--author=" .. C })
    eq(code, train.EXIT_REFUSED, "another session does not correct it: " .. said)
    eq(call(C, { "approve", fourth, "--root=" .. root }), 0, "approved before the correction")
    code, said =
      add(O, fourth, "risk: high\nbase: " .. third .. "\nnote: new", { "--author=" .. B })
    eq(code, 0, "corrected: " .. said)
    has(said, "the approval of the orchestrator", "... it says what it lacks")
    ok(not said:find("second session", 1, true), "... and not what is there: " .. said)
    local corrected = ("%s/x.nvim-%s-%s.slip.json"):format(list, fourth:sub(1, 12), lane:sub(1, 6))
    local now_there = vim.json.decode(table.concat(vim.fn.readfile(corrected), "\n"))
    eq({ now_there.author, now_there.note }, { B, nil }, "... the author and nothing else")
    ok(not said:find("an author who is not", 1, true), "... and no longer blocked: " .. said)
    code, said = add(O, fourth, "risk: high\nbase: " .. third, { "--author=" .. C })
    eq(code, train.EXIT_REFUSED, "an author that is set is not replaced: " .. said)
    os.remove(("%s/x.nvim-%s-%s.slip.json"):format(list, fourth:sub(1, 12), lane:sub(1, 6)))

    -- ── revoke ──
    code, said = call(C, { "revoke", id, "--reason=not yet" })
    eq(code, 0, "revoke: " .. said)
    has(said, "it does not land", "... is clear")
    e = doc().entries[1]
    eq({ e.state, e.reason, #e.approvals }, { "revoked", "not yet", 0 }, "revoked, with the reason")
    local id3 = ("x.nvim-%s-%s"):format(third:sub(1, 12), lane:sub(1, 6))
    local run = list .. "/" .. id3 .. ".run.json"
    vim.fn.writefile({ ('{"v":1,"state":"pushing","pid":%d}'):format(vim.uv.os_getpid()) }, run)
    code, said = call(C, { "revoke", id3 })
    eq(code, train.EXIT_REFUSED, "a push that runs is not stopped: " .. said)
    has(said, "too late", "... and it says so")
    vim.fn.writefile({ '{"v":1,"state":"landed"}' }, run)
    eq(call(C, { "revoke", id3 }), train.EXIT_REFUSED, "nor one that landed")
    eq(call(B, { "approve", id3, "--root=" .. root }), train.EXIT_REFUSED, "nothing to approve")
    os.remove(run)
    eq(doc().entries[2].state, "revoked", "the revocation of a late moment stands")

    -- ── files that cannot be read ──
    code, said = call(B, { "approve", id, "--root=" .. root })
    eq(code, 0, "approved again after a revocation")
    has(said, "this lifts the revocation by session cccccccc", "... and says whose it lifts")
    has(said, ": not yet", "... with its reason")
    -- a revocation that comes while the approval still signs: the approval does not lift it
    local no_key = train.no_key
    train.no_key = function(dir)
      eq(call(C, { "revoke", id, "--reason=stop" }), 0, "revoked in between")
      who = B
      return no_key(dir)
    end
    code, said = call(B, { "approve", id, "--root=" .. root })
    train.no_key = no_key
    eq(code, train.EXIT_REFUSED, "an approval that did not see the revocation is refused: " .. said)
    has(said, "revoked meanwhile, nothing approved", "... and says so")
    eq(doc().entries[1].state, "revoked", "... the revocation stands")
    eq(call(B, { "approve", id, "--root=" .. root }), 0, "the next one has seen it")
    eq(call(O, { "revoke", id, "--reason=halt" }), 0, "the orchestrator revokes")
    code, said = call(B, { "approve", id, "--root=" .. root })
    eq(code, train.EXIT_REFUSED, "another's approval does not lift it: " .. said)
    has(said, "stays revoked", "... and says so")
    ok(not said:find("nothing is missing", 1, true), "... and nothing else: " .. said)
    eq(doc().entries[1].state, "revoked", "... it is revoked")
    local marks = vim.json.decode(
      table.concat(vim.fn.readfile(list .. "/" .. id .. ".approval.json"), "\n")
    ).marks
    local revoked = vim.tbl_filter(function(m)
      return m.kind == "revoke"
    end, marks)
    eq(revoked[#revoked].orchestrator, true, "... and the mark notes who it was")
    eq(call(O, { "approve", id, "--root=" .. root }), 0, "the orchestrator lifts it")

    -- one commit for two targets: two entries, and each can be named
    code, said = add(A, second, "risk: normal\nbase: " .. first, { "--branch=next" })
    eq(code, 0, "the same commit for another branch: " .. said)
    local id_next = ("x.nvim-%s-%s"):format(second:sub(1, 12), lane_of("next"):sub(1, 6))
    ok(id_next ~= id, "it has an id of its own")
    code, said = call(C, { "revoke", second })
    eq(code, train.EXIT_REFUSED, "the commit names both")
    has(said, id_next .. " (next)", "... and the answer their ids")
    eq(call(C, { "revoke", id_next }), 0, "revoked by its id")
    local states = {}
    for _, one in ipairs(doc().entries) do
      states[one.id] = one.state
    end
    eq({ states[id], states[id_next] }, { "approved", "revoked" }, "... and only that one")
    ok(schema.validate(rules, (doc())), "both ids keep the schema")
    vim.fn.delete(store.dir(home, "x.nvim", lane_of("next")), "rf")
    eq(doc().entries[1].state, "approved", "... and that counts")
    local approval = list .. "/" .. id .. ".approval.json"
    local good = vim.fn.readfile(approval)
    for what, bad in pairs({
      ["half a file"] = '{"v":1,"marks":[{"kind":"appr',
      ["an empty file"] = "",
      ["another version"] = '{"v":2,"marks":[]}',
      ["a mark that is none"] = '{"v":1,"marks":[{"kind":"approve"}]}',
      ["a mark without a time"] = ('{"v":1,"marks":[{"kind":"approve","commit":"%s","session":"%s","by":"B"}]}'):format(
        second,
        B
      ),
    }) do
      vim.fn.writefile({ bad }, approval)
      e = doc().entries[1]
      eq(e.state, "waiting", what .. " is no approval")
      eq(call(B, { "approve", id, "--root=" .. root }), train.EXIT_INFRA, what .. ": not on top")
      eq(table.concat(vim.fn.readfile(approval), "\n"), bad, what .. ": left as it is")
    end
    eq(call(B, { "revoke", id }), 0, "a revocation works on a broken file")
    eq(doc().entries[1].state, "revoked", "... and stands")
    vim.fn.writefile(good, approval)
    eq(doc().entries[1].state, "approved", "the good file again")
    vim.fn.writefile({ "{" }, list .. "/" .. id .. ".run.json")
    eq(doc().entries[1].state, "waiting", "a broken progress is no approval either")
    code, said = call(C, { "revoke", id })
    eq(code, train.EXIT_INFRA, "a revocation beside a broken progress: " .. said)
    has(said, "whether its push runs is not known", "... promises nothing")
    vim.fn.writefile(good, approval)
    os.remove(list .. "/" .. id .. ".run.json")
    -- a slip somebody edited by hand: named, and it ends no command
    local whole = table.concat(vim.fn.readfile(file), "\n")
    for what, change in pairs({
      ["added without by"] = function(s)
        s.added.by = nil
      end,
      ["added without at"] = function(s)
        s.added.at = nil
      end,
      ["a need without repo"] = function(s)
        s.needs[1].repo = nil
      end,
      ["a need without sha"] = function(s)
        s.needs[1].sha = nil
      end,
      ["needs that are no list"] = function(s)
        s.needs = { repo = "x", sha = "1234567" }
      end,
      ["a note that is no text"] = function(s)
        s.note = { "x" }
      end,
    }) do
      local s = vim.json.decode(whole)
      change(s)
      vim.fn.writefile({ vim.json.encode(s) }, file)
      local c, plain = call(B, { "status" })
      eq(c, train.EXIT_INFRA, what .. ": " .. plain)
      has(plain, id .. ": the slip is not one", what .. " is named")
      has(plain, id3, what .. ": ... and the other entry is still shown")
    end
    vim.fn.writefile({ whole }, file)
    vim.fn.writefile({ '{"v":1,"state":"red","reason":{}}' }, list .. "/" .. id .. ".run.json")
    eq(call(B, { "status" }), 0, "a reason that is no text ends nothing")
    eq(doc().entries[1].state, "waiting", "... and is no approval")
    os.remove(list .. "/" .. id .. ".run.json")
    vim.fn.writefile({ "{" }, file)
    d, dcode = doc()
    eq({ #d.entries, #d.problems, dcode }, { 1, 1, train.EXIT_INFRA }, "a broken slip is told")
    code, said = call(C, { "revoke", id })
    eq(code, train.EXIT_REFUSED, "a broken slip: nothing to revoke")
    has(said, "the slip cannot be read", "... and it is not called missing")
    code, said = call(C, { "revoke", second })
    eq(code, train.EXIT_REFUSED, "a broken slip by its full SHA: " .. said)
    has(said, "the slip cannot be read", "... also by the full SHA")
    -- a slip that was edited by hand holds anything: it is named, it ends no command
    vim.fn.writefile({ (whole:gsub('"commit":"%x+"', '"commit":123')) }, file)
    d, dcode = doc()
    eq({ #d.problems, dcode }, { 1, train.EXIT_INFRA }, "a commit that is no text is told")

    eq(g("for-each-ref") .. g("status", "--porcelain"), before, "no branch and no file is changed")
    ok(#calls > 0, "the git of the spec was the one asked")
  end)

  train.deps = saved.deps
  for name, value in pairs(saved.env) do
    vim.env[name] = value or nil
  end
  vim.fn.delete(base, "rf")
  ok(fine, tostring(err))
end
