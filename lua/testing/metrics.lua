---@module 'testing.metrics'
-- @cache-allow env
-- (`from_env` takes the environment as an argument and is tested with a fake one; nothing a spec sees depends on it)
---@brief One line per heavy run: what ran, how long, how much came from the cache, how long it waited (`testing stats`).
---@description
--- The numbers behind the CI cadence (docs/CI.md, "Metrics"): does a cheaper cadence really mean fewer and shorter runs?
--- Every heavy run of the command line appends one JSON line to `metrics.jsonl`:
---
---   { v = 1, ts, kind, repo, sha?, host, os, duration_ms, wait_ms?, lock_wait_ms?, verdict, profile?,
---     files? = { selected, cached, ran }, steps? = { [name] = ms }, note? }
---
--- `wait_ms` is the wait for a turn in the machine's queue (`testing.queue`). A check in WSL (`--wsl`) takes no turn;
--- it waits for the lock of its mirror (`flock` on `~/.cache/testing-wsl/.lock`) instead: `lock_wait_ms`, part of
--- its `duration_ms`.
---
--- Whole milliseconds (the callers hand seconds to `record`); lines written before 2026-11-09 evening carry `duration_s`
--- and `wait_s` instead, `seconds_of` reads both.
---
--- `kind`: `suite` (a whole suite), `suite-partial` (a selection), `ci` (`testing ci`), `ci-commit` / `ci-commit-quick`
--- (one commit of `testing ci commit`), `ci-before-land` (its `--before-land`), `land`, `sheet` (one sheet of `testing sheets run`, its id as `profile`). `repo`: the directory name of the main checkout (`M.repo_name`: a linked
--- worktree counts for it). Never a secret, an environment value or a path below the repository.
---
--- Where: `$TESTING_METRICS_FILE`, else the user's data folder read from the environment, not from `stdpath()`
--- (`scripts/test.sh` points `stdpath('state')` at a throwaway folder and sets its own `NVIM_APPNAME`):
--- `%LOCALAPPDATA%\testing\metrics.jsonl` on Windows, `$XDG_DATA_HOME/testing/metrics.jsonl` or
--- `~/.local/share/testing/metrics.jsonl` elsewhere. Only the command-line entry arms it (`services.metrics`), so a spec
--- or an editor calling `cli.main` writes nothing; `TESTING_METRICS=off` turns it off, and a CI service (`CI` set) does
--- not record (its machine is gone after the job). The file is cut at `MAX_BYTES`: it moves to `metrics.1.jsonl`, and
--- what was there is folded into `metrics.days.jsonl` first, which stays (`testing.metrics_days`).

local testing_paths = require("testing.paths")
local M = {}

M.SCHEMA_V = 1
M.OFF_ENV = "TESTING_METRICS"
M.FILE_ENV = "TESTING_METRICS_FILE"
---When the file is moved aside.
M.MAX_BYTES = 8 * 1024 * 1024
---When the lock of a cut is a crashed run's: reading and folding 8 MB takes seconds on a busy machine.
M.CUT_STALE_MS = 120000

---@class Testing.Metrics
---@field path string
---@field host string
---@field say? fun(s: string) Where a finding about the files goes.

---@param getenv fun(name: string): string|nil
---@return string|nil
local function data_dir(getenv)
  local local_app = getenv("LOCALAPPDATA")
  if local_app and local_app ~= "" then
    return local_app
  end
  local xdg = getenv("XDG_DATA_HOME")
  if xdg and xdg ~= "" then
    return xdg
  end
  local home = getenv("HOME") or getenv("USERPROFILE")
  if home and home ~= "" then
    return home .. "/.local/share"
  end
  return nil
end

