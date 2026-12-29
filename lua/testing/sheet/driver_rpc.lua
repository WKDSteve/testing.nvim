---@module 'testing.sheet.driver_rpc'
-- @cache-env CI
-- (a live sheet reads `CI` and the variables it names, through `testing.sheet.live`; it runs only with
-- `testing sheets run --live`, never in a suite, so no spec result depends on their values)
---@brief Engine "rpc" of a test sheet as a driver: a child editor per size, one step at a time, in this process.
---@description
--- The other engines are processes that speak `testing-sheet-driver/1`; this one needs no process of its own, the
--- child editor is one already (`testing.rpc`). A driver is what `testing.sheet.session` steps through:
---
---   open_size(size)  start the target for one size; nil, or { failure = line } or { skip = reason }
---   run(step, n)     one step; { reason = why } when it failed, { raised = err } when it raised, else {}
---   close_size()     the target of this size goes away
---   prevented()      optional: why the size fails although no step did (an opener that is not in `fakes`), once each
---   close()          everything goes away; safe to call twice

local M = {}

---What the `files` and `setup` of a sheet do in the child before its first step: the files in a fresh folder of its
---sandbox (`vim.g.testing_files` names it), then `require(module).setup(opts)`.
M.SETUP_CHUNK = [[
local files, setup = ...
if type(files) == "table" and next(files) ~= nil then
  local made = vim.fn.tempname()
  vim.fn.mkdir(made, "p")
  local dir = (vim.uv.fs_realpath(made) or made):gsub("\\", "/"):gsub("/+$", "")
  local paths = vim.tbl_keys(files)
  table.sort(paths)
  for _, rel in ipairs(paths) do
    local path = dir .. "/" .. rel:gsub("/$", "")
    if rel:sub(-1) == "/" then
      vim.fn.mkdir(path, "p")
    else
      vim.fn.mkdir(vim.fs.dirname(path), "p")
      local content = files[rel]
      local text = type(content) == "table" and (table.concat(content, "\n") .. "\n") or content
      local f = assert(io.open(path, "wb"))
      f:write(text)
      f:close()
    end
  end
  vim.g.testing_files = dir
end
if type(setup) == "table" then
  local opts = setup.opts
  if opts == nil or opts == vim.NIL then
    opts = {}
  end
  require(setup.module).setup(opts)
end
]]

