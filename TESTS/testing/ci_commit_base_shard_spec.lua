-- TESTS/testing/ci_commit_base_shard_spec.lua -- `ci commit -- --shard`: the option holds for the run at the base too,
-- and the base splits its own files (other sizes, other partition). A spec file the base's shard does not hold did not
-- run there: its finding is not known to be new, the commit is `unclassified`, not a `regression`. A finding in a file
-- the base did run stays one.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields, duplicate-set-field

return function(H)
  local S = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/ci_commit_support.lua"
  ).new(H, "cs")
  local has, call = S.has, S.call

  -- a case that is red while its text file says so; the padding sets the weight of the file for the shards
  local function spec(name, size)
    local text = "local function green(path)\n  local f = assert(io.open(path, 'rb'))\n"
      .. "  local t = f:read('*a')\n  f:close()\n  return not t:find('red')\nend\n"
      .. ("describe('%s', function()\n  it('one', function()\n"):format(name)
      .. ("    assert(green('%s.txt'), '%s fails')\n  end)\nend)\n"):format(name, name)
    return text .. "-- " .. ("x"):rep(size - #text - 4) .. "\n"
  end

  -- at the base c is the heaviest file: shard 1 = c, shard 2 = a and b. The commit shrinks c: 1 = a, 2 = b and c.
  local root, c1 = S.project("proj", {
    ["gate.txt"] = "green\n",
    ["a.txt"] = "green\n",
    ["b.txt"] = "red\n",
    ["c.txt"] = "red\n",
    ["TESTS/a_spec.lua"] = spec("a", 3000),
    ["TESTS/b_spec.lua"] = spec("b", 1000),
    ["TESTS/c_spec.lua"] = spec("c", 5000),
  })
  local c2 = S.commit(root, { ["TESTS/c_spec.lua"] = spec("c", 1000) }, "shrink c")

  do
    local r = call(root, c2, "--agent", "--", "--shard=2/2")
    has(r.first, "UNCLASSIFIED", "c is red at the base too, in its other shard: not a regression")
    has(r.out, "not compared: TESTS/c_spec.lua", "... and the finding is named")
  end

  -- the base's shard holds none of the files of the path: nothing runs there, on purpose, and
  -- the base names the file as one it did not run
  do
    local r = call(root, c2, "--agent", "--force", "--", "--shard=2/2", "TESTS/c_spec.lua")
    has(r.first, "UNCLASSIFIED", "an empty shard at the base: not a regression")
    has(r.out, "not compared: TESTS/c_spec.lua", "... and the finding is named")
  end

  -- the same at the commit: its shard holds none of the files of the path
  do
    local r = call(root, c2, "--agent", "--force", "--", "--shard=1/2", "TESTS/c_spec.lua")
    has(r.first, "NOTHING-AFFECTED", "an empty shard at the commit: its own verdict, not infra")
  end

  -- a file the base's shard did run keeps its regression
  S.git_out(root, "reset", "-q", "--hard", c1)
  S.commit(
    root,
    { ["a.txt"] = "green\n", ["b.txt"] = "green\n", ["TESTS/c_spec.lua"] = spec("c", 1000) },
    "green b"
  )
  local c4 = S.commit(root, { ["b.txt"] = "red\n" }, "break b")
  do
    -- base c3 and commit c4 split alike: b is known to be green at the base
    local r = call(root, c4, "--agent", "--", "--shard=2/2")
    has(r.first, "REGRESSION 1 new", "b ran at the base: a regression stays one")
  end

  S.cleanup()
end
