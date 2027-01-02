// The webview engine of a test sheet (testing.sheet.webview): the page inside the WebView2 of an app, through
// tauri-driver and msedgedriver. Plain W3C WebDriver over HTTP, no client library.
//   node webview_runner.mjs   one JSON line per command on stdin, one answer per line on stdout
//                             (testing-sheet-driver/1): open, step, close. stdin at its end closes too.
// `open` starts the driver with the app's environment and a WebDriver session for options.application; the driver
// starts the app (a live sheet on Windows: this runner starts it and the driver attaches, see `attachEnv`). A second `open` (the next size) only sizes the window. `close` ends the session, then the whole
// tree of the driver.
//
// The driver is msedgedriver itself on Windows, tauri-driver (--native-driver options.msedgedriver) elsewhere.
// msedgedriver hands WebView2 its default switch --enable-logging, and with it msedgewebview2.exe allocates a
// console of its own (its parent, the app, is a GUI program without one): a visible window that takes the focus.
// tauri-driver 2.1 replaces `ms:edgeOptions` wholesale, so `excludeSwitches` never reaches msedgedriver through it,
// and on Windows it does nothing but that mapping; `edgeCapabilities` does it here, with the switch excluded. Every
// program starts with `windowsHide`: without a console of its own (a runner step) a console program would get a new,
// visible one.
import { spawn, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { createServer } from 'node:net';
import { createInterface } from 'node:readline';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { cssPaths } from './scan_css.mjs';

const DRIVER_SCHEMA = 'testing-sheet-driver/1';
const ELEMENT = 'element-6066-11e4-a52e-4f735466cecf';
const FIND_MS = 5000;
// msedgedriver straight (Windows), or tauri-driver in front of it.
const DIRECT = process.platform === 'win32';
const DRIVER = DIRECT ? 'msedgedriver' : 'tauri-driver';

// What tauri-driver 2.1 makes of `tauri:options` on Windows, plus the one switch it cannot exclude.
function edgeCapabilities(options) {
  return {
    'ms:edgeChromium': true,
    browserName: 'webview2',
    'ms:edgeOptions': {
      binary: options.application,
      args: options.args ?? [],
      excludeSwitches: ['enable-logging'],
    },
  };
}

// A live sheet (testing.sheet.live) keeps its page to its hosts with a switch of WebView2 (`--host-resolver-rules`).
// WebView2 reads its switches from WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS, but msedgedriver sets that variable for the
// app it starts (its own switches and user-data-dir) and drops what the app would inherit; `ms:edgeOptions.args` are the
// app's arguments, not WebView2's. With a real WebView2 the rule never arrived (2026-12-13, docmap-desktop: a host the
// sheet did not name loaded). So a live sheet on Windows starts the app itself, with the switches in that variable
// (after what the app's env or this process had there) and a debugging port, and msedgedriver attaches to that port.
export function attachEnv(options, debugPort, env = process.env) {
  const had = options.env?.WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS ?? env.WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS;
  const own = `--remote-debugging-port=${debugPort} ${options.resolver_rules}`;
  return { WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS: had ? `${had} ${own}` : own };
}

// The capabilities of a session on the WebView2 of an app that is already running (attached by its debugging port).
export function attachCapabilities(debugPort) {
  return {
    'ms:edgeChromium': true,
    browserName: 'webview2',
    'ms:edgeOptions': { debuggerAddress: `127.0.0.1:${debugPort}` },
  };
}

// A program, or a list of a program and its first arguments (a spec's stand-in).
function programOf(value) {
  return Array.isArray(value) ? value : [value];
}

// How long the driver may take to answer on its port: a deadline, not a number of tries (a try took 0.1 s or 1.1 s,
// as the closed port refused at once or not), and below the 60 s the editor waits for the answer of `open`, so the
// reason comes from here. `options.start_ms` sets it (specs).
const START_MS = 45000;

// The names of `press` (as Playwright writes them) as WebDriver key points; anything else is one character.
const KEY_POINTS = {
  Backspace: 0xe003,
  Tab: 0xe004,
  Enter: 0xe007,
  Shift: 0xe008,
  Control: 0xe009,
  Alt: 0xe00a,
  Escape: 0xe00c,
  PageUp: 0xe00e,
  PageDown: 0xe00f,
  End: 0xe010,
  Home: 0xe011,
  ArrowLeft: 0xe012,
  ArrowUp: 0xe013,
  ArrowRight: 0xe014,
  ArrowDown: 0xe015,
  Delete: 0xe017,
  Meta: 0xe03d,
};

// `Control+Shift+k`: the keys down in order, up in reverse. A name that is neither known nor one character is refused.
export function keyActions(press) {
  const parts = press === '+' ? ['+'] : press.split('+');
  const keys = parts.map((part) => {
    if (KEY_POINTS[part] !== undefined) return String.fromCharCode(KEY_POINTS[part]);
    if (part === 'Space') return ' ';
    if ([...part].length === 1) return part;
    throw new Error(`press: unknown key ${JSON.stringify(part)}`);
  });
  return [
    ...keys.map((value) => ({ type: 'keyDown', value })),
    ...keys.reverse().map((value) => ({ type: 'keyUp', value })),
  ];
}

// Select all that a text field or an editable element holds: false for anything else (and for a field that takes no
// input), which `fill` then clears as before.
export const SELECT_ALL = `const el = arguments[0];
const field = el.tagName === 'TEXTAREA' || (el.tagName === 'INPUT' && /^(text|search|url|tel|email|password|number)$/.test(el.type));
if (!field && !el.isContentEditable) return false;
if (el.disabled || el.readOnly) return false;
el.focus();
if (field) {
  el.select();
} else {
  const range = document.createRange();
  range.selectNodeContents(el);
  const selection = getSelection();
  selection.removeAllRanges();
  selection.addRange(range);
}
return true;`;

// `fill`: the new text is typed over the selected old one, so the page hears one change, from the old text to the new.
// WebDriver's Element Clear empties a field without an `input` event, and a page that redraws its field from the last
// `input` put the old text back before the new one was typed. `driver`: { script(code, args), session(method, path,
// body) }.
export async function fillElement(driver, id, value) {
  const selected = await driver.script(SELECT_ALL, [{ [ELEMENT]: decodeURIComponent(id) }]);
  if (!selected) await driver.session('POST', `/element/${id}/clear`, {});
  // (nothing to type: Backspace removes the selection)
  const text = selected && value === '' ? '\uE003' : value;
  await driver.session('POST', `/element/${id}/value`, { text });
}

// A port of the loopback that nothing listens on now: the system picks it.
function freePort() {
  return new Promise((done, fail) => {
    const probe = createServer();
    probe.once('error', fail);
    probe.listen(0, '127.0.0.1', () => {
      const { port } = probe.address();
      probe.close(() => done(port));
    });
  });
}

// The message of a failed new session: msedgedriver answers "session not created" when it does not match the version
// of WebView2 (after an update of WebView2 every session fails so), and says nothing of the way out.
export function sessionError(message) {
  const text = String(message);
  if (!/session not created/i.test(text)) return text;
  return `${text} (msedgedriver must match the WebView2 version: get the matching one and point $TESTING_MSEDGEDRIVER at it)`;
}

// A target as testing.sheet.value_text names it: a CSS selector, `role=button "Save"`, `text "Save"`.
export function targetText(t) {
  if (t === null || typeof t !== 'object') return String(t);
  if (Array.isArray(t)) return t.map(targetText).join(' or ');
  if (t.role !== undefined) return t.name !== undefined ? `role=${t.role} ${JSON.stringify(t.name)}` : `role=${t.role}`;
  if (t.text !== undefined) return `text ${JSON.stringify(t.text)}`;
  return JSON.stringify(t);
}

// The visible element of `{ role, name }` or `{ text }` in the page, run by WebDriver's Execute Script: the element, or
// `{ count }` when none or more than one matches. The role is the `role` attribute, else the usual implicit role of the
// tag (button, link, textbox, checkbox, radio, combobox, listbox, heading, img, ...); the name is aria-label,
// aria-labelledby, a <label>, alt, the value of an input button, title, placeholder or the text, as browsers compute it
// for the common cases (not the whole of the accessible name computation). A text matches the element whose own
// normalized text is exactly it, the innermost one. Everything before the search itself is what `SCAN_PAGE` shares
// (`PAGE`): a scan names the targets this search finds. One literal, read as text by a spec of the browser engine.
export const FIND_TARGET = `
const norm = (s) => String(s ?? '').replace(/\\s+/g, ' ').trim();
const visible = (el) => el.getClientRects().length > 0 && getComputedStyle(el).visibility !== 'hidden';
const roleOf = (el) => {
  const own = el.getAttribute('role');
  if (own) return own.trim().split(/\\s+/)[0];
  const tag = el.tagName.toLowerCase();
  const type = (el.getAttribute('type') || '').toLowerCase();
  if (tag === 'button') return 'button';
  if (tag === 'a' && el.hasAttribute('href')) return 'link';
  if (tag === 'textarea') return 'textbox';
  if (tag === 'select') return el.multiple || el.size > 1 ? 'listbox' : 'combobox';
  if (/^h[1-6]$/.test(tag)) return 'heading';
  if (tag === 'img') return el.getAttribute('alt') === '' ? 'presentation' : 'img';
  if (tag === 'input') {
    if (['button', 'submit', 'reset', 'image'].includes(type)) return 'button';
    if (type === 'checkbox') return 'checkbox';
    if (type === 'radio') return 'radio';
    if (type === 'range') return 'slider';
    if (type === 'number') return 'spinbutton';
    if (type === 'search') return 'searchbox';
    if (['', 'text', 'email', 'tel', 'url', 'password'].includes(type)) return 'textbox';
  }
  if (tag === 'li') return 'listitem';
  if (tag === 'ul' || tag === 'ol') return 'list';
  if (tag === 'dialog') return 'dialog';
  if (tag === 'nav') return 'navigation';
  if (tag === 'main') return 'main';
  return null;
};
const nameOf = (el) => {
  const label = el.getAttribute('aria-label');
  if (label && norm(label)) return norm(label);
  const by = el.getAttribute('aria-labelledby');
  if (by) return norm(by.split(/\\s+/).map((id) => document.getElementById(id)?.textContent ?? '').join(' '));
  if (el.labels && el.labels.length > 0) return norm([...el.labels].map((l) => l.textContent).join(' '));
  if (el.tagName === 'IMG') return norm(el.getAttribute('alt'));
  if (el.tagName === 'INPUT' && ['button', 'submit', 'reset'].includes((el.type || '').toLowerCase())) return norm(el.value);
  const text = norm(el.textContent);
  if (text) return text;
  return norm(el.getAttribute('title') || el.getAttribute('placeholder'));
};
const all = [...document.querySelectorAll('*')].filter(visible);
const matchAll = (t) => t.role !== undefined
  ? all.filter((el) => roleOf(el) === t.role && (t.name === undefined || nameOf(el) === t.name))
  : all.filter((el) => norm(el.textContent) === t.text && ![...el.children].some((c) => norm(c.textContent) === t.text));
// the search of one target
const found = matchAll(arguments[0]);
return found.length === 1 ? found[0] : { count: found.length };
`;

// A CSS stage of a target (a list of targets): the one visible element it finds, or how many.
const FIND_STAGE = `const found = [...document.querySelectorAll(arguments[0])].filter((el) => el.getClientRects().length > 0 && getComputedStyle(el).visibility !== 'hidden');
return found.length === 1 ? found[0] : { count: found.length };`;

const PAGE = FIND_TARGET.slice(0, FIND_TARGET.indexOf('// the search of one target'));

// `scan` (testing sheets scan, testing-scan/1): the visible elements with a role or a test id, in document order, each
// hung on its nearest kept ancestor, with the first target that finds exactly it: `{ role, name }`, the CSS selector of
// its test id (a CSS target takes the first match, so it counts every element of the page), `{ text }`. An element
// without a role has a text instead of a name. At most `arguments[0]` elements.
export const SCAN_PAGE = `// testing-scan
${PAGE}
${cssPaths.toString()}
const max = arguments[0] || 500;
const kept = new Map();
const elements = [];
const problems = [];
for (const el of all) {
  // an iframe is listed as the browser engine lists it: scanTree goes into it by its target, a CSS selector
  const isFrame = el.localName === 'iframe';
  const role = roleOf(el) ?? (isFrame ? 'iframe' : null);
  const testid = el.getAttribute('data-testid');
  const roled = role !== null && role !== 'presentation' && role !== 'none';
  if (!roled && !testid) continue;
  if (elements.length >= max) {
    problems.push('more than ' + max + ' elements: the rest is left out');
    break;
  }
  let up = el.parentElement;
  while (up && !kept.has(up)) up = up.parentElement;
  const parent = up ? kept.get(up) : null;
  const id = elements.length + 1;
  kept.set(el, id);
  const name = roled ? nameOf(el) : '';
  const own = isFrame ? '' : norm(el.textContent);
  const tries = [];
  if (roled && !isFrame) tries.push(name ? { role, name } : { role });
  if (testid) tries.push('[data-testid=' + JSON.stringify(testid) + ']');
  if (own) tries.push({ text: own });
  let best = null;
  // every target that finds exactly this element, in the order of the stages a module keeps
  const stages = [];
  for (const t of tries) {
    const found = typeof t === 'string' ? [...document.querySelectorAll(t)] : matchAll(t);
    if (found.length === 1 && found[0] === el) stages.push(t);
    else if (!best) best = { target: t, unique: false, matches: found.length };
  }
  // the place in the page, checked the same way (as a step takes a CSS target, by querySelector)
  const path = cssPaths(el).find((p) => {
    const found = document.querySelectorAll(p);
    return found.length === 1 && found[0] === el;
  });
  if (path) stages.push(path);
  if (stages.length > 0) {
    best = { target: stages[0], unique: true, matches: 1, stages, ...(stages[0] === path ? { fragile: true } : {}) };
  }
  elements.push({
    id,
    parent,
    depth: parent ? elements[parent - 1].depth + 1 : 0,
    role: roled ? role : 'generic',
    name: name || null,
    text: name ? null : own || null,
    testid: testid || null,
    ...(best || { target: null, unique: false, matches: 0 }),
    ...(isFrame ? { isFrame: true } : {}),
  });
}
return { url: location.href, title: document.title, elements, problems };
`;

// The tree of the page and of every iframe in it (`testing sheets scan --engine webview`), in document order: the
// elements of a frame follow their iframe, hang on it and carry `frames`, the selectors a `frame` step each takes to get
// there. WebDriver switches into the frames, so a frame of another origin is read too. `driver`: { script(code, args),
// element(selector), enter(id), leave() }, all in the frame the driver is in now.
export async function scanTree(driver, max = 500) {
  const elements = [];
  const problems = [];
  let full = false;
  const read = async (way, above, depth) => {
    const page = await driver.script(SCAN_PAGE, [max - elements.length]);
    const ids = new Map();
    for (const found of Array.isArray(page?.elements) ? page.elements : []) {
      if (elements.length >= max) {
        full = true;
        return page;
      }
      const { isFrame, ...e } = found;
      const id = elements.length + 1;
      ids.set(e.id, id);
      e.id = id;
      e.parent = e.parent === null ? above : (ids.get(e.parent) ?? above);
      e.depth += depth;
      if (way.length > 0) e.frames = way;
      elements.push(e);
      if (!isFrame) continue;
      if (!e.unique || typeof e.target !== 'string') {
        problems.push('an iframe without a selector of its own is not read');
        continue;
      }
      let inside = false;
      try {
        await driver.enter(await driver.element(e.target));
        inside = true;
        await read([...way, e.target], id, e.depth + 1);
      } catch (error) {
        problems.push('the iframe ' + e.target + ' is not read: ' + String(error.message).split('\n')[0]);
      } finally {
        if (inside) await driver.leave();
      }
    }
    // (SCAN_PAGE says of its own document that it left elements out)
    if (Array.isArray(page?.problems) && page.problems.length > 0) full = true;
    return page;
  };
  const top = await read([], null, 0);
  if (full) problems.push('more than ' + max + ' elements: the rest is left out');
  return { url: top?.url, title: top?.title, elements, problems };
}

// Is the page of the window there? `about:blank` is what a WebView2 shows before the app gave it its page.
const PAGE_LOADED = `// testing-loaded
return document.readyState === 'complete' && (window !== window.top || location.href !== 'about:blank');`;

// What the driver says when a navigation or a reload took the page away under a running script. (Not `navigat`: an error
// of the page that names `navigator` is one of the sheet.)
const NAVIGATED = /context was destroyed|cannot find context|no such execution context|document unloaded|\bnavigation\b/i;

const killed = new WeakSet(); // the programs `killTree` ended

// The whole tree: tauri-driver starts msedgedriver, which starts the app; killing only the first leaves the others.
// Resolves once the root has ended and is reaped (its `exit` event, at most `ms`): a kill only asks, and on Linux the
// root stays a zombie, a process that still answers a signal 0, until node has handled its SIGCHLD. A next try that
// starts before that would start beside the tree of the first.
export function killTree(proc, ms = 5000) {
  // (a program that never started has no pid and sends no `exit`)
  if (!proc || proc.pid === undefined || proc.exitCode !== null || proc.signalCode !== null) return Promise.resolve();
  const ended = new Promise((done) => {
    const timer = setTimeout(done, ms);
    proc.once('exit', () => {
      clearTimeout(timer);
      done();
    });
  });
  killed.add(proc);
  killPid(proc.pid);
  return ended;
}

function killPid(pid) {
  if (process.platform === 'win32') {
    spawnSync('taskkill', ['/PID', String(pid), '/T', '/F'], { stdio: 'ignore', windowsHide: true });
    return;
  }
  for (const target of [-pid, pid]) {
    try {
      process.kill(target, 'SIGKILL');
      return;
    } catch {
      // no group of that number (a program that is not detached), or gone
    }
  }
}

// The programs this runner started must not outlive it, also when it cannot end them itself: killed (its editor ran out
// of patience, or somebody ended the run) or crashed. tauri-driver has a process group of its own and reads nothing from
// the runner, so it would run on for good. On Windows it is the app that would: node puts the programs it starts into a
// job, and the system ends them with the runner, but not what they started. A second node, away from the runner's group
// and job, holds the other end of a pipe: however the runner ends, the system closes that pipe, and the guard ends what
// the runner had not ended.
const GUARD = '--guard';
function startGuard() {
  const self = fileURLToPath(import.meta.url);
  const guard = spawn(process.execPath, [self, GUARD], {
    // (not in the project: a folder that is somebody's current one cannot be removed on Windows)
    cwd: dirname(self),
    stdio: ['pipe', 'ignore', 'ignore'],
    detached: true,
    windowsHide: true,
  });
  // without a guard the runner still ends its programs itself, as long as it lives
  guard.on('error', () => {});
  guard.stdin.on('error', () => {});
  // `since`: a time before the program was started; `ended()`: did the runner end it (else it ended by itself)?
  return (proc, since, ended) => {
    if (proc.pid === undefined) return;
    guard.stdin.write(`+${proc.pid} ${since}\n`);
    // (the number may belong to another program from then on)
    proc.once('exit', () => guard.stdin.write(`${ended() ? '-' : '='}${proc.pid} ${Date.now()}\n`));
  };
}

// Windows: the programs of `running` (pid -> { since, until }) and what they started, which names its parent also when
// that is gone. A pid is given out again after its program ended, so only what began in the time of ours counts.
// `table`: rows of [pid, parent's pid, start in ms].
export function leftOver(running, table) {
  const found = [];
  for (const [pid, { since, until }] of running) {
    for (const [own, parent, start] of table) {
      if ((own === pid || parent === pid) && start >= since && start <= until) found.push(own);
    }
  }
  return found;
}

// The programs with one of these pids and their children as [pid, parent's pid, start in ms]; undefined when Windows does
// not say. (On a loaded machine PowerShell alone takes half a minute to start.)
function processTable(pids) {
  const root = process.env.SystemRoot ?? 'C:\\Windows';
  const filter = pids.map((pid) => `ProcessId=${pid} OR ParentProcessId=${pid}`).join(' OR ');
  const query =
    `Get-CimInstance Win32_Process -Filter '${filter}' -Property ProcessId,ParentProcessId,CreationDate | Where-Object CreationDate | ` +
    "ForEach-Object { '{0} {1} {2}' -f $_.ProcessId, $_.ParentProcessId, ([DateTimeOffset]$_.CreationDate).ToUnixTimeMilliseconds() }";
  const said = spawnSync(
    `${root}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe`,
    ['-NoProfile', '-NonInteractive', '-Command', query],
    { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], windowsHide: true, timeout: 120000 },
  );
  if (said.status !== 0) return undefined;
  const rows = said.stdout.split(/\r?\n/).map((line) => line.trim().split(' ').map(Number));
  return rows.filter((row) => row.length === 3 && row.every(Number.isFinite));
}

