-- TESTS/testing/pool_run_endless_spec.lua -- a file that leaves a callback which schedules itself again for ever, with real
-- editors: the file keeps its own result (the hard limit used to end it, a minute later and without its failure), a
-- warm-pool member is thrown away and the finding names the file and the place that scheduled the callback.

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
end
