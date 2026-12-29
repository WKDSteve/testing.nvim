---@module 'testing.bindings.child'
---@brief Runs the command-line driver in a headless child nvim for `:Testing` and shows the result.
---@description
--- A run from the editor never happens in the editor's own process: specs change globals, the
--- runtimepath and the current directory, and a crashing or hanging spec must not take the
--- session down. So the driver (`scripts/testing.lua`) is started as a child
---
---   nvim -n -i NONE --headless -u NONE -l <testing.nvim>/scripts/testing.lua <sub> <root> [flags]
---
--- with an ARGV LIST (SEC-01/02: no shell, no string that is parsed again) and the project root as
--- the working directory. Every flag is passed as `--name=value`, so a value that starts with `--`
--- stays a value. The result IR goes to a temporary file (`--json`), is read back, and the failures
--- become a quickfix list (UI-36) plus one summary notification.
---
--- The verdict is the child's exit code (0 green, 1 failed, 2 usage/config, 3 infrastructure); a
--- summary is never `info` unless the code is 0, and a missing or unreadable IR after code 1 is
--- reported as such rather than as "0 failed".
---
--- Why `vim.system` and not `lib.nvim.system.job`: the job wrapper has neither a `cwd` nor an exit
--- callback yet, and the specs of a project look at "this repo" through the working directory.

local M = {}

---Hard limit of one child run; the driver has its own, shorter, per-file timeouts.
M.TIMEOUT_MS = 900000

---Subcommands of the driver that this module starts.
---@type string[]
M.SUBCOMMANDS =
  { "run", "list", "doctor", "conformance", "surface", "budget", "cache-clear", "cache-stats" }

---Subcommands that are an option of `run` for the driver.
---@type table<string, string>
local RUN_OPTION = { ["cache-clear"] = "--cache-clear", ["cache-stats"] = "--cache-stats" }

---Subcommands whose exit code 1 is a finding of the report (a gate or a threshold that was not met), not a
---failure to run: the report is shown and the level is a warning.
---@type table<string, true>
M.REPORT_COMMANDS = { conformance = true, surface = true, budget = true }

-- Types: lua/testing/bindings/@types/init.lua (Testing.Child.Flags, .Opts, .Verdict).

---The driver script of this checkout.
---@return string
function M.driver()
  return require("testing.deps").self_dir() .. "/scripts/testing.lua"
end

