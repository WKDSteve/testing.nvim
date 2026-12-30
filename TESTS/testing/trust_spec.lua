-- TESTS/testing/trust_spec.lua -- workspace trust (`testing.trust`, docs/CONFIG.md "Workspace trust"): the store is
-- untrusted data (SEC-33: every hostile shape is no trust and never an error), a changed `.testing.lua` is a new
-- question, roots are compared resolved (SEC-40), CI / TESTING_TRUST / TESTING_TRUST_ROOTS decide as documented, the
-- gate is armed by the entry only and `--trust` stores, and `testing trust list|check|add|revoke` behave as documented.

---@diagnostic disable: missing-fields
-- the case body is the guard: an assertion before each use proves the value, and a nil raises and fails the case
---@diagnostic disable: need-check-nil

return function(H)
  local trust = require("testing.trust")
  local eq, ok, has = H.eq, H.ok, H.has

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-trust"
  vim.fn.mkdir(base, "p")
  local store = base .. "/state/trust.json"
  local proj = base .. "/proj"
  vim.fn.mkdir(proj, "p")
  local cfg_file = proj .. "/.testing.lua"
  -- a spec, so that `list` has something to list (it never runs it)
  local spec_file = proj .. "/TESTS/a_spec.lua"

  ---@param path string
  ---@param text string
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  ---@param extra? table
  ---@return Testing.Trust.Ctx
  local function ctx(extra)
    return vim.tbl_extend("force", { env = {}, store = store }, extra or {})
  end

  -- the list separator of TESTING_TRUST_ROOTS on this OS (like PATH)
  local sep = vim.fn.has("win32") == 1 and ";" or ":"

  local ok_all, err = pcall(function()
    -- --------------------------------------------------------------- nothing trusted: unknown
    local d = trust.decide(proj, ctx())
    eq(d.trusted, false, "an empty store trusts nothing")
    eq(d.why, "unknown", "an empty store: unknown")

    -- --------------------------------------------------------------- environment
    eq(trust.decide(proj, ctx({ env = { CI = "true" } })).how, "ci", "CI=true trusts")
    eq(trust.decide(proj, ctx({ env = { CI = "1" } })).how, "ci", "CI=1 trusts")
    eq(trust.decide(proj, ctx({ env = { CI = "false" } })).trusted, false, "CI=false does not")
    eq(trust.decide(proj, ctx({ env = { CI = "0" } })).trusted, false, "CI=0 does not")
    eq(trust.decide(proj, ctx({ env = { CI = "" } })).trusted, false, "an empty CI does not")
    eq(trust.decide(proj, ctx({ env = { TESTING_TRUST = "1" } })).how, "env", "TESTING_TRUST=1")
    eq(
      trust.decide(proj, ctx({ env = { TESTING_TRUST = "yes" } })).trusted,
      false,
      "only TESTING_TRUST=1 trusts"
    )
    eq(
      trust.decide(proj, ctx({ env = { TESTING_TRUST_ROOTS = "/nowhere" .. sep .. base } })).how,
      "root",
      "a directory of TESTING_TRUST_ROOTS trusts what is below it"
    )
    local rel =
      trust.decide(proj, ctx({ env = { TESTING_TRUST_ROOTS = "." .. sep .. "relative/dir" } }))
    eq(rel.trusted, false, "relative entries of TESTING_TRUST_ROOTS never trust (cwd-dependent)")
    eq(#rel.notes, 2, "each dropped relative entry is named")
    eq(
      trust.split_roots("C:/a;D:/b", { is_win = true }),
      { "C:/a", "D:/b" },
      "Windows separates TESTING_TRUST_ROOTS with ';' (a drive colon stays)"
    )
    -- a network folder in either spelling is the same root; nothing here touches the network
    local unc, unc_dropped = trust.split_roots(
      [[\\invented\share\repos;//invented/share/repos;\single;relative\dir;\\?\C:\x;\\.\pipe\y;\\lonely]],
      { is_win = true }
    )
    eq(
      unc,
      { "//invented/share/repos", "//invented/share/repos" },
      "\\\\server\\share is what //server/share is"
    )
    eq(#unc_dropped, 5, "a single backslash, a relative, a device path and a bare server stay out")
    eq(
      #trust.split_roots([[\\invented\share]], { is_win = false }),
      0,
      "only Windows writes network paths with backslashes"
    )
    eq(
      trust.decide(proj, ctx({ env = { TESTING_TRUST_ROOTS = base .. "-sibling" } })).trusted,
      false,
      "a sibling with the same prefix is not below the root"
    )

    -- --------------------------------------------------------------- add, hash, changed, revoke
    put(cfg_file, "return { plugin = 'p' }\n")
    local added, key = trust.add(proj, ctx())
    ok(added, "add: " .. tostring(key))
    d = trust.decide(proj, ctx())
    eq(d.how, "store", "a stored root with the same .testing.lua is trusted")
    put(cfg_file, "return { plugin = 'q' }\n")
    d = trust.decide(proj, ctx())
    eq(d.trusted, false, "a changed .testing.lua is a new question")
    eq(d.why, "changed", "the reason is the change")
    has(trust.refusal(proj, d), "changed since it was trusted", "the refusal names the change")
    os.remove(cfg_file)
    eq(trust.decide(proj, ctx()).why, "changed", "a removed .testing.lua is a change too")
    ok(trust.add(proj, ctx()), "trusted without a .testing.lua")
    eq(trust.decide(proj, ctx()).how, "store", "trusted as 'none'")
    put(cfg_file, "return {}\n")
    eq(trust.decide(proj, ctx()).why, "changed", "a .testing.lua that appears later is a change")
    ok(trust.add(proj, ctx()), "re-add")
    eq(#trust.read(store), 1, "add replaces the entry of the same root, never a second one")
    local rok, n = trust.revoke(proj, ctx())
    eq({ rok, n }, { true, 1 }, "revoke removes the entry")
    eq(trust.decide(proj, ctx()).why, "unknown", "revoked: not trusted any more")
    eq(select(2, trust.revoke(proj, ctx())), 0, "revoking again removes nothing")

    -- --------------------------------------------------------------- resolved paths (SEC-40)
    local link = base .. "/link"
    if vim.uv.fs_symlink(proj, link, { junction = true }) then
      ok(trust.add(link, ctx()), "trusted through a link")
      eq(trust.decide(proj, ctx()).how, "store", "the real path is trusted: the key is resolved")
      eq(trust.read(store)[1].root, trust.key(proj), "the stored key is the resolved root")
      trust.revoke(proj, ctx())
    end

    -- --------------------------------------------------------------- hostile store contents (SEC-33)
    local real_hash = trust.hash(proj)
    local real_key = trust.key(proj)
    local hostile = {
      { "not JSON", "{{{" },
      { "an array", "[1,2,3]" },
      { "a string", '"x"' },
      { "null", "null" },
      {
        "another version",
        vim.json.encode({ v = 2, entries = { { root = real_key, hash = real_hash } } }),
      },
      { "no version", vim.json.encode({ entries = { { root = real_key, hash = real_hash } } }) },
      { "entries a string", vim.json.encode({ v = 1, entries = "all" }) },
      {
        "a wildcard hash",
        vim.json.encode({ v = 1, entries = { { root = real_key, hash = "*" } } }),
      },
      {
        "an upper-case hash",
        vim.json.encode({ v = 1, entries = { { root = real_key, hash = real_hash:upper() } } }),
      },
      {
        "a short hash",
        vim.json.encode({ v = 1, entries = { { root = real_key, hash = "abc" } } }),
      },
      {
        "a relative root",
        vim.json.encode({ v = 1, entries = { { root = ".", hash = real_hash } } }),
      },
      {
        "a root with a newline",
        vim.json.encode({ v = 1, entries = { { root = real_key .. "\n", hash = real_hash } } }),
      },
      {
        "a root that is a list",
        vim.json.encode({ v = 1, entries = { { root = { real_key }, hash = real_hash } } }),
      },
      {
        "a negative time",
        vim.json.encode({ v = 1, entries = { { root = real_key, hash = real_hash, added = -1 } } }),
      },
      {
        "a huge root",
        vim.json.encode({
          v = 1,
          entries = { { root = "/" .. ("a"):rep(5000), hash = real_hash } },
        }),
      },
    }
    for _, case in ipairs(hostile) do
      put(store, case[2])
      local hok, hd = pcall(trust.decide, proj, ctx())
      ok(hok, case[1] .. ": decide never raises: " .. tostring(hd))
      eq(hd.trusted, false, case[1] .. ": no trust")
    end
    -- one good entry among bad ones survives, the bad ones are counted
    put(
      store,
      vim.json.encode({
        v = 1,
        entries = {
          { root = ".", hash = real_hash },
          { root = real_key, hash = real_hash, added = 1 },
          5,
        },
      })
    )
    local entries, note = trust.read(store)
    eq(#entries, 1, "the valid entry is kept")
    has(note, "2 unusable entries ignored", "the dropped entries are counted")
    eq(trust.decide(proj, ctx()).how, "store", "the valid entry still trusts")
    -- too large / not a file
    put(store, ("x"):rep(trust.MAX_BYTES + 1))
    eq(trust.decide(proj, ctx()).trusted, false, "an oversized store is no trust")
    os.remove(store)
    vim.fn.mkdir(store, "p")
    local dd = trust.decide(proj, ctx())
    eq(dd.trusted, false, "a directory in place of the store is no trust")
    has(table.concat(dd.notes, "\n"), "not a regular file", "and is named")
    vim.fn.delete(store, "d")
    -- a broken store is replaced by a good one on the next add, never merged with garbage
    put(store, "{{{")
    ok(trust.add(proj, ctx()), "add over a broken store")
    eq(#trust.read(store), 1, "the new store holds the one entry")
    os.remove(store)

    -- --------------------------------------------------------------- the gate: armed only by the entry
    eq(trust.check(proj), nil, "not armed: the library is not gated")
    local prev = trust.arm(ctx())
    local refused = trust.check(proj)
    has(refused, trust.REFUSED, "armed: an untrusted root is refused")
    has(refused, "testing trust add", "the refusal names the way out")
    eq(refused:find("\n"), nil, "the refusal is one line")
    trust.arm(ctx({ save = true, note = function() end }))
    eq(trust.check(proj), nil, "--trust: the root goes on")
    trust.arm(ctx())
    eq(trust.check(proj), nil, "--trust stored it: the next run is trusted without the flag")
    trust.arm(prev)
    os.remove(store)

    -- the CLI: services.trust arms, `--trust` is taken out of the arguments and stores
    local cli = require("testing.cli")
    put(spec_file, "return function() end\n")
    local lines = {}
    local sv = {
      out = function(s)
        lines[#lines + 1] = s
      end,
      err = function(s)
        lines[#lines + 1] = s
      end,
      trust = ctx(),
    }
    eq(cli.main({ "list", proj }, sv), 2, "cli: an untrusted root is exit 2")
    has(table.concat(lines, "\n"), trust.REFUSED, "cli: the refusal is printed")
    eq(trust.armed(), nil, "cli: the gate is disarmed after the call")
    lines = {}
    eq(cli.main({ "list", proj, "--trust" }, sv), 0, "cli: --trust runs")
    has(table.concat(lines, "\n"), "trusted from now on", "cli: --trust says it stored the root")
    eq(cli.main({ "list", proj }, sv), 0, "cli: stored, the next call runs")

    -- `--trust-once`: this run goes on, nothing is stored (decision 2026-12-13), and the refusal names it
    os.remove(store)
    lines = {}
    eq(cli.main({ "list", proj }, sv), 2, "cli: unstored again, refused")
    has(table.concat(lines, "\n"), "--trust-once", "the refusal names --trust-once")
    lines = {}
    eq(cli.main({ "list", proj, "--trust-once" }, sv), 0, "cli: --trust-once runs")
    has(table.concat(lines, "\n"), "this run only", "cli: --trust-once says it stores nothing")
    eq(vim.uv.fs_stat(store), nil, "cli: --trust-once wrote no store")
    eq(cli.main({ "list", proj, "--trust", "--trust-once" }, sv), 0, "cli: once wins over --trust")
    eq(vim.uv.fs_stat(store), nil, "cli: with both flags nothing is stored")
    eq(cli.main({ "list", proj }, sv), 2, "cli: the next call without a flag is refused again")
    eq(
      cli.main({ "list", proj, "--trust" }, sv),
      0,
      "cli: --trust stores it again for what follows"
    )

    -- `testing trust ...`
    lines = {}
    eq(cli.main({ "trust", "list" }, sv), 0, "trust list")
    has(table.concat(lines, "\n"), real_key, "trust list names the stored root")
    has(table.concat(lines, "\n"), "ok", "trust list: the file is unchanged")
    lines = {}
    eq(cli.main({ "trust", "check", proj }, sv), 0, "trust check: trusted")
    eq(cli.main({ "trust", "revoke", proj }, sv), 0, "trust revoke")
    eq(cli.main({ "trust", "revoke", proj }, sv), 1, "trust revoke: nothing to revoke is 1")
    eq(cli.main({ "trust", "check", proj }, sv), 1, "trust check: not trusted is 1")
    eq(cli.main({ "trust", "add", proj }, sv), 0, "trust add")
    eq(cli.main({ "trust", "check", proj }, sv), 0, "trust check after add")
    eq(cli.main({ "trust", "bogus" }, sv), 2, "an unknown subcommand is 2")
    eq(cli.main({ "trust", "add", base .. "/nope" }, sv), 2, "a missing directory is 2")
    eq(cli.main({ "trust" }, sv), 2, "no subcommand is 2")

    -- a store that may hold roots this reader cannot see (a JSON object of another version or shape) is never
    -- overwritten by add / revoke (its roots would be lost); broken JSON is replaced (see above)
    local odd_store = base .. "/odd/trust.json"
    for label, text in pairs({
      ["another version"] = '{"v":99,"entries":[{"root":"/kept","hash":"x","added":1}]}',
      ["another shape"] = '{"v":1,"entries":"elsewhere"}',
    }) do
      put(odd_store, text)
      local odd_added, why = trust.add(proj, ctx({ store = odd_store }))
      eq(odd_added, false, "add on a store with " .. label .. " is refused")
      has(tostring(why), "left as it is", "and says the file is left alone (" .. label .. ")")
      local revoked = trust.revoke(proj, ctx({ store = odd_store }))
      eq(revoked, false, "revoke on a store with " .. label .. " is refused")
      local f = assert(io.open(odd_store, "rb"))
      eq(f:read("*a"), text, "the store with " .. label .. " is unchanged")
      f:close()
    end
    -- a valid store with one unusable entry is still written (the bad entry is dropped, the good one kept)
    put(
      odd_store,
      ('{"v":%d,"entries":[{"root":"/kept-root","hash":"%s","added":1},{"root":7}]}'):format(
        trust.VERSION,
        string.rep("a", 64)
      )
    )
    local added_ok = trust.add(proj, ctx({ store = odd_store }))
    eq(added_ok, true, "add on a store with one unusable entry works")
    local kept = trust.read(odd_store)
    eq(#kept, 2, "the good entry is kept next to the new one")

    -- the real entry: a root trusted through the store stays trusted in `testing ci`, whose suite step runs
    -- in a throwaway XDG_STATE_HOME (the store is pinned before the environment moves)
    local here = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
    local entry = vim.fs.dirname(vim.fs.dirname(here)) .. "/scripts/testing.lua"
    local ci_proj = base .. "/ci-proj"
    put(ci_proj .. "/.testing.lua", "return {}\n")
    put(ci_proj .. "/lua/ciproj/init.lua", "return {}\n") -- a Lua project: `ci` derives the suite step
    put(ci_proj .. "/TESTS/a_spec.lua", "return function(H) H.ok(true, 'a') end\n")
    local child_env = {
      XDG_STATE_HOME = base .. "/ci-state",
      CI = "",
      TESTING_TRUST = "",
      TESTING_TRUST_ROOTS = "",
      -- `ci` would stand in the queue of this machine behind the runs of others, and with its low priority get no CPU
      -- beside them: both took it past the 120 s below
      TESTING_QUEUE = "off",
      TESTING_PRIORITY = "normal",
    }
    local function run_entry(args)
      local argv = { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", entry }
      vim.list_extend(argv, args)
      local r = vim.system(argv, { cwd = ci_proj, env = child_env, text = true }):wait(120000)
      return r.code, (r.stdout or "") .. (r.stderr or "")
    end
    local code_add = run_entry({ "trust", "add", "." })
    eq(code_add, 0, "entry: trust add")
    local code_ci, text_ci = run_entry({ "ci" })
    ok(
      not text_ci:find(trust.REFUSED, 1, true),
      "entry: ci does not refuse a stored root (got " .. text_ci:sub(1, 600) .. ")"
    )
    eq(code_ci, 0, "entry: ci on a stored root is green")

    -- a launcher in a throwaway XDG_STATE_HOME (scripts/test.sh) names the real state with --state-dir: that store
    -- decides, the environment of the specs stays the throwaway one
    local real_state = base .. "/real-state"
    eq(
      trust.store_from_args({ "run", ".", "--state-dir", real_state }),
      nil,
      "store_from_args: no store there, the default one"
    )
    -- `--trust` writes into the state directory the command line names, even before a store exists there
    eq(
      trust.store_from_args({ "run", ".", "--trust", "--state-dir", real_state }),
      real_state .. "/testing/trust.json",
      "store_from_args: --trust names the state-dir store before it exists"
    )
    eq(
      trust.store_from_args({ "run", ".", "--state-dir", real_state, "--", "--trust" }),
      nil,
      "store_from_args: a --trust after -- is not ours"
    )
    -- the entry: `--trust --state-dir <fresh>` stores there and leaves the default store as it was
    local once_proj = base .. "/once-proj"
    put(once_proj .. "/.testing.lua", "return {}\n")
    put(once_proj .. "/TESTS/a_spec.lua", "return function(H) H.ok(true, 'a') end\n")
    local fresh_state = base .. "/fresh-state"
    ---@return string
    local function default_stores()
      local parts = {}
      for _, p in
        ipairs(vim.fs.find("trust.json", { path = child_env.XDG_STATE_HOME, limit = math.huge }))
      do
        local f = io.open(p, "rb")
        parts[#parts + 1] = p .. "=" .. (f and f:read("*a") or "")
        if f then
          f:close()
        end
      end
      table.sort(parts)
      return table.concat(parts, "\n")
    end
    local stores_before = default_stores()
    H.ok(stores_before ~= "", "entry: the default store exists before (it holds ci-proj)")
    local code_fresh, text_fresh =
      run_entry({ "list", once_proj, "--trust", "--state-dir", fresh_state })
    eq(code_fresh, 0, "entry: --trust --state-dir runs (got " .. text_fresh:sub(1, 400) .. ")")
    eq(
      trust.decide(once_proj, { env = {}, store = fresh_state .. "/testing/trust.json" }).how,
      "store",
      "entry: --trust stored the root in the state-dir store"
    )
    eq(default_stores(), stores_before, "entry: the default store is not touched")
    put(real_state .. "/testing/trust.json", ('{"v":%d,"entries":[]}'):format(trust.VERSION))
    eq(
      trust.store_from_args({ "run", ".", "--state-dir", real_state }),
      real_state .. "/testing/trust.json",
      "store_from_args: split form"
    )
    eq(
      trust.store_from_args({ "--state-dir=" .. real_state, "run" }),
      real_state .. "/testing/trust.json",
      "store_from_args: = form"
    )
    eq(
      trust.store_from_args({ "--state-dir", "a", "--state-dir", real_state }),
      real_state .. "/testing/trust.json",
      "store_from_args: last wins"
    )
    eq(
      trust.store_from_args({ "run", "--", "--state-dir", real_state }),
      nil,
      "store_from_args: not after --"
    )
    eq(trust.store_from_args({ "run", "." }), nil, "store_from_args: none")
    -- a typed `~` or `$NAME` is resolved: as written it would name a folder a foreign project can bring along
    local home = vim.fs.normalize(assert(vim.uv.os_homedir()), { expand_env = false })
    eq(
      trust.store_from_args({ "run", ".", "--trust", "--state-dir=~/st" }),
      home .. "/st/testing/trust.json",
      "store_from_args: `~` is the home directory"
    )
    vim.uv.os_setenv("TESTING_SPEC_STATE", real_state)
    local from_env = trust.store_from_args({ "run", ".", "--state-dir", "$TESTING_SPEC_STATE" })
    vim.uv.os_unsetenv("TESTING_SPEC_STATE")
    eq(from_env, real_state .. "/testing/trust.json", "store_from_args: `$NAME` is resolved")
    child_env.XDG_STATE_HOME = base .. "/test-sh-state"
    local code_untrusted, text_untrusted = run_entry({ "run", ".", "--state-dir", real_state })
    ok(
      text_untrusted:find(trust.REFUSED, 1, true) ~= nil,
      "entry: an untrusted root is still refused with --state-dir"
    )
    ok(code_untrusted ~= 0, "entry: the refusal is not green")
    local added_real = trust.add(ci_proj, { env = {}, store = real_state .. "/testing/trust.json" })
    eq(added_real, true, "entry: trust added to the real state")
    local code_real, text_real = run_entry({ "run", ".", "--state-dir", real_state })
    ok(
      not text_real:find(trust.REFUSED, 1, true),
      "entry: a root trusted in the real state runs under a throwaway XDG_STATE_HOME (got "
        .. text_real:sub(1, 600)
        .. ")"
    )
    eq(code_real, 0, "entry: run on a root trusted in the real state is green")
  end)
  trust.arm(nil)
  vim.fn.delete(base, "rf")
  if not ok_all then
    error(err, 0)
  end
end
