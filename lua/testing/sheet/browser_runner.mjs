// The browser engine of a test sheet (testing.sheet.browser), with Playwright. Two ways in, one step function:
//   node browser_runner.mjs <plan.json>   the whole plan: prints one JSON line { failures, shots, steps } and exits 0 (also on
//                                         failed steps); exit 77 = a prerequisite is missing. The suite's way.
//   node browser_runner.mjs --driver      one JSON line per command on stdin, one answer per line on stdout
//                                         (testing-sheet-driver/1): open, step, close. stdin at its end closes too.
import {
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  rmdirSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { spawnSync } from 'node:child_process';
import { connectPhone, findDevice } from './android.mjs';
import { createHash } from 'node:crypto';
import { tmpdir } from 'node:os';
import { createRequire } from 'node:module';
import { basename, dirname, resolve, isAbsolute, join, sep } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { cssPaths } from './scan_css.mjs';

const SKIP = 77;
// The language of the browser: the plan's `locale` (a page that reads `navigator.language` shows its text in it, and the
// names of a scan are those of a run), never the machine's. The scan of a page and a run of its sheet must agree.
const DEFAULT_LOCALE = 'en-US';
let browserLocale = DEFAULT_LOCALE;
const setLocale = (value) => {
  browserLocale = typeof value === 'string' && value.trim() !== '' ? value.trim() : DEFAULT_LOCALE;
};
const DRIVER_SCHEMA = 'testing-sheet-driver/1';
const ACTIONS = ['open', 'press', 'click', 'tap', 'hover', 'drag', 'focus', 'fill', 'blur', 'frame', 'scheme', 'wait', 'expect', 'keep', 'measure', 'shot'];
// The steps that do something to the page: a later `wait` is timed from the start of the last of them as well
// (`after_ms`, a click until the page shows what it did).
const ACTING = ['open', 'press', 'click', 'tap', 'hover', 'drag', 'focus', 'fill', 'blur', 'scheme'];

function describe(step) {
  for (const a of ACTIONS) {
    if (step[a] !== undefined) {
      // a `drag` is { from, to }: both are named (as testing.sheet.value_text does)
      const value = a === 'drag' ? `${step.drag.from} -> ${step.drag.to}` : targetText(step[a]);
      const what = `${a} ${value.replace(/\s+/g, ' ').slice(0, 60)}`;
      return step.note ? `${step.note} (${what})` : what;
    }
  }
  return '?';
}

// A target as testing.sheet.value_text names it: a CSS selector, `role=button "Save"`, `text "Save"`.
function targetText(t) {
  if (t === null || typeof t !== 'object') return String(t);
  if (Array.isArray(t)) return t.map(targetText).join(' or ');
  if (t.role !== undefined) return t.name !== undefined ? `role=${t.role} ${JSON.stringify(t.name)}` : `role=${t.role}`;
  if (t.text !== undefined) return `text ${JSON.stringify(t.text)}`;
  return JSON.stringify(t);
}

// The element of a step: a CSS selector, `{ role, name }` (the accessible name, exact) or `{ text }` (exact), as
// Playwright's getByRole and getByText find them. More than one match by role or text is a failure of the step
// (strict); a CSS selector takes the first element that matches, as `page.click(selector)` did and as the webview
// runner does (sheets written before targets existed rely on it).
function locate(scope, t) {
  if (typeof t === 'string') return scope.locator(t).first();
  if (t.role !== undefined) return scope.getByRole(t.role, t.name !== undefined ? { name: t.name, exact: true } : {});
  return scope.getByText(t.text, { exact: true });
}

// A URL keeps its scheme; anything else is a file, relative to the project root. What follows a `?` or `#` of a file is
// the query and the fragment of its address (`page.html#tab`, `page.html?x=1`) and is kept as written. The file is the
// longest part before such a sign that exists, so a file really called `a#b.html` is loaded as before, with a fragment
// of its own too (`a#b.html#tab`); where none exists, the name ends at the first sign.
function target(value, root) {
  const isUrl = /^[a-z][a-z0-9+.-]*:/i.test(value) && !/^[a-z]:[\\/]/i.test(value);
  if (isUrl) return value;
  const file = (path) => (isAbsolute(path) ? path : resolve(root, path));
  const cuts = [...value.matchAll(/[?#]/g)].map((m) => m.index).filter((at) => at > 0);
  if (cuts.length === 0 || existsSync(file(value))) return pathToFileURL(file(value)).href;
  const cut = cuts.findLast((at) => existsSync(file(value.slice(0, at)))) ?? cuts[0];
  return pathToFileURL(file(value.slice(0, cut))).href + value.slice(cut);
}

// Polls with `evaluate`, not `waitForFunction`: that one evaluates a string with `eval` inside the page, which the
// Content-Security-Policy of a good page refuses. A navigation in between is no failure, the next poll asks the new page.
async function waitFor(page, expression, timeout) {
  const deadline = Date.now() + timeout;
  for (;;) {
    try {
      if (await page.evaluate(expression)) return;
    } catch (e) {
      if (!/context was destroyed|Cannot find context|navigat/i.test(String(e.message))) throw e;
    }
    if (Date.now() >= deadline) throw new Error(`Timeout ${timeout}ms exceeded.`);
    await new Promise((done) => setTimeout(done, 50));
  }
}

// What `promise` gives, or an error with `why` once `ms` have passed (the promise is left to itself then).
async function within(promise, ms, why) {
  let timer;
  const late = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(why)), ms);
  });
  try {
    return await Promise.race([promise, late]);
  } finally {
    clearTimeout(timer);
  }
}

