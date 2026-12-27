-- TESTS/testing/budget_update_unreadable_spec.lua -- `testing budget --update --filter` over a baseline that does not
-- read: the cases it did not measure would be gone, so nothing is written.

---@diagnostic disable: need-check-nil

return function(H)
  local eq, ok = H.eq, H.ok
  local budget = require("testing.budget")
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-budget-unreadable"
  local path = base .. "/baseline.json"
  -- a merge left its marker in the file
  local text = '<<<<<<< HEAD\n{"version":1,"cases":{"slow":{"median_ms":40}}}\n'

  local function put(s)
    vim.fn.mkdir(base, "p")
    local f = assert(io.open(path, "wb"))
    f:write(s)
    f:close()
  end
  local function slurp()
    local f = assert(io.open(path, "rb"))
    local s = f:read("*a")
    f:close()
    return s
  end
  local function update(filter)
    local said = {}
    local function keep(s)
      said[#said + 1] = s
    end
    local code = budget.main({
      root = base,
      args = { budget_update = true, baseline = path, filter = filter },
      project = { budget = { factor = 2, baseline = "baseline.json" } },
    } --[[@as table]], { out = keep, err = keep }, {
      machine = { os = "T", cpu = "fake", arch = "x", cpus = 1, nvim = "0" },
      run = function()
        return {
          {
            name = "fast",
            measure = { median_ms = 5, min_ms = 5, max_ms = 5, runs = 1, samples = { 5 } },
          },
        }
      end,
    })
    return code, table.concat(said, "\n")
  end

  local done, err = pcall(function()
    put(text)
    local code, said = update({ "fast" })
    eq(code, budget.EXIT_INFRA, "a partial update over an unreadable baseline fails: " .. said)
    eq(slurp(), text, "and leaves it as it is")
    ok(said:find("NOT written", 1, true), "and says so: " .. said)

    -- a whole update replaces it: every case is measured anew
    code, said = update(nil)
    eq(code, budget.EXIT_OK, said)
    eq(vim.json.decode(slurp()).cases.fast.median_ms, 5, "written")

    -- no baseline at all: a partial update starts one
    vim.uv.fs_unlink(path)
    code, said = update({ "fast" })
    eq(code, budget.EXIT_OK, said)
  end)
  vim.fn.delete(base, "rf")
  assert(done, err)
end
