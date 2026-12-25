---@module 'testing.record'
---@brief `testing record`: a run of your own script, as one line of the metrics.
---@description
--- The metrics hold what the command line of testing.nvim ran. A suite with a script of its own is missing there, and so in
--- `testing stats` and in the history of its machine (`testing machines --history`). The script says it in one call at
--- its end:
---
--- ```
--- testing record --verdict=green --duration=812 [--repo=<name>] [--kind=suite|ci] [--partial] [--sha=<sha>] [--profile=<name>]
--- ```
---
--- It runs nothing and proves nothing: `testing ci verify` and the hooks never read the metrics.

local M = {}

M.USAGE = table.concat({
  "usage: testing record --verdict=<green|red|infra> --duration=<seconds> [options]",
  "  one line in the metrics (testing stats, testing machines --history) for a run of your own script",
  "  --repo=NAME     the repository (default: that of the current folder)",
  "  --kind=KIND     suite (default) or ci",
  "  --partial       only a selection ran (not with --kind=ci)",
  "  --sha=SHA       the commit it ran on",
  "  --profile=NAME  a word for what ran",
}, "\n")

local VERDICTS = { green = true, red = true, infra = true }
local KINDS = { suite = true, ci = true }

---@param argv string[]
---@return table|nil entry
---@return string|nil problem
function M.parse(argv)
  local e, partial = { kind = "suite" }, false
  for _, a in ipairs(argv) do
    local name, value = a:match("^%-%-(%l+)=(.*)$")
    if a == "--partial" then
      partial = true
    elseif name == "verdict" then
      if not VERDICTS[value] then
        return nil, "--verdict is green, red or infra"
      end
      e.verdict = value
    elseif name == "duration" then
      local s = value:match("^%d+%.?%d*$") and tonumber(value)
      if not s or s > 30 * 86400 then
        return nil, "--duration is a number of seconds"
      end
      e.duration_s = s
    elseif name == "kind" then
      if not KINDS[value] then
        return nil, "--kind is suite or ci"
      end
      e.kind = value
    elseif name == "sha" then
      if not value:match("^%x+$") or #value < 7 or #value > 64 then
        return nil, "--sha is a commit id"
      end
      e.sha = value:lower()
    elseif name == "repo" or name == "profile" then
      if not value:match("^[%w._-]+$") or #value > 80 then
        return nil, ("--%s takes letters, digits, . _ and -, up to 80"):format(name)
      end
      e[name] = value
    else
      return nil, "unknown argument " .. a
    end
  end
  if not e.verdict or not e.duration_s then
    return nil, "--verdict and --duration are needed"
  end
  if partial then
    if e.kind ~= "suite" then
      return nil, "--partial goes with a suite only"
    end
    e.kind = "suite-partial"
  end
  return e
end

---@param argv string[] The arguments after `record`.
---@param sv table `out`, `err`, `metrics`, `cwd` (a spec's folder).
---@return integer code
function M.main(argv, sv)
  for _, a in ipairs(argv) do
    if a == "--help" or a == "-h" then
      sv.out(M.USAGE)
      return 0
    end
  end
  local entry, problem = M.parse(argv)
  if not entry then
    sv.err("testing record: " .. problem)
    sv.err(M.USAGE)
    return 2
  end
  local metrics = require("testing.metrics")
  entry.repo = entry.repo or metrics.repo_name(sv.cwd or vim.uv.cwd() or ".")
  if not sv.metrics then
    -- under a CI service, inside another heavy run (its line counts), or switched off: no failure of the script
    sv.out("record: nothing written, the metrics are off here")
    return 0
  end
  if not metrics.record(sv.metrics, entry) then
    sv.err("testing record: the line could not be written")
    return 3
  end
  sv.out(("record: %s %s %s"):format(entry.repo, entry.kind, entry.verdict))
  return 0
end

return M