// The median of numbers (the mean of the middle two of an even count), as testing.sheet.median.
function median(values) {
  const v = values.toSorted((a, b) => a - b);
  const mid = Math.floor(v.length / 2);
  return v.length % 2 === 1 ? v[mid] : (v[mid - 1] + v[mid]) / 2;
}

// Milliseconds to a tenth: finer is noise of the clock and the event loop.
const tenth = (ms) => Math.round(ms * 10) / 10;

// The centre of an element in the page's coordinates (also inside a frame); a hidden element is a failure.
async function centre(locator, name) {
  const box = await locator.boundingBox({ timeout: 5000 });
  if (!box) throw new Error(`${name} is not visible`);
  return { x: box.x + box.width / 2, y: box.y + box.height / 2 };
}

// A `drag`: Playwright's dragAndDrop presses on `from`, then scrolls `to` into view and only then makes the first
// move. Chrome starts an HTML5 drag on that first move and looks for the draggable element under the point it was
// pressed at; when the scroll moved the page, `from` is no longer there and no drag starts (dragstart never fires,
// only the pointerup lands on `to`). So the first move here is a small one on `from`, while it is still in place
// (the drag has started), and `to` is scrolled into view after it. Both must be there before the pointer goes down;
// a step that fails while it is down lets go again, so the steps after it start with the button up.
async function drag(page, scope, from, to) {
  const source = scope.locator(from).first();
  const target = scope.locator(to).first();
  await target.waitFor({ state: 'attached', timeout: 5000 });
  await source.hover({ timeout: 5000 });
  const start = await centre(source, from);
  await page.mouse.down();
  try {
    await page.mouse.move(start.x + 5, start.y + 5);
    await target.scrollIntoViewIfNeeded({ timeout: 5000 });
    const end = await centre(target, to);
    await page.mouse.move(end.x, end.y, { steps: 2 });
  } finally {
    await page.mouse.up();
  }
}

// Throws when the step fails; a `shot` answers { shot: file }, a `measure` { values } (testing.sheet.measure_of judges
// them). `where.frame`, once a `frame` step chose one, is the
// iframe the element and script steps act in (a Playwright Frame answers as a page does); keys and pictures stay with
// the page.
// How long the first stage of a target is alone. An acting step gives it half of its limit. A `wait` or `keep` waits for
// something to appear, and a later stage (a path in the page) often matches what was there before: it counts only at the
// end of the limit.
const headStartMs = (limit, waiting) => (waiting ? limit - Math.min(250, limit / 4) : limit / 2);

// The stages of one element (a target that is a list): the first that finds exactly one visible element wins. The first
// stage has a head start: a page that is still building up must not be taken by a later stage while the primary element
// is on its way (`headStartMs`).
async function pickStage(scope, stages, limit, waiting) {
  const start = Date.now();
  const headStart = start + headStartMs(limit, waiting);
  let counts;
  for (;;) {
    counts = [];
    for (let i = 0; i < stages.length; i += 1) {
      const t = stages[i];
      const loc = (typeof t === 'string' ? scope.locator(t) : locate(scope, t)).filter({ visible: true });
      const n = await loc.count().catch(() => 0);
      counts.push(n);
      if (n === 1 && (i === 0 || Date.now() >= headStart)) return { loc, stage: i + 1 };
      if (n === 1) break;
    }
    if (Date.now() >= start + limit) {
      throw new Error(`no stage of ${targetText(stages)} finds exactly one element in ${limit} ms (matches: ${counts.join(', ')})`);
    }
    await new Promise((done) => setTimeout(done, 50));
  }
}

// The frame a step names with `frames` (selectors of iframes from the top document, outermost first), for that step only.
async function inFrames(page, selectors, limit) {
  let scope = page;
  for (const selector of selectors) {
    const element = await scope.waitForSelector(selector, { state: 'attached', timeout: limit });
    const frame = await element.contentFrame();
    if (!frame) throw new Error(`${selector} is no iframe`);
    scope = frame;
  }
  return scope;
}

