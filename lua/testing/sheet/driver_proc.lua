---@module 'testing.sheet.driver_proc'
-- @cache-env CI
-- (a live sheet reads `CI` and the variables it names, through `testing.sheet.live`; it runs only with
-- `testing sheets run --live`, never in a suite, so no spec result depends on their values)
---@brief An engine of a test sheet as a process of its own: `testing-sheet-driver/1` over stdin and stdout.
---@description
--- One JSON line per command on stdin, one per answer on stdout (schema under `schemas/`), so a driver can be written in
--- any language. `testing.sheet.session` steps through what `new` returns, like `testing.sheet.driver_rpc`. A sheet's app
--- (`testing.sheet.app`) starts here, with the first size, after what a skip depends on, and ends with the driver.
--- A live sheet (`testing.sheet.live`) is gated here as in `testing.sheet.driver_rpc`: only with `--live` and every
--- variable it names; its hosts go to the driver (`options.live_hosts`), every failure and reason is masked, and no
--- picture of a step is kept.

---What opening a size gives when it did not open: a failure, or a skip that says why.
---@class Testing.Sheet.OpenResult
---@field failure? string
---@field skip? string
---@field skip_ci? boolean
---@field browser? string
---@field tag? string The size it really has, where the sheet does not set it (`attach`).
---@field note? string What the result says of the run beside its verdict.

local M = {}

---How long an `exit` step waits for the end of the app by default (ms): a program that closes its window still ends its
---threads and saves its state.
M.EXIT_MS = 5000

---@class Testing.Sheet.DriverHow
---@field label string What the messages call it: `browser driver`.
---@field prepare fun(): string[]|nil, string|nil, string|nil The argv of the driver, or nil and the reason of a
---skip, or nil, nil and the reason of a failure.
---@field lacks? fun(argv: string[]): string|nil Why this driver cannot run the sheet (too old for a step): a skip.
---@field cleanup? fun() What the engine set up for the run goes, after the driver ended.
---@field options fun(app: Testing.Sheet.App|nil): table The `options` of an `open` command.
---@field driver_starts_app? boolean The driver starts the app itself (webview): it is built and filled in, not started.

