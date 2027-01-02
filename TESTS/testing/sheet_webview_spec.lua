-- TESTS/testing/sheet_webview_spec.lua -- the "webview" engine of test sheets (testing.sheet.webview): the shape of its
-- steps, the skip without node, tauri-driver or msedgedriver, and the whole way down where node exists: the sheet,
-- webview_runner.mjs and the WebDriver requests it sends, against a stand-in for tauri-driver that records them. The
-- app is built and filled in here but started by the driver (tauri-driver starts it), never by the sheet. A real
-- WebView2 app is docmap-desktop's sheet, by hand: not on every machine.
-- @cache-allow time processes
-- @cache-env TESTING_NODE TESTING_TAURI_DRIVER TESTING_MSEDGEDRIVER
---@diagnostic disable: missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      -- what came first: the report cuts a long message, and a failed run's own words are what tells why
      ("%s: got %s, expected %s"):format(msg, vim.inspect(actual), vim.inspect(expected))
    )
  end
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      msg .. " (got " .. tostring(haystack):sub(1, 800) .. ")"
    )
  end
  local sheet = require("testing.sheet")
  local webview = require("testing.sheet.webview")

  local root = vim.fs.normalize(vim.fn.tempname()) .. "-webview"
  vim.fn.mkdir(root .. "/TESTS/sheets", "p")
  local function write(rel, text)
    local p = root .. "/" .. rel
    local f = assert(io.open(p, "wb"))
    f:write(text)
    f:close()
    return p
  end

  -- 1. the shape -------------------------------------------------------------------------------------------------------
  do
    local s = assert(sheet.validate({
      id = "w.x",
      title = "T",
      engine = "webview",
      app = "window",
      steps = {
        { wait = "document.title !== ''", timeout = 100 },
        { press = "Control+k" },
        { click = "#a" },
        { hover = "#a" },
        { focus = "#a" },
        { blur = true },
        { expect = "true" },
        { shot = "panel" },
        { ask = "Does it look right?" },
      },
    }))
    eq(s.sizes, { { rows = 700, cols = 1000 } }, "its default size is a window in pixels")
    for _, c in ipairs({
      { { open = "x" }, "open is not a step of a webview sheet" },
      { { scheme = "dark" }, "scheme is not a step of a webview sheet" },
      { { drag = { from = "#a", to = "#b" } }, "drag is not a step of a webview sheet" },
      { { keys = "x" }, "keys is not a step of a webview sheet" },
      { { toggle = "x" }, "toggle is not a step of a webview sheet" },
    }) do
      local none, why = sheet.validate({
        id = "x",
        title = "T",
        engine = "webview",
        app = "a",
        steps = { c[1] },
      })
      ok(none == nil, "refused: " .. vim.inspect(c[1]))
      has(why, c[2], "... says so")
    end
    local _, no_app =
      sheet.validate({ id = "x", title = "T", engine = "webview", steps = { { expect = "1" } } })
    has(no_app, "a webview sheet names its app", "a webview sheet needs an app")
    local _, unknown = sheet.validate({ id = "x", title = "T", engine = "web", steps = {} })
    has(unknown, "rpc, browser, desktop, webview or manual", "the engines are named")
  end

  -- 2. what is missing is a skip ----------------------------------------------------------------------------------------
  do
    local function rows(names)
      local out = {}
      for _, n in ipairs({ "node", "tauri-driver", "msedgedriver" }) do
        out[#out + 1] = { name = n, path = names[n] }
      end
      return out
    end
    local none, why = webview.prerequisites(rows({ node = "n", ["tauri-driver"] = "t" }))
    if require("testing.platform").is_macos() then
      has(why, "macOS", "macOS has no WebDriver of Tauri")
    else
      ok(none == nil, "without msedgedriver nothing runs")
      has(why, "msedgedriver is not installed", "... and the skip says what is missing")
      local found =
        webview.prerequisites(rows({ node = "n", ["tauri-driver"] = "t", msedgedriver = "m" }))
      eq(found, { node = "n", tauri_driver = "t", msedgedriver = "m" }, "all three: found")
      -- tauri-driver only off Windows: there the runner speaks to msedgedriver itself
      local no_tauri = webview.prerequisites(rows({ node = "n", msedgedriver = "m" }))
      if require("testing.platform").is_windows() then
        eq(
          no_tauri,
          { node = "n", msedgedriver = "m" },
          "Windows: node and msedgedriver are enough"
        )
      else
        eq(no_tauri, nil, "elsewhere tauri-driver is needed too")
      end
    end
    local s = assert(sheet.validate({
      id = "w.skip",
      title = "T",
      engine = "webview",
      app = "window",
      steps = { { expect = "true" } },
    }))
    local res = sheet.run(s, { root = root, tools = rows({}) })
    eq(res.status, "skip", "a sheet without its tools is a reported skip, never green")
  end

  -- 3. the whole way down, against a stand-in for tauri-driver ---------------------------------------------------------
  local node
  for _, row in ipairs(require("testing.tier3").tools()) do
    if row.name == "node" then
      node = row.path
    end
  end
  if not node or require("testing.platform").is_macos() then
    print("n/a  node is not installed (or macOS): the runner is not run")
    return
  end
  -- The program itself, not a launcher on the PATH (nvm for Windows, Volta): that one starts the real node as its child,
  -- so the stand-in driver would sit one level below the pid the runner knows, unlike a real msedgedriver.
  local node_said = vim.system({ node, "-p", "process.execPath" }, { text = true }):wait(30000)
  local real_path = vim.trim(node_said.stdout or "")
  if node_said.code == 0 and vim.uv.fs_stat(real_path) then
    node = real_path
  end

  -- Windows: the runner starts msedgedriver itself (the stand-in plays it), elsewhere tauri-driver
  local WIN = require("testing.platform").is_windows()
  local DRV = WIN and "msedgedriver" or "tauri-driver"
  local log = root .. "/wd.log"
  local fake = write(
    "fake_tauri_driver.mjs",
    [[
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { appendFileSync, existsSync, readFileSync } from 'node:fs';
// the page: for how many questions it still loads (a file beside the log), and whether a reload cut a script off
let loading = existsSync(process.env.FAKE_WD_LOG + '.loading') ? Number(readFileSync(process.env.FAKE_WD_LOG + '.loading', 'utf8')) : 0;
let reloaded = false;
// as tauri-driver (--port N --native-driver X, elsewhere) or as msedgedriver itself (--port=N, Windows)
const arg = (name) => {
  const i = process.argv.indexOf(name);
  if (i >= 0) return process.argv[i + 1];
  const eq = process.argv.find((a) => a.startsWith(name + '='));
  return eq ? eq.slice(name.length + 1) : undefined;
};
const port = Number(arg('--port'));
const native = arg('--native-driver') ?? null;
const role = process.argv.includes('--native-driver') ? 'tauri-driver' : 'msedgedriver';
const host = arg('--host') ?? null;
const log = (o) => appendFileSync(process.env.FAKE_WD_LOG, JSON.stringify(o) + '\n');
const nativePort = arg('--native-port') === undefined ? null : Number(arg('--native-port'));
// the trees started before this one that still run now: an earlier try must be gone before the next one starts
const alive = [];
try {
  for (const line of readFileSync(process.env.FAKE_WD_LOG, 'utf8').split('\n').filter(Boolean)) {
    const doc = JSON.parse(line);
    if (doc.started) {
      try {
        process.kill(doc.pid, 0);
        alive.push(doc.pid);
      } catch {
        // gone
      }
    }
  }
} catch {
  // no log yet
}
log({
  started: true,
  pid: process.pid,
  port,
  native,
  role,
  host,
  nativePort,
  alive,
  cwd: process.cwd().replace(/\\/g, '/'),
  probe: process.env.SHEET_PROBE ?? null,
  wv2: process.env.WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS ?? null,
});
if (process.env.FAKE_EXIT) process.exit(3);
// deaf: runs, but nothing answers on its port (a tauri-driver that is slow to come up)
if (process.env.FAKE_DEAF) setInterval(() => {}, 60000);
const E ='element-6066-11e4-a52e-4f735466cecf';
createServer((req, res) => {
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    const json = body ? JSON.parse(body) : undefined;
    const path = req.url;
    if (path !== '/status') log({ method: req.method, path, body: json ?? null });
    const send = (code, value) => {
      res.writeHead(code, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ value }));
    };
    if (path === '/status') return send(200, { ready: true });
    if (path === '/session') {
      // the session cannot be made (msedgedriver conflict, the app crashed): the process stays up, as tauri-driver does
      if (process.env.FAKE_SESSION_FAIL) return send(500, { error: 'session not created', message: 'conflict' });
      // the app as the driver's own program: it does not end with the driver (on Windows only a program that node starts
      // detached is like that, as the one of msedgedriver is; elsewhere it stays in the driver's group)
      if (process.env.FAKE_CHILD) {
        const child = spawn(process.execPath, ['-e', 'setInterval(() => {}, 60000)'],
          { stdio: 'ignore', detached: process.platform === 'win32', windowsHide: true });
        log({ child: child.pid });
      }
      return send(200, { sessionId: 's1', capabilities: {} });
    }
    if (path.endsWith('/element')) {
      if (json.value === '#missing') return send(404, { error: 'no such element', message: 'none' });
      return send(200, { [E]: 'e1' });
    }
    if (path.endsWith('/execute/sync')) {
      // testing sheets scan: the page's elements as the runner's SCAN_PAGE gives them
      if (json.script.startsWith('// testing-scan')) {
        return send(200, {
          url: 'tauri://localhost/',
          title: 'Demo',
          elements: [{ id: 1, parent: null, depth: 0, role: 'button', name: 'Save', text: null, testid: null,
            target: { role: 'button', name: 'Save' }, unique: true, matches: 1, max: json.args[0] }],
          problems: [],
        });
      }
      // `fill` selects what the field holds (SELECT_ALL)
      if (json.script.includes('selectNodeContents')) return send(200, true);
      // a CSS stage the page cannot evaluate
      if (json.script.startsWith('const found = [...document.querySelectorAll') && json.args[0] === '##') {
        return send(400, { error: 'javascript error', message: "'##' is not a valid selector" });
      }
      // a CSS stage of a target (FIND_STAGE): `#gone` is nowhere
      if (json.script.startsWith('const found = [...document.querySelectorAll')) {
        return send(200, json.args[0] === '#gone' ? { count: 0 } : { [E]: 'e3' });
      }
      // the runner's search of a target by role or text (FIND_TARGET): `{ text = "nope" }` is nowhere
      if (json.script.includes('const roleOf')) {
        return send(200, json.args[0].text === 'nope' ? { count: 0 } : { [E]: 'e2' });
      }
      if (json.script.startsWith('// testing-loaded')) return send(200, loading-- <= 0);
      if (json.script.includes('RELOADS') && !reloaded) {
        reloaded = true;
        return send(500, { error: 'javascript error', message: 'document unloaded while waiting for result' });
      }
      // a `keep`: the text of a target, and an expression
      if (json.script.includes('el.innerText.trim()')) return send(200, 'Order 7');
      if (json.script.includes('KEEP_NUMBER')) return send(200, 4711);
      if (json.script.includes('NAVIGATOR')) {
        return send(500, { error: 'javascript error', message: "null is no object (reading 'navigator')" });
      }
      if (json.script.includes('THROWS') || (json.script.includes('LOADED') && loading > 0)) return send(500, { error: 'javascript error', message: 'boom' });
      return send(200, json.script.includes('activeElement') ? '' : !json.script.includes('FALSY'));
    }
    if (path.endsWith('/screenshot')) return send(200, Buffer.from('png').toString('base64'));
    send(200, null);
    if (req.method === 'DELETE' && path === '/session/s1') setTimeout(() => process.exit(0), 50);
  });
}).listen(process.env.FAKE_DEAF ? 0 : port, '127.0.0.1');
]]
  )
  -- the app of a live sheet on Windows, which the runner starts itself: it says what it got and answers on the debugging
  -- port named in WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS, as WebView2 does
  local fake_app = write(
    "fake_app.mjs",
    [[
import { createServer } from 'node:http';
import { appendFileSync } from 'node:fs';
const wv2 = process.env.WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS ?? '';
const port = Number((wv2.match(/--remote-debugging-port=(\d+)/) ?? [])[1]);
appendFileSync(process.env.FAKE_WD_LOG, JSON.stringify({ app: true, pid: process.pid, wv2, argv: process.argv.slice(2) }) + '\n');
if (port) {
  createServer((req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ Browser: 'fake WebView2' }));
  }).listen(port, '127.0.0.1');
} else setInterval(() => {}, 60000);
]]
  )
  write(
    ".testing.lua",
    "return { sheets = { apps = { window = { run = { 'app.exe', '--demo', '${temp}' }, "
      .. "env = { SHEET_PROBE = 'probe-${temp}', FAKE_WD_LOG = '"
      .. log
      .. "' } }, failing = { run = { 'app.exe' }, env = { FAKE_SESSION_FAIL = '1', FAKE_WD_LOG = '"
      .. log
      .. "' } }, exits = { run = { 'app.exe' }, env = { FAKE_EXIT = '1', FAKE_WD_LOG = '"
      .. log
      .. "' } }, deaf = { run = { 'app.exe' }, env = { FAKE_DEAF = '1', FAKE_WD_LOG = '"
      .. log
      .. "' } }, liveapp = { run = { '"
      .. vim.fs.normalize(node)
      .. "', '"
      .. fake_app
      .. "', '--demo' }, env = { FAKE_WD_LOG = '"
      .. log
      .. "', WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS = '--from-the-app-env' } } } } }\n"
  )
  local s = assert(sheet.validate({
    id = "w.run",
    title = "T",
    engine = "webview",
    app = "window",
    sizes = { { cols = 900, rows = 600 } },
    steps = {
      { wait = "document.title !== ''", timeout = 2000 },
      { press = "Control+k" },
      { click = "#a" },
      { hover = "#a" },
      { focus = "#a" },
      { blur = true },
      { shot = "panel" },
      { frame = "#f", note = "into the iframe" },
      { frame = false, note = "back to the window" },
      { expect = "FALSY", note = "fails" },
      { click = "#never" },
    },
  }))
  local res = sheet.run(s, {
    root = root,
    out_dir = root .. "/out",
    tools = {
      { name = "node", path = node },
      { name = "tauri-driver", path = "unused" },
      { name = "msedgedriver", path = "msedge-fake" },
    },
    tauri_driver_argv = { node, fake },
    msedgedriver_argv = WIN and { node, fake } or nil,
    -- no driver_margin_ms: the default (60 s) is only an upper bound. 20 s here was red on a loaded Windows runner
    -- (4 jobs): node had not even started the stand-in when `open` gave up ("did not answer in 20000 ms")
    driver_stop_ms = 4000,
  })
  eq(res.status, "fail", "sheet.run of a webview sheet goes through the runner")
  eq(
    res.failures,
    { "900x600 step 10, fails (expect FALSY): got false" },
    "the line of the failed step"
  )
  eq(
    vim.tbl_map(vim.fs.normalize, res.snapshots),
    { "screenshot " .. root .. "/out/w.run.panel.900x600.png" },
    "the picture"
  )
  local f = io.open(root .. "/out/w.run.panel.900x600.png", "rb")
  eq(f and f:read("*a"), "png", "... decoded from the driver's base64")
  if f then
    f:close()
  end

  local calls = {}
  for _, line in ipairs(vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}) do
    calls[#calls + 1] = vim.json.decode(line)
  end
  local start = calls[1] or {}
  ok(start.started, "the stand-in for the driver was started")
  eq(start.role, DRV, "... as " .. DRV)
  if WIN then
    eq(start.host, "127.0.0.1", "... msedgedriver itself, on the loopback")
  else
    eq(start.native, "msedge-fake", "... with msedgedriver as its native driver")
  end
  -- a process reports its folder with every link resolved (the temp folder is reached through one on macOS)
  local function real(dir)
    return vim.fs.normalize(vim.uv.fs_realpath(dir or "") or tostring(dir))
  end
  eq(real(start.cwd), real(root), "... in the project root")
  ok(
    type(start.probe) == "string"
      and start.probe:find("^probe%-") ~= nil
      and not start.probe:find("${", 1, true),
    "... with the app's env, filled in (" .. tostring(start.probe) .. ")"
  )
  eq(start.wv2, vim.NIL, "... and no host rules for a sheet that is not live")

  -- a live sheet: its page keeps to its hosts through the switch WebView2 reads from its environment. msedgedriver sets
  -- that variable for an app it starts and drops the inherited one, so on Windows the runner starts the app itself,
  -- the switch and a debugging port in the variable, and the driver attaches to that port
  do
    vim.fn.writefile({}, log)
    local live_sheet = assert(sheet.validate({
      id = "w.live",
      title = "T",
      engine = "webview",
      app = "liveapp",
      sizes = { { cols = 900, rows = 600 } },
      live = { hosts = { "api.deepl.com" }, cost = "nothing, a stand-in" },
      steps = { { wait = "document.title !== ''", timeout = 2000 } },
    }))
    local live_res = sheet.run(live_sheet, {
      root = root,
      out_dir = root .. "/out",
      live = true,
      getenv = function()
        return nil
      end,
      tools = {
        { name = "node", path = node },
        { name = "tauri-driver", path = "unused" },
        { name = "msedgedriver", path = "msedge-fake" },
      },
      tauri_driver_argv = { node, fake },
      msedgedriver_argv = WIN and { node, fake } or nil,
      driver_stop_ms = 4000,
    })
    if WIN then
      local lines = vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}
      local app_line, drv_line, session_line
      for _, line in ipairs(lines) do
        local doc = vim.json.decode(line)
        if doc.app then
          app_line = app_line or doc
        elseif doc.started then
          drv_line = drv_line or doc
        elseif doc.path == "/session" then
          session_line = session_line or doc
        end
      end
      ok(
        app_line ~= nil,
        "a live webview sheet: the runner starts the app itself (" .. #lines .. " lines)"
      )
      app_line = app_line or { wv2 = "" }
      local port = tostring(app_line.wv2):match("%-%-remote%-debugging%-port=(%d+)")
      eq(
        app_line.wv2,
        "--from-the-app-env --remote-debugging-port="
          .. tostring(port)
          .. ' --host-resolver-rules="MAP * ~NOTFOUND, EXCLUDE localhost, EXCLUDE api.deepl.com"',
        "... the host rules and a debugging port reach WebView2, after the switches the app had"
      )
      eq(app_line.argv, { "--demo" }, "... with the app's arguments")
      eq((drv_line or {}).role, "msedgedriver", "... msedgedriver beside it")
      local always_live = session_line
          and session_line.body
          and session_line.body.capabilities.alwaysMatch
        or {}
      eq(
        always_live["ms:edgeOptions"],
        { debuggerAddress = "127.0.0.1:" .. tostring(port) },
        "... which attaches to that port, and starts no app of its own"
      )
      eq(
        live_res.status,
        "pass",
        "... and the sheet runs (" .. table.concat(live_res.failures or {}, "; ") .. ")"
      )
      local alive = app_line.pid and vim.uv.kill(app_line.pid, 0) == 0
      ok(not alive, "... and the app it started is ended with the sheet")
    else
      eq(live_res.status, "skip", "a live webview sheet off Windows is a skip")
      ok(
        tostring(live_res.skipped):find("runs on Windows only", 1, true) ~= nil,
        "... that says why (" .. tostring(live_res.skipped) .. ")"
      )
    end
  end

  local session = calls[2] or {}
  eq(session.path, "/session", "then a session")
  local always = session.body and session.body.capabilities.alwaysMatch or {}
  local tauri = always["tauri:options"] or {}
  if WIN then
    -- what tauri-driver would make of tauri:options, plus the switch it cannot exclude: without it msedgewebview2.exe
    -- allocates a console window of its own (--enable-logging, msedgedriver's default)
    local edge = always["ms:edgeOptions"] or {}
    eq(
      { always["ms:edgeChromium"], always.browserName, edge.excludeSwitches },
      { true, "webview2", { "enable-logging" } },
      "Windows: WebView2 through msedgedriver, without its logging switch"
    )
    tauri = { application = edge.binary, args = edge.args }
  end
  eq(
    vim.fs.basename(tostring(tauri.application)),
    "app.exe",
    "... for the app, resolved in the root"
  )
  eq(tauri.args and tauri.args[1], "--demo", "... with its arguments")
  ok(
    tauri.args and tauri.args[2] and not tauri.args[2]:find("${", 1, true),
    "... filled in (${temp} is a folder of the run)"
  )
  eq(calls[3] and calls[3].path, "/session/s1/window/rect", "the window gets the size")
  eq(calls[3] and calls[3].body, { width = 900, height = 600 }, "... in pixels")

  local paths = {}
  for i = 4, #calls do
    paths[#paths + 1] = calls[i].method .. " " .. calls[i].path:gsub("^/session/s1", "")
  end
  eq(paths, {
    "POST /execute/sync", -- wait: is the page there?
    "POST /execute/sync", -- ... and the sheet's own question
    "POST /actions", -- press
    "DELETE /actions",
    "POST /element", -- click
    "POST /element/e1/click",
    "POST /element", -- hover
    "POST /actions",
    "POST /element", -- focus
    "POST /execute/sync",
    "POST /execute/sync", -- blur
    "GET /screenshot",
    "POST /element", -- frame "#f"
    "POST /frame",
    "POST /frame", -- frame = false
    "POST /execute/sync", -- expect, red: the steps after it do not run
    "DELETE ",
  }, "every step is the WebDriver call it should be, and the session ends")
  local frames = vim.tbl_filter(function(c)
    return c.path == "/session/s1/frame"
  end, calls)
  eq(
    vim.tbl_map(function(c)
      return c.body
    end, frames),
    { { id = { ["element-6066-11e4-a52e-4f735466cecf"] = "e1" } }, { id = vim.NIL } },
    "frame: Switch To Frame with the element of the selector, then with null (the window)"
  )
  local press = calls[6] and calls[6].body.actions[1].actions or {}
  eq(#press, 4, "Control+k: two keys down, two up")
  eq(press[1] and press[1].value, string.char(0xEE, 0x80, 0x89), "... Control as its key point")
  eq(press[2] and press[2].value, "k", "... and the letter")
  eq(press[4] and press[4].type, "keyUp", "... released in reverse")
  has(
    calls[5] and calls[5].body.script,
    "document.title !== ''",
    "a wait is the sheet's expression"
  )

  -- an element that is not there, and an expression that throws, are a failed step
  local function one(step)
    vim.fn.delete(log)
    local r = sheet.run(
      assert(sheet.validate({
        id = "w.one",
        title = "T",
        engine = "webview",
        app = "window",
        steps = step[1] and step or { step },
      })),
      {
        root = root,
        out_dir = root .. "/out",
        tools = {
          { name = "node", path = node },
          { name = "tauri-driver", path = "unused" },
          { name = "msedgedriver", path = "m" },
        },
        tauri_driver_argv = { node, fake },
        msedgedriver_argv = WIN and { node, fake } or nil,
        driver_stop_ms = 4000,
      }
    )
    return r.failures[1] or ""
  end
  has(
    one({ click = "#missing" }),
    "no element #missing in 5000 ms",
    "a missing element fails the step"
  )
  has(one({ expect = "THROWS" }), "javascript error: boom", "a throwing expression fails the step")
  has(
    one({
      { keep = { text = "Order" }, as = "title" },
      { keep = "KEEP_NUMBER", as = "n" },
      { expect = "FALSY('${title}', ${n})" },
    }),
    "(with n=4711, title=Order 7)",
    "a target and an expression are kept, a later step has them"
  )
  has(
    one({ keep = { text = "nope" }, as = "x", timeout = 200 }),
    "in 200 ms (0 elements match)",
    "a target that is not there is waited for as long as the step says"
  )

  -- a wait ends at the error its expression throws, not at the end of its time; only a page that still loads and a
  -- navigation are waited for
  local function waited(expr, timeout)
    local why = one({ wait = expr, timeout = timeout })
    local asked = 0
    for _, line in ipairs(vim.fn.readfile(log)) do
      local doc = vim.json.decode(line)
      if doc.path == "/session/s1/execute/sync" and doc.body.script:find(expr, 1, true) then
        asked = asked + 1
      end
    end
    return why, asked
  end
  local why, asked = waited("THROWS", 8000)
  has(why, "javascript error: boom", "a wait whose expression throws fails with that error")
  eq(asked, 1, "... at the first one, not at the end of its time")
  why, asked = waited("NAVIGATOR", 8000)
  has(why, "reading 'navigator'", "an error that only names the navigator is one of the sheet")
  eq(asked, 1, "... not a navigation")
  why, asked = waited("RELOADS", 20000)
  eq({ why, asked }, { "", 2 }, "a poll that a reload cut off is asked again")
  write("wd.log.loading", "3")
  why, asked = waited("LOADED", 20000)
  eq({ why, asked }, { "", 1 }, "the first wait asks only once the page is there")
  write("wd.log.loading", "100000")
  why, asked = waited("LOADED", 300)
  has(why, "the page is still loading", "a page that never comes up is named at the end")
  eq(asked, 0, "... and nothing was asked of it")
  vim.fn.delete(log .. ".loading")
  has(
    waited("FALSY", 300),
    "Timeout 300ms exceeded",
    "an expression that stays false runs out of time"
  )
  has(one({ press = "Hyper" }), 'unknown key "Hyper"', "an unknown key is refused")

  -- a target by role or text is found by a script in the page (WebDriver has no role locator); `fill` clears the
  -- field and sends the text
  vim.fn.delete(log)
  local by_role = sheet.run(
    assert(sheet.validate({
      id = "w.targets",
      title = "T",
      engine = "webview",
      app = "window",
      steps = {
        { fill = { role = "textbox", name = "Name" }, value = "Ada" },
        { click = { text = "Save" } },
        { wait = { text = "Saved Ada" } },
      },
    })),
    {
      root = root,
      out_dir = root .. "/out",
      tools = {
        { name = "node", path = node },
        { name = "tauri-driver", path = "unused" },
        { name = "msedgedriver", path = "m" },
      },
      tauri_driver_argv = { node, fake },
      msedgedriver_argv = WIN and { node, fake } or nil,
      driver_stop_ms = 4000,
    }
  )
  eq({ by_role.status, by_role.failures }, { "pass", {} }, "fill, click and wait by target")
  local seen = {}
  for _, line in ipairs(vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}) do
    local c = vim.json.decode(line)
    if c.path and c.path:find("^/session/s1") then
      local p = c.path:gsub("^/session/s1", "")
      if p ~= "/window/rect" then
        seen[#seen + 1] = { c.method .. " " .. p, c.body }
      end
    end
  end
  eq(
    vim.tbl_map(function(entry)
      return entry[1]
    end, seen),
    {
      "POST /execute/sync", -- the field, by role and name
      "POST /execute/sync", -- select what the field holds
      "POST /element/e2/value",
      "POST /execute/sync", -- the button, by text
      "POST /element/e2/click",
      "POST /execute/sync", -- the wait: is the page there?
      "POST /execute/sync", -- ... and the search by text
      "DELETE ",
    },
    "each target is a search in the page, then the WebDriver call on its element"
  )
  eq(seen[3] and seen[3][2], { text = "Ada" }, "fill sends the text")
  has(
    one({ click = { text = "nope" } }),
    'no element text "nope"',
    "a target that is nowhere fails the step"
  )

  -- `frames` of a step: entered for that step, then back to where the `frame` steps were
  do
    vim.fn.delete(log)
    local framed = sheet.run(
      assert(sheet.validate({
        id = "w.frames",
        title = "T",
        engine = "webview",
        app = "window",
        sizes = { { cols = 900, rows = 600 }, { cols = 800, rows = 600 } },
        steps = { { frame = "#f" }, { click = "#ok", frames = { "#a", "#b" } } },
      })),
      {
        root = root,
        out_dir = root .. "/out",
        tools = {
          { name = "node", path = node },
          { name = "tauri-driver", path = "unused" },
          { name = "msedgedriver", path = "m" },
        },
        tauri_driver_argv = { node, fake },
        msedgedriver_argv = WIN and { node, fake } or nil,
        driver_stop_ms = 4000,
      }
    )
    eq({ framed.status, framed.failures }, { "pass", {} }, "frames: a step inside iframes")
    local walk = {}
    for _, line in ipairs(vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}) do
      local c = vim.json.decode(line)
      local p = c.path and c.path:match("^/session/s1(/.*)$")
      if p == "/frame" then
        walk[#walk + 1] = c.body.id == vim.NIL and "top" or "into"
      elseif p == "/element" then
        walk[#walk + 1] = c.body.value
      elseif p and p:find("/click$") then
        walk[#walk + 1] = "click"
      end
    end
    local one_size = {
      "#f",
      "into", -- the frame step
      "top",
      "#a",
      "into",
      "#b",
      "into", -- the way of the step
      "#ok",
      "click",
      "top",
      "#f",
      "into", -- back where the frame step was
    }
    local both = vim.deepcopy(one_size)
    both[#both + 1] = "top" -- the next size starts at the top again
    vim.list_extend(both, one_size)
    eq(walk, both, "frames: in and back out, nothing carried into the next size")
  end

  -- stages: the first wins; a later one is green with a warning; none is red
  do
    local function staged(step)
      return sheet.run(
        assert(sheet.validate({
          id = "w.stages",
          title = "T",
          engine = "webview",
          app = "window",
          steps = { step },
        })),
        {
          root = root,
          out_dir = root .. "/out",
          tools = {
            { name = "node", path = node },
            { name = "tauri-driver", path = "unused" },
            { name = "msedgedriver", path = "m" },
          },
          tauri_driver_argv = { node, fake },
          msedgedriver_argv = WIN and { node, fake } or nil,
          driver_stop_ms = 4000,
        }
      )
    end
    local primary = staged({ click = { "#ok", "#gone" } })
    eq({ primary.status, primary.notes }, { "pass", nil }, "stages: the first stage, no warning")
    local later = staged({ click = { "#gone", { text = "Save" } } })
    eq({ later.status, later.failures }, { "pass", {} }, "stages: a later stage is green")
    ok(
      (later.notes or {})[1] ~= nil
        and later.notes[1]:find("found by fallback stage 2 of 2", 1, true) ~= nil,
      "stages: ... with a warning: " .. vim.inspect(later.notes)
    )
    local invalid = staged({ click = { "##", "#ok" } })
    eq(
      { invalid.status, invalid.failures },
      { "pass", {} },
      "stages: a stage that cannot be read is not found"
    )
    local by_wait = staged({ wait = { "#gone", "#ok" } })
    ok(by_wait.status == "pass" and by_wait.notes ~= nil, "stages: a wait follows them too")
    has(
      table.concat(staged({ click = { "#gone", { text = "nope" } } }).failures, " "),
      'no stage of #gone or text "nope" finds exactly one element',
      "stages: none is red"
    )
  end

  -- 4. what goes wrong while opening leaves nothing behind ----------------------------------------------------------------
  local function starts()
    local out = {}
    for _, line in ipairs(vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}) do
      local doc = vim.json.decode(line)
      if doc.started then
        out[#out + 1] = doc
      end
    end
    return out
  end
  local function opts_for()
    return {
      root = root,
      out_dir = root .. "/out",
      tools = {
        { name = "node", path = node },
        { name = "tauri-driver", path = "unused" },
        { name = "msedgedriver", path = "m" },
      },
      tauri_driver_argv = { node, fake },
      msedgedriver_argv = WIN and { node, fake } or nil,
      driver_stop_ms = 4000,
    }
  end
  -- the session cannot be made, for two sizes: each size starts a tree, and neither may outlive the run
  vim.fn.delete(log)
  local failing = sheet.run(
    assert(sheet.validate({
      id = "w.fail",
      title = "T",
      engine = "webview",
      app = "failing",
      sizes = { { cols = 800, rows = 600 }, { cols = 900, rows = 700 } },
      steps = { { expect = "true" } },
    })),
    opts_for()
  )
  eq(failing.status, "fail", "a session that cannot be made fails the sheet")
  has(failing.failures[1], "session not created", "... with the driver's reason")
  local trees = starts()
  eq(#trees, 2, "the second size tried again with a tree of its own")
  eq(trees[2] and trees[2].alive, {}, "... once the tree of the first try was gone")
  for i, t in ipairs(trees) do
    ok(
      vim.wait(5000, function()
        return vim.uv.kill(t.pid, 0) ~= 0
      end, 50),
      ("the tree of try %d is gone (pid %d)"):format(i, t.pid)
    )
    if not WIN then
      ok(
        type(t.nativePort) == "number" and t.nativePort > 0 and t.nativePort ~= t.port,
        ("try %d names msedgedriver's port of its own (%s)"):format(i, tostring(t.nativePort))
      )
    end
  end

  -- a driver that ends at once is said at once, not after the polling
  vim.fn.delete(log)
  local t0 = vim.uv.hrtime()
  local exits = sheet.run(
    assert(sheet.validate({
      id = "w.exit",
      title = "T",
      engine = "webview",
      app = "exits",
      steps = { { expect = "true" } },
    })),
    opts_for()
  )
  local ms = (vim.uv.hrtime() - t0) / 1e6
  has(exits.failures[1], DRV .. " did not start: it ended (exit 3)", "a driver that ends says so")
  ok(ms < 8000, ("... without waiting out the polling (%d ms)"):format(ms))

  -- a driver that is slow to answer on its port: the runner waits by a deadline (not a number of tries, whose time
  -- depends on how fast the closed port refuses) and names it, before the editor's own wait for `open` runs out
  vim.fn.delete(log)
  local deaf_opts = opts_for()
  deaf_opts.webview_start_ms = 1500
  local t1 = vim.uv.hrtime()
  local deaf = sheet.run(
    assert(sheet.validate({
      id = "w.deaf",
      title = "T",
      engine = "webview",
      app = "deaf",
      steps = { { expect = "true" } },
    })),
    deaf_opts
  )
  local deaf_ms = (vim.uv.hrtime() - t1) / 1e6
  has(deaf.failures[1], DRV .. " did not answer on", "a driver that does not answer says so")
  has(deaf.failures[1], "in 1500 ms", "... after the deadline it was given")
  ok(deaf_ms < 9000, ("... and not after a number of tries (%d ms)"):format(deaf_ms))
  local deaf_tree = starts()[1]
  ok(deaf_tree and vim.wait(5000, function()
    return vim.uv.kill(deaf_tree.pid, 0) ~= 0
  end, 50), "... and its tree is gone")

  -- a runner that is killed (or crashes) cannot end its tree: nothing of it may run on, nor what watches over it. On
  -- Windows the system ends the driver with the runner and leaves the app, whose parent is gone by then
  local here = vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
  local function runs(pid)
    return vim.uv.kill(pid, 0) == 0
  end
  local function gone(pid)
    -- (Windows is asked through PowerShell, which takes half a minute to start on a loaded machine)
    return vim.wait(60000, function()
      return not runs(pid)
    end, 50)
  end
  ---A runner with an open session.
  ---@param cwd string
  ---@param with_app boolean The driver starts an app, which does not end with it.
  local function open_runner(cwd, with_app)
    vim.fn.delete(log)
    local said = {}
    local runner = vim.system({ node, here .. "/../../lua/testing/sheet/webview_runner.mjs" }, {
      cwd = cwd,
      stdin = true,
      stdout = function(_, data)
        said[#said + 1] = data
      end,
    })
    runner:write(vim.json.encode({
      cmd = "open",
      sheet = { id = "w.killed", root = cwd, out_dir = cwd .. "/out" },
      size = { cols = 800, rows = 600 },
      options = {
        tauri_driver = { node, fake },
        msedgedriver = WIN and { node, fake } or "m",
        cwd = cwd,
        application = "app.exe",
        env = { FAKE_WD_LOG = log, FAKE_CHILD = with_app and "1" or nil },
      },
    }) .. "\n")
    vim.wait(30000, function()
      return #said > 0
    end, 20)
    has(table.concat(said), '"ok":true', "a runner with an open session")
    local app
    for _, line in ipairs(vim.fn.readfile(log)) do
      app = vim.json.decode(line).child or app
    end
    local driver = (starts()[1] or {}).pid
    ok(driver and runs(driver), "... whose driver runs")
    if with_app then
      ok(app and runs(app), "... and the app of the driver")
    end
    local helpers = vim.tbl_filter(function(pid)
      return pid ~= driver
    end, vim.api.nvim_get_proc_children(runner.pid))
    ok(#helpers > 0, "... and a guard")
    return runner, { driver = driver, app = app, guard = helpers[1], ["other helper"] = helpers[2] }
  end
  local function all_gone(tree, what)
    for _, name in ipairs({ "driver", "app", "guard", "other helper" }) do
      local pid = tree[name]
      if pid then
        local ended = gone(pid)
        ok(ended, ("%s leaves no %s behind (pid %d)"):format(what, name, pid))
        if not ended then
          vim.uv.kill(pid, 9)
        end
      end
    end
  end
  do
    local runner, tree = open_runner(root, true)
    runner:kill(9)
    all_gone(tree, "a killed runner")
  end
  if WIN then
    -- the driver ends first, by itself, and the runner is killed later
    local runner, tree = open_runner(root, true)
    vim.uv.kill(tree.driver, 9)
    ok(gone(tree.driver), "the driver ended before its app")
    vim.wait(300)
    ok(runs(tree.app), "... which runs on")
    runner:kill(9)
    all_gone(tree, "a runner killed after its driver")
  end
  do
    -- the usual end: the guard goes too, and holds no folder (Windows removes none that is somebody's current one)
    local project = root .. "/project"
    vim.fn.mkdir(project, "p")
    local runner, tree = open_runner(project, false)
    runner:write(vim.json.encode({ cmd = "close" }) .. "\n")
    eq(runner:wait(30000).code, 0, "a runner that is told to close ends")
    ok(gone(tree.guard), "... and its guard with it")
    ok(not tree["other helper"] or gone(tree["other helper"]), "... and every other helper")
    ok(gone(tree.driver), "... and its driver")
    eq(vim.fn.delete(project, "rf"), 0, "... and the project's folder can be removed")
    eq(vim.fn.isdirectory(project), 0, "... and is gone")
  end

  -- testing sheets scan --engine webview: the runner starts the app, opens it, runs SCAN_PAGE in the page ----------
  do
    vim.fn.delete(log)
    local scan = require("testing.sheet.scan")
    local out, err = {}, {}
    local code = scan.main(
      { "--app", "window", "--engine", "webview", "--max", "7", "--root", root },
      {
        out = function(line)
          out[#out + 1] = line
        end,
        err = function(line)
          err[#err + 1] = line
        end,
      },
      {
        trust_check = function()
          return nil
        end,
        driver_opts = {
          tools = {
            { name = "node", path = node },
            { name = "tauri-driver", path = "unused" },
            { name = "msedgedriver", path = "msedge-fake" },
          },
          tauri_driver_argv = { node, fake },
          msedgedriver_argv = WIN and { node, fake } or nil,
          driver_stop_ms = 4000,
        },
      }
    )
    eq(code, 0, "scan webview: written (" .. table.concat(err, " | ") .. ")")
    local okd, sdoc = pcall(vim.json.decode, table.concat(out, "\n"))
    sdoc = okd and sdoc or {}
    eq(
      { sdoc.engine, sdoc.app, sdoc.url, sdoc.title },
      { "webview", "window", "tauri://localhost/", "Demo" },
      "scan webview: the page of the app"
    )
    local first = sdoc.elements and sdoc.elements[1] or {}
    eq(
      { first.target, first.unique, first.suggested, first.max },
      { { role = "button", name = "Save" }, true, "save", 7 },
      "scan webview: the elements as the page gave them, --max handed to the page"
    )
    local valid, problems = require("testing.export.schema").validate(
      require("testing.export.schema").load(
        vim.fs.dirname(
          vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))))
        ) .. "/schemas/testing-scan/1/testing-scan.schema.json"
      ),
      (function()
        local d = vim.deepcopy(sdoc)
        for _, e in ipairs(d.elements or {}) do
          e.max = nil
        end
        return d
      end)()
    )
    ok(valid, "scan webview: testing-scan/1: " .. vim.inspect(problems))
    local saw_close = false
    for _, line in ipairs(vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}) do
      local d = vim.json.decode(line)
      saw_close = saw_close or (d.method == "DELETE" and d.path == "/session/s1")
    end
    ok(saw_close, "scan webview: the session ends afterwards")
  end

  -- no program of the runner gets a console window of its own (a runner step has none to inherit)
  -- this checkout's runner (not another copy of testing.nvim on the runtimepath)
  local spec_dir = vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
  local runner_src =
    table.concat(vim.fn.readfile(spec_dir .. "/../../lua/testing/sheet/webview_runner.mjs"), "\n")
  local starts_n, hidden_n = 0, 0
  for call in runner_src:gmatch("spawn%a*%b()") do
    starts_n = starts_n + 1
    if call:find("windowsHide: true", 1, true) then
      hidden_n = hidden_n + 1
    end
  end
  ok(starts_n >= 2, ("the runner starts programs (%d found)"):format(starts_n))
  eq(hidden_n, starts_n, "... every one with windowsHide")

  -- `killTree` resolves only once the root has ended and is reaped: the next try starts after it, never beside a
  -- zombie of the first (Linux: a killed child answers a signal 0 until node has handled its SIGCHLD)
  local probe = write(
    "kill_probe.mjs",
    table.concat({
      "import { spawn } from 'node:child_process';",
      "import { pathToFileURL } from 'node:url';",
      "const { killTree } = await import(pathToFileURL(process.argv[2]).href);",
      "const p = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'],",
      "  { stdio: 'ignore', detached: process.platform !== 'win32', windowsHide: true });",
      "await new Promise((done) => p.once('spawn', done));",
      "await killTree(p);",
      "const ended = p.exitCode !== null || p.signalCode !== null;",
      "if (!ended) p.kill('SIGKILL');",
      "process.stdout.write(JSON.stringify({ ended }), () => process.exit(0));",
    }, "\n")
  )
  local killed = vim
    .system({ node, probe, spec_dir .. "/../../lua/testing/sheet/webview_runner.mjs" }, { text = true })
    :wait(30000)
  local okj, doc = pcall(vim.json.decode, vim.trim(killed.stdout or ""))
  ok(
    okj and doc.ended == true,
    "killTree waits for the end of the root: " .. tostring(killed.stdout) .. tostring(killed.stderr)
  )

  -- which programs the guard ends on Windows: a pid is given out again, and a program of somebody else is never ours
  local left_probe = write(
    "left_probe.mjs",
    table.concat({
      "import { pathToFileURL } from 'node:url';",
      "const { leftOver } = await import(pathToFileURL(process.argv[2]).href);",
      "const running = new Map([[10, { since: 100, until: 200 }]]);",
      "const table = [[10, 1, 100], [11, 10, 150], [12, 10, 99], [13, 10, 201], [14, 2, 150], [15, 11, 160]];",
      "process.stdout.write(JSON.stringify({",
      "  ours: leftOver(running, table),",
      "  reused: leftOver(running, [[10, 1, 300], [16, 10, 310]]),",
      "}), () => process.exit(0));",
    }, "\n")
  )
  local left = vim
    .system(
      { node, left_probe, spec_dir .. "/../../lua/testing/sheet/webview_runner.mjs" },
      { text = true }
    )
    :wait(30000)
  local okl, ldoc = pcall(vim.json.decode, vim.trim(left.stdout or ""))
  ok(okl, "leftOver answers: " .. tostring(left.stdout) .. tostring(left.stderr))
  eq(okl and ldoc.ours, { 10, 11 }, "the program and what it started in its time")
  eq(okl and ldoc.reused, {}, "... not a later program with its pid, nor the children of that")

  -- a new session refused for a msedgedriver that does not match WebView2 names the way out; other errors stay as they are
  local hint_probe = write(
    "hint_probe.mjs",
    table.concat({
      "import { pathToFileURL } from 'node:url';",
      "const { sessionError } = await import(pathToFileURL(process.argv[2]).href);",
      "process.stdout.write(JSON.stringify({",
      "  stale: sessionError('500: session not created: This version of Microsoft Edge WebDriver only supports 157'),",
      "  other: sessionError('connection refused'),",
      "}), () => process.exit(0));",
    }, "\n")
  )
  local hinted = vim
    .system(
      { node, hint_probe, spec_dir .. "/../../lua/testing/sheet/webview_runner.mjs" },
      { text = true }
    )
    :wait(30000)
  local okh, hdoc = pcall(vim.json.decode, vim.trim(hinted.stdout or ""))
  ok(
    okh
      and tostring(hdoc.stale):find("TESTING_MSEDGEDRIVER", 1, true) ~= nil
      and tostring(hdoc.stale):find("session not created", 1, true) ~= nil,
    "session not created names msedgedriver and WebView2: "
      .. tostring(hinted.stdout)
      .. tostring(hinted.stderr)
  )
  ok(okh and hdoc.other == "connection refused", "... other errors stay as they are")

  -- SCAN_PAGE for real: the script the runner hands WebDriver, run in a headless browser of Playwright on a page, and
  -- its targets checked with the runner's own search (FIND_TARGET), as a webview step would find them
  local pw_dir =
    require("testing.sheet.browser").playwright_dir(vim.fs.normalize(spec_dir .. "/../.."))
  if not pw_dir then
    print("n/a  playwright-core is not installed: SCAN_PAGE is not run in a browser")
    return
  end

  -- `fill` for real: a page that redraws its field from the last `input` must hold the new text alone. The stand-in does
  -- what WebDriver's commands do: Element Clear empties and reports `change` only, Element Send Keys types at the end
  -- unless the field already has the focus
  do
    local fill_probe = write(
      "fill_probe.mjs",
      table.concat({
        "import { createRequire } from 'node:module';",
        "import { resolve } from 'node:path';",
        "import { pathToFileURL } from 'node:url';",
        "const [runner, pwDir] = process.argv.slice(2);",
        "const { fillElement } = await import(pathToFileURL(runner).href);",
        "const { chromium } = createRequire(resolve(pwDir, 'package.json'))('playwright-core');",
        "let browser;",
        "for (const channel of [undefined, 'msedge', 'chrome']) {",
        "  try { browser = await chromium.launch({ headless: true, channel }); break; } catch {}",
        "}",
        "if (!browser) { console.log(JSON.stringify({ skip: 'no browser of Playwright starts' })); process.exit(0); }",
        "const page = await browser.newPage();",
        "await page.setContent('<input id=a value=old><textarea id=b>old</textarea><div id=c contenteditable>old</div>'",
        "  + '<input id=d type=number value=12><input id=e value=old><input id=f type=date value=2026-01-01>');",
        "await page.evaluate(() => {",
        "  for (const el of document.querySelectorAll('input, textarea, [contenteditable]')) {",
        "    const read = () => (el.isContentEditable ? el.textContent : el.value);",
        "    let state = read();",
        "    el.addEventListener('input', () => { state = read(); });",
        "    el.addEventListener('change', () => { if (el.isContentEditable) el.textContent = state; else el.value = state; });",
        "  }",
        "});",
        "const cleared = [];",
        "const clear = (sel) => page.$eval(sel, (el) => {",
        "  el.focus();",
        "  if (el.isContentEditable) el.textContent = ''; else el.value = '';",
        "  el.dispatchEvent(new Event('change', { bubbles: true }));",
        "  el.blur();",
        "});",
        "const sendKeys = async (sel, text) => {",
        "  await page.$eval(sel, (el) => {",
        "    if (document.activeElement === el) return;",
        "    el.focus();",
        "    if (el.setSelectionRange && el.type !== 'number' && el.type !== 'date') el.setSelectionRange(el.value.length, el.value.length);",
        "  });",
        "  if (text === '\\uE003') await page.keyboard.press('Backspace');",
        "  else if (text !== '') await page.keyboard.insertText(text);",
        "};",
        "const driver = {",
        "  script: async (code, [ref]) => {",
        "    const handle = await page.$(Object.values(ref)[0]);",
        "    return handle.evaluate((el, c) => new Function(c).apply(null, [el]), code);",
        "  },",
        "  session: async (method, path, body) => {",
        "    const [, , id, command] = path.split('/');",
        "    if (command === 'clear') { cleared.push(decodeURIComponent(id)); return clear(decodeURIComponent(id)); }",
        "    return sendKeys(decodeURIComponent(id), body.text);",
        "  },",
        "};",
        "const read = (sel) => page.$eval(sel, (el) => (el.isContentEditable ? el.textContent : el.value));",
        "const got = {};",
        "// the control: the two WebDriver commands alone leave old and new text, so the stand-in shows the fault",
        "await clear('#a');",
        "await sendKeys('#a', 'new');",
        "const control = await read('#a');",
        "await page.$eval('#a', (el) => { el.value = 'old'; el.dispatchEvent(new Event('input', { bubbles: true })); el.blur(); });",
        "for (const [sel, value] of [['#a', 'new'], ['#b', 'new'], ['#c', 'new'], ['#d', '34'], ['#e', '']]) {",
        "  await fillElement(driver, encodeURIComponent(sel), value);",
        "  got[sel.slice(1)] = await read(sel);",
        "}",
        "await fillElement(driver, encodeURIComponent('#f'), '');",
        "await browser.close();",
        "console.log(JSON.stringify({ got, control, cleared }));",
      }, "\n")
    )
    local ran = vim
      .system(
        { node, fill_probe, spec_dir .. "/../../lua/testing/sheet/webview_runner.mjs", pw_dir },
        { text = true }
      )
      :wait(120000)
    local okf, fdoc = pcall(vim.json.decode, vim.trim(ran.stdout or ""))
    ok(okf and type(fdoc) == "table", "fill: the probe answered: " .. tostring(ran.stderr))
    if okf and fdoc.skip then
      print("n/a  " .. fdoc.skip .. ": fill is not run in a browser")
    elseif okf then
      eq(fdoc.control, "oldnew", "fill: clear and type alone keep the old text on such a page")
      eq(
        fdoc.got,
        { a = "new", b = "new", c = "new", d = "34", e = "" },
        "fill: the new text alone, in every kind of text field"
      )
      eq(fdoc.cleared, { "#f" }, "fill: a field with no text to select is cleared as before")
    end
  end
  local page = write(
    "scan_page.html",
    [[<!doctype html><html><head><title>Scan me</title></head><body>
<header><h1>Demo</h1><nav><a href="#a">Home</a><a href="#b">Docs</a></nav></header>
<main><form><label>Name <input data-testid="name"></label>
<button>Save</button><button data-testid="save2">Save</button><button>Cancel</button>
<input type="checkbox" aria-label="Agree"></form>
<div data-testid="plain">Just text</div><ul><li>one</li><li>two</li><li><span>alone</span></li></ul>
<p hidden><button>Hidden</button></p>
<section id="more-482913"><a href="#x">More</a><a href="#y">More</a></section></main></body></html>
]]
  )
  local scan_probe = write(
    "scan_probe.mjs",
    table.concat({
      "import { createRequire } from 'node:module';",
      "import { readFileSync } from 'node:fs';",
      "import { resolve } from 'node:path';",
      "import { pathToFileURL } from 'node:url';",
      "const [runner, pwDir, pagePath] = process.argv.slice(2);",
      "const { SCAN_PAGE, FIND_TARGET, scanTree } = await import(pathToFileURL(runner).href);",
      "const { chromium } = createRequire(resolve(pwDir, 'package.json'))('playwright-core');",
      "let browser;",
      "for (const channel of [undefined, 'msedge', 'chrome']) {",
      "  try { browser = await chromium.launch({ headless: true, channel }); break; } catch {}",
      "}",
      "if (!browser) { console.log(JSON.stringify({ skip: 'no browser of Playwright starts' })); process.exit(0); }",
      "const page = await browser.newPage();",
      "await page.setContent(readFileSync(pagePath, 'utf8'));",
      "const run = (code, args) => page.evaluate(([c, a]) => new Function(c).apply(null, a), [code, args]);",
      "const scan = await run(SCAN_PAGE, [500]);",
      "const small = await run(SCAN_PAGE, [3]);",
      "const found = {};",
      "for (const e of scan.elements) {",
      "  if (e.fragile) {",
      "    found[e.id] = await page.evaluate((s) => document.querySelectorAll(s).length, e.target);",
      "  } else if (e.unique && typeof e.target === 'object') {",
      "    const n = await run(FIND_TARGET + ';', [e.target]).catch(() => null);",
      "    found[e.id] = n && typeof n === 'object' && 'count' in n ? n.count : 1;",
      "  }",
      "}",
      "const inner = \"<button>Deep</button><iframe title='nest' srcdoc='<button>Deeper</button>'></iframe>\";",
      "await page.setContent('<button>Before</button><iframe data-testid=inner></iframe><button>After</button>');",
      "await page.$eval('iframe', (el, html) => new Promise((done) => { el.onload = done; el.srcdoc = html; }), inner);",
      "await page.waitForLoadState('load');",
      "await page.waitForTimeout(500);",
      "let current = page.mainFrame();",
      "const driver = {",
      "  script: (code, args) => current.evaluate(([c, a]) => new Function(c).apply(null, a), [code, args]),",
      "  element: (selector) => current.$(selector),",
      "  enter: async (handle) => { current = await handle.contentFrame(); },",
      "  leave: async () => { current = current.parentFrame(); },",
      "};",
      "const tree = await scanTree(driver, 500);",
      "const cut = await scanTree(driver, 3);",
      "await browser.close();",
      "console.log(JSON.stringify({ scan, small, found, tree, cut }));",
    }, "\n")
  )
  local probed = vim
    .system(
      { node, scan_probe, spec_dir .. "/../../lua/testing/sheet/webview_runner.mjs", pw_dir, page },
      { text = true }
    )
    :wait(120000)
  local okp, got = pcall(vim.json.decode, vim.trim(probed.stdout or ""))
  ok(okp and type(got) == "table", "SCAN_PAGE: the probe answered: " .. tostring(probed.stderr))
  if not okp or type(got) ~= "table" then
    return
  end
  if got.skip then
    print("n/a  " .. got.skip .. ": SCAN_PAGE is not run in a browser")
    return
  end
  local by = {}
  for _, e in ipairs(got.scan.elements) do
    local label = e.name ~= vim.NIL and e.name or e.text
    by[e.role .. ":" .. tostring(label) .. ":" .. tostring(e.testid)] = e
  end
  local function at(key)
    local e = by[key]
    ok(e ~= nil, "SCAN_PAGE: there is " .. key .. " in " .. vim.inspect(vim.tbl_keys(by)))
    return e or {}
  end
  eq(
    { at("heading:Demo:vim.NIL").target, at("heading:Demo:vim.NIL").unique },
    { { role = "heading", name = "Demo" }, true },
    "SCAN_PAGE: a heading by role and name"
  )
  local save = at("button:Save:vim.NIL")
  eq(
    { save.target, save.unique, save.matches, save.fragile },
    { "form > button:nth-of-type(1)", true, 1, true },
    "SCAN_PAGE: two buttons Save: the one without a test id by its place, marked fragile"
  )
  local save2 = at("button:Save:save2")
  eq(
    { save2.target, save2.unique },
    { '[data-testid="save2"]', true },
    "SCAN_PAGE: the second Save by its test id"
  )
  eq(
    at("textbox:Name:name").target,
    { role = "textbox", name = "Name" },
    "SCAN_PAGE: a field by its label"
  )
  local plain = at("generic:Just text:plain")
  eq(
    { plain.target, plain.unique, plain.name },
    { '[data-testid="plain"]', true, vim.NIL },
    "SCAN_PAGE: an element without a role only with a test id, with its text"
  )
  local alone = at("listitem:alone:vim.NIL")
  eq(alone.unique, true, "SCAN_PAGE: an item by role and name")
  local link = at("link:Home:vim.NIL")
  local nav = got.scan.elements[link.parent]
  eq(nav and nav.role, "navigation", "SCAN_PAGE: the parent of a link is its navigation")
  eq(link.depth, nav and nav.depth + 1, "SCAN_PAGE: one level deeper")
  ok(by["button:Hidden:vim.NIL"] == nil, "SCAN_PAGE: a hidden element is not there")
  for _, e in ipairs(got.scan.elements) do
    eq(e.unique, true, "SCAN_PAGE: every element has a unique target: " .. vim.inspect(e))
    if e.fragile or type(e.target) == "table" then
      eq(
        got.found[tostring(e.id)],
        1,
        "SCAN_PAGE: the runner's search finds the one " .. vim.inspect(e.target)
      )
    end
  end
  -- scanTree: the elements of the frames follow their iframe, with the way there
  local rows = {}
  for _, e in ipairs(got.tree.elements) do
    rows[#rows + 1] = {
      e.id,
      e.role,
      e.name ~= vim.NIL and e.name or "",
      e.parent ~= vim.NIL and e.parent or 0,
      e.depth,
      e.frames and table.concat(e.frames, " > ") or "",
    }
  end
  local outer = '[data-testid="inner"]'
  eq(rows, {
    { 1, "button", "Before", 0, 0, "" },
    { 2, "iframe", "", 0, 0, "" },
    { 3, "button", "Deep", 2, 1, outer },
    { 4, "iframe", "nest", 2, 1, outer },
    { 5, "button", "Deeper", 4, 2, outer .. " > iframe" },
    { 6, "button", "After", 0, 0, "" },
  }, "scanTree: the page and its frames in document order")
  eq(got.tree.problems, {}, "scanTree: nothing left unread")
  eq(
    { #got.cut.elements, got.cut.problems },
    { 3, { "more than 3 elements: the rest is left out" } },
    "scanTree: at most max elements over all frames"
  )
  eq(#got.small.elements, 3, "SCAN_PAGE: at most max elements")
  ok(
    type(got.small.problems[1]) == "string"
      and got.small.problems[1]:find("more than 3", 1, true) ~= nil,
    "SCAN_PAGE: ... and says the rest is left out"
  )
end