async function runStep(page, step, where) {
  const limit = step.wait !== undefined || step.keep !== undefined ? step.timeout ?? 2000 : 5000;
  const scope = step.frames ? await inFrames(page, step.frames, limit) : where.frame ?? page;
  const at = async (t, limit = 5000, waiting = false) => {
    if (!Array.isArray(t)) return locate(scope, t);
    const picked = await pickStage(scope, t, limit, waiting);
    if (picked.stage > 1) where.fallback = picked.stage;
    return picked.loc;
  };
  if (step.open !== undefined) {
    where.frame = undefined;
    await page.goto(target(step.open, where.root), step.timeout ? { timeout: step.timeout } : {});
  } else if (step.frame !== undefined) {
    if (step.frame === false) {
      where.frame = undefined;
    } else {
      // in the frame the steps act in now: a frame inside a frame is two steps
      const element = await scope.waitForSelector(step.frame, { timeout: 5000 });
      const frame = await element.contentFrame();
      if (!frame) throw new Error(`${step.frame} is no iframe`);
      where.frame = frame;
    }
  } else if (step.press !== undefined) {
    await page.keyboard.press(step.press);
  } else if (step.click !== undefined) {
    await (await at(step.click)).click({ timeout: 5000 });
  } else if (step.tap !== undefined) {
    // a finger on the touch screen of a `touch = true` sheet (Playwright needs `hasTouch`: without `touch = true` the step fails and says the page does not support tap)
    await (await at(step.tap)).tap({ timeout: 5000 });
  } else if (step.hover !== undefined) {
    // the pointer stays over the element: a later `shot` shows its :hover state (JS cannot trigger :hover)
    await (await at(step.hover)).hover({ timeout: 5000 });
  } else if (step.drag !== undefined) {
    // pointer down on `from`, moved onto `to`, released there: HTML5 drag and drop and pointer handlers both see it
    await drag(page, scope, step.drag.from, step.drag.to);
  } else if (step.focus !== undefined) {
    await (await at(step.focus)).focus({ timeout: 5000 });
  } else if (step.fill !== undefined) {
    // the field is cleared, then the text entered (input events fire as for typing)
    await (await at(step.fill)).fill(step.value, { timeout: 5000 });
  } else if (step.blur !== undefined) {
    // the keyboard focus leaves whatever has it; a handler that gives it to another element is a failure of the step
    const holder = await scope.evaluate(() => {
      document.activeElement?.blur();
      const now = document.activeElement;
      return !now || now === document.body || now === document.documentElement ? '' : now.outerHTML.slice(0, 80);
    });
    if (holder) throw new Error(`the focus is on ${holder}`);
  } else if (step.scheme !== undefined) {
    // prefers-color-scheme for the page from now on (light or dark), without reloading it
    await page.emulateMedia({ colorScheme: step.scheme });
  } else if (step.wait !== undefined) {
    if (typeof step.wait === 'object') {
      // a target: until it is there and visible
      await (await at(step.wait, step.timeout ?? 2000, true)).waitFor({ state: 'visible', timeout: step.timeout ?? 2000 });
    } else {
      await waitFor(scope, step.wait, step.timeout ?? 2000);
    }
  } else if (step.expect !== undefined) {
    const value = await scope.evaluate(step.expect);
    if (!value) throw new Error(`got ${JSON.stringify(value)}`);
  } else if (step.keep !== undefined) {
    // what testing.sheet.keep keeps under the step's name: of a target its text as the page shows it, of a field its value
    if (typeof step.keep === 'object') {
      const found = await at(step.keep, step.timeout ?? 2000, true);
      await found.waitFor({ state: 'visible', timeout: step.timeout ?? 2000 });
      return { kept: await found.evaluate((el) => ('value' in el && el.matches('input, textarea, select') ? el.value : el.innerText.trim())) };
    }
    return { kept: await within(scope.evaluate(step.keep), step.timeout ?? 5000, `no value within ${step.timeout ?? 5000}ms`) };
  } else if (step.measure !== undefined) {
    // `runs` readings in the page (an async expression is awaited), the median counts; each reading within `timeout`
    // (default as a `wait`): one that never ends is a red step, not a plan past its limit
    const values = [];
    const limit = step.timeout ?? 2000;
    for (let i = 0; i < (step.runs ?? 1); i += 1) {
      const v = await within(scope.evaluate(step.measure), limit, `${step.name}: no reading within ${limit}ms`);
      if (typeof v !== 'number' || !Number.isFinite(v)) {
        throw new Error(`${step.name}: got ${JSON.stringify(v) ?? 'undefined'}, not a number`);
      }
      values.push(v);
    }
    return { values };
  } else if (step.shot !== undefined) {
    if (!existsSync(where.out_dir)) mkdirSync(where.out_dir, { recursive: true });
    const file = resolve(where.out_dir, `${where.id}.${step.shot}.${where.tag}.png`);
    // `element`: only that element (the grid of an rpc sheet's screen, `testing.sheet.shot`), else the viewport
    if (step.element !== undefined) {
      await scope.locator(step.element).screenshot({ path: file, timeout: step.timeout ?? 5000 });
    } else {
      await page.screenshot({ path: file });
    }
    return { shot: file };
  }
  return {};
}

// A step with its duration, measured here next to the page (not in the process that asked for it): `ms` the step
// itself; a `wait` also `after_ms`, from the start of the last acting step (`after_n`) to the moment its condition held.
// A `measure` whose median broke `min` / `max` answers `broke`: the size ends there, as after any failed step.
async function timedStep(page, step, where, n) {
  const started = performance.now();
  if (ACTING.some((a) => step[a] !== undefined)) where.acted = { at: started, n };
  where.fallback = undefined;
  const out = await runStep(page, step, where);
  if (where.fallback) out.fallback = where.fallback;
  const ended = performance.now();
  out.ms = tenth(ended - started);
  if (step.wait !== undefined && where.acted) {
    out.after_ms = tenth(ended - where.acted.at);
    out.after_n = where.acted.n;
  }
  if (out.values) {
    const m = median(out.values);
    out.broke = (step.max !== undefined && m > step.max) || (step.min !== undefined && m < step.min);
  }
  return out;
}

// `media` of a sheet (camera, microphone, screen): Chromium answers getUserMedia and getDisplayMedia without asking and
// with its own test devices. Both switches always go together: the fake UI alone would share the real screen and open
// the real camera, the fake devices alone would wait for a permission nobody gives.
function mediaArgs(media) {
  if (!media || media.length === 0) return [];
  return ['--use-fake-ui-for-media-stream', '--use-fake-device-for-media-stream'];
}

