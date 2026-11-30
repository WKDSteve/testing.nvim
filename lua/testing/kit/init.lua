---@module 'testing.kit'
---@brief Optional building blocks for specs: what a block replaces or creates is undone when the case ends.
---@description
--- `testing.kit` is the ground the building blocks of specs stand on (a fixture folder, a stand-in for a field, the
--- messages of `vim.notify`, ...): **optional**, a spec that does not use them is unchanged. Two rules hold for every
--- block (docs/KIT.md):
---
--- 1. **What a block replaces or creates, it undoes when the case ends**, whatever the outcome, newest first:
---    `kit.defer(fn)`. The case is the one the runner has open (busted: the `it`; a harness file: the file), or the
---    innermost `kit.scope(fn)` around the call, which undoes it when `fn` returns or raises. A script spec runs as
---    an editor of its own (`nvim -l`) without a case of the runner: it needs a `kit.scope(fn)`.
--- 2. **A block that checks something books the check in the case the runner has open** (`kit.check`, `kit.fail`),
---    with the line of the spec that called the block as its place, under every dialect, the project's own
---    `harness.lua` too. Without a runner (a file started with `nvim -l`) a failed check raises `FAIL <msg>`.
---
--- ```lua
--- local kit = require("testing.kit")
--- local orig = vim.o.columns
--- vim.o.columns = 40
--- kit.defer(function() vim.o.columns = orig end)   -- back when the case ends, also after a failed check
--- ```

local M = {}

---Cleanup lists of the open `kit.scope` calls, innermost last.
---@type function[][]
local SCOPES = {}

---The runner context whose case the blocks act on, when it has one open.
---@return Testing.Assert.Context|nil
local function host()
  local a = require("testing.core.assert").host()
  if a and a.current() then
    return a
  end
  return nil
end

