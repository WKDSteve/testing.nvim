-- TESTS/testing/ci_runner_guard_solo_check_spec.lua -- `testing ci runner-guard solo-check <owner/repo>`: a look at what the
-- solo detection finds (accounts with the list they came from, the ignored ones, what the guard would do) that writes
-- NOTHING, unlike the hook `check`, which records an answer and ends solo mode. No network: a fake `gh`.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      msg .. " (missing " .. vim.inspect(needle) .. " in " .. tostring(haystack):sub(1, 1500) .. ")"
    )
  end

  local guard = require("testing.ci.runner_guard")
  local REPO = "WKDSteve/tasks.nvim"
  local SHA = ("a"):rep(40)
  local NOW = 1800000000

  local function sink()
    local o = { out = {}, err = {} }
    o.sv = {
      out = function(s)
        o.out[#o.out + 1] = s
      end,
      err = function(s)
        o.err[#o.err + 1] = s
      end,
    }
    return o
  end
  local function tmp()
    local d = vim.fn.tempname()
    vim.fn.mkdir(d, "p")
    return (vim.fs.normalize(d))
  end
  ---A fake GitHub: `collab`, `contrib` and `pulls` are the logins of the three lists.
  local function fake(state)
    return function(args)
      local endpoint = args[2] or ""
      for name, list in pairs({
        collaborators = "collab",
        contributors = "contrib",
        pulls = "pulls",
      }) do
        if endpoint:find("/" .. name .. "?", 1, true) then
          if state.fail then
            return nil, "HTTP 500: boom"
          end
          local l = state[list] or {}
          return table.concat(l, "\n") .. (#l > 0 and "\n" or "")
        end
      end
      return nil, "unexpected " .. endpoint
    end
  end
  ---Every file below `dir` with its text: the "before" and "after" of a look.
  local function snapshot(dir)
    local out = {}
    for name, kind in vim.fs.dir(dir, { depth = 8 }) do
      if kind == "file" then
        local f = assert(io.open(dir .. "/" .. name, "rb"))
        out[name] = f:read("*a")
        f:close()
      else
        out[name] = kind
      end
    end
    return out
  end
  local function look(root, state, args)
    local o = sink()
    local code = guard.main(
      vim.list_extend({ "solo-check" }, args or { REPO, "--runners=" .. root }),
      o.sv,
      { root = root, gh = fake(state), now = NOW, env = { GITHUB_RUN_ID = "77", GITHUB_SHA = SHA } }
    )
    return code, table.concat(o.out, "\n"), table.concat(o.err, "\n")
  end

  local root = tmp()
  do
    local o = sink()
    guard.trust_main({ "--mode=solo", REPO, "--runners=" .. root }, o.sv, { root = root })
    guard.main({ "solo-ignore", "add", "claude", "--runners=" .. root }, o.sv, { root = root })
  end
  local before = snapshot(root)
  ok(before["reviewed.json"] ~= nil, "the runner folder has a list of repositories to compare")

  -- somebody else: named with the lists, the ignored one marked, the verdict says what the hook would do
  local state =
    { collab = { "WKDSteve", "eve" }, contrib = { "WKDSteve", "eve", "claude" }, pulls = { "bob" } }
  local code, out, err = look(root, state)
  eq({ code, err }, { 0, "" }, "foreign: an answer is exit 0")
  has(out, "eve: collaborator, contributor", "foreign: the account with each list it came from")
  has(out, "bob: pull request by", "foreign: the author of a pull request")
  has(out, "claude: contributor (ignored", "foreign: an account on the ignore list is marked")
  has(
    out,
    "would end solo mode: collaborator eve, contributor eve, pull request by bob",
    "foreign: what the guard would do"
  )
  ok(not out:find("WKDSteve:", 1, true), "foreign: the owner is not listed")
  eq(snapshot(root), before, "foreign: the runner folder is as it was (no answer kept, no flip)")
  eq(
    guard.read(guard.store_path(root))[REPO:lower()].mode,
    "solo",
    "foreign: the repository is still solo"
  )

  -- alone: only the owner and an ignored account
  code, out =
    look(root, { collab = { "WKDSteve" }, contrib = { "WKDSteve", "claude" }, pulls = {} })
  eq(code, 0, "alone: exit 0")
  has(out, "solo: runs", "alone: the guard would let it run")
  eq(
    snapshot(root),
    before,
    "alone: nothing was written (the hook would keep an answer for the run)"
  )

  -- the document
  code, out = look(root, state, { REPO, "--json", "--runners=" .. root })
  eq(code, 0, "json: exit 0")
  local doc = vim.json.decode(out)
  eq(doc.schema, "testing-solo-check/1", "json: the schema")
  local schema = require("testing.export.schema")
  local plugin = vim.fs.dirname(
    vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))))
  )
  local valid, problems = schema.validate(
    schema.load(plugin .. "/schemas/testing-solo-check/1/testing-solo-check.schema.json"),
    doc
  )
  ok(valid, "json: valid against testing-solo-check/1: " .. vim.inspect(problems))
  eq(
    { doc.repo, doc.owner, doc.verdict },
    { REPO, "wkdsteve", "foreign" },
    "json: repository, owner, verdict"
  )
  eq(doc.accounts, {
    { login = "bob", from = { "pull request by" }, ignored = false },
    { login = "claude", from = { "contributor" }, ignored = true },
    { login = "eve", from = { "collaborator", "contributor" }, ignored = false },
  }, "json: the accounts with their lists")
  eq(snapshot(root), before, "json: nothing written either")

  -- no answer: exit 1 with the reason; usage: exit 2
  code, out, err = look(root, { fail = true })
  eq(code, 1, "unknown: no answer from GitHub is exit 1")
  has(err, "unknown:", "unknown: says so")
  has(err, "boom", "unknown: ... with the reason")
  eq(out, "", "unknown: no verdict printed")
  eq(snapshot(root), before, "unknown: nothing written")
  eq((look(root, state, {})), 2, "usage: no repository")
  eq((look(root, state, { "not-a-repo" })), 2, "usage: not owner/name")
  eq((look(root, state, { REPO, "--bogus" })), 2, "usage: an unknown option")

  vim.fn.delete(root, "rf")
end
