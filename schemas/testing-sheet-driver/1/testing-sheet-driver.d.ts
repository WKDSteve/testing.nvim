/** What testing.nvim sends an engine's driver process: one JSON line each on stdin. The end of stdin means close. */
export type TestingSheetDriverCommand =
  | {
      cmd: "open";
      sheet: { id: string; root: string; out_dir: string };
      size: { rows: number; cols: number };
      /** `headed`, and what the engine's driver needs to find (`playwright_dir`, `channel`). */
      options: { headed?: boolean; [key: string]: unknown };
    }
  /** The step as the sheet has it, e.g. `{ click: "Mute" }`, `{ press: "Shift+ArrowLeft" }` (sheet-driver from level 2 on), `{ tray: "hub", item: "Quit" }`, `{ notice: "hub" }` (from level 4 on). */
  | { cmd: "step"; n: number; step: Record<string, unknown> }
  | { cmd: "close" }
  /** After `open`: the tree of the target for `testing sheets scan` (desktop, webview); at most `max` elements. */
  | { cmd: "scan"; max?: number; /** Desktop: the person points at an element for that long at most. */ pick_ms?: number }
  /** Desktop, without `open`: the windows of the running programs. */
  | { cmd: "windows" }
  /** Desktop, in place of `open`: one of them as it is, for a `scan`. */
  | { cmd: "attach"; id: string; pid: number }
  /** Before `open`, optional: what the driver can (`level`); a driver from before the command answers `ok: false`. */
  | { cmd: "version" };

/** One JSON line on stdout per command. A reader ignores unknown fields. */
export interface TestingSheetDriverAnswer {
  schema: "testing-sheet-driver/1";
  ok: boolean;
  /** Why a step failed. */
  reason?: string;
  /** `open`: a prerequisite is missing, the sheet is a reported skip. */
  skip?: string;
  /** The command itself could not be done. */
  error?: string;
  /** `step`: the file a `shot` wrote. */
  shot?: string;
  /** `step`: how long the step took, measured by the driver next to its target. */
  ms?: number;
  /** `step` of a `wait`: from the start of the last acting step (`after_n`) to the moment the condition held. */
  after_ms?: number;
  after_n?: number;
  /** `step` of a `measure`: its readings; testing.nvim takes the median and judges `min` / `max`. */
  values?: number[];
  /** `step` of a `keep`: the value it read; testing.nvim keeps a text or a number and refuses anything else. */
  kept?: unknown;
  /** Which stage of a target found the element (2 and on); absent for the first. */
  fallback?: number;
  /** `scan`: as in testing-scan/1 (`elements` without `suggested`); `url` only for a page. */
  title?: string;
  url?: string;
  elements?: Record<string, unknown>[];
  problems?: string[];
  /** `windows`: the front one first; `id` is the handle, decimal. */
  windows?: { id: string; pid: number; title: string; program: string; minimized: boolean }[];
  /** `attach`: the size of the window. */
  size?: { cols: number; rows: number };
  /** `scan` with `pick_ms`: the id of the element pointed at, or null, and how pointing ended. */
  picked?: number | null;
  pick_end?: "taken" | "left" | "timeout";
  /** `version`: what the driver can, as one number it raises with every change a sheet can see (sheet-driver: 2 knows `press`, 3 `tray` and `notice`). */
  level?: number;
  driver?: string;
  version?: string;
}