---Is there a case or a scope to undo things in? (A block may check before it changes anything.)
---@return boolean
function M.active()
  return SCOPES[#SCOPES] ~= nil or host() ~= nil
end

---Undo `fn` when the case (or the innermost `kit.scope`) ends, whatever its outcome; newest first.
---@param fn fun()
function M.defer(fn)
  if type(fn) ~= "function" then
    error("testing.kit: defer(fn) takes a function", 2)
  end
  local scope = SCOPES[#SCOPES]
  if scope then
    scope[#scope + 1] = fn
    return
  end
  local a = host()
  if a then
    a.defer(fn)
    return
  end
  error(
    "testing.kit: nothing would undo this: no case of the runner is open and no kit.scope(fn) is around the call "
      .. "(run the spec with testing.nvim, or wrap the code in kit.scope)",
    2
  )
end

---Run `fn(...)`; what it deferred is undone when it returns or raises, newest first. The error of `fn` is raised
---again unchanged; a cleanup that fails raises after all cleanups ran (the first message).
---Note: a failed check inside `fn` that a `pcall` of the spec asked about is booked, not raised (the scope's own
---`pcall` is the innermost protected call; docs/DIALECTS.md): ask such a question outside the scope.
---@param fn function
---@return any ... What `fn` returned.
function M.scope(fn, ...)
  if type(fn) ~= "function" then
    error("testing.kit: scope(fn) takes a function", 2)
  end
  local list = {}
  SCOPES[#SCOPES + 1] = list
  local res = { pcall(fn, ...) }
  -- (an inner scope removed its own list, also when it raised: this one is on top)
  for i = #SCOPES, 1, -1 do
    if SCOPES[i] == list then
      table.remove(SCOPES, i)
      break
    end
  end
  local first
  while #list > 0 do
    local ok, err = pcall(table.remove(list))
    if not ok and first == nil then
      first = tostring(err)
    end
  end
  if not res[1] then
    error(res[2], 0)
  end
  if first then
    error("testing.kit: cleanup failed: " .. first, 0)
  end
  return (table.unpack or unpack)(res, 2, table.maxn(res))
end

---A check of a building block, booked in the open case with the line of the spec that called the block. Without a
---case of the runner a failed check raises `FAIL <msg>`.
---@param value any Truthy holds.
---@param msg string What was checked: it reads as the failure line.
---@return boolean ok
function M.check(value, msg)
  local a = host()
  if a then
    return a.ok(value, msg)
  end
  if not value then
    error("FAIL " .. tostring(msg), 0)
  end
  return true
end

-- ── the building blocks (one file each below lua/testing/kit/, loaded on first use) ──

---B1: a temporary folder with files from a table, its real path with `/`, removed when the case ends.
---`tree` maps a relative path to a string, a list of lines, or (a path ending in `/`) an empty folder.
---@param tree? table<string, string|string[]|true>
---@return string dir
function M.tmpdir(tree)
  return require("testing.kit.tmpdir")(tree)
end

---B2: `target[key] = value` until the case ends; returns the value it replaced. Patching a field again and again puts
---the first value back in the end.
---@param target table
---@param key any
---@param value any
---@return any previous
function M.patch(target, key, value)
  return require("testing.kit.patch").patch(target, key, value)
end

---B2: environment variables until the case ends (`vim.NIL` or `false` removes one); returns the previous values.
---@param vars table<string, string|number|false|userdata>
---@return table<string, string> previous
function M.env(vars)
  return require("testing.kit.patch").env(vars)
end

---B2: `package.loaded[name] = fake` until the case ends (`nil` unloads, the next `require` loads it fresh).
---@param name string
---@param fake any
---@return any previous
function M.module(name, fake)
  return require("testing.kit.patch").module(name, fake)
end

---B3: the messages of `vim.notify` in a list (`{ msg, level, opts }`) until the case ends, with `:has(text, level?)`,
---`:texts()` and `:clear()`. The messages are kept, not shown.
---@return Testing.Kit.Notifications
function M.notifications()
  return require("testing.kit.notifications")()
end

---B4: `vim.system` answered from `script` (a list of `{ match = { argv prefix }, code, signal, stdout, stderr }` or
---`{ match, error = "..." }`; the first line that matches wins) until the case ends. Returns the calls
---(`{ argv, opts, stdin, line }`), in order.
---@param script Testing.Kit.SystemLine[]
---@return Testing.Kit.SystemCall[] calls
function M.system(script)
  return require("testing.kit.system")(script)
end

---B5: wait until `pred()` is truthy and return its value; else a failed check `<what>: not true after <ms> ms`.
---@param pred fun(): any
---@param opts? { timeout?: integer, what?: string, interval?: integer }
---@return any value
function M.wait_until(pred, opts)
  return require("testing.kit.wait").wait_until(pred, opts)
end

---B5: sleep `ms` on purpose; the event loop runs meanwhile.
---@param ms integer
function M.settle(ms)
  return require("testing.kit.wait").settle(ms)
end

---B6: unload `name` (with `opts.prefix` also `name.*`), require it again and return it; unloaded again when the case
---ends, the entries from before come back.
---@param name string
---@param opts? { prefix?: boolean }
---@return any module
function M.fresh(name, opts)
  return require("testing.kit.fresh")(name, opts)
end

---B7: a scratch buffer with `lines` (current, `ft`, `name`, `cursor`), wiped when the case ends.
---@param lines? string[]
---@param opts? { ft?: string, name?: string, cursor?: integer[], current?: boolean }
---@return integer buf
function M.buf(lines, opts)
  return require("testing.kit.buf").buf(lines, opts)
end

---B7: all lines of a buffer (default: the current one).
---@param buf? integer
---@return string[]
function M.lines(buf)
  return require("testing.kit.buf").lines(buf)
end

---B8: `fn(...)` must raise; returns the error (a passed check), else a failed check and nil. Built on `a.ask`.
---@param fn function
---@return any err
function M.raises(fn, ...)
  return require("testing.kit.raises")(fn, ...)
end

---A failed check of a building block (see `check`).
---@param msg string
---@return boolean ok always false
function M.fail(msg)
  local a = host()
  if a then
    return a.fail(msg)
  end
  error("FAIL " .. tostring(msg), 0)
end

return M
