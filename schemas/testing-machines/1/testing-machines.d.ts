// testing-machines/1: what `testing machines --json` prints (schemas/testing-machines/1/testing-machines.schema.json,
// docs/CI.md, Machines). Never an address, an account or a MAC address.

export type MachineState = 'online' | 'asleep' | 'offline' | 'unknown';

export interface Machine {
  id: string;
  label: string;
  kind: 'local' | 'wsl' | 'ssh';
  state: MachineState;
  checked?: string;
  capabilities: string[];
  slots: number;
  /** Taken and free places. Missing: not known, never 0. */
  busy?: number;
  free?: number;
  /** Runs that wait for a place: only of the machine that answers and its WSL2. */
  waiting?: number;
  wake: boolean;
  load?: { cpu_percent?: number; mem_free_mb?: number };
  current?: { what: string; repo?: string; sha?: string; since?: string };
  last?: { repo?: string; sha?: string; verdict?: string; at?: string; duration_s?: number }[];
  stats?: { runs_7d: number; busy_s_7d: number; green_7d: number };
  /** Only with `--history`. */
  history?: MachineHistory;
}

export interface MachineCounts {
  /** Whole runs and checked commits. */
  runs: number;
  /** Runs of a selection. */
  partial_runs: number;
  busy_s: number;
  /** Of `runs` only. */
  verdicts: { green: number; red: number; other: number };
  /** Missing: none. */
  landings?: number;
  /** Test sheets, one by one; missing: none. */
  sheets?: number;
}

/** What ran ON the machine in the asked days. */
export interface MachineHistory {
  /** The oldest known day; missing: nothing is known. */
  since?: string;
  totals: MachineCounts;
  days: (MachineCounts & { day: string })[];
  repos: (MachineCounts & { repo: string; last: string })[];
  started_from: { machine: string; runs: number }[];
  sources: { what: 'here' | 'machine'; state: 'read' | 'kept' | 'never' | 'failed'; at?: string }[];
  /** `unrecorded-scripts`, `other-accounts`, `inside-wsl`, `older-runs`; ignore an unknown one. */
  gaps: string[];
}

export interface TestingMachines {
  schema: 'testing-machines/1';
  generated: string;
  machines: Machine[];
  /** With `--history`: what this machine is ahead of UTC (`+01:00`); days are its days. */
  tz?: string;
  former?: { id: string; label: string; history: MachineHistory }[];
  unknown?: MachineHistory;
}
