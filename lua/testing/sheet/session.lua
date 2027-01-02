---@module 'testing.sheet.session'
-- @cache-env CI
-- @cache-env TESTING_REAL_DESKTOP
---@brief One run of a test sheet, one step at a time: open, peek, step, close.
---@description
--- `testing.sheet.run` is the loop over this for the rpc engine, `testing sheets step` the same loop with a client
--- in it. Sizes run in order, the first failed step ends a size, and a sheet skipped by `requires` ends the run.
---
---   local session = require("testing.sheet.session").open(s, opts)
---   while session:peek() do       -- what comes next (starts the target of the next size when needed)
---     session:step()              -- exactly that step, returns its result
---   end
---   session:close()               -- always; a second call does nothing
---   local result = session:result()
---
--- Who stops a run: `cancel` makes `result` report `aborted`. It can be called from a libuv callback (it only
--- sets a flag); a `wait` step sees it at its next poll, a browser step at once, anything else when it returns.

local testing_paths = require("testing.paths")
local M = {}

---Whether this runs on a CI service (`CI` set and not `0`/`false`): there a `requires` skip of a feature sheet is red.
---@param getenv? fun(name: string): string|nil Replaced by a spec (default `os.getenv`).
---@return boolean
function M.under_ci(getenv)
  local v = (getenv or os.getenv)("CI")
  return v ~= nil and v ~= "" and v ~= "0" and v:lower() ~= "false"
end

