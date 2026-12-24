-- scripts/bench-watch.lua -- the D.7 budget "after one change, under 1 s median" for a LONG-LIVED process: `--watch`.
-- A manual tool, never a CI step: wall time depends on the machine and its load.
--
--   nvim -n -i NONE --headless -u NONE -l scripts/bench-watch.lua <project> <file> [changes] [-- <watch options>]
--
--   <project>  a COPY of a project: the script edits <file> in it
--   <file>     path relative to <project> (no absolute path, no `..`): a spec file or a source module
--   changes    measured changes (default 7): odd ones append a comment line, even ones put the file back, so the
--              file ends as it was; it is also put back when the script fails
--   options    passed to `testing <project> --watch` (for example `--isolated file`); a path there limits the
--              first run (otherwise the whole suite runs once before the first change is measured)
--
-- Protocol: start `testing <project> --watch <options>` as a child process, wait for the first full run to end
-- ("Waiting for changes"), then per change: write the file, take the time, wait for the line `watch: run <n>
-- finished`, take the time again; pause 300 ms; next change. Prints one line per change (wall time from the write
-- to the result line, plus the watcher's own split from its timing line: quiet, scan and plan, run) and the medians.
-- The difference between the wall time and the watcher's total is what the file system and the output pipe took
-- before the watcher saw the change. The watcher (and the child editors it started) are ended with their process
-- tree at the end.

local uv = vim.uv
local argv = _G.arg or {}
local project, file, changes = argv[1], argv[2], tonumber(argv[3] or "") or 7
local extra = {}
local after_dashes = false
for i = 1, #argv do
  if after_dashes then
    extra[#extra + 1] = argv[i]
  elseif argv[i] == "--" then
    after_dashes = true
  end
end

---One line on stdout, flushed at once (the result must not wait in a buffer when the script ends).
local function say(line)
  io.stdout:write(line, "\n")
  io.stdout:flush()
end

local function die(msg, code)
  io.stderr:write("bench-watch: " .. msg .. "\n")
  io.stderr:flush()
  os.exit(code or 2)
end

if not project or not file then
  die("usage: bench-watch.lua <project> <file> [changes] [-- <watch options>]")
end
if file:match("^/") or file:match("^%a:") or file:find("..", 1, true) then
  die("<file> must be a path below <project> (no absolute path, no '..'): " .. file)
end
project = vim.fs.normalize(vim.fn.fnamemodify(project, ":p"), { expand_env = false }):gsub("/$", "")
local path = project .. "/" .. file
local st = uv.fs_lstat(path)
if not st or st.type ~= "file" then
  die("<file> is not a regular file of <project> (or a symlink): " .. file)
end

local function slurp(p)
  local f = assert(io.open(p, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end
local function spit(p, s)
  local f = assert(io.open(p, "wb"))
  f:write(s)
  f:close()
end
local original = slurp(path)
local function restore()
  pcall(spit, path, original)
end

local this = debug.getinfo(1, "S").source:sub(2)
local runner = vim.fs.normalize(vim.fn.fnamemodify(this, ":p:h"), { expand_env = false })
  .. "/testing.lua"
local cmd = {
  vim.v.progpath,
  "-n",
  "-i",
  "NONE",
  "--headless",
  "-u",
  "NONE",
  "-l",
  runner,
  project,
  "--watch",
}
vim.list_extend(cmd, extra)

local lines = {} ---@type { t: number, text: string }[]
local pending = ""
local function on_data(_, data)
  if not data then
    return
  end
  local now = uv.hrtime()
  pending = pending .. data
  while true do
    local nl = pending:find("\n", 1, true)
    if not nl then
      break
    end
    lines[#lines + 1] = { t = now, text = (pending:sub(1, nl - 1):gsub("\r$", "")) }
    pending = pending:sub(nl + 1)
  end
end

local proc = vim.system(cmd, { stdout = on_data, stderr = on_data, cwd = project })
local pid = proc.pid

local function kill_tree()
  if vim.fn.has("win32") == 1 then
    vim.system({ "taskkill", "/T", "/F", "/PID", tostring(pid) }):wait(10000)
  else
    pcall(uv.kill, -pid, "sigterm")
    proc:kill("sigterm")
  end
  proc:wait(10000)
end

---Index of the first line at or after `from` that matches `pat`, waiting up to `ms`.
local function wait_line(pat, from, ms)
  local found
  vim.wait(ms, function()
    for i = from, #lines do
      if lines[i].text:find(pat) then
        found = i
        return true
      end
    end
    return proc:is_closing()
  end, 2)
  return found
end

local ok, err = pcall(function()
  local ready = wait_line("Waiting for changes", 1, 30 * 60 * 1000)
  if not ready then
    error(
      "the first run did not end (or the watcher exited):\n"
        .. table.concat(
          vim.tbl_map(function(l)
            return l.text
          end, vim.list_slice(lines, math.max(1, #lines - 30))),
          "\n"
        )
    )
  end
  local function median(xs)
    local s = vim.deepcopy(xs)
    table.sort(s)
    if #s == 0 then
      return 0
    end
    local m = math.floor((#s + 1) / 2)
    return #s % 2 == 1 and s[m] or (s[m] + s[m + 1]) / 2
  end
  local walls, totals, quiets, plans, runs = {}, {}, {}, {}, {}
  for i = 1, changes do
    vim.wait(300)
    local from = #lines + 1
    local text = i % 2 == 1 and (original .. ("\n-- bench-watch %d %d\n"):format(i, uv.hrtime()))
      or original
    local t0 = uv.hrtime()
    spit(path, text)
    local done = wait_line("^watch: run %d+ finished", from, 10 * 60 * 1000)
    if not done then
      error(("change %d: no result line within 10 minutes"):format(i))
    end
    local wall = (lines[done].t - t0) / 1e6
    local timing = wait_line("ms from the first change to the result", from, 0)
    local t, q, p, r
    if timing then
      t, q, p, r = lines[timing].text:match(
        "(%d+) ms from the first change to the result %(quiet (%d+) ms, scan and plan (%d+) ms, run (%d+) ms%)"
      )
    end
    walls[#walls + 1] = wall
    totals[#totals + 1] = tonumber(t) or 0
    quiets[#quiets + 1] = tonumber(q) or 0
    plans[#plans + 1] = tonumber(p) or 0
    runs[#runs + 1] = tonumber(r) or 0
    say(
      ("change %d: %.0f ms from the write to the result (watcher: total %s, quiet %s, scan and plan %s, run %s)"):format(
        i,
        wall,
        t or "?",
        q or "?",
        p or "?",
        r or "?"
      )
    )
  end
  say(
    ("median of %d: %.0f ms from the write to the result (watcher: total %.0f, quiet %.0f, scan and plan %.0f, run %.0f)"):format(
      changes,
      median(walls),
      median(totals),
      median(quiets),
      median(plans),
      median(runs)
    )
  )
end)
restore()
kill_tree()
if not ok then
  die(tostring(err), 1)
end
os.exit(0)