// `pick_dir` of a sheet: a throwaway copy of the fixture folder that window.showDirectoryPicker answers with (the
// stand-in pick_dir.js reads and writes it through the binding `__testingPickDir`). Every path the page names is
// checked to stay below the copy. Answers the function that removes the copy.
const PICK_DIR_SCRIPT = join(dirname(fileURLToPath(import.meta.url)), 'pick_dir.js');

async function installPickDir(page, fixture) {
  const base = mkdtempSync(join(tmpdir(), 'testing-sheet-pick-'));
  const top = join(base, basename(fixture));
  cpSync(fixture, top, { recursive: true });
  const inside = (rel) => {
    if (typeof rel !== 'string' || /[\\:]/.test(rel) || rel.split('/').some((p) => p === '..' || p === '.')) {
      throw new Error(`pick_dir: the page named a path outside the folder: ${rel}`);
    }
    const full = rel === '' ? top : resolve(top, rel);
    if (full !== top && !full.startsWith(top + sep)) throw new Error(`pick_dir: outside the folder: ${rel}`);
    return full;
  };
  const kindOf = (full) => {
    try {
      return statSync(full).isDirectory() ? 'directory' : 'file';
    } catch {
      return null;
    }
  };
  const ops = {
    stat: ({ path }) => kindOf(inside(path)),
    list: ({ path }) => {
      const full = inside(path);
      if (kindOf(full) !== 'directory') return null;
      return readdirSync(full, { withFileTypes: true })
        .map((e) => ({ name: e.name, kind: e.isDirectory() ? 'directory' : 'file' }))
        .sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
    },
    read: ({ path }) => {
      const full = inside(path);
      if (kindOf(full) !== 'file') return null;
      return { data: readFileSync(full).toString('base64'), mtime: Math.floor(statSync(full).mtimeMs) };
    },
    write: ({ path, data }) => {
      writeFileSync(inside(path), Buffer.from(data, 'base64'));
      return true;
    },
    mkdir: ({ path }) => {
      mkdirSync(inside(path), { recursive: true });
      return true;
    },
    remove: ({ path, recursive }) => {
      const full = inside(path);
      const kind = kindOf(full);
      if (!kind) return 'missing';
      if (kind === 'directory') {
        if (!recursive && readdirSync(full).length > 0) return 'not-empty';
        if (recursive) rmSync(full, { recursive: true, force: true });
        else rmdirSync(full);
      } else {
        rmSync(full);
      }
      return null;
    },
  };
  await page.exposeBinding('__testingPickDir', (_source, op, args) => {
    if (!Object.hasOwn(ops, op)) throw new Error(`pick_dir: unknown operation ${op}`);
    return ops[op](args || {});
  });
  const script = readFileSync(PICK_DIR_SCRIPT, 'utf8').replace('__TESTING_PICK_DIR_NAME__', JSON.stringify(basename(fixture)));
  await page.addInitScript({ content: script });
  return () => {
    try {
      rmSync(base, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
    } catch {
      // left in the temp folder
    }
  };
}

// An unpacked extension needs a persistent context (a profile of its own, thrown away at the end): `launch` cannot
// load one. It answers like a browser (`newPage({ viewport })`, `close()`), so the steps do not know the difference.
// Headless works with the full Chromium (`channel: 'chromium'`, the new headless mode), not with the headless shell.
// On Windows a closing Chromium can hold files of its profile for a moment: removing it is tidying up, never a reason to
// lose the result of the run (a throw here would end the runner after the steps).
function dropProfile(profile) {
  try {
    rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
  } catch {
    // left in the temp folder
  }
}

// The id Chromium gives an unpacked extension with a `key` in its manifest: the first 128 bits of the SHA-256 of the
// public key, each hex digit written as a letter a..p.
function extensionId(extension) {
  const manifest = JSON.parse(readFileSync(join(extension, 'manifest.json'), 'utf8'));
  if (typeof manifest.key !== 'string' || manifest.key === '') {
    throw new Error('native_host needs a "key" in the manifest.json of the extension (a fixed extension id)');
  }
  const hex = createHash('sha256').update(Buffer.from(manifest.key, 'base64')).digest('hex').slice(0, 32);
  return [...hex].map((c) => String.fromCharCode(97 + Number.parseInt(c, 16))).join('');
}

// Where Playwright's Chromium looks for a host of the user on Windows, before Software\Google\Chrome (measured).
const CHROMIUM_HOSTS = 'HKCU\\Software\\Chromium\\NativeMessagingHosts';

// Registers the sheet's native messaging host for this run (testing.sheet.native_host prepared it and removes what is
// left afterwards). Answers the function that takes it away again.
function registerHost(host, extension, profile) {
  if (host.env_error) throw new Error(host.env_error);
  const manifest = JSON.stringify({
    name: host.name,
    description: 'native messaging host of a testing.nvim sheet run',
    path: host.path,
    type: 'stdio',
    allowed_origins: [`chrome-extension://${extensionId(extension)}/`],
  });
  if (process.platform !== 'win32') {
    // Linux and macOS read the hosts of a profile from its folder: nothing outside the run's profile changes
    const dir = join(profile, 'NativeMessagingHosts');
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, `${host.name}.json`), manifest);
    return () => {};
  }
  const file = join(host.dir, `${host.name}.json`);
  writeFileSync(file, manifest);
  const key = `${CHROMIUM_HOSTS}\\${host.name}`;
  // the Lua side checked this before the run; a key that came since is somebody else's
  if (spawnSync('reg', ['query', key]).status === 0) {
    throw new Error(`a native messaging host ${host.name} is registered for Chromium already (${key})`);
  }
  const add = spawnSync('reg', ['add', key, '/ve', '/t', 'REG_SZ', '/d', file, '/f'], { encoding: 'utf8' });
  if (add.status !== 0) {
    throw new Error(`the native messaging host cannot be registered: ${String(add.stderr).trim()}`);
  }
  return () => {
    spawnSync('reg', ['delete', key, '/f']);
  };
}

