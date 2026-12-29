---@module 'testing.bindings.trust_prompt'
-- @cache-env CI TESTING_TRUST TESTING_TRUST_ROOTS
---@brief Asks once whether to trust a project root a run from the editor was refused for.
---@description
--- The workspace trust gate (`testing.trust`) ends a run in an untrusted root with exit 2 and a message that
--- contains `trust.REFUSED`. From the command line that is the answer; from the editor (`:Testing <cmd>`,
--- `:Testing ci`) the user is asked once instead: yes stores the root (`trust.add`, the same store
--- `testing trust add <root>` writes) and the caller starts the run again, no leaves the refusal as it is.
--- Without a UI (a headless nvim) nobody can answer: no question, the refusal stands.

local testing_paths = require("testing.paths")
local M = {}

M.YES = "Yes, trust it and save that"
M.ONCE = "Only this time"
M.NO = "No"
M.YES_ALL = "Yes, trust them and save that"

---The roots a "only this time" answer was given for and no run has used yet (normalized). The run that follows the
---answer takes it (`M.take_once`) and its child gets `--trust-once`: trusted for that run, nothing stored.
---Each with the time it was given: a run that never started must not leave a grant for a later, different run
---(`M.ask_many` drops its grant as soon as the run it asked for has started).
---@type table<string, number>
local once = {}

---How long an "only this time" waits for its run to build the child's arguments (seconds).
M.ONCE_TTL_S = 60

---Seam for specs: seconds on a monotonic clock.
---@return number
function M.clock()
  return vim.uv.hrtime() / 1e9
end

---@param root string
---@return string
local function key(root)
  return testing_paths.trim(testing_paths.norm(root))
end

---Grant `root` one run without storing anything.
---@param root string
function M.allow_once(root)
  once[key(root)] = M.clock()
end

---Did the user say "only this time" for `root` and has no child used it yet? Taking it spends it: the next run is asked
---about again. Called where the argument list of a child is built (`testing.bindings.child`, `testing.ci.editor`,
---`testing.ci.repos`, `testing.sheet.panel`).
---@param root string
---@return boolean
function M.take_once(root)
  local k = key(root)
  local at = once[k]
  once[k] = nil
  return at ~= nil and M.clock() - at <= M.ONCE_TTL_S
end

---Seam for specs: is there a UI that can answer?
---@return boolean
function M.interactive()
  return #vim.api.nvim_list_uis() > 0
end

---Seam for specs: the trust context `trust.add` stores with (nil: the default store).
---@type Testing.Trust.Ctx|nil
M.ctx = nil

---Did the child end with the trust gate's refusal?
---@param code integer|nil
---@param stderr string|nil
---@return boolean
function M.refused(code, stderr)
  return code == 2
    and type(stderr) == "string"
    and stderr:find(require("testing.trust").REFUSED, 1, true) ~= nil
end

---Ask whether to trust `root`. `on_answer(true)` after the root was stored, `on_answer(false)` when there is no UI,
---the user said no or cancelled, or storing failed (then with the reason, which is also notified).
---@param root string
---@param on_answer fun(trusted: boolean, err?: string)
function M.ask(root, on_answer)
  if not M.interactive() then
    on_answer(false)
    return
  end
  -- the harmless answer first: a cancelled question (nil) is the first one's meaning, a no
  vim.ui.select({ M.NO, M.ONCE, M.YES }, {
    prompt = ("testing: %s is not trusted; running it executes its .testing.lua, TESTS/minimal_init.lua and specs. Trust it?"):format(
      root
    ),
  }, function(choice)
    if choice == M.ONCE then
      M.allow_once(root)
      on_answer(true)
      return
    end
    if choice ~= M.YES then
      on_answer(false)
      return
    end
    local ok, err = require("testing.trust").add(root, M.ctx)
    if not ok then
      require("testing.notify")
        .get()
        .error("testing: cannot trust " .. root .. ": " .. tostring(err))
      on_answer(false, err)
      return
    end
    on_answer(true)
  end)
end

---The environment that decides the trust gate in a child (`scripts/testing.lua` reads the same three names).
---@return table<string, string|nil>
local function trust_env()
  local env = {}
  for _, name in ipairs({ "CI", "TESTING_TRUST", "TESTING_TRUST_ROOTS" }) do
    env[name] = vim.uv.os_getenv(name)
  end
  return env
end

---The roots of `dirs` the gate would refuse a run in. Never raises: a root that cannot be decided is left out (the
---child says what it says).
---@param dirs string[]
---@return string[]
function M.untrusted(dirs)
  local trust = require("testing.trust")
  local ctx = vim.tbl_extend("force", { env = trust_env() }, M.ctx or {})
  local out = {}
  for _, dir in ipairs(dirs) do
    local ok, d = pcall(trust.decide, dir, ctx)
    if ok and type(d) == "table" and not d.trusted then
      out[#out + 1] = dir
    end
  end
  return out
end

---Ask once for all the roots of a multi-repository run that are not trusted, then `on_done()`. Yes stores them all
---(`trust.add`), no (or no UI, or an escape) leaves them as they are: the run starts anyway, and the child reports an
---untrusted repository as an `error` row, as it does from the command line.
---
---"Only this time" is offered only with `opts.once`, for a run of one repository. A run over several works on them in
---processes of its own, which a grant of this editor does not reach (or, given to the whole process, would also trust
---repositories nobody was asked about). The grant is for the run `on_done` starts: that builds the argument list of its
---child before it returns, and a grant it did not take is dropped, so that no later run finds it.
---@param dirs string[] The repositories of the run.
---@param on_done fun(trusted?: string[]) Called once, after the answer.
---@param opts? { once?: boolean } `once`: offer "only this time" (a run of one repository).
function M.ask_many(dirs, on_done, opts)
  local pending = M.interactive() and M.untrusted(dirs) or {}
  if #pending == 0 then
    on_done()
    return
  end
  local names = vim.tbl_map(function(d)
    return vim.fs.basename(d)
  end, pending)
  local once_offered = opts ~= nil and opts.once == true
  vim.ui.select(once_offered and { M.NO, M.ONCE, M.YES_ALL } or { M.NO, M.YES_ALL }, {
    prompt = ("testing: %d of the repositories are not trusted (%s); running them executes their .testing.lua, TESTS/minimal_init.lua and specs. Trust them?"):format(
      #pending,
      #names > 5 and (table.concat(vim.list_slice(names, 1, 5), ", ") .. ", ...")
        or table.concat(names, ", ")
    ),
  }, function(choice)
    if once_offered and choice == M.ONCE then
      for _, dir in ipairs(pending) do
        M.allow_once(dir)
      end
      local ran, err = pcall(on_done, pending)
      for _, dir in ipairs(pending) do
        once[key(dir)] = nil
      end
      if not ran then
        error(err, 0)
      end
      return
    end
    if choice ~= M.YES_ALL then
      on_done()
      return
    end
    local stored = {}
    for _, dir in ipairs(pending) do
      local ok, err = require("testing.trust").add(dir, M.ctx)
      if ok then
        stored[#stored + 1] = dir
      else
        require("testing.notify")
          .get()
          .error("testing: cannot trust " .. dir .. ": " .. tostring(err))
      end
    end
    on_done(stored)
  end)
end

return M
