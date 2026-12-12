-- TESTS/testing/sheet_android_spec.lua -- browser sheets on a real Android phone (`device = "android"`,
-- lua/testing/sheet/android.mjs): the form, the ports of the app for `adb reverse`, the choice of the phone, the window
-- in front and the filter that hides the tabs of the person (in node), and the way without a phone through a stand-in
-- for adb: no phone, two phones, a phone in use are each a skip that says why. No phone is needed here; the green run
-- on a real one is the sheet `testing.android-phone`.
-- @cache-allow spawn
-- (it starts node, and the browser driver with a stand-in for adb)
---@diagnostic disable: missing-fields
return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local sheet = require("testing.sheet")
  local browser = require("testing.sheet.browser")
  local here = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local project = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(here)))

  -- 1. the form ---------------------------------------------------------------------------------------------------------
  local function base(extra)
    return vim.tbl_extend("force", {
      id = "a.sheet",
      title = "phone",
      engine = "browser",
      device = "android",
      steps = { { open = "https://example.org/" } },
    }, extra or {})
  end
  local function refused(s, part, msg)
    local got, err = sheet.validate(s)
    ok(
      got == nil and type(err) == "string" and err:find(part, 1, true) ~= nil,
      msg .. " (got " .. tostring(err) .. ")"
    )
  end
  ok(sheet.validate(base()) ~= nil, "a browser sheet on the phone loads")
  refused(base({ device = "ios" }), 'device: "android"', "another device")
  refused(
    base({ engine = "rpc", steps = { { expect = "true" } } }),
    "device belongs to a browser sheet",
    "an rpc sheet"
  )
  refused(base({ media = { "camera" } }), "media does not go with device", "media")
  refused(base({ pick_dir = "x" }), "pick_dir does not go with device", "pick_dir")

  -- 2. the ports of the app ---------------------------------------------------------------------------------------------
  eq(
    browser.app_ports({
      vars = { link = "http://127.0.0.1:43123/x", temp = "C:/t", other = "http://localhost:5000" },
    }),
    { 5000, 43123 },
    "the ports of the app's links, for adb reverse"
  )
  eq(browser.app_ports(nil), {}, "no app, no port")
  eq(
    browser.app_ports({ vars = { link = "https://example.org:8443/" } }),
    {},
    "not a port of this machine"
  )

  local node = vim.fn.exepath("node")
  if node == "" then
    print("n/a  no node: the rest is skipped")
    return
  end
  local android = (project .. "/lua/testing/sheet/android.mjs"):gsub("\\", "/")

  -- 3. android.mjs in node ----------------------------------------------------------------------------------------------
  local probe = [[
import * as a from 'file:///]] .. android:gsub("^/", "") .. [[';
const serialOf = (e) => ({ bd30fe6f: 'FP5', '100.114.201.106:5555': 'FP5', 'emulator-5554': 'EMU' })[e] ?? null;
const out = {};
out.both = a.pickDevice(['100.114.201.106:5555', 'bd30fe6f'], undefined, serialOf);
out.none = a.pickDevice([], undefined, serialOf);
out.two = a.pickDevice(['bd30fe6f', 'emulator-5554'], undefined, serialOf);
out.named = a.pickDevice(['bd30fe6f', 'emulator-5554'], 'emulator-5554', serialOf);
out.gone = a.pickDevice(['bd30fe6f'], 'nope', serialOf);
out.front = a.parseFocus('  mCurrentFocus=Window{1a2b u0 com.android.chrome/com.google.android.apps.chrome.Main}\n');
out.nofocus = a.parseFocus('  mCurrentFocus=null\n');
out.chrome = a.chromeTab(out.front);
out.webapk = a.chromeTab({ pkg: 'com.android.chrome', activity: 'org.chromium.webapk.shell_apk.Main2' });
out.home = a.phoneFree({ pkg: 'com.launcher', activity: 'Home' }, 'com.launcher');
out.inuse = a.phoneFree({ pkg: 'org.signal', activity: 'Main' }, 'com.launcher');
// the filter: a tab of the person is let go, the tab the sheet creates is passed on
const f = new a.TargetFilter('http://127.0.0.1:5000');
const theirs = f.fromChrome({ method: 'Target.attachedToTarget', params: { sessionId: 'S1', waitingForDebugger: true,
  targetInfo: { targetId: 'T1', type: 'page', url: 'https://mail.example/' } } });
out.theirs = { client: theirs.toClient.length, chrome: theirs.toChrome.map((m) => m.method) };
f.fromClient({ id: 7, method: 'Target.createTarget', params: { url: 'about:blank' } });
const created = f.fromChrome({ id: 7, result: { targetId: 'T2' } });
const mine = f.fromChrome({ method: 'Target.attachedToTarget', params: { sessionId: 'S2',
  targetInfo: { targetId: 'T2', type: 'page', url: 'about:blank' } } });
out.mine = { answer: created.toClient.length, client: mine.toClient.length, chrome: mine.toChrome.length };
const onTheirs = f.fromChrome({ method: 'Page.frameNavigated', sessionId: 'S1', params: {} });
out.onTheirs = onTheirs.toClient.length;
const worker = f.fromChrome({ method: 'Target.attachedToTarget', params: { sessionId: 'S3',
  targetInfo: { targetId: 'W1', type: 'service_worker', url: 'http://127.0.0.1:5000/sw.js' } } });
out.worker = worker.toClient.length;
console.log(JSON.stringify(out));
]]
  local done = vim.system({ node, "--input-type=module", "-e", probe }, { text = true }):wait(30000)
  local got = done.code == 0 and vim.json.decode(vim.trim(done.stdout)) or {}
  ok(done.code == 0, "android.mjs loads in node (" .. tostring(done.stderr):sub(1, 300) .. ")")
  eq(got.both, { serial = "bd30fe6f" }, "one phone on the cable and the network: its USB entry")
  eq(
    got.none,
    { skip = "no Android device with USB debugging is connected (adb devices)" },
    "no phone: a skip"
  )
  eq(
    got.two,
    { skip = "2 devices are connected: set ANDROID_SERIAL to the one to use" },
    "two phones: a skip"
  )
  eq(got.named, { serial = "emulator-5554" }, "ANDROID_SERIAL picks one")
  eq(
    got.gone,
    { skip = "ANDROID_SERIAL nope is not connected" },
    "ANDROID_SERIAL of no phone: a skip"
  )
  eq(
    got.front,
    { pkg = "com.android.chrome", activity = "com.google.android.apps.chrome.Main" },
    "the window in front"
  )
  eq(got.nofocus, vim.NIL, "no window in front")
  eq({ got.chrome, got.webapk }, { true, false }, "a tab of Chrome, not an installed web app")
  eq(
    { got.home, got.inuse },
    { true, false },
    "the home screen is free, another app is the person's"
  )
  eq(
    got.theirs,
    { client = 0, chrome = { "Runtime.runIfWaitingForDebugger", "Target.detachFromTarget" } },
    "a tab of the person: hidden from Playwright, let run and let go"
  )
  eq(got.mine, { answer = 1, client = 1, chrome = 0 }, "the tab the sheet creates: passed on")
  eq(got.onTheirs, 0, "what comes on the session of a tab of the person: dropped")
  eq(got.worker, 1, "a worker of the app's origin: passed on")

  -- 4. the way without a phone, through a stand-in for adb ------------------------------------------------------------
  local pw_dir = browser.playwright_dir(project)
  if not pw_dir then
    print("n/a  no playwright-core: the run without a phone is skipped")
    return
  end
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-android"
  vim.fn.mkdir(root, "p")
  local fake = root .. "/fake_adb.mjs"
  local f = assert(io.open(fake, "wb"))
  f:write([[
const args = process.argv.slice(2);
const a = args[0] === '-s' ? args.slice(2) : args;
const mode = process.env.FAKE_ADB;
if (a[0] === 'devices') {
  const list = mode === 'none' ? [] : mode === 'two' ? ['AAA\tdevice', 'BBB\tdevice'] : ['AAA\tdevice'];
  process.stdout.write(['List of devices attached', ...list, ''].join('\n'));
} else if (a[0] === 'shell' && a[1] === 'getprop') {
  process.stdout.write(args[1] + '\n');
} else if (a[0] === 'shell' && a[1] === 'dumpsys') {
  process.stdout.write('  mCurrentFocus=Window{1 u0 org.signal/org.signal.Main}\n');
} else if (a[0] === 'shell' && a[1] === 'cmd') {
  process.stdout.write('priority=0\ncom.launcher/.Home\n');
} else {
  process.stderr.write('the stand-in does not do ' + a.join(' ') + '\n');
  process.exit(1);
}
]])
  f:close()
  local saved = {
    ADB = vim.env.ADB,
    FAKE_ADB = vim.env.FAKE_ADB,
    ANDROID_SERIAL = vim.env.ANDROID_SERIAL,
    CI = vim.env.CI,
    GITHUB_ACTIONS = vim.env.GITHUB_ACTIONS,
  }
  vim.env.ADB = vim.json.encode({ node, fake })
  vim.env.ANDROID_SERIAL = nil
  -- the runs without a phone are the ones of a machine; a workflow sets CI (the case under CI comes below)
  vim.env.CI, vim.env.GITHUB_ACTIONS = nil, nil
  local function run(mode)
    vim.env.FAKE_ADB = mode
    return sheet.run(
      assert(sheet.validate(base({ id = "a." .. mode }))),
      { root = root, playwright_dir = pw_dir }
    )
  end
  local ok_run, err = pcall(function()
    local none = run("none")
    eq(none.status, "skip", "no phone: the sheet is a skip")
    eq(
      none.skipped,
      "no Android device with USB debugging is connected (adb devices)",
      "... that says why"
    )
    local two = run("two")
    eq(
      two.skipped,
      "2 devices are connected: set ANDROID_SERIAL to the one to use",
      "two phones: a skip that says why"
    )
    -- under CI no phone is there by design: a skip of the machine, never the failure of a feature sheet
    vim.env.CI = "true"
    local ci = sheet.run(
      assert(sheet.validate(base({ id = "a.ci", feature = "testing.sheets" }))),
      { root = root, playwright_dir = pw_dir }
    )
    vim.env.CI = nil
    eq(ci.status, "skip", "under CI: a skip, not a failure")
    eq(
      ci.skipped,
      "a sheet on a phone (device) does not run under CI: no phone is attached there",
      "... that says why"
    )
    local busy = run("busy")
    eq(busy.status, "skip", "a phone in use: a skip, nothing is started on it")
    eq(
      busy.skipped,
      "the phone is in use (org.signal/org.signal.Main is in front): run again when it is free",
      "... naming the app in front"
    )
  end)
  for k, v in pairs(saved) do
    vim.env[k] = v
  end
  vim.fn.delete(root, "rf")
  ok(ok_run, tostring(err))
end
