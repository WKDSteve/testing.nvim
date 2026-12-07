-- TESTS/testing/sheet_rpc_app_spec.lua -- an rpc sheet with an app of `sheets.apps` (testing.sheet.driver_rpc): a
-- small HTTP server (an `nvim -l` script) starts before the first child, once for all sizes; the child finds its
-- `${link}` and `${temp}` as TESTING_APP_LINK and TESTING_APP_TEMP and talks to it for real; afterwards the server and
-- the folder of the run are gone. An app that does not start fails the sheet with its reason.
-- @cache-allow time processes
---@diagnostic disable: missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      msg .. " (got " .. tostring(haystack):sub(1, 800) .. ")"
    )
  end
  local sheet = require("testing.sheet")
  local driver_rpc = require("testing.sheet.driver_rpc")
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/child/support.lua")
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-rpc-app"
  vim.fn.mkdir(root .. "/TESTS/sheets", "p")
  local function write(rel, text)
    local p = root .. "/" .. rel
    vim.fn.mkdir(vim.fs.dirname(p), "p")
    local f = assert(io.open(p, "wb"))
    f:write(text)
    f:close()
    return p
  end
  local function read(p)
    local f = io.open(p, "rb")
    if not f then
      return nil
    end
    local text = f:read("*a")
    f:close()
    return text
  end

  -- 1. what the child learns of its app -------------------------------------------------------------------------------
  local paths, values = driver_rpc.app_env({ temp = "C:/t/run", link = "http://127.0.0.1:9/" })
  eq(paths, { TESTING_APP_TEMP = "C:/t/run" }, "app_env: the folder of the run as a path")
  eq(
    values,
    { TESTING_APP_LINK = "http://127.0.0.1:9/" },
    "app_env: ready.as as it is (an URL is no path)"
  )
  eq({ driver_rpc.app_env(nil) }, { nil, {} }, "app_env: nothing without an app")

  -- 2. a real server ----------------------------------------------------------------------------------------------
  -- says its URL on stdout, writes its pid to the log, answers each request with "hello"
  write(
    "server.lua",
    [[
local uv = vim.uv
local log = assert(io.open(_G.arg[1], "ab"))
log:write(tostring(vim.fn.getpid()), "\n")
log:close()
local server = uv.new_tcp()
assert(server:bind("127.0.0.1", 0))
assert(server:listen(16, function()
  local c = uv.new_tcp()
  server:accept(c)
  c:read_start(function(_, data)
    if data and data:find("\r\n\r\n", 1, true) then
      c:write("HTTP/1.0 200 OK\r\nContent-Length: 5\r\n\r\nhello", function()
        c:close()
      end)
    elseif not data then
      c:close()
    end
  end)
end))
io.stdout:write("http://127.0.0.1:" .. server:getsockname().port .. "/\n")
io.stdout:flush()
vim.wait(120000, function()
  return false
end)
]]
  )
  local nvim = vim.v.progpath:gsub("\\", "/")
  local log = root .. "/server.log"
  write(".testing.lua", "return { sheets = { apps = " .. vim.inspect({
    srv = {
      run = { nvim, "--headless", "-u", "NONE", "-l", "server.lua", log },
      ready = { stdout = "^http://", as = "link", timeout_ms = 20000 },
    },
    broken = {
      run = { nvim, "--headless", "-u", "NONE", "-l", "missing.lua" },
      ready = { stdout = "^http://", as = "link", timeout_ms = 3000 },
    },
  }) .. " } }\n")

  local seen = root .. "/seen"
  -- the child's request: libuv's own TCP, no curl needed; the answer lands in a global a wait step reads
  local fetch = [[
_G.got = nil
local host, port = vim.env.TESTING_APP_LINK:match("^http://([%d.]+):(%d+)/$")
local c = vim.uv.new_tcp()
local parts = {}
c:connect(host, tonumber(port), function(err)
  if err then
    _G.got = "connect: " .. err
    return
  end
  c:write("GET / HTTP/1.0\r\nHost: x\r\n\r\n")
  c:read_start(function(_, data)
    if data then
      parts[#parts + 1] = data
    else
      c:close()
      _G.got = table.concat(parts)
    end
  end)
end)
]]
  local s = assert(sheet.validate({
    id = "rpc-app",
    title = "rpc sheet with an app",
    app = "srv",
    minit = S.minit,
    sizes = { { rows = 24, cols = 80 }, { rows = 12, cols = 40 } },
    steps = {
      { expect = [[(vim.env.TESTING_APP_LINK or ""):match("^http://127%.0%.0%.1:%d+/$") ~= nil]] },
      { expect = [[vim.fn.isdirectory(vim.env.TESTING_APP_TEMP or "") == 1]] },
      {
        lua = ("local f = assert(io.open(%q, 'wb')) f:write(vim.env.TESTING_APP_TEMP) f:close()"):format(
          seen
        ),
      },
      { lua = fetch },
      { wait = [[_G.got ~= nil]], timeout = 10000 },
      { expect = [[_G.got:find("hello", 1, true) ~= nil]], note = "the server answered" },
    },
  }))
  s.path = root .. "/TESTS/sheets/rpc-app.sheet.lua"
  local res = sheet.run(s, { root = root, ci = false, update = false })
  eq(
    { res.ok, res.status, res.failures },
    { true, "pass", {} },
    "rpc+app: every step in both sizes"
  )

  local pids = vim.split(vim.trim(read(log) or ""), "\n", { trimempty = true })
  eq(#pids, 1, "rpc+app: one server for both sizes")
  local temp = read(seen)
  ok(temp ~= nil and temp ~= "", "rpc+app: the child saw the folder of the run")
  eq(vim.fn.isdirectory(temp or ""), 0, "rpc+app: the folder of the run is gone afterwards")
  local pid = tonumber(pids[1])
  local gone = vim.wait(10000, function()
    return not pid or vim.uv.kill(pid, 0) ~= 0
  end, 100)
  ok(gone, "rpc+app: the server has ended")

  -- 3. an app that does not start fails the sheet, with its reason -----------------------------------------------
  local bad = assert(sheet.validate({
    id = "rpc-broken",
    title = "rpc sheet with a broken app",
    app = "broken",
    minit = S.minit,
    steps = { { expect = "true" } },
  }))
  bad.path = root .. "/TESTS/sheets/rpc-broken.sheet.lua"
  local fail = sheet.run(bad, { root = root, ci = false, update = false })
  eq({ fail.ok, fail.status }, { false, "fail" }, "broken: the sheet fails")
  has(table.concat(fail.failures, "\n"), "the app broken did not start", "broken: ... says why")

  vim.fn.delete(root, "rf")
end
