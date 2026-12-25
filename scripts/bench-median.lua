-- scripts/bench-median.lua -- the reference of the nightly bench job (.github/workflows/bench.yml).
--
--   nvim -n -i NONE --headless -u NONE -l scripts/bench-median.lua <out.json> <baseline.json>...
--
-- Writes `<out.json>`: per case the median of the medians of the given baselines (the last green nightly runs of the
-- same runner type; `testing.budget.median_baseline`). Exit 0 written, 2 usage / nothing readable, 3 no lib.nvim.

-- The working directory can be a repository nobody trusts, so no module comes from there: the relative entries leave
-- the search paths before the first `require` (testing.module_path; the same lines in every script).
local search = { path = package.path, cpath = package.cpath }
do
  local windows = package.config:sub(1, 1) == "\\"
  local function absolute(entry)
    if windows then
      return entry:find("^%a:[/\\]") ~= nil or entry:find("^[/\\][/\\][^/\\]") ~= nil
    end
    return entry:sub(1, 1) == "/"
  end
  local function filter(text, separator)
    local kept, all = {}, true
    for entry in text:gmatch("[^" .. separator .. "]+") do
      if absolute(entry) then
        kept[#kept + 1] = entry
      else
        all = false
      end
    end
    return table.concat(kept, separator), all
  end
  package.path, package.cpath = filter(search.path, ";"), filter(search.cpath, ";")
  for _, option in ipairs({ "runtimepath", "packpath" }) do
    -- a comma in a directory name is written `\,`
    local text, all = filter(vim.o[option]:gsub("\\,", "\1"), ",")
    if not all then
      vim.o[option] = text:gsub("\1", "\\,")
    end
  end
end

local this = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(this, { expand_env = false })))
-- `$NAME` in a directory name: behind a backslash `runtimepath` takes it as written (as `testing.paths.rtp`)
vim.opt.rtp:prepend(package.config:sub(1, 1) == "\\" and repo or (repo:gsub("%$", "\\$")))

local deps = require("testing.deps")
local lib, why = deps.resolve("lib.nvim", repo)
if not lib then
  io.stderr:write((why or "testing: lib.nvim was not found") .. "\n")
  os.exit(3)
end
local too_old = deps.lib_problem(lib)
if too_old then
  io.stderr:write(too_old .. "\n")
  os.exit(3)
end
vim.opt.rtp:append(require("testing.paths").rtp(lib.dir))

local args = vim.deepcopy(_G.arg or {})
local out = table.remove(args, 1)
if not out or #args == 0 then
  io.stderr:write("usage: bench-median.lua <out.json> <baseline.json>...\n")
  os.exit(2)
end
local ok, err, skipped = require("testing.budget").write_median(out, args)
for _, line in ipairs(skipped) do
  io.stderr:write("skipped: " .. line .. "\n")
end
if not ok then
  io.stderr:write("bench-median: " .. tostring(err) .. "\n")
  os.exit(2)
end
io.stdout:write(("median of %d baseline(s) written: %s\n"):format(#args - #skipped, out))
