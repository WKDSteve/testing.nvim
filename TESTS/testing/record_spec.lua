-- TESTS/testing/record_spec.lua -- `testing record`: a run of a script of the user becomes one line of the metrics, with
-- the fields the statistics read; a wrong call writes nothing, switched-off metrics are no failure of the script.

---@diagnostic disable: need-check-nil

return function(H)
  local eq, ok = H.eq, H.ok
  local record = require("testing.record")
  local metrics = require("testing.metrics")
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-record"
  local m = { path = tmp .. "/metrics.jsonl", host = "h" }
  local function call(argv, armed)
    local out = {}
    local say = function(s)
      out[#out + 1] = s
    end
    local code = record.main(
      argv,
      { out = say, err = say, metrics = armed ~= false and m or nil, cwd = tmp .. "/lib.nvim" }
    )
    return code, table.concat(out, "\n")
  end

  eq((call({ "--verdict=green", "--duration=812.5" })), 0, "a run")
  eq((call({
    "--verdict=red",
    "--duration=3",
    "--repo=y.nvim",
    "--partial",
    "--sha=ABCDEF1234",
    "--profile=nightly",
  })), 0, "a selection")
  local lines = metrics.read(m.path)
  eq(#lines, 2, "two lines")
  local a, b = lines[1], lines[2]
  eq(
    { a.kind, a.repo, a.verdict, a.duration_ms, a.host },
    { "suite", "lib.nvim", "green", 812500, "h" },
    "the repository of the folder"
  )
  eq(
    { b.kind, b.repo, b.verdict, b.sha, b.profile },
    { "suite-partial", "y.nvim", "red", "abcdef1234", "nightly" },
    "what was said"
  )

  for _, bad in ipairs({
    {},
    { "--verdict=green" },
    { "--verdict=fine", "--duration=1" },
    { "--verdict=green", "--duration=-1" },
    { "--verdict=green", "--duration=1e999" },
    { "--verdict=green", "--duration=1", "--repo=a b" },
    { "--verdict=green", "--duration=1", "--sha=HEAD" },
    { "--verdict=green", "--duration=1", "--kind=land" },
    { "--verdict=green", "--duration=1", "--kind=ci", "--partial" },
    { "--verdict=green", "--duration=1", "extra" },
  }) do
    eq((call(bad)), 2, "refused: " .. table.concat(bad, " "))
  end
  eq(#metrics.read(m.path), 2, "... and nothing written")

  local code, said = call({ "--verdict=green", "--duration=1" }, false)
  eq(code, 0, "metrics off: no failure")
  ok(said:find("nothing written", 1, true), "... and said")
  vim.fn.delete(tmp, "rf")
end