function guard() {
  const running = new Map();
  const lines = createInterface({ input: process.stdin });
  lines.on('line', (line) => {
    const [pid, time] = line.slice(1).split(' ').map(Number);
    if (!Number.isInteger(pid) || pid <= 1) return;
    if (line[0] === '+') running.set(pid, { since: time, until: Infinity });
    // a driver that ended by itself: on Windows its app may run on; elsewhere the number of its group says nothing now
    else if (line[0] === '=' && process.platform === 'win32' && running.has(pid)) running.get(pid).until = time;
    else running.delete(pid);
  });
  lines.on('close', () => {
    const now = Date.now();
    let pids = [...running.keys()];
    if (process.platform === 'win32' && pids.length > 0) {
      for (const span of running.values()) span.until = Math.min(span.until, now);
      const table = processTable(pids);
      // (without the table: what still has the pid of a program that was not seen to end)
      pids = table ? leftOver(running, table) : pids.filter((pid) => running.get(pid).until === now);
    }
    for (const pid of pids) killPid(pid);
    process.exit(0);
  });
}

function driver() {
  let tauri; // the tauri-driver process
  let app; // the app, when this runner started it (a live sheet on Windows: attached, not started by the driver)
  let base; // http://127.0.0.1:<port>/session/<id>
  let server; // http://127.0.0.1:<port>
  let where;
  let watched; // tells the guard about a program; started with the first one
  let stopping = false;
  const watch = (proc, since) => watched(proc, since, () => stopping || killed.has(proc));
  let loaded = false; // the page was seen loaded since `open`
  let chosen = []; // the iframes the `frame` steps lead through, outermost first
  let fallback; // the stage the step in hand found its element by, when it was not the first
  const answer = (o) => process.stdout.write(`${JSON.stringify({ schema: DRIVER_SCHEMA, ...o })}\n`);

  const call = async (method, url, body, ms = 30000) => {
    const r = await fetch(url, {
      method,
      signal: AbortSignal.timeout(ms),
      headers: { 'content-type': 'application/json' },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    const j = await r.json().catch(() => ({}));
    if (!r.ok) {
      const v = j.value ?? {};
      throw new Error(`${v.error ?? r.status}: ${String(v.message ?? '').split('\n')[0]}`);
    }
    return j.value;
  };
  const session = (method, path, body, ms) => call(method, base + path, body, ms);
  const script = (code, args = []) => session('POST', '/execute/sync', { script: code, args });

  // the one element a selector names, waited for as Playwright does
  const element = async (selector) => {
    const deadline = Date.now() + FIND_MS;
    for (;;) {
      try {
        const found = await session('POST', '/element', { using: 'css selector', value: selector });
        const id = found?.[ELEMENT] ?? found?.ELEMENT;
        if (typeof id !== 'string') throw new Error(`the driver named no element: ${JSON.stringify(found)}`);
        return encodeURIComponent(id);
      } catch (e) {
        if (Date.now() >= deadline) throw new Error(`no element ${selector} in ${FIND_MS} ms (${e.message})`);
      }
      await new Promise((done) => setTimeout(done, 100));
    }
  };
  const ref = (id) => ({ [ELEMENT]: id });
  // A target that is not a CSS selector, `{ role, name }` or `{ text }`, found by a script in the page (WebDriver has
  // no role locator): the element returned is a reference, more than one match is a failure as in a browser sheet.
  // one look at the stages of a target: { id, stage } of the first that finds exactly one element, the primary one at
  // once, a later one only after `headStart` (the page may still be building up); else { counts }
  // A stage the page cannot evaluate (an invalid selector) counts as not found, as in a browser sheet; `problem` says why.
  const lookStages = async (stages, headStart) => {
    const counts = [];
    let problem;
    for (let i = 0; i < stages.length; i += 1) {
      const t = stages[i];
      const found = await script(typeof t === 'string' ? FIND_STAGE : FIND_TARGET, [t]).catch((e) => {
        problem = e.message;
        return null;
      });
      const id = found?.[ELEMENT] ?? found?.ELEMENT;
      if (typeof id === 'string') {
        if (i > 0 && Date.now() < headStart) return { counts, problem };
        if (i > 0) fallback = i + 1;
        return { id: encodeURIComponent(id), stage: i + 1 };
      }
      counts.push(found?.count ?? 0);
    }
    return { counts, problem };
  };
  // the first stage alone: half of the limit of an acting step; a `wait` or `keep` only takes a later one at the end of
  // its limit (what a later stage matches was often there before)
  const headStartOf = (limit, waiting) => Date.now() + (waiting ? limit - Math.min(250, limit / 4) : limit / 2);
  const target = async (t, limit = FIND_MS, waiting = false) => {
    if (typeof t === 'string') return element(t);
    if (Array.isArray(t)) {
      const end = Date.now() + limit;
      const headStart = headStartOf(limit, waiting);
      for (;;) {
        const look = await lookStages(t, headStart);
        if (look.id) return look.id;
        if (Date.now() >= end) {
          throw new Error(`no stage of ${targetText(t)} finds exactly one element in ${limit} ms (matches: ${look.counts.join(', ')}${look.problem ? `; ${look.problem}` : ''})`);
        }
        await new Promise((done) => setTimeout(done, 100));
      }
    }
    const deadline = Date.now() + limit;
    let last = 'nothing matches';
    for (;;) {
      const found = await script(FIND_TARGET, [t]).catch((e) => ({ problem: e.message }));
      const id = found?.[ELEMENT] ?? found?.ELEMENT;
      if (typeof id === 'string') return encodeURIComponent(id);
      if (found && typeof found.count === 'number') last = `${found.count} elements match`;
      else if (found?.problem) last = found.problem;
      if (Date.now() >= deadline) throw new Error(`no element ${targetText(t)} in ${limit} ms (${last})`);
      await new Promise((done) => setTimeout(done, 100));
    }
  };
  // an expression of the sheet, as the body of a function: no eval, which the page's CSP may refuse
  const evaluate = (expression) => script(`return (\n${expression}\n);`);

  // A tree that did not become a session (tauri-driver, msedgedriver, the app) is ended here, also when `open` is tried
  // again for the next size: a second start must never leave the first one behind.
  const start = async (options) => {
    await killTree(tauri);
    await killTree(app);
    tauri = undefined;
    app = undefined;
    try {
      await startTree(options);
    } catch (e) {
      await killTree(tauri);
      await killTree(app);
      tauri = undefined;
      app = undefined;
      base = undefined;
      throw e;
    }
  };

  // The app of a live sheet on Windows, started here with its switches; resolves with its debugging port once WebView2
  // answers there (the port the system had free; WebView2 takes the one it is given).
  const startApp = async (options) => {
    const debugPort = await freePort();
    const since = Date.now();
    app = spawn(options.application, options.args ?? [], {
      cwd: options.cwd,
      env: { ...process.env, ...(options.env ?? {}), ...attachEnv(options, debugPort) },
      stdio: 'ignore',
      windowsHide: true,
    });
    let failed;
    watch(app, since);
    app.on('error', (e) => {
      failed = e.message;
    });
    app.on('exit', (code, signal) => {
      failed = failed ?? `it ended (${signal ?? `exit ${code}`})`;
    });
    const deadline = Date.now() + (options.start_ms ?? START_MS);
    let up = false;
    while (!failed && !up && Date.now() < deadline) {
      try {
        up = (await fetch(`http://127.0.0.1:${debugPort}/json/version`, { signal: AbortSignal.timeout(1000) })).ok;
      } catch {
        // WebView2 is not up yet
      }
      if (!up) await new Promise((done) => setTimeout(done, 100));
    }
    if (failed) throw new Error(`the app did not start: ${failed}`);
    if (!up) throw new Error(`the app's WebView2 did not answer on port ${debugPort} in ${options.start_ms ?? START_MS} ms`);
    return debugPort;
  };

  const startTree = async (options) => {
    // the ports free right now (not a guess in a range): two webview sheets at once, or a driver of somebody else,
    // never meet; behind tauri-driver msedgedriver's port is named too, its default would be shared
    const port = await freePort();
    server = `http://127.0.0.1:${port}`;
    let exe;
    let argv;
    if (DIRECT) {
      const [program, ...first] = programOf(options.msedgedriver);
      exe = program;
      argv = [...first, `--port=${port}`, '--host=127.0.0.1'];
    } else {
      const nativePort = await freePort();
      const [program, ...first] = programOf(options.tauri_driver);
      exe = program;
      argv = [...first, '--port', String(port), '--native-port', String(nativePort)];
      argv.push('--native-driver', ...programOf(options.msedgedriver).slice(0, 1));
    }
    const attach = DIRECT && Boolean(options.resolver_rules);
    watched = watched ?? startGuard();
    const since = Date.now();
    tauri = spawn(exe, argv, {
      cwd: options.cwd,
      env: { ...process.env, ...(options.env ?? {}) },
      stdio: 'ignore',
      detached: !DIRECT,
      windowsHide: true,
    });
    let failed;
    watch(tauri, since);
    tauri.on('error', (e) => {
      failed = e.message;
    });
    // a driver that ends at once (wrong msedgedriver, a port taken after all) is said now, not after the polling
    tauri.on('exit', (code, signal) => {
      failed = failed ?? `it ended (${signal ?? `exit ${code}`})`;
    });
    let up = false;
    const deadline = Date.now() + (options.start_ms ?? START_MS);
    while (!failed && !up && Date.now() < deadline) {
      try {
        up = (await fetch(`${server}/status`, { signal: AbortSignal.timeout(1000) })).ok;
      } catch {
        // not up yet
      }
      if (!up) await new Promise((done) => setTimeout(done, 100));
    }
    if (failed) throw new Error(`${DRIVER} did not start: ${failed}`);
    if (!up) throw new Error(`${DRIVER} did not answer on ${server} in ${options.start_ms ?? START_MS} ms`);
    const alwaysMatch = attach
      ? attachCapabilities(await startApp(options))
      : DIRECT
        ? edgeCapabilities(options)
        : { 'tauri:options': { application: options.application, args: options.args ?? [] } };
    let created;
    try {
      created = await call('POST', `${server}/session`, { capabilities: { alwaysMatch } }, 60000);
    } catch (e) {
      throw new Error(sessionError(e && e.message ? e.message : e));
    }
    base = `${server}/session/${created.sessionId}`;
  };

  const shutdown = async () => {
    stopping = true;
    if (base) await call('DELETE', base, undefined, 5000).catch(() => {});
    base = undefined;
    await killTree(tauri);
    tauri = undefined;
    // an attached app is not the driver's: ending the session leaves it running
    await killTree(app);
    app = undefined;
  };
  const leave = () => process.stdout.write('', () => process.exit(0));

  // Throws when the step fails; a `shot` answers { shot: file }, a `keep` { kept: value }.
  const runStep = async (step) => {
    if (step.frame !== undefined) {
      // WebDriver's Switch To Frame: the element and script steps after it act in that iframe (a frame inside it is
      // found from there), `false` is the top of the window again
      const id = step.frame === false ? null : ref(await element(step.frame));
      await session('POST', '/frame', { id });
      chosen = step.frame === false ? [] : [...chosen, step.frame];
    } else if (step.press !== undefined) {
      await session('POST', '/actions', { actions: [{ type: 'key', id: 'keyboard', actions: keyActions(step.press) }] });
      await session('DELETE', '/actions');
    } else if (step.click !== undefined) {
      await session('POST', `/element/${await target(step.click)}/click`, {});
    } else if (step.hover !== undefined) {
      // the pointer stays over the element: a later `shot` shows its :hover state
      const id = await target(step.hover);
      await session('POST', '/actions', {
        actions: [
          {
            type: 'pointer',
            id: 'mouse',
            parameters: { pointerType: 'mouse' },
            actions: [{ type: 'pointerMove', duration: 0, origin: ref(id), x: 0, y: 0 }],
          },
        ],
      });
    } else if (step.focus !== undefined) {
      const id = await target(step.focus);
      await script('arguments[0].focus();', [ref(id)]);
    } else if (step.fill !== undefined) {
      // the text replaces what the field holds (input events fire as for typing)
      await fillElement({ script, session }, await target(step.fill), step.value);
    } else if (step.blur !== undefined) {
      const holder = await script(`
        document.activeElement && document.activeElement.blur();
        const now = document.activeElement;
        return !now || now === document.body || now === document.documentElement ? '' : now.outerHTML.slice(0, 80);`);
      if (holder) throw new Error(`the focus is on ${holder}`);
    } else if (step.wait !== undefined) {
      const timeout = step.timeout ?? 2000;
      const deadline = Date.now() + timeout;
      const headStart = headStartOf(timeout, true);
      let last;
      for (;;) {
        const wasLoaded = loaded;
        // Before the first wait the page has to be there: in one that still loads every expression reads nothing. After
        // that an expression that throws ends the step with its error, as in a browser and an rpc sheet; only a poll that
        // a navigation cut off asks the new page again.
        // a target: until exactly one visible element matches
        const probe = !loaded
          ? script(PAGE_LOADED).then((there) => {
              loaded = there === true;
              last = loaded ? undefined : 'the page is still loading';
              return false;
            })
          : Array.isArray(step.wait)
          ? lookStages(step.wait, headStart).then((look) => {
              if (look.id) return true;
              last = `no stage of ${targetText(step.wait)} finds exactly one element (matches: ${look.counts.join(', ')})`;
              return false;
            })
          : typeof step.wait === 'object'
          ? script(FIND_TARGET, [step.wait]).then((found) => {
              if (found?.[ELEMENT] ?? found?.ELEMENT) return true;
              last = `${found?.count ?? 0} elements match ${targetText(step.wait)}`;
              return false;
            })
          : evaluate(step.wait);
        const value = await probe.catch((e) => {
          if (!NAVIGATED.test(String(e.message))) throw e;
          last = e.message;
          return false;
        });
        if (value) break;
        if (Date.now() >= deadline) throw new Error(`Timeout ${timeout}ms exceeded.${last ? ` Last answer: ${last}` : ''}`);
        // (the page has just come up: the step's own question follows at once)
        if (!wasLoaded && loaded) continue;
        await new Promise((done) => setTimeout(done, 50));
      }
    } else if (step.expect !== undefined) {
      const value = await evaluate(step.expect);
      if (!value) throw new Error(`got ${JSON.stringify(value)}`);
    } else if (step.shot !== undefined) {
      if (!existsSync(where.out_dir)) mkdirSync(where.out_dir, { recursive: true });
      const file = resolve(where.out_dir, `${where.id}.${step.shot}.${where.tag}.png`);
      writeFileSync(file, Buffer.from(await session('GET', '/screenshot'), 'base64'));
      return { shot: file };
    } else if (step.keep !== undefined) {
      // what testing.sheet.keep keeps under the step's name: of a target its text as the page shows it, of a field its
      // value. Within its `timeout`, as a browser sheet: until exactly one visible element matches
      if (typeof step.keep !== 'object') return { kept: await evaluate(step.keep) };
      const id = await target(step.keep, step.timeout ?? 2000, true);
      const kept = await script(
        "const el = arguments[0]; return 'value' in el && el.matches('input, textarea, select') ? el.value : el.innerText.trim();",
        [ref(id)],
      );
      return { kept };
    } else {
      throw new Error('this driver does not know the step');
    }
    return {};
  };

  // from the top of the window through each iframe
  const enterFrames = async (selectors) => {
    await session('POST', '/frame', { id: null });
    for (const selector of selectors) await session('POST', '/frame', { id: ref(await element(selector)) });
  };
  // `frames` of a step (an element inside iframes): entered for that step, then back where the `frame` steps were
  const runInFrames = async (step) => {
    if (!step.frames) return runStep(step);
    try {
      await enterFrames(step.frames);
      return await runStep(step);
    } finally {
      // (a page the step navigated away from has no such frames any more: the top of the window stays)
      await enterFrames(chosen).catch(() => {});
    }
  };

  const handle = async (line) => {
    if (line.trim() === '' || stopping) return;
    let cmd;
    try {
      cmd = JSON.parse(line);
    } catch (e) {
      answer({ ok: false, error: `not JSON: ${e.message}` });
      return;
    }
    if (cmd.cmd === 'open') {
      const options = cmd.options ?? {};
      if (!options.application) {
        answer({ ok: false, error: 'open names no app (options.application)' });
        return;
      }
      try {
        if (!base) await start(options);
        if (stopping) {
          await shutdown();
          return;
        }
        const { cols, rows } = cmd.size;
        await session('POST', '/window/rect', { width: cols, height: rows });
        // a size starts at the top of the window, whatever `frame` step the one before ended in
        if (chosen.length > 0) await session('POST', '/frame', { id: null });
        chosen = [];
        loaded = false;
        where = { out_dir: cmd.sheet.out_dir, id: cmd.sheet.id, tag: `${cols}x${rows}` };
        answer({ ok: true });
      } catch (e) {
        answer({ ok: false, error: String(e.message).split('\n')[0] });
      }
    } else if (cmd.cmd === 'step') {
      if (!base || !where) {
        answer({ ok: false, error: 'step before open' });
        return;
      }
      try {
        fallback = undefined;
        const done = await runInFrames(cmd.step);
        answer({ ok: true, ...done, ...(fallback ? { fallback } : {}) });
      } catch (e) {
        answer({ ok: false, reason: String(e.message).split('\n')[0] });
      }
    } else if (cmd.cmd === 'scan') {
      if (!base || !where) {
        answer({ ok: false, error: 'scan before open' });
        return;
      }
      try {
        const page = await scanTree(
          {
            script,
            element,
            enter: (id) => session('POST', '/frame', { id: ref(id) }),
            leave: () => session('POST', '/frame/parent', {}),
          },
          cmd.max ?? 500,
        );
        answer({ ok: true, ...page });
      } catch (e) {
        answer({ ok: false, error: String(e.message).split('\n')[0] });
      }
    } else if (cmd.cmd === 'close') {
      await shutdown();
      answer({ ok: true });
      leave();
    } else {
      answer({ ok: false, error: `unknown command ${cmd.cmd}` });
    }
  };

  // Commands in order, each finished before the next. The end of stdin aborts at once: the app must not outlive it.
  const lines = createInterface({ input: process.stdin });
  let queue = Promise.resolve();
  lines.on('line', (line) => {
    queue = queue.then(() => handle(line)).catch((e) => answer({ ok: false, error: String(e.message).split('\n')[0] }));
  });
  lines.on('close', () => {
    shutdown().finally(leave);
  });
}

// imported by a spec for `killTree`: no driver then
if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  if (process.argv[2] === GUARD) guard();
  else driver();
}
