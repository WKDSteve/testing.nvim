// testing-machine-runs/1: what `testing machines runs --json` prints
// (schemas/testing-machine-runs/1/testing-machine-runs.schema.json, docs/CI.md, Machines).

export interface MachineRun {
  started: string;
  /** When it ended. */
  at: string;
  /** Where it ran. */
  machine: string;
  /** Where its command was given; missing: on the same machine. */
  started_from?: string;
  kind: string;
  repo: string;
  sha?: string;
  profile?: string;
  verdict: string;
  duration_s: number;
}

export interface TestingMachineRuns {
  schema: 'testing-machine-runs/1';
  generated: string;
  tz: string;
  runs: MachineRun[];
  /** The `--cursor` of the next page; missing on the last one. */
  next?: string;
}