---@param s Testing.Sheet
---@param opts table `driver_argv`, `driver_margin_ms`, `driver_stop_ms`, `out_dir`, `live`, `getenv`.
---@param ctx Testing.Sheet.DriverContext
---@param how Testing.Sheet.DriverHow
---@return table driver See `testing.sheet.driver_rpc`.
function M.new(s, opts, ctx, how)
  local margin = opts.driver_margin_ms or 60000
  local stop_ms = opts.driver_stop_ms or 6000
  local proc, exit_code, app
  ---An `exit` step saw the app end: the next size starts a new one.
  local app_done = false
  ---The watch of the app's processes while the sheet has a `procs` step (`testing.sheet.proc_watch`).
  ---@type Testing.Sheet.ProcWatch|nil
  local watch
  local answers, partial, stderr = {}, "", {}
  local live = s.live and require("testing.sheet.live") or nil
  ---@type fun(text: any): any
  local mask = function(text)
    return text
  end

  ---Fast context: only tables.
  local function on_stdout(_, data)
    if not data then
      return
    end
    partial = partial .. data
    for line in partial:gmatch("([^\n]*)\n") do
      answers[#answers + 1] = line
    end
    partial = partial:match("([^\n]*)$") or ""
  end

  ---Closed stdin first: the driver takes its browser with it, a killed one may leave a window behind. Kill only what
  ---does not listen.
  local function stop()
    if not proc or exit_code ~= nil then
      return
    end
    pcall(proc.write, proc, nil)
    vim.wait(stop_ms, function()
      return exit_code ~= nil
    end, 10)
    if exit_code == nil then
      pcall(proc.kill, proc, 9)
    end
  end

  local resolved ---@type string[]|nil
  ---The command of the helper process, once: what says whether it can run here at all. Asked before `ctx.prepare`, so a
  ---sheet that is skipped for a missing prerequisite has saved and touched nothing.
  ---@return string[]|nil argv, string|nil skip_reason, string|nil failure_reason
  local function resolve()
    if resolved then
      return resolved
    end
    local argv = opts.driver_argv
    if not argv then
      local prepared, skip_why, fail_why = how.prepare()
      if not prepared then
        return nil, skip_why, fail_why
      end
      argv = prepared
    end
    local lacking = how.lacks and how.lacks(argv)
    if lacking then
      return nil, lacking
    end
    resolved = argv
    return argv
  end

  ---@return string|nil skip_reason, string|nil failure_reason
  local function start()
    local argv, skip_why, fail_why = resolve()
    if not argv then
      return skip_why, fail_why
    end
    local ok, obj = pcall(vim.system, argv, {
      stdin = true,
      text = false,
      stdout = on_stdout,
      stderr = function(_, data)
        if data and #stderr < 50 then
          stderr[#stderr + 1] = data
        end
      end,
    }, function(done)
      exit_code = done.code
    end)
    if not ok then
      return nil, ("the %s did not start: %s"):format(how.label, tostring(obj))
    end
    proc = obj
    return nil
  end

  ---One command, one answer. Nil and why when there is no answer: the driver ended, is too slow, or the run was
  ---cancelled. The last two end the driver: it may still be working on the command.
  ---@param msg table
  ---@param ms integer
  ---@return table|nil answer, string|nil why
  local function request(msg, ms)
    if not proc then
      return nil, ("the %s is not running"):format(how.label)
    end
    pcall(proc.write, proc, vim.json.encode(msg) .. "\n")
    vim.wait(ms, function()
      return #answers > 0 or exit_code ~= nil or ctx.cancelled()
    end, 10)
    local line = table.remove(answers, 1)
    if line then
      local decoded, doc = pcall(vim.json.decode, line)
      if not decoded or type(doc) ~= "table" then
        stop()
        return nil, ("the %s answered something else: %s"):format(how.label, line:sub(1, 200))
      end
      return doc
    end
    if exit_code ~= nil then
      local why = vim.trim(table.concat(stderr)):sub(1, 300)
      return nil, ("the %s ended (exit %d): %s"):format(how.label, exit_code, why)
    end
    stop()
    if ctx.cancelled() then
      return nil, "aborted"
    end
    return nil, ("the %s did not answer in %d ms"):format(how.label, ms)
  end

  local wants_procs = false
  for _, st in ipairs(s.steps or {}) do
    wants_procs = wants_procs or st.procs ~= nil
  end

  ---Watches the app's processes from now on; `of` names another process to watch with all below it.
  ---@param of? integer
  ---@return string|nil skip, string|nil failure
  local function watch_app(of)
    local pw = require("testing.sheet.proc_watch")
    local argv, skip = opts.proc_watch_argv, nil
    if not argv then
      argv, skip = pw.find()
    end
    if not argv then
      return skip, nil
    end
    -- the driver starts the app (webview: tauri-driver under the runner): the driver process is watched, the app is
    -- one of its descendants
    local pid = of or (how.driver_starts_app and proc and proc.pid or (app and app.pid))
    if not pid then
      return nil, "a procs step needs an app this harness starts (its process)"
    end
    local w, err = pw.start(argv, pid, { cancelled = ctx.cancelled })
    if not w then
      return nil, err
    end
    watch = w
    return nil, nil
  end

  local D = {}
  ---What a failure line of a live sheet shows: the values of its variables masked (a sheet that is not live: as is).
  ---@param text any
  ---@return any
  function D.mask(text)
    return mask(text)
  end

  ---@param size { rows: integer, cols: integer }
  ---@return Testing.Sheet.OpenResult|nil
  function D.open_size(size)
    local tag = ("%dx%d"):format(size.cols, size.rows)
    if live then
      local getenv = opts.getenv or vim.uv.os_getenv
      local why, kind = live.gate(s, opts, getenv)
      if why then
        return { skip = why, skip_ci = kind == "ci" or nil }
      end
      mask = live.masker(live.values(s, getenv))
    end
    if s.attach then
      local why, ci = require("testing.sheet.attach").gate(opts.getenv)
      if why then
        return { skip = why, skip_ci = ci }
      end
    end
    if not proc then
      local argv, skip_why, fail_why = resolve()
      if not argv then
        if skip_why then
          return { skip = skip_why }
        end
        return { failure = mask(("%s: %s"):format(tag, tostring(fail_why))) }
      end
    end
    local why = ctx.prepare and ctx.prepare()
    if why then
      return { failure = why }
    end
    local failed = D.open_target(size, tag)
    if failed and failed.failure then
      return { failure = mask(failed.failure), skip = failed.skip }
    end
    return failed
  end

  ---@param size { rows: integer, cols: integer }
  ---@param tag string
  ---@return Testing.Sheet.OpenResult|nil
  function D.open_target(size, tag)
    if not proc then
      local skip_why, fail_why = start()
      if skip_why then
        return { skip = skip_why }
      end
      if fail_why then
        return { failure = ("%s: %s"):format(tag, fail_why) }
      end
    end
    if app and app_done then
      if watch then
        watch.stop()
        watch = nil
      end
      app.stop()
      app, app_done = nil, false
    end
    -- one app for all sizes, as one browser (but a new one after an `exit` step)
    if s.app and not app then
      -- the watch of an app that then did not start
      if watch and not how.driver_starts_app then
        watch.stop()
        watch = nil
      end
      local started, aerr, skip = require("testing.sheet.app").start(s.app, ctx.root, {
        cancelled = ctx.cancelled,
        prepare_only = how.driver_starts_app,
        -- from before the app's start on: what it starts at once is seen too
        watch = wants_procs and not how.driver_starts_app and watch_app or nil,
        first_exit = s.steps and s.steps[1] and s.steps[1].exit,
      })
      if skip then
        return { skip = skip }
      end
      if not started then
        return { failure = ("%s: the app %s did not start: %s"):format(tag, s.app, tostring(aerr)) }
      end
      app = started
      -- the driver starts this app itself: watched is the driver, before it acts
      if wants_procs and how.driver_starts_app then
        local skip_why, fail_why = watch_app()
        if skip_why then
          return { skip = skip_why }
        end
        if fail_why then
          return { failure = ("%s: %s"):format(tag, fail_why) }
        end
      end
    end
    local about = {
      id = s.id,
      root = ctx.root,
      out_dir = opts.out_dir or (ctx.root .. "/TESTS/sheets/out"),
    }
    if s.attach then
      return require("testing.sheet.attach").open(s, about, function(msg)
        return request(msg, margin)
      end)
    end
    local options = how.options(app)
    if live then
      options.live_hosts = vim.deepcopy(s.live.hosts)
    end
    local answer, why = request({
      cmd = "open",
      sheet = about,
      size = size,
      options = options,
    }, margin + (app and app.window_ms or 0))
    if not answer then
      return { failure = ("%s: %s"):format(tag, why) }
    end
    if answer.skip then
      return { skip = tostring(answer.skip) }
    end
    if not answer.ok then
      return { failure = ("%s: %s"):format(tag, tostring(answer.error or answer.reason)) }
    end
    if type(answer.browser) == "string" then
      return { browser = answer.browser }
    end
    return nil
  end

  ---The driver process alone, with no target opened: for a command that needs none (`windows`, `attach`).
  ---@return Testing.Sheet.OpenResult|nil
  function D.begin()
    if proc then
      return nil
    end
    local skip_why, fail_why = start()
    if skip_why or fail_why then
      return { skip = skip_why, failure = fail_why }
    end
    return nil
  end

  ---@param step Testing.Sheet.Step
  ---@param n integer
  ---@return { reason?: string, shot?: string, ms?: number, after_ms?: number, after_n?: integer, measure?: Testing.Sheet.Measure }
  function D.run(step, n)
    local out = D.run_step(step, n)
    out.reason = mask(out.reason)
    return out
  end

  ---The app ends by itself, with the code of the step. It is not asked to end here: a step before did (a key, a click),
  ---or it ends on its own.
  ---@param step Testing.Sheet.Step
  ---@return { reason?: string }
  local function run_exit(step)
    if not app or not app.exit_code then
      return { reason = "an exit step needs an app this harness starts (its process)" }
    end
    local limit = step.timeout or M.EXIT_MS
    vim.wait(limit, function()
      return app.exit_code() ~= nil or ctx.cancelled()
    end, 10)
    local code = app.exit_code()
    if code == nil then
      return {
        reason = ctx.cancelled() and "aborted"
          or ("the app %s still runs after %d ms"):format(s.app, limit),
      }
    end
    app_done = true
    if code ~= step.exit then
      local said = vim.trim(app.stderr()):sub(-300)
      return {
        reason = ("the app %s ended with exit code %d, not %d%s"):format(
          s.app,
          code,
          step.exit,
          said ~= "" and (": " .. said) or ""
        ),
      }
    end
    return {}
  end

  ---@param step Testing.Sheet.Step
  ---@param n integer
  ---@return table
  function D.run_step(step, n)
    if step.exit then
      return run_exit(step)
    end
    -- a fixed wait is not the driver's: nothing is to be looked at, the app only goes on by itself
    if step.pause then
      vim.wait(step.pause, function()
        return ctx.cancelled()
      end, 10)
      return ctx.cancelled() and { reason = "aborted" } or {}
    end
    if step.procs then
      if not watch then
        return { reason = "no watch of the app's processes runs" }
      end
      local reason, err = watch.verdict()
      watch = nil
      -- a later procs step (after this one, or in the next size) judges from here on; without one no watch runs on
      local again
      local later = #(s.sizes or {}) > 1
      for i = n + 1, #(s.steps or {}) do
        later = later or s.steps[i].procs ~= nil
      end
      -- (after an `exit` step the next size watches its own app from the start)
      if later and not app_done then
        again = select(2, watch_app())
      end
      return { reason = err or reason or again }
    end
    -- the app's control interface is read here, not by the driver: the folder and its secret stay in this process
    if step.control then
      local out = require("testing.sheet.control").run(step, app, s.app)
      return { reason = out.reason, skip = out.skip }
    end
    if app then
      local expanded, eerr = require("testing.sheet.app").expand_step(step, app.vars)
      if not expanded then
        return { reason = eerr }
      end
      step = expanded
    end
    -- a `measure` may take its `timeout` per reading, `runs` times
    local own = step.measure
        and (step.runs or 1) * (step.timeout or require("testing.sheet").DEFAULT_WAIT_MS)
      or (step.timeout or 0)
    local answer, why = request({ cmd = "step", n = n, step = step }, own + margin)
    if not answer then
      return { reason = why }
    end
    if not answer.ok then
      return { reason = tostring(answer.reason or answer.error) }
    end
    -- the durations as the driver measured them next to its target (testing-sheet-driver/1 `ms`, `after_ms`)
    local out = {
      shot = answer.shot,
      ms = tonumber(answer.ms),
      after_ms = tonumber(answer.after_ms),
      after_n = tonumber(answer.after_n),
      kept = answer.kept,
      fallback = tonumber(answer.fallback),
    }
    if step.measure and type(answer.values) == "table" and #answer.values > 0 then
      local sheet = require("testing.sheet")
      for _, v in ipairs(answer.values) do
        if not sheet.is_reading(v) then
          out.reason = ("%s: got %s, not a number"):format(step.name, vim.inspect(v))
          return out
        end
      end
      out.measure, out.reason = sheet.measure_of(step, answer.values)
    end
    return out
  end

  ---The picture of the target after a step, moved out of the project's shots into `dir`. Nil when there is none.
  ---@param n integer
  ---@param tag string The size.
  ---@param dir string
  ---@return string|nil
  function D.evidence(n, tag, dir)
    -- a picture cannot be masked
    if live then
      return nil
    end
    local name = ("step-%03d"):format(n)
    local answer = request({ cmd = "step", n = n, step = { shot = name } }, margin)
    if not answer or not answer.ok or type(answer.shot) ~= "string" then
      return nil
    end
    vim.fn.mkdir(dir, "p")
    local to = ("%s/%s-%s.png"):format(dir, tag, name)
    -- A copy, not a rename: the project and the cache folder can lie on different drives.
    local copied = vim.uv.fs_copyfile(answer.shot, to)
    os.remove(answer.shot)
    return copied and to or nil
  end

  ---Another command of `testing-sheet-driver/1` than a step (`scan`), after `open_size`: its answer, or nil and why.
  ---@param msg table
  ---@param ms? integer How long it may take; default the driver's margin.
  ---@return table|nil answer, string|nil why
  function D.ask(msg, ms)
    return request(msg, ms or margin)
  end

  ---The target stays until the next size opens: a window still shows the last step.
  function D.close_size() end

  function D.close()
    if proc then
      if exit_code == nil and not ctx.cancelled() then
        request({ cmd = "close" }, 10000)
      end
      stop()
      proc = nil
    end
    if how.cleanup then
      how.cleanup()
    end
    if watch then
      watch.stop()
      watch = nil
    end
    if app then
      app.stop()
      app = nil
    end
  end

  return D
end

return M