async function launchWithExtension(chromium, headless, channel, extension, nativeHost, media, executable) {
  if (!existsSync(join(extension, 'manifest.json'))) {
    throw new Error(`the extension ${extension} has no manifest.json`);
  }
  const profile = mkdtempSync(join(tmpdir(), 'testing-sheet-profile-'));
  let context;
  let unregister = () => {};
  if (nativeHost) {
    // what goes wrong with the sheet's host (no key in the extension, a foreign key, an env that cannot be filled in)
    // is the sheet's fault: a red run, never a skip that hides it
    try {
      unregister = registerHost(nativeHost, extension, profile);
    } catch (e) {
      dropProfile(profile);
      e.sheetFailure = true;
      throw e;
    }
  }
  try {
    context = await chromium.launchPersistentContext(profile, {
      headless,
      // the program the sheet names (`chromium`), else Playwright's own. Up to Chrome 131 a bare `--headless` is the old
      // mode, which loads no extension: the new one is asked for by name
      ...(executable ? { executablePath: executable } : { channel: channel || 'chromium' }),
      locale: browserLocale,
      args: [...(executable && headless ? ['--headless=new'] : []), `--disable-extensions-except=${extension}`, `--load-extension=${extension}`, ...mediaArgs(media)],
      // Chromium hands its environment to the host it starts: the sheet's `native_host.env` reaches the host this way
      ...(nativeHost && nativeHost.env ? { env: { ...process.env, ...nativeHost.env } } : {}),
    });
  } catch (e) {
    unregister();
    dropProfile(profile);
    throw new Error(`chromium with the extension cannot be started (${String(e.message).split('\n')[0]})`);
  }
  return {
    // said only of a program the sheet names: the verdict then tells which version it was
    named: executable ? context.browser()?.version() : undefined,
    newPage: async (opts = {}) => {
      const page = await context.newPage();
      if (opts.viewport) await page.setViewportSize(opts.viewport);
      return page;
    },
    // the closing is bounded here, so that the host's key and the profile go even when Chrome is slow to shut down
    boundsItself: true,
    close: async () => {
      await Promise.race([context.close().catch(() => {}), new Promise((done) => setTimeout(done, CLOSE_MS))]);
      unregister();
      dropProfile(profile);
    },
  };
}

// `touch = true` of a sheet: a phone-like touch screen. Chromium then answers `(pointer: coarse)` and `(hover: none)`,
// has `ontouchstart` and sends touch events for `tap`; without it nothing changes (mouse, `pointer: fine`).
function touchOptions(touch) {
  return touch === true ? { hasTouch: true, isMobile: true } : {};
}

// Answers with the browser, or throws an Error whose message is the reason for the skip.
async function launch(playwrightDir, headless, channel, extension, nativeHost, media, executable) {
  let chromium;
  try {
    ({ chromium } = createRequire(resolve(playwrightDir, 'package.json'))('playwright-core'));
  } catch {
    throw new Error('playwright-core cannot be loaded');
  }
  if (extension) return launchWithExtension(chromium, headless, channel, extension, nativeHost, media, executable);
  const args = mediaArgs(media);
  // the project asked for this browser (sheets.browser of .testing.lua): nothing else proves what it wants proved
  if (channel) {
    try {
      return await chromium.launch({ headless, channel, args });
    } catch (e) {
      throw new Error(`${channel} cannot be started (${String(e.message).split('\n')[0]})`);
    }
  }
  try {
    return await chromium.launch({ headless, args });
  } catch (e) {
    // a visible window is for looking, any Chromium will do: Playwright's own full build is a separate install from the
    // headless shell the suite uses, and it can be missing or broken while that one works
    if (!headless) {
      for (const channel of ['chrome', 'msedge']) {
        try {
          return await chromium.launch({ headless, channel, args });
        } catch {
          // the next one; the message below names the first failure
        }
      }
    }
    throw new Error(`chromium cannot be started (${String(e.message).split('\n')[0]}); npx playwright install chromium`);
  }
}

// How long a browser may take to close once the answer is out. Chrome as installed on Windows can take half a minute
// and more to shut down, an empty one too; that time counted against the plan's limit (exit 124 with every step done).
// Past it the process leaves, and Playwright ends the browser it started on the way out.
const CLOSE_MS = 5000;
// A browser that bounds its own closing (an extension's profile, with its clean-up after it) is waited for.
const closeWithin = (browser, ms = CLOSE_MS) =>
  browser.boundsItself
    ? browser.close().catch(() => {})
    : Promise.race([browser.close().catch(() => {}), new Promise((done) => setTimeout(done, ms))]);
// a pipe's write is asynchronous on Windows: the answer has to be out before the exit
const leaveWith = (code) => process.stdout.write('', () => process.exit(code));

