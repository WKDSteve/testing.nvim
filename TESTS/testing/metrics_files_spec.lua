-- TESTS/testing/metrics_files_spec.lua -- the spec files of the suite step of a check: from the document of `testing ci`
-- into a line of the metrics, and into the hit rate of `testing stats` (whole runs only).

return function(t)
  local eq = t.eq
  local metrics = require("testing.metrics")
  local stats = require("testing.stats")

  eq(metrics.files_of(nil), nil, "no steps")
  eq(metrics.files_of({ { name = "stylua" } }), nil, "no step says its files: no field")
  eq(
    metrics.files_of({
      { name = "stylua" },
      { name = "suite", files = { selected = 8, cached = 6, ran = 2 } },
      { name = "suite-2", files = { selected = 2, cached = 0, ran = 2 } },
    }),
    { selected = 10, cached = 6, ran = 4 },
    "the suite steps, summed"
  )

  local function line(kind, selected, cached)
    return {
      ts = "2026-11-09T10:00:00Z",
      kind = kind,
      repo = "a",
      duration_s = 1,
      verdict = "clean",
      files = { selected = selected, cached = cached, ran = selected - cached },
    }
  end
  local doc = stats.aggregate({
    line("ci", 10, 5),
    line("ci-commit", 10, 7),
    line("suite", 20, 0),
    line("suite-partial", 100, 100),
  })
  eq(
    { doc.cache.selected, doc.cache.cached, doc.cache.hit_rate },
    { 40, 12, 30 },
    "whole runs count, a narrow one does not"
  )
  eq(
    vim.tbl_map(function(k)
      return { k.kind, k.selected }
    end, doc.cache.by_kind),
    { { "ci", 10 }, { "ci-commit", 10 }, { "suite", 20 }, { "suite-partial", 100 } },
    "every kind is listed apart"
  )
end
