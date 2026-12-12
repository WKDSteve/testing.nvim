// The way to Chrome on a real Android phone for a browser sheet with `device = "android"` (testing.sheet.browser), taken
// from the device suite of tasks-desktop (ui/e2e-device/android.ts, cdp-filter.ts): adb picks the phone, `adb reverse`
// makes the ports of the sheet's app reachable on it, and Playwright drives Chrome through its DevTools socket (the way
// chrome://inspect works), behind a filter that hides every tab of the person.
//
// Input goes to the sheet's own tab over DevTools, never to the screen: no other app of the person gets a tap. A phone
// in use (another app in front) is left alone: the sheet is a skip that says so. Nothing is touched that this module
// did not set up: a reverse rule that was there before stays, and only the forward and reverse rules it added go.

import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { createServer } from 'node:net';
import { createRequire } from 'node:module';
import { join, resolve } from 'node:path';

const CHROME = 'com.android.chrome';

/** The adb to run: `$ADB`, else the one of `$ANDROID_HOME` (or `$ANDROID_SDK_ROOT`), else `adb` on the PATH. */
export function adbProgram(env = process.env) {
  if (env.ADB) return env.ADB;
  for (const home of [env.ANDROID_HOME, env.ANDROID_SDK_ROOT]) {
    if (!home) continue;
    const exe = join(home, 'platform-tools', process.platform === 'win32' ? 'adb.exe' : 'adb');
    if (existsSync(exe)) return exe;
  }
  return 'adb';
}

export function adb(serial, ...args) {
  const program = adbProgram();
  const full = serial === null ? args : ['-s', serial, ...args];
  // a list of a program and its first arguments: a spec's stand-in (`node fake_adb.mjs`)
  const [exe, ...first] = program.startsWith('[') ? JSON.parse(program) : [program];
  return execFileSync(exe, [...first, ...full], { encoding: 'utf8', timeout: 30_000, windowsHide: true });
}

/**
 * An entry of `adb devices` that is a phone over the network, not over USB: `adb connect <ip>:<port>` (also IPv6 in
 * brackets) or the wireless debugging of Android 11+ (`adb-<serial>-<id>._adb-tls-connect._tcp`).
 */
export function isNetworkSerial(serial) {
  return serial.includes('._adb-tls-connect._tcp') || /^[\d.]+:\d+$/.test(serial) || /^\[[0-9a-f:]+\]:\d+$/i.test(serial);
}

/**
 * The phone to use among the entries adb lists as ready: `ANDROID_SERIAL` when given, else the one phone. A phone on the
 * cable and over the network at once is two entries of one phone (the same `ro.serialno`, asked with `serialOf`): it
 * counts once, by its USB entry. Two phones without `ANDROID_SERIAL` are a skip, so that no sheet picks one by chance.
 */
export function pickDevice(ready, wanted, serialOf) {
  if (wanted) return ready.includes(wanted) ? { serial: wanted } : { skip: `ANDROID_SERIAL ${wanted} is not connected` };
  if (ready.length === 0) return { skip: 'no Android device with USB debugging is connected (adb devices)' };
  const byPhone = new Map();
  for (const entry of ready) {
    const phone = ready.length > 1 ? (serialOf(entry) ?? entry) : entry;
    const kept = byPhone.get(phone);
    if (kept === undefined || (isNetworkSerial(kept) && !isNetworkSerial(entry))) byPhone.set(phone, entry);
  }
  if (byPhone.size > 1) return { skip: `${byPhone.size} devices are connected: set ANDROID_SERIAL to the one to use` };
  return { serial: [...byPhone.values()][0] };
}

function serialNumber(entry) {
  try {
    const out = adb(entry, 'shell', 'getprop', 'ro.serialno').trim();
    return out === '' ? null : out;
  } catch {
    return null;
  }
}

