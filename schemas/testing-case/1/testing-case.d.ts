/**
 * testing-case/1: a test case of the editor (`TESTS/cases/<id>.case.json`), a module of named targets
 * (`<id>.module.json`) or a run list (`<id>.list.json`), told apart by `kind`. Written in the canonical form of
 * `testing.case` (docs/SHEETS.md, "Test cases"). A reader keeps fields it does not know and refuses a higher schema.
 */
export type TestingCaseFile = TestingCase | TestingCaseModule | TestingCaseList;

/** A target of a module in place of the target itself: `targets[target]` of `<module>.module.json` next to the case. */
export interface TestingCaseUse {
  module: string;
  target: string;
}

/**
 * A step of `testing-sheet-steps/1`: its action field first, then the fields the action takes, `note` last. Where a
 * field takes a target, a `TestingCaseUse` may stand for it.
 */
export interface TestingCaseStep {
  note?: string;
  [field: string]: unknown;
}

export interface TestingCase {
  schema: "testing-case/1";
  kind: "case";
  id: string;
  title: string;
  task?: string;
  feature?: string;
  engine: "rpc" | "pty" | "browser" | "desktop" | "webview" | "manual";
  app?: string;
  /** A window that is open already, in place of an app (desktop): a part of its title, its program, or both. */
  attach?: { title?: string; program?: string };
  minit?: string;
  config?: "user";
  sizes?: { rows: number; cols: number }[];
  args?: string[];
  prompts?: "cancel" | "real";
  ui?: "after-start" | "before-enter";
  /** Stand-ins for programs (rpc and pty): names, or names with what each prints and ends with. */
  fakes?: string[] | Record<string, { stdout?: string; stderr?: string; exit_code?: number; sleep_ms?: number }>;
  extension?: string;
  native_host?: Record<string, unknown>;
  media?: ("camera" | "microphone" | "screen")[];
  /** The page runs on a phone-like touch screen (hasTouch, isMobile); a `tap` step needs it. Browser only. */
  touch?: boolean;
  pick_dir?: string;
  /** Chrome on a real Android phone over adb instead of a browser of this machine. */
  device?: "android";
  /** Its clipboard steps write and read the clipboard of this machine; without it they are a reported skip. */
  clipboard?: "real";
  requires?: { lua: string; reason: string }[];
  files?: Record<string, string | string[] | true>;
  setup?: { module: string; opts?: Record<string, unknown> };
  live?: Record<string, unknown>;
  perf?: "cli";
  /** The default limits of the steps in ms (`wait`, `lua`, `settle`, `expect`), as `limits` of a sheet; rpc only. */
  limits?: { wait?: number; lua?: number; settle?: number; expect?: number };
  /** The terminal UI runs in a tmux of its own, with `allow-passthrough` on or off (default off); pty only. */
  tmux?: { allow_passthrough?: boolean };
  steps: TestingCaseStep[];
  judge?: string[];
  manual?: string[];
  notes?: string;
  [field: string]: unknown;
}

export interface TestingCaseModule {
  schema: "testing-case/1";
  kind: "module";
  id: string;
  title?: string;
  engine: "rpc" | "browser" | "desktop" | "webview";
  /** Name to target: a selector or an accessible name, or `{ role, name }` / `{ text }` / `{ require, fn }` (rpc). */
  targets: Record<string, string | Record<string, unknown>>;
  [field: string]: unknown;
}

export interface TestingCaseList {
  schema: "testing-case/1";
  kind: "list";
  id: string;
  title: string;
  /** The ids of the cases, in the order they run (`<id>.case.json` next to the list). */
  cases: string[];
  [field: string]: unknown;
}
