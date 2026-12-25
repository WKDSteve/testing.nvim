-- TESTS/testing/pool_run_endless_spec.lua -- a file that leaves a callback which schedules itself again for ever, with real
-- editors: the file keeps its own result (the hard limit used to end it, a minute later and without its failure), a
-- warm-pool member is thrown away and the finding names the file and the place that scheduled the callback. A long chain
-- that does end is over before the next case, and an endless one does not cost every case of the file the full wait.

-- @cache-env LC_ALL NVIM TZ
-- (the variables the child environment of the pool run is built from: their values join the key)
return function(H)
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local P = dofile(dir .. "/pool_run_support.lua")(H)
  local eq, has, S, run, findings, statuses = P.eq, P.has, P.S, P.run, P.findings, P.statuses

  local files = {
    ["TESTS/a_spec.lua"] = [==[return function(H)
  local function again()
    vim.schedule(again)
  end
  again()
  H.ok(false, "the failure of a")
end]==],
    ["TESTS/b_spec.lua"] = "return function(H) H.ok(true, 'b') end",
  }
  local order = { "TESTS/a_spec.lua", "TESTS/b_spec.lua" }
  for _, reuse in ipairs({ true, false }) do
    local how = reuse and "pool" or "child per file"
    -- the limits end a file that hangs after 8 s: this spec stays short when it is red
    local rep = run(files, order, {
      size = 1,
      reuse = reuse,
      extra = { timeouts = { file_ms = 6000 }, grace_ms = 2000 },
    })
    eq(statuses(rep), { "TESTS/a_spec.lua:fail", "TESTS/b_spec.lua:pass" }, how .. ": the results")
    has(
      vim.inspect(S.case_of(rep, "TESTS/a_spec.lua")),
      "the failure of a",
      how .. ": the failure of the file is reported"
    )
    if reuse then
      eq(rep.pool.discarded, 1, "the member was discarded")
      eq(rep.pool.spawned, 2, "the next file got a new member")
      local f = findings(rep, "pool")
      eq(#f, 1, "one pool finding")
      local message = f[1] and f[1].message
      has(message, "TESTS/a_spec.lua leaves state", "the file is named")
      has(message, "a_spec.lua:3", "and the place that scheduled the callback")
    end
  end

  -- work in slices: 25 callbacks of 10 ms, each schedules the next; the case after it finds the work done. Longer than the
  -- 200 ms of a drain, and far below the 2 s a chain gets, on a machine where a sleep takes several times as long, too
  local chain = {
    ["TESTS/chain_spec.lua"] = [==[describe("chain", function()
  local left = 25
  local function slice()
    vim.uv.sleep(10)
    left = left - 1
    if left > 0 then
      vim.schedule(slice)
    end
  end
  it("starts", function()
    vim.schedule(slice)
    assert.are.equal(25, left)
  end)
  it("is over", function() assert.are.equal(0, left) end)
end)]==],
  }
  -- an endless callback and many cases: the first pays the long wait, the others the short one
  local many = {
    ["TESTS/many_spec.lua"] = [==[describe("many", function()
  local function again() vim.schedule(again) end
  it("case 0", function()
    again()
    assert.are.equal(1, 1)
  end)
  for i = 1, 10 do
    it("case " .. i, function() assert.are.equal(1, 1) end)
  end
end)]==],
  }
  for _, reuse in ipairs({ true, false }) do
    local how = reuse and "pool" or "child per file"
    local rep = run(
      chain,
      { "TESTS/chain_spec.lua" },
      { size = 1, reuse = reuse, dialect = "busted" }
    )
    eq(
      statuses(rep),
      { "TESTS/chain_spec.lua:pass", "TESTS/chain_spec.lua:pass" },
      how .. ": a chain of 250 ms is over before the next case"
    )
  end
  -- (eleven long waits would take 22 s)
  local rep = run(many, { "TESTS/many_spec.lua" }, {
    size = 1,
    reuse = false,
    dialect = "busted",
    extra = { timeouts = { file_ms = 10000 }, grace_ms = 2000 },
  })
  local want = {}
  for i = 1, 11 do
    want[i] = "TESTS/many_spec.lua:pass"
  end
  eq(statuses(rep), want, "many cases with an endless callback stay below the limit of the file")
end