/** The phone to use, or `{ skip }`: no adb, no phone, two phones. */
export function findDevice(env = process.env) {
  let out;
  try {
    out = adb(null, 'devices');
  } catch (error) {
    return { skip: `adb is not available (${String(error?.message ?? error).split('\n')[0]})` };
  }
  const ready = out
    .split(/\r?\n/)
    .slice(1)
    .map((line) => line.trim().split(/\s+/))
    .filter(([serial, state]) => serial && state === 'device')
    .map(([serial]) => serial);
  return pickDevice(ready, env.ANDROID_SERIAL, serialNumber);
}

/** The window in front, from `dumpsys window`: `{ pkg, activity }`, null when no window has the focus. */
export function parseFocus(dumpsys) {
  const focus = /mCurrentFocus=(?:null|Window\{\S+ \S+ ([^}]*)\})/.exec(dumpsys);
  const title = focus?.[1]?.trim();
  if (title === undefined || title === '') return null;
  const slash = title.indexOf('/');
  return slash < 0 ? { pkg: title, activity: '' } : { pkg: title.slice(0, slash), activity: title.slice(slash + 1) };
}

/** A tab of Chrome itself (not an installed web app or a custom tab of another app, which run under its package too). */
export function chromeTab(front) {
  return front?.pkg === CHROME && /\.(ChromeTabbedActivity\d*|Main)$/.test(front.activity);
}

/** The phone may be taken: a tab of Chrome, the home screen or nothing is in front. */
export function phoneFree(front, home) {
  return front === null || chromeTab(front) || front.pkg === home;
}

function launcher(serial) {
  const out = adb(serial, 'shell', 'cmd', 'package', 'resolve-activity', '--brief', '-a', 'android.intent.action.MAIN',
    '-c', 'android.intent.category.HOME');
  const last = out.trim().split(/\r?\n/).pop() ?? '';
  return /^[\w.]+\//.test(last) ? last.split('/')[0] : null;
}

function named(front) {
  return front === null ? 'nothing' : `${front.pkg}/${front.activity}`;
}

function freePort() {
  return new Promise((done, fail) => {
    const server = createServer();
    server.once('error', fail);
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address();
      server.close(() => done(port));
    });
  });
}

/** Ids of the filter's own requests: far above the ones Playwright counts up from 1. */
const OWN_IDS_FROM = 1_000_000_000;
/** The browser session Playwright asks for; Chrome on Android drops it, the filter answers it on the connection. */
const BROWSER_SESSION = 'cdp-filter-browser-session';

/**
 * The decisions of the filter between Playwright and Chrome on the phone, without the sockets: Playwright sees the tabs
 * the sheet opens (and their frames and workers) and the workers of the origin of its app. Every other tab of the person
 * is let go at once (detached, never changed). `connectOverCDP` attaches to every live tab, and Chrome on Android leaves
 * the detach of a service worker in such a tab unanswered: without the filter the connect can wait forever.
 */
export class TargetFilter {
  constructor(origin) {
    this.origin = origin;
    this.nextOwnId = OWN_IDS_FROM;
    this.creating = new Set();
    this.targets = new Set();
    this.sessions = new Set();
    this.held = new Map();
    this.viaBrowser = new Set();
    this.attachingViaBrowser = new Set();
  }

  fromClient(message) {
    if (message.method === 'Target.attachToBrowserTarget' && message.sessionId === undefined) {
      return { toClient: [{ id: message.id, result: { sessionId: BROWSER_SESSION } }], toChrome: [] };
    }
    if (message.method === 'Target.detachFromTarget' && message.params?.sessionId === BROWSER_SESSION) {
      return { toClient: [{ id: message.id, result: {} }], toChrome: [] };
    }
    if (message.sessionId === BROWSER_SESSION) {
      const { sessionId: _browser, ...rest } = message;
      if (rest.id !== undefined) this.viaBrowser.add(rest.id);
      const target = rest.params?.targetId;
      if (rest.method === 'Target.attachToTarget' && typeof target === 'string') this.attachingViaBrowser.add(target);
      return { toClient: [], toChrome: [rest] };
    }
    if (message.method === 'Target.createTarget' && message.sessionId === undefined && message.id !== undefined) {
      this.creating.add(message.id);
    }
    return { toClient: [], toChrome: [message] };
  }

