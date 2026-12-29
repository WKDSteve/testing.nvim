---@module 'testing.check_start'
---@brief `testing check-start [<root>]`: ask each app of `sheets.apps` with `check_start` whether it would start, without
---a window (appkit's `--check-start`, the line `appkit-check-start/1`), and book each of its checks as a case.
---@description
--- In the fast run (the step `check-start` of a pipeline, preset of `testing.ci.presets`) instead of starting the app.
--- Each check prints one line, `ok` or `FAIL`, `<app>/<check>` and its detail; the last line says what a green answer
--- proves and what not: the start was checked without a window, no render is proven. The real start stays in the full
--- run and the smoke of the CI.
---
--- An app whose program is not there, does not end in time, or answers with no line of `appkit-check-start/1` is a
--- skip with its reason, never green. Exit codes: 0 every check of every app holds, 1 a check failed, 2 usage or a
--- `.testing.lua` that does not load, 77 nothing was checked fully (no app with `check_start`, or an app skipped).

local testing_paths = require("testing.paths")
local M = {}

M.SCHEMA = "appkit-check-start/1"
M.EXIT_OK, M.EXIT_RED, M.EXIT_USAGE, M.EXIT_SKIP = 0, 1, 2, 77
---How long an app may take for its answer (it makes no window and does no work of its engine: seconds at most).
M.TIMEOUT_MS = 30000
---What a green answer proves, said with every run.
M.PROVES_LINE =
  "check-start: the start was checked without a window; no render is proven (the real start stays)"

---@class Testing.CheckStart.Case
---@field app string
---@field check string
---@field ok boolean
---@field detail string

---Read the answer of an app: the last non-empty line of its stdout, a document of `appkit-check-start/1`.
---@param stdout string
---@return table|nil doc
---@return string|nil why
function M.parse(stdout)
  local last
  for line in tostring(stdout or ""):gmatch("[^\r\n]+") do
    if line:match("%S") then
      last = line
    end
  end
  if not last then
    return nil, "no line on stdout"
  end
  local ok, doc = pcall(vim.json.decode, last, { luanil = { object = true, array = true } })
  if not ok or type(doc) ~= "table" then
    return nil, "the line is no JSON"
  end
  if doc.schema ~= M.SCHEMA then
    return nil, ("not %s (schema %s)"):format(M.SCHEMA, tostring(doc.schema))
  end
  if type(doc.ok) ~= "boolean" or type(doc.checks) ~= "table" or #doc.checks == 0 then
    return nil, "no checks"
  end
  for _, c in ipairs(doc.checks) do
    if type(c) ~= "table" or type(c.name) ~= "string" or type(c.ok) ~= "boolean" then
      return nil, "a check without name or ok"
    end
  end
  return doc, nil
end

---@class Testing.CheckStart.Deps
---@field run fun(argv: string[], root: string, ms: integer, env?: table<string, string>): { code: integer, stdout: string, stderr: string }
---@field exists fun(path: string): boolean

---@type Testing.CheckStart.Deps
M.deps = {
  run = function(argv, root, ms, env)
    -- a window program on Windows: wait for the process, its exit code is the answer (never assume it behaves like a
    -- console program and returns at once)
    local ok, obj = pcall(require("testing.start"), argv, { cwd = root, text = true, env = env })
    if not ok then
      return { code = -1, stdout = "", stderr = tostring(obj) }
    end
    ---@cast obj vim.SystemObj
    local done = obj:wait(ms)
    return { code = done.code, stdout = done.stdout or "", stderr = done.stderr or "" }
  end,
  exists = function(path)
    return vim.fn.executable(require("testing.start_argv")({ path })[1]) == 1
      or vim.uv.fs_stat(path) ~= nil
  end,
}

---Ask one app. It runs with the `env` of the app's entry, `${temp}` a folder of this question that is removed after
---it: a build that does not know `--check-start` starts as the app would in a sheet (its window off the screens, its
---config in the run's folder), never with the window and the folders of whoever runs it.
---@param name string
---@param spec { exe: string, args?: string[] }
---@param root string
---@param app_env? table<string, string> The `env` of the app's entry.
---@return Testing.CheckStart.Case[] cases
---@return string|nil skip Why the app was not checked.
function M.ask(name, spec, root, app_env)
  local app = require("testing.sheet.app")
  local exe = app.resolve(spec.exe, root)
  if not M.deps.exists(exe) then
    return {}, ("%s: %s is not there (build it first)"):format(name, spec.exe)
  end
  local argv = { exe }
  vim.list_extend(argv, spec.args or { "--check-start" })
  local temp = testing_paths.norm(vim.fn.tempname()) .. "-check-start"
  vim.fn.mkdir(temp, "p")
  local env
  for k, v in pairs(app_env or {}) do
    local e, eerr = app.expand(tostring(v), { temp = temp })
    if not e then
      pcall(vim.fn.delete, temp, "rf")
      return {}, ("%s: env %s: %s"):format(name, k, eerr)
    end
    env = env or {}
    env[k] = e
  end
  local r = M.deps.run(argv, root, M.TIMEOUT_MS, env)
  pcall(vim.fn.delete, temp, "rf")
  if r.code == -1 then
    return {}, ("%s: could not start: %s"):format(name, vim.trim(r.stderr))
  end
  if r.code == 124 then
    return {}, ("%s: no answer within %d ms"):format(name, M.TIMEOUT_MS)
  end
  local doc, why = M.parse(r.stdout)
  if not doc then
    return {}, ("%s: %s (exit %d)"):format(name, why, r.code)
  end
  local cases = {}
  for _, c in ipairs(doc.checks) do
    cases[#cases + 1] = {
      app = name,
      check = c.name,
      ok = c.ok,
      detail = type(c.detail) == "string" and c.detail or "",
    }
  end
  return cases, nil
end

---@param argv string[] `[<root>]`
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer exit
function M.main(argv, sv)
  local root = "."
  for _, a in ipairs(argv) do
    if a == "-h" or a == "--help" then
      sv.out("usage: testing check-start [<root>]")
      return M.EXIT_OK
    elseif a:sub(1, 1) == "-" then
      sv.err("testing check-start: unknown option " .. a)
      return M.EXIT_USAGE
    else
      root = a
    end
  end
  root = testing_paths.root(root):gsub("/$", "")
  local sheets, err = require("testing.sheet.app").config(root)
  if err then
    sv.err("testing check-start: " .. tostring(err))
    return M.EXIT_USAGE
  end
  local names = {}
  for name, spec in pairs(type(sheets.apps) == "table" and sheets.apps or {}) do
    if type(spec) == "table" and spec.check_start ~= nil then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  if #names == 0 then
    sv.out("skip: no app of sheets.apps has check_start")
    return M.EXIT_SKIP
  end
  local red, skipped, checked = 0, {}, 0
  for _, name in ipairs(names) do
    local spec = sheets.apps[name]
    local problem = require("testing.sheet.app").check(spec)
    local cases, skip
    if problem then
      cases, skip = {}, ("%s: %s"):format(name, problem)
    else
      cases, skip = M.ask(name, spec.check_start, root, spec.env)
    end
    if skip then
      skipped[#skipped + 1] = skip
      sv.out("skip " .. skip)
    else
      checked = checked + 1
    end
    for _, c in ipairs(cases) do
      if not c.ok then
        red = red + 1
      end
      sv.out(("%s %s/%s  %s"):format(c.ok and "ok  " or "FAIL", c.app, c.check, c.detail))
    end
  end
  sv.out(M.PROVES_LINE)
  if red > 0 then
    return M.EXIT_RED
  end
  if #skipped > 0 then
    -- the last line is the reason of a skipped step (`testing ci`)
    sv.out("skip: " .. table.concat(skipped, "; "))
    return M.EXIT_SKIP
  end
  return checked > 0 and M.EXIT_OK or M.EXIT_SKIP
end

return M