async function wholePlan(planPath) {
  const plan = JSON.parse(readFileSync(planPath, 'utf8'));
  setLocale(plan.locale);
  let browser;
  try {
    browser = await launch(
      plan.playwright_dir,
      true,
      plan.channel,
      plan.extension,
      plan.native_host,
      plan.media,
      plan.chromium,
    );
  } catch (e) {
    if (e.sheetFailure) {
      console.log(JSON.stringify({ failures: [String(e.message).split('\n')[0]], shots: [] }));
      return;
    }
    console.log(`SKIP: ${e.message}`);
    process.exit(SKIP);
  }
  const failures = [];
  const shots = [];
  // per step that ran: { size, n, ms, after_ms?, after_n?, values? }; a failed step has none
  const steps = [];
  for (const size of plan.sizes) {
    const tag = `${size.cols}x${size.rows}`;
    const page = await browser.newPage({ viewport: { width: size.cols, height: size.rows }, locale: browserLocale, ...touchOptions(plan.touch) });
    // a fresh copy of the folder per size: what one size wrote is not the start of the next
    const dropPick = plan.pick_dir ? await installPickDir(page, plan.pick_dir) : () => {};
    const where = { root: plan.root, out_dir: plan.out_dir, id: plan.id, tag };
    let n = 0;
    for (const step of plan.steps) {
      n += 1;
      let out;
      try {
        out = await timedStep(page, step, where, n);
      } catch (e) {
        failures.push(`${tag} step ${n}, ${describe(step)}: ${String(e.message).split('\n')[0]}`);
        break;
      }
      const { shot, broke, ...timing } = out;
      if (shot) shots.push(`screenshot ${shot}`);
      steps.push({ size: tag, n, ...timing });
      // the failure line of a broken bound is written by testing.sheet.browser (testing.sheet.measure_of)
      if (broke) break;
    }
    await page.close();
    dropPick();
  }
  // the answer first: what the steps found does not wait for the browser to go
  console.log(JSON.stringify({ failures, shots, steps, browser: browser.named }));
  await closeWithin(browser);
  leaveWith(0);
}

// The hosts a page of a live sheet may reach (testing.sheet.live): the named ones and this machine. Any other request is
// aborted and its host noted in `blocked`; data:, blob:, file: and extension pages are not network.
const LOOPBACK = ['localhost', '127.0.0.1', '[::1]', '::1'];
async function limitHosts(page, hosts, blocked) {
  const allowed = new Set([...LOOPBACK, ...hosts.map((h) => String(h).toLowerCase())]);
  const judge = (url) => {
    let u;
    try {
      u = new URL(url);
    } catch {
      return true;
    }
    if (!['http:', 'https:', 'ws:', 'wss:'].includes(u.protocol)) return true;
    if (allowed.has(u.hostname.toLowerCase())) return true;
    blocked.push(u.hostname);
    return false;
  };
  // the whole context: a page the page opens (window.open, target=_blank) is held to the same hosts
  await page.context().route('**/*', (route) =>
    judge(route.request().url()) ? route.continue() : route.abort('blockedbyclient'),
  );
  if (typeof page.context().routeWebSocket === 'function') {
    await page.context().routeWebSocket(/.*/, (ws) => {
      if (judge(ws.url())) ws.connectToServer();
      else ws.close({ code: 1008, reason: 'not a host of the live sheet' });
    });
  }
}