  fromChrome(message) {
    const out = { toClient: [], toChrome: [] };
    if (message.sessionId !== undefined && !this.sessions.has(message.sessionId)) return out;
    if (message.id !== undefined) {
      if (message.id >= OWN_IDS_FROM) return out;
      const viaBrowser = message.sessionId === undefined && this.viaBrowser.delete(message.id);
      const opened = message.result?.sessionId;
      if (typeof opened === 'string') this.sessions.add(opened);
      if (message.sessionId === undefined && this.creating.delete(message.id)) {
        const created = message.result?.targetId;
        if (typeof created === 'string') {
          this.targets.add(created);
          const event = this.held.get(created);
          if (event) {
            this.held.delete(created);
            this.allow(event, out);
          }
        }
        if (this.creating.size === 0) for (const event of this.held.values()) this.release(event, out);
        if (this.creating.size === 0) this.held.clear();
      }
      out.toClient.push(viaBrowser ? { ...message, sessionId: BROWSER_SESSION } : message);
      return out;
    }
    switch (message.method) {
      case 'Target.attachedToTarget': {
        const info = message.params?.targetInfo;
        if (message.sessionId === undefined && this.targets.has(info.targetId) && this.attachingViaBrowser.delete(info.targetId)) {
          this.sessions.add(message.params?.sessionId);
          out.toClient.push({ ...message, sessionId: BROWSER_SESSION });
          return out;
        }
        if (this.ours(info, message)) this.allow(message, out);
        else if (info.type === 'page' && (info.url === '' || info.url === 'about:blank') && this.creating.size > 0) {
          this.held.set(info.targetId, message);
        } else this.release(message, out);
        return out;
      }
      case 'Target.detachedFromTarget': {
        if (this.sessions.delete(message.params?.sessionId)) out.toClient.push(message);
        return out;
      }
      default: {
        const info = message.params?.targetInfo;
        const target = info?.targetId ?? message.params?.targetId;
        if (target === undefined || this.targets.has(target)) out.toClient.push(message);
        return out;
      }
    }
  }

  ours(info, message) {
    if (message.sessionId !== undefined) return true;
    if (this.targets.has(info.targetId)) return true;
    if (info.openerId !== undefined && this.targets.has(info.openerId)) return true;
    return info.type !== 'page' && sameOrigin(info.url, this.origin);
  }

  allow(event, out) {
    this.targets.add(event.params.targetInfo.targetId);
    this.sessions.add(event.params.sessionId);
    out.toClient.push(event);
  }

  release(event, out) {
    const session = event.params?.sessionId;
    if (event.params?.waitingForDebugger === true) {
      out.toChrome.push({ id: this.nextOwnId++, method: 'Runtime.runIfWaitingForDebugger', sessionId: session });
    }
    const detach = { id: this.nextOwnId++, method: 'Target.detachFromTarget', params: { sessionId: session } };
    if (event.sessionId !== undefined) detach.sessionId = event.sessionId;
    out.toChrome.push(detach);
  }
}

function sameOrigin(url, origin) {
  try {
    return origin !== '' && new URL(url).origin === origin;
  } catch {
    return false;
  }
}

/** The WebSocket client and server playwright-core brings along (no package of its own to install). */
function wsOf(playwrightDir) {
  const bundle = createRequire(resolve(playwrightDir, 'package.json'))('playwright-core/lib/utilsBundle');
  if (!bundle.ws || !bundle.wsServer) throw new Error('playwright-core brings no WebSocket server (lib/utilsBundle)');
  return { WebSocket: bundle.ws, WebSocketServer: bundle.wsServer };
}

