-- TESTS/testing/explorer_property_spec.lua -- the incremental update of the view tests equals a rebuild: random
-- projects (files, describe chains, cases, the files that are one case) and random sequences of results, put into
-- the tree with `nodes.set_many` in random batches, show on every node what `nodes.build` of the final results
-- shows (status, sign, highlight, columns). Fixed seeds: a failure names the seed and the step and repeats.

return function(H)
  local ok = H.ok
  local nodes = require("testing.explorer.nodes")

  local STATUSES = vim.list_extend({}, nodes.SEVERITY)
  -- `running`, `queued` and `stale` are marks of a run and of the store, never a recorded result
  STATUSES = vim.tbl_filter(function(s)
    return s ~= "running" and s ~= "queued" and s ~= "stale" and s ~= "never"
  end, STATUSES)
  local TITLES = { "a", "b", "c::d" }

  ---A random project: its cases, keyed by id.
  local function project(rand)
    local cases, order = {}, {}
    for f = 1, rand(1, 3) do
      local file = ("TESTS/f%d_spec.lua"):format(f)
      if rand(1, 4) == 1 then
        -- a file that is one case (the `return function(H)` dialects)
        local id = file .. "::" .. file:match("([^/]+)$")
        cases[id] = { id = id, file = file, name = file:match("([^/]+)$") }
        order[#order + 1] = id
      else
        for c = 1, rand(1, 6) do
          local describe = {}
          for d = 1, rand(0, 3) do
            describe[d] = TITLES[rand(1, #TITLES)]
          end
          local name = "case " .. c
          local id =
            table.concat(vim.list_extend(vim.list_extend({ file }, describe), { name }), "::")
          if not cases[id] then
            cases[id] = {
              id = id,
              file = file,
              name = name,
              describe = #describe > 0 and describe or nil,
              line = c,
            }
            order[#order + 1] = id
          end
        end
      end
    end
    for _, id in ipairs(order) do
      cases[id].status = STATUSES[rand(1, #STATUSES)]
      cases[id].duration_ms = rand(0, 500)
    end
    return cases, order
  end

  local function build(cases, order)
    local list = {}
    for _, id in ipairs(order) do
      list[#list + 1] = vim.deepcopy(cases[id])
    end
    return nodes.build({ root = "C:/p", cases = list })
  end

  ---What every node shows, by id.
  local function looks(top)
    local out = {}
    local function walk(node)
      out[node.id] =
        { status = node.status, icon = node.icon, hl = node.hl, columns = node.columns }
      if type(node.children) == "table" then
        for _, c in ipairs(node.children) do
          walk(c)
        end
      end
    end
    walk(top)
    return out
  end

  local runs, failures = 0, {}
  for seed = 1, 60 do
    local rng = { state = seed }
    -- a small LCG of its own: the same sequence on every machine and every LuaJIT
    local function rand(lo, hi)
      rng.state = (rng.state * 1103515245 + 12345) % 2147483648
      return lo + rng.state % (hi - lo + 1)
    end
    local cases, order = project(rand)
    local top = build(cases, order)
    local index = nodes.index(top)
    for step = 1, rand(1, 25) do
      local batch = {}
      for _ = 1, rand(1, 4) do
        local id = order[rand(1, #order)]
        local status = STATUSES[rand(1, #STATUSES)]
        local ms = rand(0, 500)
        cases[id].status, cases[id].duration_ms = status, ms
        batch[#batch + 1] = { id = id, status = status, duration_ms = ms }
      end
      nodes.set_many(index, batch)
      local want, got = looks(build(cases, order)), looks(top)
      runs = runs + 1
      if not vim.deep_equal(got, want) then
        for id, w in pairs(want) do
          if not vim.deep_equal(got[id], w) then
            failures[#failures + 1] = ("seed %d step %d: %s shows %s, a rebuild %s"):format(
              seed,
              step,
              id,
              vim.inspect(got[id], { newline = " ", indent = "" }),
              vim.inspect(w, { newline = " ", indent = "" })
            )
            break
          end
        end
        break
      end
    end
  end
  ok(runs > 200, "enough random steps ran: " .. runs)
  ok(#failures == 0, "set_many equals a rebuild:\n" .. table.concat(failures, "\n"))
end
