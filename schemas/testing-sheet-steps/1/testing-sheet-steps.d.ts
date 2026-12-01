/**
 * `testing call steps` (document testing-sheet-steps/1): the steps of a sheet per engine with their fields, types and
 * bounds, from the catalog that loading a sheet is checked against. A reader ignores unknown fields.
 */
export interface TestingSheetSteps {
  schema: "testing-sheet-steps/1";
  /** The engines that run steps (a manual sheet has none). */
  engines: string[];
  /** Every field type a step uses: the Lua type(s) of its value (`|` between alternatives) and what it means. */
  types: Record<string, { lua: string; summary: string }>;
  /** Every action, in the order an error of a sheet names them. */
  steps: Step[];
  /** The check words of the child editor of an rpc sheet; `setup = { module = "testing.sheet.words" }` makes them globals. */
  words: Word[];
}

export interface Word {
  name: string;
  /** `type`: `string`, `integer` or `any`. */
  args: { name: string; type: string; optional: boolean }[];
  /** `boolean`, `string`, `integer`, or `true` (an error when it does not hold). */
  returns: string;
  summary: string;
}

export interface Step {
  /** The field that names the step's action; a step has exactly one. */
  action: string;
  /** The engines this step runs in. */
  engines: string[];
  summary: string;
  /** The action's own field first, then the others it takes; the last is `note`, which every step takes. */
  fields: Field[];
}

export interface Field {
  name: string;
  /** A key of `types`. */
  type: string;
  required: boolean;
  /** The least value (`ms`, `integer`). */
  min?: number;
  /** The most value (`ms`, `integer`). */
  max?: number;
  /** The values of an `enum`. */
  values?: string[];
  /** Another type in these engines (a `wait` is `lua` in rpc, `js` in a page, `want` on the desktop). */
  by_engine?: Record<string, string>;
  summary: string;
}