---@param argv string[]
---@param name string
---@param values string[]|string|boolean|nil `true` is a switch without a value
local function add_flag(argv, name, values)
  if values == nil or values == false then
    return
  end
  if values == true then
    argv[#argv + 1] = "--" .. name
    return
  end
  ---@type string[]
  local list = type(values) == "string" and { values } or values --[[@as string[] ]]
  for _, v in ipairs(list) do
    argv[#argv + 1] = ("--%s=%s"):format(name, v)
  end
end

---The argument list of the child process (nothing is started).
---@param sub "run"|"list"|"doctor"|"conformance"|"surface"|"budget"|"cache-clear"|"cache-stats"
---@param opts Testing.Child.Opts
---@return string[] argv
---@return string|nil err
function M.build_argv(sub, opts)
  if not vim.tbl_contains(M.SUBCOMMANDS, sub) then
    return {}, ("unknown subcommand %s"):format(vim.inspect(sub))
  end
  if type(opts) ~= "table" or type(opts.root) ~= "string" or opts.root == "" then
    return {}, "no project root"
  end
  local argv = {
    vim.v.progpath,
    "-n",
    "-i",
    "NONE",
    "--headless",
    "-u",
    "NONE",
    "-l",
    M.driver(),
    RUN_OPTION[sub] and "run" or sub,
    opts.root,
    RUN_OPTION[sub],
  }
  -- "only this time" (testing.bindings.trust_prompt): this run is trusted, nothing is stored. The answer was given for
  -- a run: looking at the cache does not spend it
  if sub ~= "cache-stats" and require("testing.bindings.trust_prompt").take_once(opts.root) then
    argv[#argv + 1] = "--trust-once"
  end
  local flags = opts.flags or {}
  add_flag(argv, "file", flags.file)
  add_flag(argv, "filter", flags.filter)
  add_flag(argv, "reporter", flags.reporter)
  add_flag(argv, "rtp", flags.rtp)
  add_flag(argv, "config", flags.config)
  add_flag(argv, "cached", flags.cached)
  add_flag(argv, "no-cache", flags.no_cache)
  add_flag(argv, "linked-tmp", flags.linked_tmp)
  add_flag(argv, "changed", flags.changed)
  add_flag(argv, "since", flags.since)
  add_flag(argv, "shard", flags.shard)
  add_flag(argv, "lf", flags.lf)
  add_flag(argv, "ff", flags.ff)
  -- arguments of a subcommand with its own grammar (`conformance --gate`, `surface --from=...`): verbatim
  for _, a in ipairs(flags.raw or {}) do
    argv[#argv + 1] = tostring(a)
  end
  if sub == "run" and opts.json then
    add_flag(argv, "json", opts.json)
  end
  if sub == "run" and opts.events then
    add_flag(argv, "events", opts.events)
  end
  return argv
end

---`<REPO>/x`, a relative path or an absolute one, as an absolute path below `root` (the quickfix list of a run, the
---jumps of the matrix view).
---@param file string
---@param root string
---@return string
function M.resolve_path(file, root)
  if file:sub(1, 6) == "<REPO>" then
    return root .. file:sub(7)
  end
  if file:sub(1, 1) == "/" or file:match("^%a:") then
    return file
  end
  return root .. "/" .. file
end

---@param s any
---@return string
local function one_line(s)
  local text = tostring(s or ""):gsub("%s+", " ")
  return #text > 300 and (require("testing.report.util").cap(text, 297) .. "...") or text
end

---@type table<string, true>
local FAILED = { fail = true, error = true, timeout = true, crash = true, xpass = true }

---Quickfix items for the cases of an IR that did not pass.
---@param ir table Decoded `Testing.Result`.
---@param root string
---@return table[]
function M.failure_items(ir, root)
  local items = {}
  for _, case in ipairs(type(ir) == "table" and ir.cases or {}) do
    if type(case) == "table" and FAILED[case.status] then
      local file, line, why = case.file, case.line, nil
      for _, a in ipairs(type(case.assertions) == "table" and case.assertions or {}) do
        if type(a) == "table" and a.ok == false then
          why = a.msg or ("expected " .. tostring(a.expected) .. ", got " .. tostring(a.actual))
          if type(a.file) == "string" and a.file ~= "" then
            file, line = a.file, a.line or line
          elseif type(a.line) == "number" then
            -- no file: the assertion was written in the file of the case
            line = a.line
          end
          break
        end
      end
      if not why and type(case.error) == "table" then
        why = case.error.message
      end
      if not why then
        why = case.reason
      end
      if type(file) == "string" and file ~= "" then
        items[#items + 1] = {
          filename = M.resolve_path(file, root),
          lnum = type(line) == "number" and line or 1,
          text = one_line(("[%s] %s%s"):format(case.status, case.id, why and (": " .. why) or "")),
          type = "E",
        }
      end
    end
  end
  return items
end

---The files the cases of an IR name, absolute, each once (what a run touched, green or red).
---@param ir table Decoded `Testing.Result`.
---@param root string
---@return string[]
function M.case_files(ir, root)
  local seen, out = {}, {}
  for _, case in ipairs(type(ir) == "table" and type(ir.cases) == "table" and ir.cases or {}) do
    if type(case) == "table" and type(case.file) == "string" and case.file ~= "" then
      local file = M.resolve_path(case.file, root)
      if not seen[file] then
        seen[file] = true
        out[#out + 1] = file
      end
    end
  end
  return out
end

---Read and decode the IR a run wrote; nil with a reason when there is none.
---@param path string|nil
---@return table|nil ir
---@return string|nil err
local function read_ir(path)
  if not path then
    return nil, "no IR path"
  end
  local text, rerr = require("lib.nvim.fs.read")(path)
  if not text then
    return nil, tostring(rerr)
  end
  local ir, derr = require("lib.nvim.json").decode(text)
  if type(ir) ~= "table" or type(ir.summary) ~= "table" then
    return nil, "not a result IR: " .. tostring(derr)
  end
  return ir
end

---@param text string|nil
---@param n integer
---@return string
local function head(text, n)
  local lines = {}
  for line in (text or ""):gmatch("[^\r\n]+") do
    lines[#lines + 1] = line
    if #lines >= n then
      break
    end
  end
  return table.concat(lines, "\n")
end

---Turn the finished child into what the user is shown. Pure apart from reading the IR file.
---@param sub "run"|"list"|"doctor"|"conformance"|"surface"|"budget"|"cache-clear"|"cache-stats"
---@param res { code: integer, signal?: integer, stdout?: string, stderr?: string }
---@param opts Testing.Child.Opts
---@return Testing.Child.Verdict
function M.interpret(sub, res, opts)
  local code = res.code or -1
  local stderr = head(res.stderr, 8)
  if res.signal and res.signal ~= 0 then
    return {
      level = "error",
      message = ("the test process was killed by signal %d (limit %d s); no verdict"):format(
        res.signal,
        math.floor(M.TIMEOUT_MS / 1000)
      ),
      items = {},
    }
  end

  if sub == "cache-stats" then
    local line = (res.stdout or ""):match("cache: (%d+ entr[^\r\n]*%))")
    if code == 0 and line then
      return {
        level = "info",
        message = ("result cache of %s: %s"):format(opts.root, line),
        items = {},
      }
    end
    return {
      level = "error",
      message = ("testing cache-stats failed (exit %d)\n%s"):format(code, stderr),
      items = {},
      refused = require("testing.bindings.trust_prompt").refused(code, res.stderr),
    }
  end

  if sub == "cache-clear" then
    -- the child knows the folder: it read `cache.project_key` and `TESTING_CACHE_HOME` as a run does
    local n, dir = (res.stdout or ""):match("cache cleared: (%d+) entr%a+ removed %(([^\r\n]*)%)")
    if code == 0 and n then
      return {
        level = "info",
        message = ("result cache of %s cleared: %d entr%s removed (%s)"):format(
          opts.root,
          n,
          n == "1" and "y" or "ies",
          dir
        ),
        items = {},
        cache_dir = dir,
      }
    end
    local refused = require("testing.bindings.trust_prompt").refused(code, res.stderr)
    return {
      level = "error",
      message = ("result cache of %s not cleared%s\n%s"):format(
        opts.root,
        refused
            and ": the repository is not trusted, so its .testing.lua, which can name the folder, was not executed"
          or (" (exit %d)"):format(code),
        stderr
      ),
      items = {},
    }
  end

  if sub ~= "run" then
    local lines = vim.split(vim.trim(res.stdout or ""), "\n", { plain = true })
    if code == 1 and M.REPORT_COMMANDS[sub] then
      return {
        level = "warn",
        message = ("testing %s: the report has findings that fail its gate (exit 1)"):format(sub),
        items = {},
        lines = #lines > 0 and lines[1] ~= "" and lines or nil,
      }
    end
    if code ~= 0 then
      -- `--json` with exit 2/3 writes the report document to stderr: that is output for the viewer (its
      -- notes say why), not a message (one line of JSON, often kilobytes long)
      local err_text = vim.trim(res.stderr or "")
      if (#lines == 0 or lines[1] == "") and err_text:sub(1, 1) == "{" then
        return {
          level = "error",
          message = ("testing %s failed (exit %d)"):format(sub, code),
          items = {},
          lines = vim.split(err_text, "\n", { plain = true }),
        }
      end
      return {
        level = "error",
        message = ("testing %s failed (exit %d)\n%s"):format(sub, code, stderr),
        items = {},
        lines = #lines > 0 and lines[1] ~= "" and lines or nil,
      }
    end
    return { level = "info", message = ("testing %s done"):format(sub), items = {}, lines = lines }
  end

  if code == 0 then
    local ir = read_ir(opts.json)
    local s = ir and ir.summary or nil
    return {
      files = ir and M.case_files(ir, opts.root) or nil,
      level = "info",
      message = s and ("all green: %d passed, %d skipped, %d expected failures"):format(
        s.pass or 0,
        s.skip or 0,
        s.xfail or 0
      ) or "all green",
      items = {},
    }
  end

  if code == 1 then
    local ir, why = read_ir(opts.json)
    if not ir then
      return {
        level = "error",
        message = ("the run failed, but its result file could not be read (%s)\n%s"):format(
          one_line(why),
          stderr
        ),
        items = {},
      }
    end
    local items = M.failure_items(ir, opts.root)
    local s = ir.summary
    local bad = (s.fail or 0) + (s.error or 0) + (s.timeout or 0) + (s.crash or 0) + (s.xpass or 0)
    return {
      files = M.case_files(ir, opts.root),
      level = "error",
      message = ("%d failed (%d passed, %d skipped); %d in the quickfix list"):format(
        bad,
        s.pass or 0,
        s.skip or 0,
        #items
      ),
      items = items,
    }
  end

  local kind = code == 2 and "usage or configuration error" or "infrastructure error"
  return {
    level = "error",
    message = ("no verdict: %s (exit %d)\n%s"):format(kind, code, stderr),
    items = {},
  }
end

---Apply a verdict: the notification, the quickfix list, the viewer.
---@param verdict Testing.Child.Verdict
---@param title string
function M.show(verdict, title)
  local notify = require("testing.notify").get()
  if verdict.level == "error" then
    notify.error(verdict.message)
  elseif verdict.level == "warn" then
    notify.warn(verdict.message)
  else
    notify.info(verdict.message)
  end
  if #verdict.items > 0 then
    require("lib.nvim.ui.list").qf(verdict.items, "testing: failures", { open = "auto" })
  end
  if verdict.files or #verdict.items > 0 then
    local ok_diag, err = pcall(require("testing.bindings.diagnostics").apply, verdict)
    if not ok_diag then
      notify.warn("cannot set the diagnostics of the run: " .. tostring(err))
    end
  end
  if verdict.lines and #verdict.lines > 0 then
    local prefix = require("testing.config").get().notify_prefix
    require("lib.nvim.output").create(prefix).dump(verdict.lines, title)
  end
end

---Start the child. The callback runs on the main loop with the verdict, exactly once, when the
---process has ended. When the process cannot be started, nothing is called back: the function
---returns `false` and the reason instead.
---@param sub "run"|"list"|"doctor"|"conformance"|"surface"|"budget"|"cache-clear"|"cache-stats"
---@param opts Testing.Child.Opts
---@param on_done? fun(verdict: Testing.Child.Verdict)
---@return boolean started
---@return string|nil err
function M.start(sub, opts, on_done)
  on_done = on_done or function(verdict)
    M.show(verdict, "testing " .. sub)
  end
  local given = opts
  opts = vim.tbl_extend("force", {}, opts)
  local own_json = false
  if sub == "run" and not opts.json then
    opts.json = vim.fn.tempname() .. ".testing-ir.json"
    own_json = true
  end
  -- While a tree shows results, the run writes its events to a file that is read as it grows
  -- (`testing.bindings.live`); nobody listening: no file, no flag.
  local live_run
  if sub == "run" and not opts.events then
    local ok_live, followed = pcall(function()
      return require("testing.bindings.live").begin(opts.root, opts.live)
    end)
    live_run = ok_live and followed or nil
    if live_run then
      opts.events = live_run.path
    end
  end
  local argv, err = M.build_argv(sub, opts)
  if err then
    if live_run then
      live_run.finish(nil)
    end
    return false, err
  end

  local t0 = vim.uv.hrtime()
  local function finish(res)
    vim.schedule(function()
      if live_run then
        -- before the verdict is read: the stream ends here, also for a run that is started again below
        pcall(live_run.finish, res.code)
      end
      local function report()
        local ok, verdict = pcall(M.interpret, sub, res, opts)
        if not ok then
          verdict = {
            level = "error",
            message = "cannot read the result: " .. tostring(verdict),
            items = {},
          }
        end
        if own_json then
          pcall(os.remove, opts.json)
        end
        if sub == "run" then
          local announce = require("testing.bindings.announce")
          announce.done("run", opts.root, announce.of_run(res), t0)
        end
        on_done(verdict)
      end
      -- an untrusted root: ask once, and on yes run again (with the caller's options, so a fresh IR file)
      local prompt = require("testing.bindings.trust_prompt")
      if not opts.trust_asked and prompt.refused(res.code, res.stderr) then
        prompt.ask(opts.root, function(trusted)
          local again = vim.tbl_extend("force", {}, given, { trust_asked = true })
          if trusted and M.start(sub, again, on_done) then
            if own_json then
              pcall(os.remove, opts.json)
            end
            return
          end
          report()
        end)
        return
      end
      report()
    end)
  end

  local system = (opts.system or vim.system) --[[@as function]]
  local ok, started =
    pcall(system, argv, { cwd = opts.root, text = true, timeout = M.TIMEOUT_MS }, finish)
  if not ok then
    if live_run then
      live_run.finish(nil)
    end
    return false, tostring(started)
  end
  return true
end

return M