function driver() {
  let browser;
  // Chrome on an Android phone (`device = "android"`, android.mjs): taken instead of a browser of this machine
  let phone;
  // the hosts a live page reached that the sheet does not name, and how many of them a step has reported
  let blocked = [];
  let reported = 0;
  // the hosts the last step reached that the sheet does not name, as the reason of its failure; undefined when none
  const blockedReason = () => {
    if (blocked.length <= reported) return undefined;
    const hosts = [...new Set(blocked.slice(reported))];
    reported = blocked.length;
    return `the page reached ${hosts.join(', ')}, which the live sheet does not name (blocked)`;
  };
  let page;
  let where;
  let dropPick = () => {};
  let stopping = false;
  const answer = (o) => process.stdout.write(`${JSON.stringify({ schema: DRIVER_SCHEMA, ...o })}\n`);
  const closePage = async () => {
    if (page) await page.close().catch(() => {});
    page = undefined;
    dropPick();
    dropPick = () => {};
  };
  // A browser that does not close in time must not keep this process: whoever started it kills it then.
  const shutdown = async () => {
    stopping = true;
    await closePage();
    const closing = browser;
    browser = undefined;
    if (closing) {
      await Promise.race([closing.close().catch(() => {}), new Promise((done) => setTimeout(done, 4000))]);
    }
    // the phone: the connection, the filter and the adb rules the run added go; Chrome and the person's tabs stay
    const leaving = phone;
    phone = undefined;
    if (leaving) {
      await Promise.race([leaving.close().catch(() => {}), new Promise((done) => setTimeout(done, 10000))]);
    }
  };
  // a pipe's write is asynchronous on Windows: the last answer has to be out before the exit
  const leave = () => process.stdout.write('', () => process.exit(0));

  const handle = async (line) => {
    if (line.trim() === '' || stopping) return;
    let cmd;
    try {
      cmd = JSON.parse(line);
    } catch (e) {
      answer({ ok: false, error: `not JSON: ${e.message}` });
      return;
    }
    if (cmd.cmd === 'open' && cmd.options.device === 'android') {
      await closePage();
      if (!phone) {
        let chromium;
        try {
          ({ chromium } = createRequire(resolve(cmd.options.playwright_dir, 'package.json'))('playwright-core'));
        } catch {
          answer({ ok: false, skip: 'playwright-core cannot be loaded' });
          return;
        }
        const found = findDevice();
        if (found.skip) {
          answer({ ok: false, skip: found.skip });
          return;
        }
        try {
          phone = await connectPhone(chromium, cmd.options.playwright_dir, found.serial, cmd.options.reverse_ports ?? []);
        } catch (e) {
          // a phone in use is its state, not the sheet's fault
          const why = String(e.message).split('\n')[0];
          answer(e.skip ? { ok: false, skip: why } : { ok: false, error: why });
          return;
        }
      }
      // the phone's own screen: the sizes of the sheet name the run, they do not size the page
      page = await phone.context.newPage();
      if (Array.isArray(cmd.options.live_hosts)) {
        blocked = [];
        reported = 0;
        await limitHosts(page, cmd.options.live_hosts, blocked);
      }
      const { cols, rows } = cmd.size;
      where = { root: cmd.sheet.root, out_dir: cmd.sheet.out_dir, id: cmd.sheet.id, tag: `${cols}x${rows}` };
      answer({ ok: true });
    } else if (cmd.cmd === 'open') {
      await closePage();
      if (!browser) {
        setLocale(cmd.options.locale);
        try {
          browser = await launch(
            cmd.options.playwright_dir,
            !cmd.options.headed,
            cmd.options.channel,
            cmd.options.extension,
            cmd.options.native_host,
            cmd.options.media,
            cmd.options.chromium,
          );
        } catch (e) {
          answer(e.sheetFailure ? { ok: false, error: e.message } : { ok: false, skip: e.message });
          return;
        }
        // stdin ended while the browser was starting
        if (stopping) {
          await shutdown();
          return;
        }
      }
      const { cols, rows } = cmd.size;
      page = await browser.newPage({ viewport: { width: cols, height: rows }, locale: browserLocale, ...touchOptions(cmd.options.touch) });
      if (cmd.options.pick_dir) dropPick = await installPickDir(page, cmd.options.pick_dir);
      if (Array.isArray(cmd.options.live_hosts)) {
        blocked = [];
        reported = 0;
        await limitHosts(page, cmd.options.live_hosts, blocked);
      }
      where = { root: cmd.sheet.root, out_dir: cmd.sheet.out_dir, id: cmd.sheet.id, tag: `${cols}x${rows}` };
      answer({ ok: true, browser: browser.named });
    } else if (cmd.cmd === 'step') {
      if (!page) {
        answer({ ok: false, error: 'step before open' });
        return;
      }
      try {
        // a broken bound is judged by testing.sheet.measure_of on the other side, from `values`
        const { broke, ...out } = await timedStep(page, cmd.step, where, cmd.n);
        const why = blockedReason();
        answer(why ? { ok: false, reason: why } : { ok: true, ...out });
      } catch (e) {
        // a step that failed on a blocked request (an `open` of such a host) says why
        answer({ ok: false, reason: blockedReason() ?? String(e.message).split('\n')[0] });
      }
    } else if (cmd.cmd === 'close') {
      await shutdown();
      answer({ ok: true });
      leave();
    } else {
      answer({ ok: false, error: `unknown command ${cmd.cmd}` });
    }
  };

  // Commands in order, each finished before the next. The end of stdin does not wait for its turn: it is how a run is
  // aborted (or its owner died), also in the middle of a step, and a browser must not outlive it.
  const lines = createInterface({ input: process.stdin });
  let queue = Promise.resolve();
  lines.on('line', (line) => {
    queue = queue.then(() => handle(line)).catch((e) => answer({ ok: false, error: String(e.message).split('\n')[0] }));
  });
  lines.on('close', () => {
    shutdown().finally(leave);
  });
}

// `--scan <plan.json>` (testing sheets scan, testing-scan/1): the accessibility tree of one page as data, each element
// with the target a step takes. Playwright's aria snapshot names roles and accessible names as getByRole finds them;
// its `ai` mode gives each element a reference (`aria-ref=e5`), through which the test id is read and a target is
// checked against the element itself. Elements without a role of their own (generic, none) are kept only when they
// carry a test id; the others hang on their nearest kept ancestor.
const NO_ROLE = new Set(['generic', 'none', 'presentation']);

async function countOf(page, t) {
  const loc = typeof t === 'string' ? page.locator(t) : t.role !== undefined
    ? page.getByRole(t.role, t.name !== undefined ? { name: t.name, exact: true } : {})
    : page.getByText(t.text, { exact: true });
  const n = await loc.count().catch(() => 0);
  return { loc, n };
}

// The way into the frame of an element: a selector per iframe, outermost first, as `frame` steps take them one after the
// other (each finds its iframe alone in the frame before it). [] for the page itself, null when an iframe on the way
// has no selector of its own.
async function framesTo(frame, known) {
  const parent = frame.parentFrame();
  if (!parent) return [];
  if (known.has(frame)) return known.get(frame);
  let way = null;
  const outer = await framesTo(parent, known);
  const element = await frame.frameElement().catch(() => null);
  if (outer && element) {
    const testid = await element.getAttribute('data-testid').catch(() => null);
    const tries = testid ? [`[data-testid=${JSON.stringify(testid)}]`] : [];
    tries.push(...(await element.evaluate(cssPaths).catch(() => [])));
    for (const selector of tries) {
      const loc = parent.locator(selector);
      if ((await loc.count().catch(() => 0)) !== 1) continue;
      const found = await loc.elementHandle({ timeout: 2000 }).catch(() => null);
      const same = found ? await element.evaluate((el, other) => el === other, found).catch(() => false) : false;
      if (same) {
        way = [...outer, selector];
        break;
      }
    }
  }
  known.set(frame, way);
  return way;
}