---The metrics of the command-line entry; nil when off (by hand, in CI, or no place to write).
---@param getenv? fun(name: string): string|nil
---@return Testing.Metrics|nil
function M.from_env(getenv)
  getenv = getenv or os.getenv
  if getenv(M.OFF_ENV) == "off" then
    return nil
  end
  -- a child of a heavy run (`testing ci commit` starts `testing ci` at the commit and the base) is part of that run's
  -- line, not a line of its own
  local token = getenv(require("testing.queue").TOKEN_ENV)
  if token and token ~= "" then
    return nil
  end
  local file = getenv(M.FILE_ENV)
  if not (file and file ~= "") then
    local ci = getenv("CI")
    if ci and ci ~= "" and ci ~= "0" and ci ~= "false" then
      return nil
    end
    local dir = data_dir(getenv)
    if not dir then
      return nil
    end
    file = dir .. "/testing/metrics.jsonl"
  end
  local ok, host = pcall(vim.uv.os_gethostname)
  return {
    path = vim.fs.normalize(file, { expand_env = true }),
    host = ok and type(host) == "string" and host or "?",
  }
end

---@return string
local function this_os()
  local sys = vim.uv.os_uname().sysname:lower()
  if sys:find("windows", 1, true) then
    return "windows"
  elseif sys == "darwin" then
    return "macos"
  end
  return "linux"
end

---Whole milliseconds of a number of seconds. Written as integers: the JSON encoder prints 16 digits, so a tenth of a
---second (70.1) came out as 70.09999999999999.
---@param s number|nil
---@return integer|nil
function M.ms(s)
  if type(s) ~= "number" then
    return nil
  end
  return math.floor(s * 1000 + 0.5)
end

---Is it a number JSON can write? `1e999` and `NaN` are read as numbers and end the encoder.
---@param v any
---@return boolean
function M.is_number(v)
  return type(v) == "number" and v == v and math.abs(v) < math.huge
end

---The seconds of a line: `duration_ms` (written since 2026-11-09 evening), else the older `duration_s`. A number that
---is none (`M.is_number`) counts 0, so no reader's sum or document breaks on it.
---@param e table
---@param field "duration"|"wait"|"lock_wait"
---@return number
function M.seconds_of(e, field)
  local ms = e[field .. "_ms"]
  if M.is_number(ms) then
    return ms / 1000
  end
  local s = e[field .. "_s"]
  return M.is_number(s) and s or 0
end

---The name of a repository as a line carries it: the directory name of its main checkout. A linked worktree
---(`git worktree add ../repo-topic`) has a `.git` FILE that points into `<main>/.git/worktrees/<name>`; its runs are
---the repository's, not those of a repository named like the worktree's folder. Read from that file, no git is
---started; anything else (a checkout, a submodule, no git) is the directory name.
---@param root string
---@return string
function M.repo_name(root)
  root = testing_paths.norm(root)
  local base = vim.fs.basename(root)
  local st = vim.uv.fs_stat(root .. "/.git")
  if not st or st.type ~= "file" then
    return base
  end
  local f = io.open(root .. "/.git", "rb")
  if not f then
    return base
  end
  local text = f:read(4096) or ""
  f:close()
  local gitdir = text:match("^gitdir:%s*([^\r\n]-)%s*[\r\n]") or text:match("^gitdir:%s*(.-)%s*$")
  if not gitdir or gitdir == "" then
    return base
  end
  gitdir = testing_paths.norm(gitdir)
  if not (gitdir:match("^/") or gitdir:match("^%a:")) then
    gitdir = testing_paths.norm(root .. "/" .. gitdir)
  end
  local main = gitdir:match("^(.*)/%.git/worktrees/[^/]+$")
  if not main or main == "" then
    return base
  end
  return vim.fs.basename(main)
end

---Move a full file aside. The file it replaces is folded into the days before it goes; when that fails nothing is
---moved, and the file grows until it works. One run at a time: two that both saw a full file would replace the part the
---first one had just moved.
---@param path string
---@param say? fun(s: string)
local function cut(path, say)
  local function full()
    local st = vim.uv.fs_stat(path)
    return st ~= nil and st.size > M.MAX_BYTES
  end
  if not full() then
    return
  end
  local older = (path:gsub("%.jsonl$", "")) .. ".1.jsonl"
  require("testing.statelock").with(path, function()
    if not full() then
      return
    end
    local ran, folded, err, note = pcall(require("testing.metrics_days").fold, path, older)
    if not ran then
      folded, err = false, tostring(folded)
    end
    if not folded then
      -- broken lines are told once, when their copy is made: that is now, also when the write after it failed
      local why = ("metrics: %s is full and was not cut: %s"):format(path, tostring(err))
      note = note and (note .. "\n" .. why) or why
    else
      os.remove(older)
      os.rename(path, older)
    end
    if note and say then
      say(note)
    end
  end, { stale_ms = M.CUT_STALE_MS })
