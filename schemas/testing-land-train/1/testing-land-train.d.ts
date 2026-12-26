// testing-land-train/1: what `testing ci train status --json` prints
// (schemas/testing-land-train/1/testing-land-train.schema.json, docs/CI.md, A list of commits that wait to land).

export interface LandTrainApproval {
  by: string;
  at: string;
  /** Given by the session this machine names as its orchestrator. */
  orchestrator: boolean;
}

export interface LandTrainEntry {
  id: string;
  repo: string;
  /** Where it is to land. */
  branch: string;
  commit: string;
  base: string;
  risk: 'low' | 'normal' | 'high';
  /** Commits of other repositories that have to be there first. */
  needs: { repo: string; sha: string }[];
  added: { at: string; by: string };
  task?: string;
  tested?: string;
  not_tested?: string;
  reviewed?: string;
  note?: string;
  machine?: string;
  agent?: string;
  model?: string;
  /** waiting, approved, running, landed, red, conflict, revoked; show an unknown one as it is. */
  state: string;
  /** What it waits for, or why it did not land. */
  reason?: string;
  /** Those that stand. */
  approvals: LandTrainApproval[];
  /** Its commit on the target. */
  landed_as?: string;
}

export interface TestingLandTrain {
  schema: 'testing-land-train/1';
  generated: string;
  /** Without one nothing of high risk is approved. */
  orchestrator_named: boolean;
  entries: LandTrainEntry[];
  /** What of the list could not be read. */
  problems: string[];
}
