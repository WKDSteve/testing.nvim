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
  wake: boolean;
  load?: { cpu_percent?: number; mem_free_mb?: number };
  current?: { what: string; repo?: string; sha?: string; since?: string };
  last?: { repo?: string; sha?: string; verdict?: string; at?: string; duration_s?: number }[];
  stats?: { runs_7d: number; busy_s_7d: number; green_7d: number };
}

export interface TestingMachines {
  schema: 'testing-machines/1';
  generated: string;
  machines: Machine[];
}
