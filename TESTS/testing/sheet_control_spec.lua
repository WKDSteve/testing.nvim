-- TESTS/testing/sheet_control_spec.lua -- the `control` step of a sheet (`testing.sheet.control`): a number the app says
-- through the control interface of the appkit family, read with the secret of the app's folder (never in the sheet),
-- checked against min / max until its timeout; a reported skip without an interface. A hub in memory stands in for
-- the app: it writes hub.json and control.secret, pairs, exchanges the code and answers a route (chunked).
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
  local control = require("testing.sheet.control")
  local app_mod = require("testing.sheet.app")

  local root = vim.fs.normalize(vim.fn.tempname()) .. "-control"
  vim.fn.mkdir(root .. "/TESTS/sheets", "p")
  local function write(rel, text)
    local p = root .. "/" .. rel
    local f = assert(io.open(p, "wb"))
    f:write(text)
    f:close()
    return p
  end
  local nvim = vim.v.progpath:gsub("\\", "/")
  local SECRET = "the-secret-of-the-folder"

  -- the hub: dropouts_per_hour is 2.5 for the first two readings and 0 from the third on (a step waits for it)
  local hub = write("fake_hub.lua", [[
local dir = assert(os.getenv("HUB_DIR"))
local SECRET, CODE, TOKEN = "]] .. SECRET .. [[", "the-code", "the-token"
local reads, once = 0, 0
local server = vim.uv.new_tcp()
server:bind("127.0.0.1", 0)
server:listen(16, function()
  local c = vim.uv.new_tcp()
  server:accept(c)
  local buf = ""
  c:read_start(function(_, data)
    if not data then
      c:close()
      return
    end
    buf = buf .. data
    local head, body = buf:match("^(.-)\r\n\r\n(.*)$")
    if not head then
      return
    end
    if #body < tonumber(head:match("Content%-Length: (%d+)") or "0") then
      return
    end
    local method, path = head:match("^(%u+) (%S+)")
    local auth = head:match("\nAuthorization: ([^\r]*)")
    local function reply(status, doc, chunked)
      local text = vim.json.encode(doc)
      local out
      if chunked then
        local half = math.floor(#text / 2)
        out = ("HTTP/1.1 %d X\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n%x\r\n%s\r\n%x\r\n%s\r\n0\r\n\r\n")
          :format(status, half, text:sub(1, half), #text - half, text:sub(half + 1))
      else
        out = ("HTTP/1.1 %d X\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"):format(status, #text, text)
      end
      c:write(out, function()
        c:shutdown(function()
          c:close()
        end)
      end)
    end
    if method == "POST" and path == "/api/control/pair" then
      if auth == "Bearer " .. SECRET then
        reply(200, { code = CODE })
      else
        reply(401, { error = "no" })
      end
    elseif method == "POST" and path == "/auth/exchange" then
      local okj, sent = pcall(vim.json.decode, body)
      if head:find("\nOrigin: http://127.0.0.1:") and okj and sent.code == CODE then
        reply(200, { token = TOKEN })
      else
        reply(403, { error = "no" })
      end
    elseif method == "GET" and path == "/api/x/hang" then
      return -- it takes the request and never answers
    elseif method == "GET" and path == "/api/x/once" then
      once = once + 1
      if once > 1 then
        return -- answers the first reading, then never again
      end
      reply(200, { inputs = { { peak_db = -17.5 } } })
    elseif method == "GET" and path == "/api/x/state" then
      if auth ~= "Bearer " .. TOKEN then
        reply(401, { error = "no" })
        return
      end
      reads = reads + 1
      reply(200, {
        dropouts_per_hour = reads >= 3 and 0 or 2.5,
        glitches = 2,
        label = "x",
        inputs = { { peak_db = -17.5 } },
      }, true)
    else
      reply(404, { error = "no" })
    end
  end)
end)
local port = server:getsockname().port
local function put(name, text)
  local f = assert(io.open(dir .. "/" .. name, "wb"))
  f:write(text)
  f:close()
end
put("control.secret", SECRET .. "\n")
put("hub.json", vim.json.encode({ app = "x", port = port, pid = 1, version = "1", instance = "i" }))
vim.wait(120000)
]])
  write("fake_app.lua", "vim.wait(120000)\n")
  local function entry(extra)
    return vim.tbl_extend("force", {
      run = { nvim, "--headless", "-u", "NONE", "-l", "fake_hub.lua" },
      env = { HUB_DIR = "${temp}" },
      window = "demo",
    }, extra or {})
  end
  write(".testing.lua", "return { sheets = { apps = " .. vim.inspect({
    hub = entry({ control = "${temp}" }),
    plain = {
      run = { nvim, "--headless", "-u", "NONE", "-l", "fake_app.lua" },
      window = "demo",
    },
  }) .. " } }\n")
  local log = root .. "/driver.log"
  local fake = write(
    "fake_driver.lua",
    [[
local log = _G.arg[1]
while true do
  local line = io.stdin:read("*l")
  if not line then break end
  local f = assert(io.open(log, "ab")); f:write(line, "\n"); f:close()
  local cmd = vim.json.decode(line)
  io.stdout:write(vim.json.encode({ schema = "testing-sheet-driver/1", ok = true }), "\n")
  io.stdout:flush()
  if cmd.cmd == "close" then break end
end
]]
  )
  local function opts()
    return {
      root = root,
      driver_argv = { nvim, "--headless", "-u", "NONE", "-l", fake, log },
      driver_margin_ms = 20000,
      driver_stop_ms = 2000,
    }
  end

  -- 1. where the number is ---------------------------------------------------------------------------------------------
  do
    local doc = { a = { b = { 4, { c = 5 } } }, z = 0, n = vim.NIL }
    eq({ control.at(doc, "z") }, { 0 }, "a key")
    eq({ control.at(doc, "a.b.1") }, { 4 }, "a list position from 1")
    eq({ control.at(doc, "a.b.2.c") }, { 5 }, "deeper")
    local _, why = control.at(doc, "a.b.3")
    eq(why, "a.b.3 is not there", "a position past the end")
    _, why = control.at(doc, "n")
    eq(why, "n is null", "a null is no value, and says so")
    _, why = control.at(doc, "z.y")
    has(why, "z holds no fields", "a number has no fields")
    ok(control.valid_at("inputs.1.peak_db") and control.valid_at("a-b_c"), "names and positions")
    for _, bad in ipairs({ "", ".a", "a.", "a..b", "a b", "a/b" }) do
      ok(not control.valid_at(bad), "not a place: " .. vim.inspect(bad))
    end
    ok(control.valid_path("/api/pult/state") and control.valid_path("/a?b=1"), "routes")
    for _, bad in ipairs({ "api/x", "/a b", "/a/../b", "", "/a\r\nX: y" }) do
      ok(not control.valid_path(bad), "not a route: " .. vim.inspect(bad))
    end
    eq(control.judge({ at = "x", max = 0 }, 0), nil, "on the bound holds")
    has(control.judge({ at = "x", max = 0 }, 0.5), "x is 0.5, above 0", "above max")
    has(control.judge({ at = "x", min = -60 }, -61), "x is -61, below -60", "below min")
    has(control.judge({ at = "x" }, "loud"), 'x is "loud", not a number', "a text is no number")
    has(control.judge({ at = "x" }, true), "not a number", "nor is a boolean")
    eq(control.judge({ at = "x" }, { a = 1 }), "x is a table, not a number", "a table is named")
    eq(control.judge({ at = "x" }, { 1, 2 }), "x is a list, not a number", "so is a list")
    eq(
      control.judge({ at = "x" }, ("y"):rep(200)),
      ('x is "%s..., not a number'):format(("y"):rep(57)),
      "a long text is cut"
    )
  end

  -- 2. the shape -------------------------------------------------------------------------------------------------------
  do
    local function load(engine, step, app)
      return sheet.validate({
        id = "c.x",
        title = "T",
        engine = engine,
        app = app or "hub",
        steps = { step },
      })
    end
    local good =
      { control = "/api/x/state", at = "inputs.1.peak_db", min = -60, max = 0, timeout = 2000 }
    ok(load("desktop", good) ~= nil, "a control step in a desktop sheet")
    ok(load("webview", good) ~= nil, "... and in a webview sheet")
    ok(load("browser", good) ~= nil, "... and in a browser sheet")
    ok(
      load("desktop", { control = "/api/x/state", at = "glitches" }) ~= nil,
      "min and max may be left out"
    )
    for _, c in ipairs({
      { "rpc", good, "control is not a step of" },
      { "desktop", { control = "/api/x/state" }, "a control step takes at" },
      { "desktop", { wait = "x", at = "y" }, "a control step takes at" },
      { "desktop", { control = "api/x", at = "y" }, ".control: a route of the app from /" },
      { "desktop", { control = "/a/../b", at = "y" }, ".control: a route of the app from /" },
      { "desktop", { control = "/a", at = "a..b" }, ".at: keys and list positions" },
      { "desktop", { control = "/a", at = "y", min = 1, max = 0 }, "min is above max" },
      { "desktop", { control = "/a", at = "y", max = 1 / 0 }, ".max must be a finite number" },
      {
        "desktop",
        { control = "/a", at = "y", name = "n" },
        "name, unit and runs belong to a measure step",
      },
      {
        "desktop",
        { control = "/a", at = "y", runs = 2 },
        "name, unit and runs belong to a measure step",
      },
      { "desktop", { control = "/a", at = 1 }, ".at must be a string" },
    }) do
      local s, err = load(c[1], c[2])
      ok(s == nil, "refused: " .. vim.inspect(c[2]))
      has(err, c[3], "... says why")
    end
    -- min and max still belong to a measure step only, apart from control
    local _, err = load("desktop", { wait = "x", max = 1 })
    has(err, "name, min, max, unit and runs belong to a measure step", "max on a wait step")

    eq(
      app_mod.check({ run = { "x" }, control = "${temp}" }),
      nil,
      "an app may name its control folder"
    )
    has(
      app_mod.check({ run = { "x" }, control = "" }),
      "control must be a folder",
      "not an empty one"
    )
    has(app_mod.check({ run = { "x" }, control = 1 }), "control must be a folder", "nor a number")
  end

  -- 3. the step against the hub ----------------------------------------------------------------------------------------
  do
    eq(
      control.run({ control = "/api/x/state", at = "glitches" }, nil, nil).skip,
      "the sheet names no app: a control step reads the control interface of its app",
      "no app: a skip"
    )
    has(
      control.run({ control = "/api/x/state", at = "glitches" }, { vars = {} }, "plain").skip,
      'the app plain has no control interface (no control in sheets.apps["plain"])',
      "an app without a control folder: a skip"
    )
    local empty = vim.fs.normalize(vim.fn.tempname()) .. "-empty"
    vim.fn.mkdir(empty, "p")
    local out = control.run(
      { control = "/api/x/state", at = "glitches", timeout = 300 },
      { control = empty },
      "hub"
    )
    eq(
      out.reason,
      "no hub.json and control.secret yet (in 300 ms)",
      "a folder the hub never wrote: red"
    )
    vim.fn.delete(empty, "rf")

    local dir = vim.fs.normalize(vim.fn.tempname()) .. "-hub"
    vim.fn.mkdir(dir, "p")
    local proc = vim.system(
      { nvim, "--headless", "-u", "NONE", "-l", hub },
      { env = { HUB_DIR = dir }, cwd = root }
    )
    ok(
      vim.wait(15000, function()
        return vim.uv.fs_stat(dir .. "/hub.json") ~= nil
      end, 20),
      "the hub came up"
    )
    local app = { control = dir }
    local function step(t)
      return control.run(
        vim.tbl_extend("force", { control = "/api/x/state", timeout = 3000 }, t),
        app,
        "hub"
      )
    end
    local held = step({ at = "dropouts_per_hour", max = 0 })
    eq(held, { value = 0 }, "it reads again until the number holds (2.5, 2.5, then 0)")
    eq(
      step({ at = "inputs.1.peak_db", min = -60, max = 0 }),
      { value = -17.5 },
      "a level in a list"
    )
    eq(step({ at = "glitches" }), { value = 2 }, "without bounds: a number")
    local red = step({ at = "glitches", max = 0, timeout = 300 })
    eq(
      red.reason,
      "glitches is 2, above 0 (in 300 ms)",
      "a number that never holds: red, with the last reading"
    )
    red = step({ at = "label", timeout = 300 })
    eq(red.reason, 'label is "x", not a number (in 300 ms)', "a text is red")
    red = step({ at = "inputs.2.peak_db", timeout = 300 })
    eq(red.reason, "inputs.2 is not there (in 300 ms)", "a place that is not there is red")
    red = step({ control = "/api/x/nope", at = "glitches", timeout = 300 })
    eq(red.reason, "/api/x/nope gave HTTP 404 (in 300 ms)", "a route the hub does not know")
    -- a hub that never answers holds the step about its timeout, not the 5 s of a request
    local began = vim.uv.hrtime()
    red = step({ control = "/api/x/hang", at = "glitches", timeout = 300 })
    local took = (vim.uv.hrtime() - began) / 1e6
    eq(red.reason, "no answer in time (in 300 ms)", "a hub that never answers")
    ok(
      took < 2500,
      ("... ends near its timeout of 300 ms, not after 5 s (took %d ms)"):format(took)
    )
    red = step({ at = "inputs", timeout = 300 })
    eq(red.reason, "inputs is a list, not a number (in 300 ms)", "a list is named, not printed")
    -- the request that the end of the step cuts short does not replace what the app last said
    red = step({ control = "/api/x/once", at = "inputs", timeout = 1500 })
    eq(
      red.reason,
      "inputs is a list, not a number (in 1500 ms)",
      "the last answer stays the reason"
    )
    -- another secret than the hub's: the pairing is refused, and the secret is in no message
    local f = assert(io.open(dir .. "/control.secret", "wb"))
    f:write("not-the-secret")
    f:close()
    red = step({ at = "glitches", timeout = 300 })
    eq(red.reason, "pairing was refused (HTTP 401) (in 300 ms)", "a wrong secret")
    proc:kill(9)
    proc:wait(5000)
    vim.fn.delete(dir, "rf")
  end

  -- 4. a sheet: the step runs in this process, the driver never sees it ------------------------------------------------
  do
    vim.fn.delete(log)
    local s = assert(sheet.validate({
      id = "c.hub",
      title = "T",
      engine = "desktop",
      app = "hub",
      steps = {
        { click = "Start" },
        {
          control = "/api/x/state",
          at = "dropouts_per_hour",
          max = 0,
          timeout = 5000,
          note = "no dropouts",
        },
        { control = "/api/x/state", at = "inputs.1.peak_db", min = -60, max = 0 },
        { control = "/api/x/state", at = "glitches", max = 0, timeout = 200, note = "no glitches" },
      },
    }))
    local res = sheet.run(s, opts())
    eq(res.status, "fail", "the third control step is red")
    eq(
      res.failures,
      { "1000x700 step 4, no glitches (control /api/x/state): glitches is 2, above 0 (in 200 ms)" },
      "its line"
    )
    local text = table.concat(vim.fn.readfile(log), "\n")
    ok(not text:find('"control"', 1, true), "the driver was given no control step")
    ok(not text:find(SECRET, 1, true), "nor the secret")
    has(text, '"click":"Start"', "the window steps went to the driver")

    -- a browser sheet: step by step through the driver, not as one plan of the runner
    vim.fn.delete(log)
    local function page(steps)
      return assert(sheet.validate({
        id = "c.page",
        title = "T",
        engine = "browser",
        app = "hub",
        steps = steps,
      }))
    end
    local planned = 0
    local page_opts = vim.tbl_extend("force", opts(), {
      run = function()
        planned = planned + 1
        return { code = 0, stdout = '{"failures":[],"shots":[],"steps":[]}', stderr = "" }
      end,
    })
    local browsed = sheet.run(
      page({
        { click = "#mute" },
        { control = "/api/x/state", at = "dropouts_per_hour", max = 0, timeout = 5000 },
        { click = "#after" },
      }),
      page_opts
    )
    eq({ browsed.status, browsed.failures }, { "pass", {} }, "a browser sheet with a control step")
    eq(planned, 0, "... is no plan of the runner")
    text = table.concat(vim.fn.readfile(log), "\n")
    ok(not text:find('"control"', 1, true), "the browser driver was given no control step")
    ok(not text:find(SECRET, 1, true), "nor the secret")
    local mute, after = text:find("#mute", 1, true), text:find("#after", 1, true)
    ok(mute and after and mute < after, "the page went on after the control step")
    browsed = sheet.run(
      page({ { control = "/api/x/state", at = "glitches", max = 0, timeout = 200 } }),
      page_opts
    )
    has(
      browsed.failures[1],
      "step 1, control /api/x/state: glitches is 2, above 0 (in 200 ms)",
      "a number out of its bounds is red in a browser sheet too"
    )
    ok(not vim.inspect(browsed):find(SECRET, 1, true), "no secret in the result")

    local plain = assert(sheet.validate({
      id = "c.plain",
      title = "T",
      engine = "desktop",
      app = "plain",
      steps = {
        { control = "/api/x/state", at = "glitches", max = 0 },
        { click = "Start" },
      },
    }))
    local skipped = sheet.run(plain, opts())
    eq(skipped.status, "skip", "an app without an interface: the sheet is a skip")
    ok(skipped.ok, "... not a failure")
    has(
      skipped.skipped,
      'step 1, control /api/x/state: the app plain has no control interface (no control in sheets.apps["plain"])',
      "the reason names the step and the app"
    )
  end

  vim.fn.delete(root, "rf")
end