end

---The spec files of the suite steps of a `testing-ci/1` document (or its list of steps), as a line records them; nil
---when no step says any (an older runner, a pipeline without the suite).
---@param steps any
---@return { selected: integer, cached: integer, ran: integer }|nil
function M.files_of(steps)
  local sum
  for _, s in ipairs(type(steps) == "table" and steps or {}) do
    local f = type(s) == "table" and s.files
    if type(f) == "table" then
      sum = sum or { selected = 0, cached = 0, ran = 0 }
      for _, key in ipairs({ "selected", "cached", "ran" }) do
        sum[key] = sum[key] + (tonumber(f[key]) or 0)
      end
    end
  end
  return sum
end

---Does the file end in the middle of a line? A write that was cut off (a killed run, a full disk) leaves one, and what
---is appended to it is lost with it: the next line has to start with a newline.
---@param path string
---@return boolean
function M.cut_off(path)
  local f = io.open(path, "rb")
  if not f then
    return false
  end
  local size = f:seek("end")
  local last = "\n"
  if size and size > 0 and f:seek("set", size - 1) then
    last = f:read(1)
  end
  f:close()
  return last ~= "\n"
end

---Append one run. Never raises and never fails the run: a line that cannot be written is lost.
---@param m Testing.Metrics|nil nil: not armed (a library call), nothing happens.
---@param entry table `kind`, `repo`, `duration_s`, `verdict` and what else there is (see the module's description).
---@return boolean written
function M.record(m, entry)
  if not m or type(entry) ~= "table" or type(entry.kind) ~= "string" then
    return false
  end
  local ok = pcall(function()
    -- the caller wins (`os = "wsl"` for a run in WSL started from Windows)
    local line = vim.tbl_extend("force", {
      v = M.SCHEMA_V,
      ts = os.date("!%Y-%m-%dT%H:%M:%SZ"),
      host = m.host,
      os = this_os(),
    }, entry)
    -- the callers give seconds; the line keeps whole milliseconds
    line.duration_ms, line.duration_s = M.ms(line.duration_s), nil
    line.wait_ms, line.wait_s = M.ms(line.wait_s), nil
    line.lock_wait_ms, line.lock_wait_s = M.ms(line.lock_wait_s), nil
    if type(line.steps) == "table" then
      local steps = {}
      for name, s in pairs(line.steps) do
        steps[name] = M.ms(s)
      end
      line.steps = steps
    end
    -- a cut that fails costs no line
    pcall(cut, m.path, m.say)
    local json = vim.json.encode(line) .. "\n"
    local function append()
      local text = (M.cut_off(m.path) and "\n" or "") .. json
      return require("lib.nvim.fs.write.append")(m.path, text)
    end
    -- one writer at a time: on Windows two appends at once overwrite each other, and lines are lost
    local locked, wrote, err = require("testing.statelock").with(m.path, append)
    if not locked then
      -- a lock that cannot be had costs no line
      wrote, err = append()
    end
    if not wrote then
      error(err)
    end
  end)
  return ok
end

---The runs of a text; broken lines are skipped and counted.
---@param text string
---@return table[] entries
---@return integer broken
function M.parse(text)
  local out, broken = {}, 0
  for line in text:gmatch("[^\n]+") do
    local ok, doc = pcall(vim.json.decode, line)
    if ok and type(doc) == "table" and doc.v == M.SCHEMA_V and type(doc.kind) == "string" then
      out[#out + 1] = doc
    else
      broken = broken + 1
    end
  end
  return out, broken
end

---The lines of a metrics file (and its moved-aside part), oldest first; broken lines are skipped and counted.
---@param path string
---@return table[] entries
---@return integer broken
function M.read(path)
  local out, broken = {}, 0
  for _, p in ipairs({ (path:gsub("%.jsonl$", "")) .. ".1.jsonl", path }) do
    local f = io.open(p, "rb")
    if f then
      local entries, bad = M.parse(f:read("*a") or "")
      f:close()
      vim.list_extend(out, entries)
      broken = broken + bad
    end
  end
  return out, broken
end

return M