// `scope` is the frame of the element: a target holds there, which is where the steps act after the `frame` steps.
async function scanElement(scope, own, e) {
  const tries = [];
  if (!NO_ROLE.has(e.role)) tries.push(e.name ? { role: e.role, name: e.name } : { role: e.role });
  if (e.testid) tries.push(`[data-testid=${JSON.stringify(e.testid)}]`);
  if (e.text) tries.push({ text: e.text });
  let best;
  // every target that finds exactly this element, in the order of the stages a module keeps
  const stages = [];
  const holds = async (t) => {
    const { loc, n } = await countOf(scope, t);
    if (n !== 1) return { n, same: false };
    // exactly one match: is it this element? (a text can match its parent's text too)
    const handle = await loc.elementHandle({ timeout: 2000 }).catch(() => null);
    const same = handle ? await own.evaluate((el, other) => el === other, handle).catch(() => false) : false;
    return { n, same };
  };
  for (const t of tries) {
    const { n, same } = await holds(t);
    if (same) stages.push(t);
    else if (!best) best = { target: t, unique: false, matches: n };
  }
  // the place in the page, checked the same way (an element inside a frame is not reached by a path of the page)
  let path;
  for (const candidate of await own.evaluate(cssPaths).catch(() => [])) {
    if ((await holds(candidate)).same) {
      path = candidate;
      break;
    }
  }
  if (path) stages.push(path);
  if (stages.length === 0) return best || { target: null, unique: false, matches: 0 };
  return { target: stages[0], unique: true, matches: 1, stages, ...(stages[0] === path ? { fragile: true } : {}) };
}

async function scan(planPath) {
  const plan = JSON.parse(readFileSync(planPath, 'utf8'));
  setLocale(plan.locale);
  let browser;
  try {
    browser = await launch(plan.playwright_dir, true, plan.channel, plan.extension, plan.native_host);
  } catch (e) {
    if (e.sheetFailure) {
      console.log(JSON.stringify({ error: String(e.message).split('\n')[0] }));
      return;
    }
    console.log(`SKIP: ${e.message}`);
    process.exit(SKIP);
  }
  try {
    const page = await browser.newPage({ viewport: { width: plan.size.cols, height: plan.size.rows }, locale: browserLocale });
    await page.goto(target(plan.open, plan.root), { timeout: plan.open_ms || 30000 });
    if (plan.wait_ms) await page.waitForTimeout(plan.wait_ms);
    const tree = await page.ariaSnapshotJSON({ mode: 'ai' });
    const flat = [];
    const walk = (node, parent) => {
      if (node === null || typeof node !== 'object') return;
      const e = { ref: node.ref, role: node.role, name: node.name, text: typeof node.text === 'string' ? node.text : undefined, parent };
      flat.push(e);
      for (const child of node.children || []) walk(child, e);
    };
    for (const node of Array.isArray(tree) ? tree : [tree]) walk(node, null);
    const problems = [];
    const max = plan.max_elements || 500;
    const elements = [];
    const idOf = new Map();
    const ways = new Map();
    for (const e of flat) {
      if (!e.ref) continue;
      e.testid = await page.locator(`aria-ref=${e.ref}`).getAttribute('data-testid', { timeout: 2000 }).catch(() => null);
      if (NO_ROLE.has(e.role) && !e.testid) continue;
      if (elements.length >= max) {
        problems.push(`more than ${max} elements: the rest is left out`);
        break;
      }
      let up = e.parent;
      while (up && !idOf.has(up)) up = up.parent;
      const id = elements.length + 1;
      idOf.set(e, id);
      const parent = up ? idOf.get(up) : null;
      const depth = parent ? elements[parent - 1].depth + 1 : 0;
      const own = page.locator(`aria-ref=${e.ref}`);
      const handle = await own.elementHandle({ timeout: 2000 }).catch(() => null);
      const frame = handle ? await handle.ownerFrame().catch(() => null) : null;
      const frames = frame ? await framesTo(frame, ways) : [];
      // a frame without a way: the target is counted in the page, where it finds nothing of that frame
      const found = await scanElement(frames ? (frame ?? page) : page, own, e);
      if (frames && frames.length > 0) found.frames = frames;
      elements.push({
        id,
        parent,
        depth,
        role: e.role,
        name: e.name || null,
        text: e.text || null,
        testid: e.testid || null,
        ...found,
      });
    }
    console.log(JSON.stringify({ url: page.url(), title: await page.title(), locale: browserLocale, elements, problems }));
  } catch (e) {
    console.log(JSON.stringify({ error: String(e.message).split('\n')[0] }));
  } finally {
    await closeWithin(browser);
  }
  leaveWith(0);
}

if (process.argv[2] === '--driver') {
  driver();
} else if (process.argv[2] === '--scan') {
  await scan(process.argv[3]);
} else {
  await wholePlan(process.argv[2]);
}
