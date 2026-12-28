/**
 * testing-usage/1 (`testing call usage`): how often each function of a Lua repository ran, per machine, and which specs
 * name it. A local document with personal numbers and names of machines, never part of an export folder. A reader
 * ignores unknown fields and refuses a higher schema.
 */
export type TestingUsage = UsageAvailable | UsageUnavailable;

interface UsageHead {
  schema: "testing-usage/1";
  plugin: "testing.nvim";
  root: string;
  /** The name runtime-analysis.nvim counts the repository under. */
  namespace: string;
  /** Telemetry files of this namespace that were not used. */
  skipped: { file: string; reason: string }[];
}

export interface UsageUnavailable extends UsageHead {
  available: false;
  reason: string;
}

export interface UsageAvailable extends UsageHead {
  available: true;
  /** Which functions are listed; `totals` always counts all of them. */
  only: "all" | "unnamed" | "unnamed-strict";
  spec_files: number;
  totals: { functions: number; called: number; unnamed: number; unnamed_strict: number };
  /** This machine first, then the others by name. */
  machines: UsageMachine[];
  /** Sorted by calls per session on the busiest machine, the most first. */
  functions: UsageFunction[];
}

export interface UsageMachine {
  host: string;
  source: "store" | "export";
  /** `YYYY-MM-DD`: the day the counting began. */
  from: string;
  /** `YYYY-MM-DD`: the last day with a recorded call. */
  to: string;
  sessions: number;
  /** Unix time of the export; absent for the store. */
  exported_at?: number;
  /** Telemetry keys docmap.nvim found the function of. */
  placed: number;
  /** The keys it did not. */
  unplaced: {
    calls: number;
    keys: {
      key: string;
      calls: number;
      reason: "no-module" | "module-not-in-map" | "function-not-in-map" | "ambiguous";
    }[];
  };
}

export interface UsageFunction {
  /** `<module>#<name>`, as in testing-targets/1. */
  id: string;
  file: string;
  line: number;
  module: string;
  name: string;
  /** Its name is in no Lua file of the spec folders. Not the same as untested. */
  no_spec_names: boolean;
  /** No spec requires its module and names it (the strict reading). */
  no_spec_loads_and_names: boolean;
  /** The Lua files of the spec folders that name it. */
  specs: {
    file: string;
    /** A spec that requires the module of the function. */
    loads: boolean;
    flaky: boolean;
    last?: { status: "pass" | "fail" | "skip"; ts?: number; stale: boolean };
  }[];
  /** One entry per machine that measured it. Never summed: the periods differ. */
  machines: {
    host: string;
    /** 0: not called from `from` to `to`, nothing more. */
    calls: number;
    per_session: number;
    /** null: no call was timed. */
    mean_ms: number | null;
    max_ms: number | null;
    from: string;
    to: string;
    sessions: number;
  }[];
}
