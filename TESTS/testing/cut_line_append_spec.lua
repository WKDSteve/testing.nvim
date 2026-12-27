-- TESTS/testing/cut_line_append_spec.lua -- a run log and a metrics file whose last write was cut off (no newline):
-- the next line stands on its own, it is not glued to the rest and lost with it.

---@diagnostic disable: need-check-nil

return function(H)
  local eq = H.eq
  local runlog = require("testing.runlog")
  local metrics = require("testing.metrics")
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-cut-line"
  local root = base .. "/proj"
  local state = base .. "/state"

  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  local done, err = pcall(function()
    vim.fn.mkdir(root, "p")

    local path = runlog.path(root, { state_dir = state })
    put(path, '{"v":1,"ts":1')
    local opts = { state_dir = state, now = 2000000000 }
    local entry = {
      ts = 2000000000,
      run = "r1",
      kind = "run",
      scope = "full",
      verdict = "green",
      red = {},
    }
    local ok, why = runlog.append(root, entry, opts)
    eq(why, nil, "runlog: appended")
    eq(ok, true, "runlog: and said so")
    eq(#runlog.read(path), 1, "runlog: the new line is readable")

    local m = { path = base .. "/metrics.jsonl", host = "h" }
    put(m.path, '{"v":1,"kind":"su')
    eq(metrics.record(m, { kind = "suite", repo = "p", duration_s = 1 }), true, "metrics: written")
    local lines, broken = metrics.read(m.path)
    eq(#lines, 1, "metrics: the new line is readable")
    eq(broken, 1, "metrics: the cut one is counted")
    eq(metrics.record(m, { kind = "suite", repo = "p", duration_s = 1 }), true, "metrics: again")
    local f = assert(io.open(m.path, "rb"))
    eq(f:read("*a"):find("\n\n", 1, true), nil, "metrics: no empty line after a whole one")
    f:close()
  end)
  vim.fn.delete(base, "rf")
  assert(done, err)
end