-- `config = "user"`: one call and the start of a child on the user's whole config (measured: the first draw of a
-- config with 50 plugins took 6 s on Windows)
M.USER_CALL_TIMEOUT_MS = 30000
M.USER_BOOT_TIMEOUT_MS = 60000
-- The RPC limit of a `keys` step without a `timeout` of its own (or the child's own limit, when that is longer): the
-- feed answers only once the typeahead is empty, so keys that run a command that computes (`:checkhealth`) wait for
-- it. 21 sheets in 10 repositories ran `:checkhealth` as keys into the default 10 s under load (2026-11-29).
M.KEYS_TIMEOUT_MS = 60000
---How long the child may take to say what its `g:clipboard` is when its size ends (ms).
M.CLIPBOARD_READ_MS = 2000

-- What answers a prompt, by its name (`testing.rpc.PROMPTS`).
M.ANSWERS = {
  ["hit-enter"] = '{ input = "<CR>" }',
  more = '{ input = "q" } (or " " for the next page)',
  confirm = '{ input = "<letter of a choice>" } (or "<Esc>")',
}

---The failure of a step that ran into a prompt of the child: which prompt, and how a sheet answers it.
---@param prompt string `hit-enter`, `more` or `confirm`
---@return string
function M.prompt_failure(prompt)
  return ("the child shows a %s prompt; answer it with %s (a step { prompt = %q } waits for it)"):format(
    prompt,
    M.ANSWERS[prompt] or '{ input = "<CR>" }',
    prompt
  )
end

---How many of the last lines of the screen a failure behind a prompt quotes.
M.PROMPT_LINES = 6

---What the screen says when `err` is a call that waits behind a prompt of the child (`testing.rpc.prompt_of`): the
---last lines that are not blank, read from what the attached UI was told (no call into the child, which waits), as
---` (the screen says: a | b | c)`. Empty for another error or a screen that cannot be read. A hit-enter prompt at the
---start of a real config named only its kind, and the message that caused it was gone by the next run.
---@param child table
---@param err any
---@return string
function M.prompt_screen(child, err)
  if not require("testing.rpc").prompt_of(err) or type(child.ui_screen) ~= "function" then
    return ""
  end
  local ok, scr = pcall(child.ui_screen)
  if not ok or type(scr) ~= "table" or type(scr.lines) ~= "table" then
    return ""
  end
  local lines = {}
  for _, l in ipairs(scr.lines) do
    local t = vim.trim(tostring(l))
    if t ~= "" then
      lines[#lines + 1] = t:sub(1, 200)
    end
  end
  lines = vim.list_slice(lines, math.max(1, #lines - M.PROMPT_LINES + 1))
  return #lines > 0 and (" (the screen says: " .. table.concat(lines, " | ") .. ")") or ""
end

---Whether the error of a child's start is a time limit that ran out (the boot call, or the first `nvim_ui_attach`),
---not an error the child reported: on a busy machine (a build, a runner, a low CPU priority) the child of a whole
---config is not slow because of the sheet.
---@param err any
---@return boolean
function M.start_timeout(err)
  local s = tostring(err)
  return s:find("timed out after", 1, true) ~= nil or s:find("no answer within", 1, true) ~= nil
end

---What the machine looked like when a start ran out of time: the load (POSIX; Windows has none) and whether this
---run has a lowered CPU priority (`testing.priority`, which its children inherit).
---@param info? { load?: number, cpus?: integer, priority?: integer }
---@return string
function M.load_note(info)
  info = info or {}
  local parts = {}
  if info.load and info.load > 0 then
    parts[#parts + 1] = ("load %.1f on %d CPUs"):format(info.load, info.cpus or 0)
  end
  if info.priority and info.priority > 0 then
    parts[#parts + 1] = "this run has a low CPU priority (TESTING_PRIORITY=normal keeps it normal)"
  else
    parts[#parts + 1] = "run it again when the machine is idle"
  end
  return table.concat(parts, "; ")
end

---The machine as `load_note` reads it.
---@return { load?: number, cpus?: integer, priority?: integer }
function M.machine()
  local okl, load = pcall(vim.uv.loadavg)
  local okp, prio = pcall(vim.uv.os_getpriority, 0)
  return {
    load = okl and load or nil,
    cpus = #(vim.uv.cpu_info() or {}),
    priority = okp and type(prio) == "number" and prio or nil,
  }
end

---The failure of a size whose child did not start in time: marked as a start under load, not as a finding of the
---sheet (`unstarted`; the sheet stays red: a config that hangs at its start looks the same).
---@param tag string The size (`120x30`).
---@param err any
---@param info? { load?: number, cpus?: integer, priority?: integer } Default: `M.machine()`.
---@return { failure: string, unstarted: true }
function M.unstarted_failure(tag, err, info)
  return {
    failure = ("%s: the child did not start in time, the machine may be busy (%s): %s"):format(
      tag,
      M.load_note(info or M.machine()),
      (tostring(err):gsub("^the child did not start: ", ""))
    ),
    unstarted = true,
  }
end

---@param v any
---@return string
local function shown(v)
  local s = vim.inspect(v)
  return #s > 200 and (require("testing.report.util").cap(s, 200) .. "...") or s
end

---@class Testing.Sheet.RpcStepCtx
---@field sheet Testing.Sheet
---@field size table
---@field root string
---@field opts table
---@field snapshots string[]
---@field cancelled fun(): boolean
---@field screen fun(): table
---@field on_restart? fun()

---Run one step; returns nil or the reason it failed, and what a `shot` made (`{ shot = path }`) or why it was skipped
---(`{ skip = why }`), or what a `keep` read (`{ kept = value }`).
---@param child table testing.rpc handle
---@param step Testing.Sheet.Step
---@param ctx Testing.Sheet.RpcStepCtx
---@return string|nil
---@return { shot?: string, skip?: string, measure?: Testing.Sheet.Measure, kept?: any }|nil
local function run_step(child, step, ctx)
  -- `limits` of the sheet: the defaults of its steps; a `timeout` of the step goes first
  local limits = ctx.sheet.limits or {}
  if step.keys then
    -- an error the keys caused (`E492: Not an editor command`) fails the step; feed itself never raises
    child.lua("vim.v.errmsg = ''")
    -- `timeout`: the RPC limit of the keys, as of a `lua` step; without one `M.KEYS_TIMEOUT_MS`. The feed returns once
    -- the typeahead is empty, so keys that run a command that computes (`:checkhealth`) answer only when it is done:
    -- under load that was past the default 10 s (cmdlog.nvim, 2026-11-29: `RPC call nvim_feedkeys timed out after
    -- 10000 ms`)
    child.feed(step.keys, {
      timeout = step.timeout or math.max(M.KEYS_TIMEOUT_MS, child.call_timeout_ms or 0),
    })
    local msg = child.lua_get("vim.v.errmsg")
    if msg ~= nil and msg ~= "" and not step.ignore_errmsg then
      return "the keys caused an error: " .. msg
    end
  elseif step.input then
    child.input(step.input)
  elseif step.call then
    -- the same way as `lua` and `expect`: one RPC call, its limit from the step. The comparison runs in the child,
    -- so results that cannot cross RPC (functions, userdata) can be checked
    return child.request("nvim_exec_lua", {
      M.CALL,
      {
        {
          require = step.call.require,
          fn = step.call.fn,
          args = step.args,
          returns = step.returns,
          matcher = step.matcher,
          save = step.save,
        },
      },
    }, step.timeout or limits.lua) or nil
  elseif step.lua then
    -- `timeout` is the RPC limit of this one call: a command that computes in the child (`:checkhealth`) answers
    -- only when it is done, and under load that is past the default limit
    child.request("nvim_exec_lua", { step.lua, {} }, step.timeout or limits.lua)
  elseif step.settle then
    -- `limits.settle` is the least a settle of this sheet waits for the child to go idle
    local idle, why = child.settle(math.max(step.settle, limits.settle or 0))
    if not idle then
      return why or "not idle"
    end
  elseif step.steady then
    -- read from what the attached UI was told, no call into the child: decorators that draw debounced after the lines
    -- change the picture without a call to wait for, and a file watcher keeps `settle` from ever being idle
    local timeout = step.timeout or (step.steady + require("testing.sheet").DEFAULT_WAIT_MS)
    local deadline = vim.uv.hrtime() + timeout * 1e6
    while true do
      local quiet = child.ui_quiet_ms()
      if quiet and quiet >= step.steady then
        break
      end
      if ctx.cancelled() then
        return "aborted"
      end
      if vim.uv.hrtime() >= deadline then
        return quiet and ("the screen changed %d ms ago, still after %d ms"):format(quiet, timeout)
          or ("the UI drew nothing in %d ms"):format(timeout)
      end
      vim.wait(20)
    end
  elseif step.prompt then
    -- asked through `nvim_get_mode`, which the editor answers in a prompt too: no call waits behind it
    local timeout = step.timeout or require("testing.sheet").DEFAULT_WAIT_MS
    local deadline = vim.uv.hrtime() + timeout * 1e6
    local rpc = require("testing.rpc")
    while true do
      local mode = child.prompt()
      local shown_now = mode and rpc.PROMPTS[mode]
      if shown_now == step.prompt then
        break
      end
      if ctx.cancelled() then
        return "aborted"
      end
      if vim.uv.hrtime() >= deadline then
        return ("no %s prompt after %d ms%s"):format(
          step.prompt,
          timeout,
          shown_now and (" (the child shows a " .. shown_now .. " prompt)") or ""
        )
      end
      vim.wait(20)
    end
  elseif step.wait then
    -- a loop of its own: every poll is an RPC call that waits with `vim.wait` itself, and a
    -- `vim.wait` inside the condition of another one does not keep the outer deadline
    local timeout = step.timeout or limits.wait or require("testing.sheet").DEFAULT_WAIT_MS
    local deadline = vim.uv.hrtime() + timeout * 1e6
    local last
    -- one poll may wait as long as the step: a child busy with the command before it answers the poll only then
    local poll_ms = math.max(child.call_timeout_ms or 0, timeout)
    local expr = "return (" .. step.wait .. ")"
    while true do
      last = child.request("nvim_exec_lua", { expr, {} }, poll_ms)
      if last then
        break
      end
      if ctx.cancelled() then
        return "aborted"
      end
      if vim.uv.hrtime() >= deadline then
        return ("still %s after %d ms"):format(shown(last), timeout)
      end
      vim.wait(20)
    end
  elseif step.measure then
    -- `runs` times, the median counts: one reading under load would make the check flutter
    local sheet = require("testing.sheet")
    local values = {}
    for i = 1, step.runs or 1 do
      -- `timeout`: the RPC limit of one reading, as of a `lua` step (an if, not `a and b or c`: a reading of nil or
      -- false must not be asked a second time)
      local v
      local limit = step.timeout or limits.expect
      if limit then
        v = child.request("nvim_exec_lua", { "return (" .. step.measure .. ")", {} }, limit)
      else
        v = child.lua_get(step.measure)
      end
      if not sheet.is_reading(v) then
        return ("%s: got %s, not a number"):format(step.name, shown(v))
      end
      values[i] = v
    end
    local m, why = sheet.measure_of(step, values)
    return why, { measure = m }
  elseif step.expect then
    -- `timeout`: the RPC limit of the call, as of a `lua` step
    local limit = step.timeout or limits.expect
    local v
    if limit then
      v = child.request("nvim_exec_lua", { "return (" .. step.expect .. ")", {} }, limit)
    else
      v = child.lua_get(step.expect)
    end
    if not v then
      return "got " .. shown(v)
    end
  elseif step.keep then
    -- `testing.sheet.keep` takes it: this step only reads
    local v = child.request(
      "nvim_exec_lua",
      { "return (" .. step.keep .. ")", {} },
      step.timeout or limits.expect
    )
    return nil, { kept = v }
  elseif step.rebaseline then
    -- a plugin that keeps a timer for ever (it was set up by the steps before): that timer is the new quiet of settle
    child.rebaseline()
  elseif step.restart then
    -- as a person does: quit (VimLeavePre runs), start again on what the first editor left in the sandbox
    child.restart({
      quit = true,
      keep_sandbox = true,
      args = M.command_line(step.args or ctx.sheet.args, ctx.size) or {},
    })
    -- the UI first again: the editor lays out its windows for the size of its UI
    child.screen()
    if ctx.on_restart then
      ctx.on_restart()
    end
  elseif step.screen then
    local name = ("%s.%dx%d"):format(step.screen, ctx.size.cols, ctx.size.rows)
    local res = require("testing.screen").compare(name, ctx.screen(), {
      root = ctx.root,
      file = ctx.sheet.path,
      masks = step.masks,
      cursor = step.cursor,
      mode = step.mode,
      groups = step.groups,
      update = ctx.opts.update,
      ci = ctx.opts.ci,
    })
    ctx.snapshots[#ctx.snapshots + 1] = res.message
    if not res.ok then
      return res.message
    end
  elseif step.hl then
    local resolved
    if step.hl.group then
      -- the UI names the group a link ends in: follow the links of the group asked for, in the child
      resolved = child.lua(M.RESOLVE_GROUP, step.hl.group)
      if resolved == nil then
        return ("there is no highlight group %s"):format(step.hl.group)
      end
    end
    return require("testing.screen").hl_check(ctx.screen(), step.hl, resolved)
  elseif step.shot then
    -- the screen drawn as a page and photographed by the browser engine (`testing.sheet.shot`); without it a skip
    local path, failure, skip = require("testing.sheet.shot").take(child.screen(), {
      sheet = ctx.sheet,
      size = ctx.size,
      root = ctx.root,
      name = step.shot,
      out_dir = ctx.opts.out_dir,
      browser = ctx.opts.browser,
    })
    if skip then
      return nil, { skip = skip }
    end
    if failure then
      return failure
    end
    return nil, { shot = path }
  end
  return nil
end

-- In the child: call the function of a `call` step, compare its first result; nil or why it does not hold.
M.CALL = [[
local c = ...
local name = c.require .. "." .. c.fn
local function shown(v)
  local s = vim.inspect(v):gsub("%s*\n%s*", " ")
  if #s <= 200 then
    return s
  end
  local cut = 200
  -- back over continuation bytes: never half a character (the child cannot require testing.report.util)
  while cut > 0 and (s:byte(cut + 1) or 0) >= 128 and s:byte(cut + 1) < 192 do
    cut = cut - 1
  end
  return s:sub(1, cut) .. "..."
end
local value = require(c.require)
for part in c.fn:gmatch("[^.]+") do
  if type(value) ~= "table" then
    value = nil
    break
  end
  value = value[part]
end
if type(value) ~= "function" then
  return ("call %s: no function of that name (%s)"):format(name, type(value))
end
local ok, got = pcall(value, unpack(c.args or {}))
local matcher = c.matcher or (c.returns ~= nil and "deep_eq" or nil)
if matcher == "error" then
  if ok then
    return ("call %s: expected an error, it returned %s"):format(name, shown(got))
  end
  if c.returns and not tostring(got):find(c.returns, 1, true) then
    return ("call %s: the error %s does not hold %s"):format(name, shown(tostring(got)), shown(c.returns))
  end
  return nil
end
if not ok then
  return ("call %s raised: %s"):format(name, tostring(got))
end
local holds = true
if matcher == "type" then
  holds = type(got) == c.returns
  got = holds and got or type(got)
elseif matcher == "eq" then
  holds = got == c.returns
elseif matcher == "deep_eq" then
  holds = vim.deep_equal(got, c.returns)
end
if not holds then
  local what = matcher == "type" and ("type " .. tostring(c.returns)) or shown(c.returns)
  return ("call %s: want %s, got %s"):format(name, what, shown(got))
end
if c.save then
  local mine = rawget(_G, "__testing_saved") or {}
  if rawget(_G, c.save) ~= nil and not mine[c.save] then
    return ("call %s: save: the global %s exists already"):format(name, c.save)
  end
  mine[c.save] = true
  rawset(_G, "__testing_saved", mine)
  rawset(_G, c.save, got)
end
return nil
]]

-- In the child: the group `...` ends in after its links, nil when it is not defined.
M.RESOLVE_GROUP = [[
local name = ...
if vim.fn.hlexists(name) == 0 then
  return nil
end
for _ = 1, 100 do
  local ok, def = pcall(vim.api.nvim_get_hl, 0, { name = name, create = false })
  if not ok or type(def) ~= "table" or not def.link then
    return name
  end
  name = def.link
end
return name
]]

---The command line of a start: the sheet's (or a restart's) arguments after one that gives the editor the sheet's
---size, as a terminal does. What they run at startup (`+LastSession`) lays its windows out for that size; without
---it the editor starts at 80x24 and the UI attached afterwards scales the layout. Nil without arguments.
---@param args string[]|nil
---@param size { rows: integer, cols: integer }
---@return string[]|nil
function M.command_line(args, size)
  if not args or #args == 0 then
    return nil
  end
  return vim.list_extend(
    { "--cmd", ("set lines=%d columns=%d"):format(size.rows, size.cols) },
    args
  )
end

---@class Testing.Sheet.DriverContext
---@field root string The project root (normalized).
---@field snapshots string[] Where the messages of the screen steps go.
---@field cancelled fun(): boolean
---@field prepare? fun(): string|nil Saves the clipboard and lists the windows of the machine (`Session:_prepare`), nil
---when the sheet uses neither. Called when no gate can skip the sheet any more, before anything of it runs.
---@field note? fun(text: string) A remark on the sheet that changes no verdict (`Testing.Sheet.Result.notes`).

M.APP_ENV_PREFIX = "TESTING_APP_"

---What the child of an rpc sheet learns of its app: `TESTING_APP_TEMP` (the folder of the run, a path) and
---`TESTING_APP_<AS>` for the line `ready.as` caught (`TESTING_APP_LINK`, an URL: passed as it is, not as a path).
---@param vars? table<string, string> The `vars` of `testing.sheet.app.start`.
---@return table<string, string>|nil paths, table<string, string> values Nil without an app.
function M.app_env(vars)
  if not vars then
    return nil, {}
  end
  local paths, values = {}, {}
  for k, v in pairs(vars) do
    local name = M.APP_ENV_PREFIX .. k:upper()
    if k == "temp" then
      paths[name] = v
    else
      values[name] = v
    end
  end
  return paths, values
end

---@param s Testing.Sheet
---@param opts table As `testing.sheet.run`; `capture_screen` adds the screen text to each step's answer.
---@param ctx Testing.Sheet.DriverContext
---@return table driver
function M.new(s, opts, ctx)
  local minit = s.minit or require("testing.sheet").DEFAULT_MINIT
  -- absolute: a drive (`C:/`, `C:\`), a POSIX root or a UNC path in either slash style
  if not minit:match("^%a:[/\\]") and not minit:match("^[/\\]") then
    minit = ctx.root .. "/" .. minit
  end
  -- the child inherits what the project lets its spec children inherit (`env_allow` of `.testing.lua`, MAGICK_* for
  -- an ImageMagick that finds its modules through it); never secrets or NVIM*, `testing.child.env` sees to that
  local env_allow = vim.list_extend({}, opts.env_allow or {})
  local loaded = require("testing.config.project").load(ctx.root)
  if not loaded.error and type(loaded.config.env_allow) == "table" then
    vim.list_extend(env_allow, loaded.config.env_allow)
  end
  local D = {}
  local child, size
  ---@type Testing.FakePrograms|nil
  local fake
  local prevented_seen = 0
  -- a live sheet: the values of its variables, masked wherever the run shows something (`testing.sheet.live`)
  local live = s.live and require("testing.sheet.live") or nil
  local mask = function(text)
    return text
  end
  local blocked_seen = 0
  ---What a failure line of a live sheet shows: the values of its variables masked (a sheet that is not live: as is).
  ---@param text any
  ---@return any
  function D.mask(text)
    return mask(text)
  end
  -- the app of `sheets.apps` the sheet names: one for all sizes, started before the first child, stopped by `close`
  ---@type Testing.Sheet.App|nil
  local app

  ---@param new_size { rows: integer, cols: integer }
  ---@return { failure?: string, skip?: string }|nil
  function D.open_size(new_size)
    size = new_size
    local tag = ("%dx%d"):format(size.cols, size.rows)
    local live_env, live_guard
    if live then
      local getenv = opts.getenv or vim.uv.os_getenv
      local why, kind = live.gate(s, opts, getenv)
      if why then
        return { skip = why, skip_ci = kind == "ci" or nil }
      end
      live_env = live.values(s, getenv)
      mask = live.masker(live_env)
      live_guard = live.guard_config(s)
      blocked_seen = 0
    end
    local user
    if s.config == "user" then
      -- the user's installed config, read only; where there is none (CI) the sheet is a skip, never green
      local uc = require("testing.child.user_config")
      local getenv = opts.getenv or os.getenv
      local refused = require("testing.machine").user_config_refusal(opts.getenv)
      if refused then
        return { skip = refused }
      end
      -- the project IS a Neovim config (`sheets.user_config = "root"` in its .testing.lua): the root of the run is the
      -- config, a worktree or the commit `ci commit` checks, not the installed one in %LOCALAPPDATA%\nvim
      local mode = not loaded.error
          and type(loaded.config.sheets) == "table"
          and loaded.config.sheets.user_config
        or nil
      if mode ~= nil and mode ~= "root" then
        return {
          failure = ('%s: sheets.user_config in .testing.lua is %s: the only value is "root"'):format(
            s.id,
            vim.inspect(mode)
          ),
        }
      end
      if mode == "root" then
        local base = getenv
        getenv = function(name)
          if name == uc.CONFIG_ENV then
            return ctx.root
          end
          return base(name)
        end
      end
      local why
      user, why = uc.locate(getenv)
      if not user then
        return { skip = why }
      end
      if mode ~= "root" then
        -- a plugin's own sheet checks the tree of the run, not the checkout the config has installed
        user.project = {
          name = require("testing.sheet.tasks").project_name(ctx.root),
          root = require("testing.paths").root(ctx.root):gsub("/+$", ""),
        }
      end
    end
    if ctx.prepare and not s.requires then
      local why = ctx.prepare()
      if why then
        return { failure = why }
      end
    end
    if s.app and not app then
      local started, aerr, skip =
        require("testing.sheet.app").start(s.app, ctx.root, { cancelled = ctx.cancelled })
      if skip then
        return { skip = skip }
      end
      if not started then
        return { failure = ("%s: the app %s did not start: %s"):format(tag, s.app, tostring(aerr)) }
      end
      app = started
    end
    -- a live sheet's values are keys and URLs, not paths: passed as they are (`raw_env`)
    local env = nil
    local app_paths, app_values = M.app_env(app and app.vars)
    if app_paths then
      env = app_paths
      live_env = vim.tbl_extend("force", app_values, live_env or {})
    end
    if opts.child_env then
      -- what the engine around this driver gives the child, as it is (the pty engine's tmux)
      live_env = vim.tbl_extend("force", live_env or {}, opts.child_env)
    end
    if s.clipboard == "real" then
      -- the child's own `wl-copy` and `wl-paste` (`+` and `*`) look in its private runtime folder otherwise; every
      -- other sheet stays cut off from the compositor
      local socket = require("testing.sheet.clipboard_linux").socket(opts.getenv)
      if socket then
        live_env = vim.tbl_extend("force", { WAYLAND_DISPLAY = socket }, live_env or {})
      end
    end
    if s.fakes then
      -- stand-ins first on the child's PATH, a fresh log per size; a step reads it with
      -- `require("testing.fake_programs").read(vim.env.TESTING_FAKES)`
      if fake then
        fake:close()
      end
      local programs = require("testing.fake_programs")
      fake = programs.new(programs.with_pwsh(s.fakes))
      prevented_seen = 0
      env = vim.tbl_extend("force", env or {}, {
        PATH = fake:path(vim.env.PATH or ""),
        TESTING_FAKES = fake.dir,
      })
    end
    local spawn = vim.tbl_extend("force", {
      root = ctx.root,
      minit = not user and minit or nil,
      user_config = user,
      -- a real config with all its plugins starts and draws slower than a minimal init
      call_timeout_ms = user and M.USER_CALL_TIMEOUT_MS or nil,
      boot_timeout_ms = user and M.USER_BOOT_TIMEOUT_MS or nil,
      size = size,
      -- a live child: its network guard lets it reach the named hosts only
      guard = live_guard or false,
      extra_env = env,
      env_allow = #env_allow > 0 and env_allow or nil,
      raw_env = live_env,
      -- a call behind a prompt fails at once and says so, `screen` reads the prompt from the UI
      watch_prompts = true,
      -- confirm(), input() and inputlist() from Lua answer "cancelled" at once (a lua step that calls input() would
      -- otherwise hang to the RPC timeout); `prompts = "real"` lets them show their prompt for a `prompt` step
      prompts = s.prompts == "real" and "real" or "cancel",
      -- `clipboard = "real"`: `+` and `*` of the child reach the clipboard of the machine (not the fake of a spec)
      real_clipboard = s.clipboard == "real" or nil,
      args = M.command_line(s.args, size),
      -- `before-enter`: the UI is there at `VimEnter` (what a plugin does at startup "only with a UI")
      ui = s.ui,
    }, opts.spawn or {})
    if fake then
      -- the starts of the stand-ins go straight to them (past cmd.exe and the `.exe` search on Windows); installed
      -- FIRST, so a spawn trace of `opts.spawn` (`testing perf`) wraps it and still sees the call as the plugin made it
      local preload =
        { { module = "testing.fake_redirect", opts = { dir = fake.dir, guard = true } } }
      spawn.preload = vim.list_extend(preload, spawn.preload or {})
    end
    -- a spawn that raises is a failure of this size, not an error out of `run` (expect hands the
    -- verdict to the harness, it must not throw past it)
    local spawned, c, err = pcall(require("testing.rpc").spawn, spawn)
    if not spawned then
      c, err = nil, c
    end
    if not c then
      local missing = user and require("testing.child.user_config").missing_plugins(err)
      if missing then
        return { skip = missing }
      end
      if M.start_timeout(err) then
        return M.unstarted_failure(tag, err)
      end
      return { failure = ("%s: the child did not start: %s"):format(tag, tostring(err)) }
    end
    child = c
    -- a sheet is checked against real time: inside a lowered suite its child editor goes back to normal (Windows)
    require("testing.priority").raise(child.pid)
    local answer
    local attached = false
    local ok, perr = pcall(function()
      -- attach the UI first: the editor lays out windows (floats too) for the size of its UI
      child.screen()
      attached = true
      if live then
        -- the guard watches while a case is open: the whole size is one
        child.guard.begin_case({ id = s.id, name = s.title })
      end
      for _, req in ipairs(s.requires or {}) do
        local met, rerr = pcall(child.lua_get, req.lua)
        if not met then
          answer = {
            failure = ("%s: requires %q raised: %s%s"):format(
              tag,
              req.lua,
              tostring(rerr),
              M.prompt_screen(child, rerr)
            ),
          }
          return
        end
        if not rerr then
          answer = { skip = req.reason }
          return
        end
      end
      -- `requires` is met: now, for `setup` may already write the clipboard or open a window
      local why = ctx.prepare and ctx.prepare()
      if why then
        answer = { failure = why }
        return
      end
      -- the sheet's `files` and `setup`, as data: before the first step, in each size (a restart does not repeat them)
      if s.files or s.setup then
        local set, serr =
          pcall(child.lua, M.SETUP_CHUNK, s.files or vim.empty_dict(), s.setup or vim.NIL)
        if not set then
          answer = {
            failure = ("%s: setup before step 1: %s%s"):format(
              tag,
              tostring(serr),
              M.prompt_screen(child, serr)
            ),
          }
          return
        end
      end
    end)
    if not ok then
      if not attached and M.start_timeout(perr) then
        -- the first draw of a child that is still starting (its config loads) is part of its start
        answer = M.unstarted_failure(tag, mask(tostring(perr)))
      else
        answer = { failure = mask(("%s: %s"):format(tag, tostring(perr))) }
      end
    end
    if answer then
      D.close_size()
    end
    return answer
  end

  ---Say it when the init or a step chose a clipboard outside the child and the sheet does not ask for the real one.
  local function note_clipboard()
    if not ctx.note then
      return
    end
    local clipboard = require("testing.child.clipboard")
    -- a child that does not answer now says nothing here: its step did
    local limit = child.call_timeout_ms
    child.call_timeout_ms = math.min(limit or M.CLIPBOARD_READ_MS, M.CLIPBOARD_READ_MS)
    local read, value = pcall(child.lua, clipboard.READ)
    child.call_timeout_ms = limit
    local name = read and clipboard.outside(value)
    if name then
      ctx.note(
        ('g:clipboard is %q, set by the sheet or its init: + and * leave the child; say clipboard = "real" if that is meant'):format(
          (name:gsub("%c", " "))
        )
      )
    end
  end

  ---@param step Testing.Sheet.Step
  ---@return { reason?: string, raised?: string, screen?: string[], shot?: string, skip?: string, measure?: Testing.Sheet.Measure }
  function D.run(step)
    local ok, why, made = pcall(run_step, child, step, {
      sheet = s,
      size = size,
      root = ctx.root,
      opts = opts,
      snapshots = ctx.snapshots,
      cancelled = ctx.cancelled,
      -- a new editor has a new guard: a live sheet opens its case again, or the network goes unwatched
      on_restart = function()
        if live then
          child.guard.begin_case({ id = s.id, name = s.title })
          blocked_seen = 0
        end
      end,
      -- what a screen, hl or snapshot step sees: masked in a live sheet
      screen = function()
        local shot = child.screen()
        return live and live.mask_screen(shot, mask) or shot
      end,
    })
    local out = {}
    local prompt = not ok and require("testing.rpc").prompt_of(why)
    if prompt then
      -- no crash: the child waits for an answer, and the sheet should say which; and what caused it, read from the
      -- UI: in a suite run (no captured screen) the message was otherwise gone by the next run
      out.reason = M.prompt_failure(prompt) .. M.prompt_screen(child, why)
    elseif not ok then
      out.raised = tostring(why)
    elseif why then
      out.reason = why
    elseif made then
      out.shot, out.skip, out.kept = made.shot, made.skip, made.kept
    end
    -- a measure that broke its bound is a failure, and its value is still a result
    if ok and made and made.measure then
      out.measure = made.measure
    end
    if live and not out.raised and not out.reason then
      out.reason = D.blocked()
    end
    -- E3: what the child shows after the step; a stepped run only, the suite never pays for it, and a screen
    -- that cannot be read says nothing about the step
    if opts.capture_screen and not out.raised then
      local got, screen = pcall(child.screen)
      if got and type(screen) == "table" then
        out.screen = vim.tbl_map(mask, screen.lines)
      end
    end
    out.reason, out.raised = mask(out.reason), mask(out.raised)
    return out
  end

  ---What a live child started or reached that its sheet did not name, since the last step; nil when nothing.
  ---@return string|nil
  function D.blocked()
    local got, res = pcall(child.guard.collect)
    local findings = got and type(res) == "table" and res.findings or {}
    local lines = {}
    for i = blocked_seen + 1, #findings do
      local f = findings[i]
      if f.id == "network.blocked" or f.id == "process.spawn_blocked" then
        lines[#lines + 1] = tostring(f.message)
      end
    end
    blocked_seen = #findings
    if #lines == 0 then
      return nil
    end
    return "the live sheet reached what it does not name (live.hosts): "
      .. table.concat(lines, "; ")
  end

  ---The openers of the system that the child would have started since the last call and that are not in `fakes`; nil
  ---when there were none.
  ---@return string|nil
  function D.prevented()
    if not fake then
      return nil
    end
    local all = require("testing.fake_redirect").prevented(fake.dir)
    local new = vim.list_slice(all, prevented_seen + 1)
    prevented_seen = #all
    return #new > 0 and table.concat(new, "; ") or nil
  end

  function D.close_size()
    if child then
      -- here and not after the start: what a step set is seen too
      note_clipboard()
      pcall(child.kill)
      child = nil
    end
  end

  function D.close()
    D.close_size()
    if fake then
      fake:close()
      fake = nil
    end
    if app then
      pcall(app.stop)
      app = nil
    end
  end

  return D
end

return M
