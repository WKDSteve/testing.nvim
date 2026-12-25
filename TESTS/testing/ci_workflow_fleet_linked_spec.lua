-- TESTS/testing/ci_workflow_fleet_linked_spec.lua -- `testing init --workflow=public --fleet` and the nightly file of
-- `ci.workflow.linked_tmp` (testing.ci.workflow_fleet): looked at and written only where the switch is on, named when it
-- is left over, and never replaced when somebody wrote it by hand. Throwaway repositories below a temp folder.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local eq, has, ok = H.eq, H.has, H.ok
  local read = require("lib.nvim.fs.read")
  local workflow = require("testing.ci.workflow")
  local fleet = require("testing.ci.workflow_fleet")
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-ci-fleet-linked"
  local LINKED = workflow.LINKED_PATH

  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function git(dir, ...)
    local res = vim.system({ "git", "-C", dir, ... }, { text = true }):wait(30000)
    assert(res.code == 0, ("git %s: %s"):format(table.concat({ ... }, " "), res.stderr or ""))
    return vim.trim(res.stdout or "")
  end
  ---@param on boolean The switch.
  ---@param linked (fun(want: string): string|nil)|nil The nightly file that is committed, from the generated one.
  ---@param main (fun(want: string): string)|nil The same for ci.yml.
  local function repo(group, name, on, linked, main)
    local root = ("%s/%s/%s"):format(tmp, group, name)
    local function config(switch)
      write(
        root .. "/.testing.lua",
        ("return { deps = { 'lib.nvim' }, ci = { default = 'full', profiles = { full = { 'suite', 'conformance' } }, workflow = { name = %q%s } } }\n"):format(
          name,
          switch and ", linked_tmp = true" or ""
        )
      )
    end
    config(true)
    local want, _, nightly = workflow.render(root)
    config(on)
    write(root .. "/" .. workflow.PATH, main and main(want) or want)
    local text = linked and linked(nightly)
    if text then
      write(root .. "/" .. LINKED, text)
    end
    git(root, "init", "-q", "-b", "main")
    git(root, "config", "user.name", "t")
    git(root, "config", "user.email", "t@example.invalid")
    git(root, "config", "commit.gpgsign", "false")
    git(root, "add", "-A")
    git(root, "commit", "-q", "-m", "init")
    return root, nightly
  end
  local function run(group, opts)
    local out = {}
    local function say(s)
      out[#out + 1] = s
    end
    local code = fleet.run(
      vim.tbl_extend("force", { roots = { tmp .. "/" .. group } }, opts or {}),
      { out = say, err = say }
    )
    return code, table.concat(out, "\n")
  end
  local function same(text)
    return text
  end
  local function older(text)
    return (text:gsub("47 3", "0 0"))
  end
  local function by_hand()
    return "name: my own\n"
  end

  -- nobody has the switch: a file of the user's own is no business of the fleet, and nothing new is said
  repo("off", "a.nvim", false)
  repo("off", "b.nvim", false, by_hand)
  local code, out = run("off", { write = true })
  eq(code, 0, "off: in sync\n" .. out)
  ok(not out:find("linked", 1, true), "off: not a word about the nightly file\n" .. out)
  ok(not vim.uv.fs_stat(tmp .. "/off/a.nvim/" .. LINKED), "off: and none is written")

  -- each state once
  local synced = repo("on", "synced.nvim", true, same)
  local missing, want = repo("on", "missing.nvim", true)
  local drift1, want1 = repo("on", "drift1.nvim", true, older)
  local drift2 = repo("on", "drift2.nvim", true, older)
  local hand = repo("on", "hand.nvim", true, by_hand)
  local left, left_text = repo("on", "left.nvim", false, same)
  local held = repo("on", "held.nvim", true)
  write(held .. "/.testing.lua", read(held .. "/.testing.lua") .. "-- wip\n")
  local all = { synced, missing, drift1, drift2, hand, left, held }
  local function heads()
    return vim.tbl_map(function(dir)
      return git(dir, "rev-parse", "HEAD")
    end, all)
  end
  local before = heads()
  code, out = run("on")
  eq(code, 1, "list: differences are left")
  for _, line in ipairs({
    "missing.nvim%s+missing: no .github/workflows/linked%-tmp.yml\n",
    "drift1.nvim%s+linked%-tmp.yml out of sync %x+ %(template, 2 repositories%)\n",
    "hand.nvim%s+not generated: .github/workflows/linked%-tmp.yml is kept as it is\n",
    "left.nvim%s+left over: .github/workflows/linked%-tmp.yml ",
    "synced.nvim%s+linked%-tmp.yml in sync\n",
  }) do
    ok(out:find(line), "list: " .. line .. "\n" .. out)
  end
  has(out, "7 repositories, 7 in sync", "list: the count of the repositories is that of ci.yml")
  has(out, "1 in sync, 2 template, 0 own, 2 missing, 1 not generated, 1 left over", "list: the sum")
  eq(heads(), before, "list: no commit")
  ok(not vim.uv.fs_stat(missing .. "/" .. LINKED), "list: no file")

  -- --write
  write(missing .. "/notes.txt", "staged by someone else\n")
  git(missing, "add", "notes.txt")
  code, out = run("on", { write = true })
  eq(code, 1, "write: the kept, the left over and the held one remain")
  has(out, "3 written, 1 held (nothing pushed)", "write: the sum")
  eq(read(missing .. "/" .. LINKED), want, "write: the missing file is there")
  eq(read(drift1 .. "/" .. LINKED), want1, "write: the older one is the generated one")
  for _, dir in ipairs({ missing, drift1, drift2 }) do
    eq(git(dir, "show", "--name-only", "--format=", "HEAD"), LINKED, "write: a commit of that file")
  end
  eq(git(missing, "diff", "--cached", "--name-only"), "notes.txt", "write: the staged file stays")
  has(git(missing, "log", "-1", "--format=%B"), "the file was missing", "write: the reason")
  eq(read(hand .. "/" .. LINKED), "name: my own\n", "write: the one by hand is as it was")
  eq(read(left .. "/" .. LINKED), left_text, "write: the left over one is not deleted")
  ok(not vim.uv.fs_stat(held .. "/" .. LINKED), "write: nothing in a repository somebody works in")
  local after = heads()
  for _, i in ipairs({ 1, 5, 6, 7 }) do
    eq(after[i], before[i], "write: no commit in " .. vim.fs.basename(all[i]))
  end

  -- the same lines changed in both files of one repository are its own, not two repositories' (a new action SHA)
  local function sha(text)
    return (text:gsub("(actions/checkout@)%x+", "%1" .. ("0"):rep(40)))
  end
  local both = repo("both", "both.nvim", true, sha, sha)
  code, out = run("both", { write = true })
  eq(code, 1, "both: left alone")
  ok(not out:find("(template,", 1, true), "both: no template difference\n" .. out)
  eq(git(both, "rev-list", "--count", "HEAD"), "1", "both: no commit")

  vim.fn.delete(tmp, "rf")
end
