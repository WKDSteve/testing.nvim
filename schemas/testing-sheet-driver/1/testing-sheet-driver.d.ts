/** What testing.nvim sends an engine's driver process: one JSON line each on stdin. The end of stdin means close. */
export type TestingSheetDriverCommand =
  | {
      cmd: "open";
      sheet: { id: string; root: string; out_dir: string };
      size: { rows: number; cols: number };
      /** `headed`, and what the engine's driver needs to find (`playwright_dir`, `channel`). */
      options: { headed?: boolean; [key: string]: unknown };
    }
  | { cmd: "step"; n: number; step: Record<string, unknown> }
  | { cmd: "close" }
  /** After `open`: the tree of the target for `testing sheets scan` (desktop, webview); at most `max` elements. */
  | { cmd: "scan"; max?: number };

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
  /** `scan`: as in testing-scan/1 (`elements` without `suggested`); `url` only for a page. */
  title?: string;
  url?: string;
  elements?: Record<string, unknown>[];
  problems?: string[];
}