/** Starts the filter on a free port of the loopback in front of Chrome's browser websocket. */
function startFilter(playwrightDir, upstream, origin) {
  const { WebSocket, WebSocketServer } = wsOf(playwrightDir);
  return new Promise((done, fail) => {
    const server = new WebSocketServer({ host: '127.0.0.1', port: 0, perMessageDeflate: false });
    server.once('error', fail);
    server.on('connection', (client) => {
      const filter = new TargetFilter(origin);
      const chrome = new WebSocket(upstream, { perMessageDeflate: false, maxPayload: 256 * 1024 * 1024 });
      const early = [];
      const route = (routed) => {
        for (const m of routed.toClient) client.send(JSON.stringify(m));
        for (const m of routed.toChrome) chrome.send(JSON.stringify(m));
      };
      client.on('message', (data) => {
        const text = String(data);
        if (chrome.readyState === WebSocket.OPEN) route(filter.fromClient(JSON.parse(text)));
        else early.push(text);
      });
      chrome.on('open', () => {
        for (const text of early.splice(0)) route(filter.fromClient(JSON.parse(text)));
      });
      chrome.on('message', (data) => route(filter.fromChrome(JSON.parse(String(data)))));
      const end = () => {
        client.close();
        chrome.close();
      };
      client.on('close', end);
      chrome.on('close', end);
      chrome.on('error', end);
      client.on('error', end);
    });
    server.once('listening', () => {
      const { port } = server.address();
      done({
        endpoint: `ws://127.0.0.1:${port}/devtools/browser`,
        close: () =>
          new Promise((closed) => {
            for (const c of server.clients) c.terminate();
            server.close(() => closed());
          }),
      });
    });
  });
}

/** Runs every step, also when one fails, and throws the first error afterwards. */
async function cleanUp(steps) {
  const errors = [];
  for (const step of steps) {
    try {
      await step();
    } catch (error) {
      errors.push(error);
    }
  }
  if (errors.length > 0) throw errors[0];
}

/**
 * Connects to Chrome on the phone: `{ browser, context, close }`, or throws. An error with `skip` set is the phone's
 * state (in use), not the sheet's fault. `ports` are the ports of the sheet's app: each is reachable on the phone at
 * 127.0.0.1:port through `adb reverse`, unless a rule for it was there already (then it is left as it is).
 */
export async function connectPhone(chromium, playwrightDir, serial, ports) {
  const front = parseFocus(adb(serial, 'shell', 'dumpsys', 'window'));
  if (!phoneFree(front, launcher(serial))) {
    const e = new Error(`the phone is in use (${named(front)} is in front): run again when it is free`);
    e.skip = true;
    throw e;
  }
  adb(serial, 'shell', 'am', 'start', '-n', `${CHROME}/com.google.android.apps.chrome.Main`);
  const deadline = Date.now() + 15_000;
  while (!adb(serial, 'shell', 'cat /proc/net/unix').includes('@chrome_devtools_remote')) {
    if (Date.now() > deadline) throw new Error('Chrome on the phone opened no DevTools socket (is USB debugging on?)');
    await new Promise((r) => setTimeout(r, 500));
  }
  const devtoolsPort = await freePort();
  const added = [];
  let filter = null;
  let browser = null;
  const undo = () =>
    cleanUp([
      () => browser?.close(),
      () => filter?.close(),
      ...added.map((port) => () => adb(serial, 'reverse', '--remove', `tcp:${port}`)),
      () => adb(serial, 'forward', '--remove', `tcp:${devtoolsPort}`),
    ]);
  adb(serial, 'forward', `tcp:${devtoolsPort}`, 'localabstract:chrome_devtools_remote');
  try {
    const before = adb(serial, 'reverse', '--list');
    for (const port of ports) {
      if (before.includes(`tcp:${port} `)) continue;
      adb(serial, 'reverse', `tcp:${port}`, `tcp:${port}`);
      added.push(port);
    }
    const version = await (
      await fetch(`http://127.0.0.1:${devtoolsPort}/json/version`, { signal: AbortSignal.timeout(10_000) })
    ).json();
    const origin = ports.length > 0 ? `http://127.0.0.1:${ports[0]}` : '';
    filter = await startFilter(playwrightDir, version.webSocketDebuggerUrl, origin);
    browser = await chromium.connectOverCDP(filter.endpoint, { timeout: 30_000 });
    const context = browser.contexts()[0];
    if (!context) throw new Error('Chrome on the phone has no browser context');
    return { browser, context, close: undo };
  } catch (error) {
    await undo().catch(() => undefined);
    throw error;
  }
}
