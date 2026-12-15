---@module 'testing.ci.runners'
---@brief The failure lines of common test runners, as error formats: a red process step without an error format of
---its own is read with them, so that `ci commit` compares it test by test instead of as a whole.
---@description
--- A process step that names no `efm` (a repository's own `ui-test`, `rust-test`, ...) used to have no findings when
--- it was red. `testing.ci.baseline` then compared it as a whole: red at the base too meant "known", and a test that
--- turned red in that step went through as "0 new" (tasks-desktop, 2026-11-22: three new red Vitest files behind an
--- already red `ui-test`). With these formats such a step names its red tests, and a new one is a new finding.
---
--- Only the line that names one failed test is read, once per test (the matcher drops repeats):
---   * Vitest (default reporter): ` FAIL  <file> > <suite> > <test>`, and ` FAIL  <file> [ <file> ]` for a file that
---     failed as a whole (it did not load).
---   * cargo test (libtest): `test <path::to::test> ... FAILED`; the test path stands where a file would.
---   * pytest (short summary): `FAILED <file>::<test> - <reason>` and `ERROR ...`, with or without the reason.
---   * Python unittest: `FAIL: <test> (<module.Class.test>)` and `ERROR: ...`; the dotted name stands for the file.
---
---   * Playwright (the summary of the list, line and dot reporters): the lines below `  <n> failed`, each
---     `    [<project>] › <file>:<line>:<col> › <title>` (the project only when the config names one). Not the progress
---     lines (they start with a running number) and not the `flaky` block below it (those passed on a retry).
---
--- Not read: TAP. A red step whose output matches none of them stays a whole-step item, and `ci commit` says so.
--- The formats are only used for a red step (`testing.ci`): a green step's output is never searched.

local M = {}

---The error formats, tried in this order on every line (`testing.ci.report.matcher`).
---@type string[]
M.EFM = {
  " FAIL  %F > %m",
  " FAIL  %f [ %m ]",
  "test %f ... FAILED",
  "FAILED %f - %m",
  "FAILED %f",
  "ERROR %f - %m",
  "ERROR %f",
  "FAIL: %m (%f)",
  "ERROR: %m (%f)",
}

---Whether what stands where the file is names a test: a path (`/`, `\`, a file name with a dot), a dotted name or a
---`::` path. A log line such as `ERROR 12:30:01` or `ERROR timeout` names none and is no finding.
---@param f Testing.Ci.Finding
---@return boolean
function M.names_a_test(f)
  local id = f.file or ""
  return id:find("::", 1, true) ~= nil or id:find("[/\\]") ~= nil or id:find("%a%.%a") ~= nil
end

---The separator of a Playwright summary line (U+203A).
M.PW_SEP = " \u{203A} "

---One entry of the `failed` block of a Playwright summary, without its indentation: the failed test, or nil.
---@param entry string `[<project>] › <file>:<line>:<col> › <title>` or the same without the project.
---@return Testing.Ci.Finding|nil
function M.playwright_entry(entry)
  local sep = vim.pesc(M.PW_SEP)
  local project, rest = entry:match("^%[([^%]]+)%]" .. sep .. "(.*)$")
  rest = rest or entry
  local file, line, col, title = rest:match("^(%S-):(%d+):(%d+)" .. sep .. "(.*)$")
  if not file then
    return nil
  end
  -- the per-failure header pads the title with box-drawing lines (U+2500); the summary may carry blanks
  local bar = "\u{2500}"
  title = vim.trim(title)
  while title:sub(-#bar) == bar do
    title = vim.trim(title:sub(1, -#bar - 1))
  end
  return {
    file = file,
    line = tonumber(line),
    col = tonumber(col),
    text = project and ("[" .. project .. "] " .. title) or title,
  }
end

---A matcher of the runners' failure lines: the error formats, and the `failed` block of a Playwright summary.
---@return Testing.Ci.Matcher
function M.matcher()
  local report = require("testing.ci.report")
  local base = report.matcher(M.EFM, M.names_a_test)
  local in_failed, seen, extra = false, {}, 0
  local function feed(raw)
    base.feed(raw)
    local line = report.normalize_line(raw)
    -- a block header of the summary: `  1 failed`, `  2 flaky`, `  39 passed (1.3m)`, `  1 did not run`
    local what = line:match("^  %d+ (%a+)")
    if what then
      in_failed = what == "failed"
      return
    end
    if not in_failed then
      return
    end
    local entry = line:match("^    (%S.*)$")
    if not entry then
      in_failed = false
      return
    end
    local f = M.playwright_entry(entry)
    if not f then
      return
    end
    f.file = report.normalize_file(f.file)
    local key = table.concat({ f.file, tostring(f.line), tostring(f.col), f.text }, "\0")
    if seen[key] then
      return
    end
    seen[key] = true
    extra = extra + 1
    if #base.list < report.MAX_FINDINGS then
      base.list[#base.list + 1] = f
    end
  end
  return {
    feed = feed,
    list = base.list,
    total = function()
      return base.total() + extra
    end,
    matched = function()
      return base.matched() + extra
    end,
  }
end

return M
