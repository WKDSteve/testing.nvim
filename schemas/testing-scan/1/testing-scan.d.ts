// testing-scan/1: what `testing sheets scan` writes (schemas/testing-scan/1/testing-scan.schema.json, docs/SHEETS.md).

/**
 * A target a step takes: a CSS selector, `{ role, name }` (exact accessible name) or `{ text }` (exact); with the engine
 * `desktop` a string is the whole accessible name a desktop step takes (`click = "Save"`), not a selector.
 */
export type ScanTarget = string | { role: string; name?: string } | { text: string };

export interface ScanElement {
  /** 1, 2, ... in document order. */
  id: number;
  /** The id of the nearest kept ancestor; null at the top. */
  parent: number | null;
  depth: number;
  role: string;
  name: string | null;
  /** The element's own text when it has no name. */
  text: string | null;
  /** `data-testid` (browser, webview) or AutomationId (desktop). */
  testid: string | null;
  /** The first target that finds exactly this element (the last resort a CSS path, `fragile`); else the first there is (`unique` false); null: none. */
  target: ScanTarget | null;
  unique: boolean;
  matches: number;
  /** true: `target` is a CSS path to the element's place in the page. Absent otherwise. */
  fragile?: boolean;
  /** With `unique`: every target that finds exactly this element, `target` first; a module keeps them as stages. */
  stages?: ScanTarget[];
  /** Inside iframes (engines `browser` and `webview`): the selectors of the `frame` steps that lead there; `target` holds in that frame. */
  frames?: string[];
  /** A name for the target in a module, unique within the document. */
  suggested: string;
}

export interface TestingScan {
  schema: 'testing-scan/1';
  engine: 'browser' | 'webview' | 'desktop';
  app: string | null;
  url: string;
  title: string | null;
  /** The language of the browser (`sheets.browser.locale`, default `en-US`); null for `webview` and `desktop`. */
  locale?: string | null;
  size: { cols: number; rows: number };
  /** UTC, `YYYY-MM-DDTHH:MM:SSZ`. */
  scanned_at: string;
  elements: ScanElement[];
  problems: string[];
  /** Only with `--pick-ms`: the id of the element the person pointed at; null when they took none. */
  picked?: number | null;
  /** Only with `--pick-ms`: how pointing ended (a click, a right click, the time). */
  pick_end?: 'taken' | 'left' | 'timeout';
}