---What a sheet would do to the desktop of the person at this machine: nil when nothing. A stand-in a spec gives for a
---part (`clipboard_backend`, `windows_backend`, a driver of its own) covers that part only.
---@param s Testing.Sheet
---@param opts? table
---@return string|nil
function M.touches_desktop(s, opts)
  opts = opts or {}
  if s.clipboard == "real" and not opts.clipboard_backend then
    return "writes the real clipboard"
  end
  if require("testing.sheet.windows").uses(s) and not opts.windows_backend then
    return "opens programs on the screen"
  end
  local app_stand_in = opts.drivers
    or opts.driver_argv
    or opts.tauri_driver_argv
    or opts.msedgedriver_argv
    or opts.desktop_driver
  local engines = { s.engine }
  for _, t in pairs(s.targets or {}) do
    engines[#engines + 1] = type(t) == "table" and t.engine or nil
  end
  if
    not app_stand_in
    and (vim.tbl_contains(engines, "desktop") or vim.tbl_contains(engines, "webview"))
  then
    return "opens the window of an app"
  end
  return nil
end

---Why such a sheet does not run here without being asked for; nil when it was (`--real-desktop`, `opts.real_desktop`,
---`$TESTING_REAL_DESKTOP=1`) or when it touches nothing. Under CI the gates of the clipboard and of the windows speak.
---@param s Testing.Sheet
---@param opts? table
---@return string|nil why
function M.desktop_gate(s, opts)
  opts = opts or {}
  local what = M.touches_desktop(s, opts)
  if not what or opts.real_desktop or M.under_ci(opts.getenv) then
    return nil
  end
  if (opts.getenv or os.getenv)("TESTING_REAL_DESKTOP") == "1" then
    return nil
  end
  return ("n/a: the sheet %s; it runs only when asked for (--real-desktop or TESTING_REAL_DESKTOP=1)"):format(
    what
  )
end

---@class Testing.Sheet.NextStep
---@field size string The size as a tag: `80x24`.
---@field n integer The number of the step, from 1.
---@field total integer How many steps a size has.
---@field action string `keys`, `wait`, ...
---@field value any The action's value.
---@field note? string

---@class Testing.Sheet.StepResult: Testing.Sheet.NextStep
---@field status "pass"|"fail"|"skip"
---@field ms integer How long the step took (as its driver measured it next to the target, where it does).
---@field after_ms? integer A browser `wait`: from the start of the last acting step (`after_n`) until it held.
---@field after_n? integer
---@field reason? string Why the step failed.
---@field failure? string The failure line, as in `Testing.Sheet.Result.failures`.
---@field shot? string The file of a `shot` step.
---@field image? string A stepped run: the picture of the target after this step, in a folder of the run.
---@field screen? string[] The child's screen after the step (`capture_screen`).
---@field measure? Testing.Sheet.Measure What a `measure` step measured (also when it broke its bound).

---@class Testing.Sheet.Session
---@field sheet Testing.Sheet
---@field opts table
---@field root string
---@field driver? table `testing.sheet.driver_rpc`, `testing.sheet.browser`, ... or `testing.sheet.multi`; none for a
---manual sheet.
---@field provided? string[] the `$<NAME>_DIR` this session set for a worktree (`testing.perf.run.provide_deps`)
---@field failures string[]
---@field snapshots string[]
---@field notes? string[] What is worth saying about the run without being a failure, each once per sheet.
---@field skipped? string
---@field clipboard? Testing.Sheet.Clipboard The real clipboard, saved by `prepare`, put back by `close`.
---@field windows? Testing.Sheet.Windows The windows of other programs, with those open at `prepare`.
---@field prepared? true
---@field release_limits? fun() Gives back what `prepare` kept of the time limits for `close`.
---@field clipboard_error? string Why the clipboard does not hold again what it held, and where that lies.
---@field prepare_error? string Why nothing may run: the clipboard was not saved or the windows were not listed.
---@field machine_skip? true The skip is the gate of the clipboard, of the windows or of a phone (not here by design: no CI failure
---of a feature sheet).
---@field aborted boolean
---@field closed boolean
---@field tag? string The size that is running.
---@field size_i integer
---@field step_i integer
---@field size_open boolean
---@field size_done boolean
local Session = {}
Session.__index = Session

---@param step Testing.Sheet.Step
---@return string action, any value
local function action_of(step)
  local sheet = require("testing.sheet")
  for _, a in ipairs(sheet.ACTIONS) do
    if step[a] ~= nil then
      return a, sheet.value_text(step[a])
    end
  end
  return "?", nil
end
M.action_of = action_of

---@param s Testing.Sheet
---@param opts? table As `testing.sheet.run`, and: `capture_screen`, `headed`, `on_size(tag, state, reason)`.
---@return Testing.Sheet.Session
function M.open(s, opts)
  opts = opts or {}
  local self = setmetatable({
    sheet = s,
    opts = opts,
    root = testing_paths.root(opts.root or vim.fn.getcwd()):gsub("/+$", ""),
    failures = {},
    snapshots = {},
    aborted = false,
    size_i = 0,
    step_i = 0,
    size_open = false,
    size_done = false,
    closed = false,
  }, Session)
  -- a linked worktree (`.claude/worktrees/<name>`) has no sibling checkouts: the dependencies the main checkout
  -- resolves go to the child as `$<NAME>_DIR` while this session lasts, as `testing perf` does (docmap.nvim: the child
  -- of `sheets run` died without lib.nvim); what is set already stays, `close` takes back what was set here
  local perf_run = require("testing.perf.run")
  local main = perf_run.main_checkout(self.root)
  if main then
    self.provided = perf_run.provide_deps(self.root, main, vim.fs.basename(main))
  end
  -- a live sheet that does not run here (no `--live`, CI, a variable not set) is skipped before the clipboard and the
  -- windows of the machine are touched; their driver would only ask when the first size opens. A live sheet without
  -- either is left to its driver.
  if
    s.live
    and (require("testing.sheet.clipboard").uses(s) or require("testing.sheet.windows").uses(s))
  then
    local why, kind = require("testing.sheet.live").gate(s, opts, opts.getenv or vim.uv.os_getenv)
    if why then
      self.skipped, self.skip_ci = why, kind == "ci" or nil
      return self
    end
  end
  -- the clipboard and the windows of the person at the machine only when asked for
  local unasked = M.desktop_gate(s, opts)
  if unasked then
    self.skipped, self.machine_skip, self.skip_ci = unasked, true, true
    return self
  end
  -- the real clipboard (`testing.sheet.clipboard`): not here (no `clipboard = "real"`, CI, another system) the sheet
  -- is a reported skip before anything starts. Only gates here: what it holds is saved by `prepare`
  if require("testing.sheet.clipboard").uses(s) then
    local clipboard = require("testing.sheet.clipboard")
    local why, kind = clipboard.gate(s, { getenv = opts.getenv, backend = opts.clipboard_backend })
    if why then
      self.skipped, self.machine_skip, self.skip_ci = why, true, kind == "ci" or nil
      return self
    end
    self.clipboard = clipboard.new({ backend = opts.clipboard_backend })
  end
  -- a phone (`device`): no runner of a workflow has one, so under CI the sheet is a reported skip of the machine
  if s.device and M.under_ci(opts.getenv) then
    self.skipped, self.machine_skip, self.skip_ci =
      "a sheet on a phone (device) does not run under CI: no phone is attached there", true, true
    return self
  end
  -- the windows of other programs (`testing.sheet.windows`): not here (CI, another system) a reported skip; the
  -- windows open at `prepare` are the ones that do not count
  if require("testing.sheet.windows").uses(s) then
    local windows = require("testing.sheet.windows")
    local why, kind = windows.gate({ getenv = opts.getenv, backend = opts.windows_backend })
    if why then
      self.skipped, self.machine_skip, self.skip_ci = why, true, kind == "ci" or nil
      return self
    end
    self.windows = windows.new({ backend = opts.windows_backend })
  end
  local ctx = {
    root = self.root,
    snapshots = self.snapshots,
    cancelled = function()
      return self.aborted
    end,
    prepare = (self.clipboard or self.windows) and function()
      return self:_prepare()
    end or nil,
    -- once per sheet, not once per size. None with `clipboard = "real"`, the only one is about that; asked here because
    -- the sheet of a target (`multi`) does not carry the field.
    note = s.clipboard ~= "real" and function(text)
      self.notes = self.notes or {}
      if not vim.tbl_contains(self.notes, text) then
        self.notes[#self.notes + 1] = text
      end
    end or nil,
  }
  if s.engine == "rpc" then
    self.driver = require("testing.sheet.driver_rpc").new(s, opts, ctx)
  elseif s.engine == "pty" then
    self.driver = require("testing.sheet.pty").driver(s, opts, ctx)
  elseif s.engine == "browser" then
    self.driver = require("testing.sheet.browser").driver(s, opts, ctx)
  elseif s.engine == "desktop" then
    self.driver = require("testing.sheet.desktop").driver(s, opts, ctx)
  elseif s.engine == "webview" then
    self.driver = require("testing.sheet.webview").driver(s, opts, ctx)
  elseif s.engine == "multi" then
    -- one driver per target, each step on the one it names
    self.driver = require("testing.sheet.multi").driver(s, opts, ctx)
  elseif #s.steps > 0 then
    -- a manual sheet with questions: nothing to start, a person answers
    self.driver =
      { open_size = function() end, close_size = function() end, close = function() end }
  end
  -- (a multi sheet keeps the values itself: every target finds them)
  if s.engine ~= "multi" and require("testing.sheet.keep").uses(s) then
    self.driver = require("testing.sheet.keep").driver(self.driver)
  end
  return self
end

---Stop the run; `result` reports `aborted`. Only sets a flag: safe in a libuv callback.
function Session:cancel()
  self.aborted = true
end

---@param tag string
---@param state string
---@param reason? string
function Session:_notify(tag, state, reason)
  if self.opts.on_size then
    self.opts.on_size(tag, state, reason)
  end
end

---Save the clipboard and list the windows, once. A driver calls it (`ctx.prepare`) when the sheet will not be skipped
---any more, and before anything of the sheet can write the clipboard or open a window.
---@return string|nil err Nothing may run then.
function Session:_prepare()
  if self.prepared then
    return self.prepare_error
  end
  self.prepared = true
  -- stays when a time limit raises in here
  self.prepare_error = "the clipboard and the windows were not looked at to the end, nothing ran"
  local err
  if self.clipboard then
    local serr = self.clipboard:save()
    err = serr and ("the clipboard could not be saved, nothing ran: " .. serr)
    if not serr then
      self.release_limits = require("testing.run.timeout").reserve(
        require("testing.sheet.clipboard").RESTORE_MS,
        "kept for putting the clipboard back"
      )
    end
  end
  if not err and self.windows then
    local berr = self.windows:baseline()
    err = berr and ("the windows could not be listed, nothing ran: " .. berr)
  end
  self.prepare_error = err
  return err
end

---Start sizes until one has a step to run. Nil when the run has nothing left.
---@return Testing.Sheet.NextStep|nil
function Session:peek()
  if self.closed or self.aborted or not self.driver then
    return nil
  end
  local s = self.sheet
  while true do
    if self.size_open then
      if not self.size_done and self.step_i < #s.steps then
        local step = s.steps[self.step_i + 1]
        local action, value = action_of(step)
        return {
          size = self.tag,
          n = self.step_i + 1,
          total = #s.steps,
          action = action,
          value = value,
          note = step.note,
        }
      end
      self.driver.close_size()
      self.size_open = false
      -- one that came after the last step (a timer, a quit)
      local late = self.driver.prevented and self.driver.prevented()
      if late then
        self.failures[#self.failures + 1] = self.tag .. ": " .. late
        self:_notify(self.tag, "failed", late)
      end
    end
    if self.skipped or self.prepare_error or self.size_i >= #s.sizes then
      return nil
    end
    self.size_i = self.size_i + 1
    local size = s.sizes[self.size_i]
    self.tag = ("%dx%d"):format(size.cols, size.rows)
    local answer = self.driver.open_size(size)
    self.browser = answer and answer.browser or self.browser
    if answer and answer.tag then
      self.tag = answer.tag
    end
    if answer and answer.note then
      self.notes = self.notes or {}
      self.notes[#self.notes + 1] = answer.note
    end
    if not answer and (self.clipboard or self.windows) and self:_prepare() then
      -- a driver that did not ask (`ctx.prepare`)
      self.driver.close_size()
    end
    if self.prepare_error then
      answer = { failure = self.prepare_error }
    end
    local early = self.driver.prevented and self.driver.prevented()
    if early then
      -- the minimal init, `requires` or `setup` wanted to start an opener: no skip and no pass
      if not answer then
        self.driver.close_size()
      end
      local why = answer and answer.failure
      answer = { failure = self.tag .. ": " .. early .. (why and "; " .. why or "") }
    end
    if answer and answer.skip then
      self.skipped, self.skip_ci = answer.skip, answer.skip_ci
      self:_notify(self.tag, "skip", answer.skip)
    elseif answer and answer.failure then
      self.failures[#self.failures + 1] = answer.failure
      if answer.unstarted then
        self.unstarted = (self.unstarted or 0) + 1
      end
      self:_notify(self.tag, "failed", answer.failure)
    else
      self.size_open, self.size_done, self.step_i = true, false, 0
      self:_notify(self.tag, "open")
    end
  end
end

---Run the step `peek` names. A question takes its answer here; without one it is passed over and stays with `judge`.
---@param answer? { yes: boolean, note?: string }
---@return Testing.Sheet.StepResult|nil
function Session:step(answer)
  local next_step = self:peek()
  if not next_step then
    return nil
  end
  ---@cast next_step Testing.Sheet.StepResult
  local sheet = require("testing.sheet")
  local step = self.sheet.steps[next_step.n]
  local started = vim.uv.hrtime()
  ---@type Testing.Sheet.StepOut
  local out
  if step.ask then
    out = {}
    if answer and not answer.yes then
      out.reason = "answered no" .. (answer.note and (": " .. answer.note) or "")
    end
  elseif self.windows and require("testing.sheet.windows").owns(step, self.sheet.engine) then
    -- the windows of other programs belong to the machine: looked at and closed here
    out = self.windows:run(step)
  elseif step.clipboard or step.copy then
    -- the clipboard belongs to the machine, not to a target: read and set here for every engine
    out = self.clipboard:run(step, self.root)
  else
    out = self.driver.run(step, next_step.n)
  end
  local prevented = self.driver.prevented and self.driver.prevented()
  if prevented then
    -- first in the line: what else went wrong follows from it
    local why = out.raised or out.reason
    out.raised, out.reason = nil, prevented .. (why and "; " .. why or "")
  end
  -- a driver that times the step next to its target (the browser runner) is believed over the clock here, which also
  -- counts the way to the driver and back
  local ms = out.ms or (vim.uv.hrtime() - started) / 1e6
  next_step.ms = math.floor(ms + 0.5)
  if out.after_ms then
    next_step.after_ms, next_step.after_n = math.floor(out.after_ms + 0.5), out.after_n
  end
  next_step.status = "pass"
  next_step.screen, next_step.shot = out.screen, out.shot
  if out.fallback then
    local note = require("testing.sheet").fallback_note(step, next_step.n, out.fallback)
    self.notes = self.notes or {}
    if not vim.tbl_contains(self.notes, note) then
      self.notes[#self.notes + 1] = note
    end
  end
  if out.measure then
    out.measure.size, out.measure.n = self.tag, next_step.n
    next_step.measure = out.measure
    self.measures = self.measures or {}
    self.measures[#self.measures + 1] = out.measure
  end
  -- only a stepped run asks for it, `sheet.run` pays nothing; a picture that cannot be had fails no step
  if self.opts.evidence_dir and self.driver.evidence and not out.raised then
    next_step.image = self.driver.evidence(next_step.n, self.tag, self.opts.evidence_dir)
  end
  if out.shot then
    self.snapshots[#self.snapshots + 1] = "screenshot " .. out.shot
  end
  if out.skip and not out.raised and not out.reason then
    -- a step that could not be done here (an rpc `shot` without a browser): the others go on, the sheet is a skip
    next_step.status, next_step.reason = "skip", out.skip
    self.step_skips = self.step_skips or {}
    self.step_skips[#self.step_skips + 1] = ("%s step %d, %s: %s"):format(
      self.tag,
      next_step.n,
      sheet._describe(step),
      out.skip
    )
  end
  local line
  if out.raised then
    -- the step that raised by number and kind: `RPC call nvim_exec_lua timed out` alone does not say which
    line = ("%s step %d, %s: %s"):format(self.tag, next_step.n, sheet._describe(step), out.raised)
    next_step.reason = out.raised
  elseif out.reason then
    line = ("%s step %d, %s: %s"):format(self.tag, next_step.n, sheet._describe(step), out.reason)
    next_step.reason = out.reason
  end
  if line and self.driver.mask then
    -- a live sheet: the whole line, the text of the step with it (`testing.sheet.live`)
    line = self.driver.mask(line)
    next_step.reason = self.driver.mask(next_step.reason)
  end
  if line then
    next_step.status, next_step.failure = "fail", line
    self.failures[#self.failures + 1] = line
    self.size_done = true
  elseif next_step.status == "pass" and not step.ask then
    -- a question waits for a person: its time says nothing about the target
    self.timings = self.timings or {}
    self.timings[#self.timings + 1] = {
      size = self.tag,
      n = next_step.n,
      step = sheet._describe(step),
      ms = ms,
      after_ms = out.after_ms,
      after_n = out.after_n,
    }
  end
  self.step_i = next_step.n
  return next_step
end

---The target and everything else goes away. Safe to call twice, after an abort and after a time limit.
function Session:close()
  if self.closed then
    return
  end
  -- a time limit that has passed (or passes now) raises again at its next check: not in here, or the clipboard of the
  -- user stays with what the sheet put there
  local timeout = require("testing.run.timeout")
  timeout.pause()
  self.closed = true
  local ok, err = pcall(self._close, self)
  timeout.resume()
  if not ok then
    error(err, 0)
  end
end

function Session:_close()
  if self.driver then
    pcall(self.driver.close_size)
    pcall(self.driver.close)
  end
  -- after the target is gone: nothing of the run copies any more
  if self.clipboard then
    local ok, rerr = pcall(self.clipboard.restore, self.clipboard)
    self.clipboard = nil
    if not ok or rerr then
      self.clipboard_error = "the clipboard could not be put back: " .. tostring(rerr)
      self.failures[#self.failures + 1] = self.clipboard_error
    end
  end
  if self.release_limits then
    self.release_limits()
    self.release_limits = nil
  end
  if self.windows then
    pcall(self.windows.stop, self.windows)
  end
  if self.provided then
    require("testing.perf.run").restore_deps(self.provided)
    self.provided = nil
  end
end

---The verdict so far, in the shape of `testing.sheet.run`; `aborted` only when `cancel` was called.
---@return Testing.Sheet.Result
function Session:result()
  local result = {
    ok = true,
    status = "pass",
    failures = self.failures,
    snapshots = self.snapshots,
    measures = self.measures,
    timings = self.timings,
    browser = self.browser,
    notes = self.notes,
  }
  if self.aborted then
    -- nothing is proved by half a run, whatever its steps did so far
    result.ok, result.status = false, "aborted"
  elseif #self.failures > 0 then
    result.ok, result.status = false, "fail"
    -- every failure is a child that did not start in time: red (nothing was proved), but no finding of the sheet
    result.unstarted = self.unstarted == #self.failures or nil
  elseif
    self.skipped
    and self.sheet.feature
    and not self.machine_skip
    and not self.sheet.live
    and self.sheet.config ~= "user"
    and M.under_ci(self.opts.getenv)
  then
    -- a feature sheet in CI: the checkouts of the workflow provide what `requires` asks for, so a skip there is a
    -- mistake of the provision, not a machine that lacks a plugin (a live sheet never runs on CI, on purpose; nor
    -- does a sheet of the user's installed config, which no workflow has)
    result.ok, result.status = false, "fail"
    result.failures = {
      ("feature sheet %s is skipped under CI (%s): the workflow provides what `requires` asks for"):format(
        self.sheet.id,
        self.skipped
      ),
    }
  elseif self.skipped then
    -- a missing prerequisite is information, never a green run
    result.status, result.skipped = "skip", self.skipped
    -- a gate that CI closes on purpose (real clipboard, live, windows, phone): `--strict` does not count it
    result.skip_ci = self.skip_ci or nil
  elseif self.step_skips then
    -- so is a step that was skipped (its picture is not there), whatever the other steps proved
    result.status, result.skipped = "skip", table.concat(self.step_skips, "; ")
  elseif self.sheet.engine == "manual" then
    result.status = "manual"
  end
  return result
end

return M
