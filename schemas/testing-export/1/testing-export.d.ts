/* Generated from schemas/testing-export/1/testing-export.schema.json by contract/check.mjs. Do not edit. */

/**
 * The documents testing.nvim writes for an app or a web page: the fleet, one repository, the manifest of an export folder. The engine writes them, never the app (docs/OUTPUT-FORMATS.md). This schema describes exactly what this version writes (a field nobody listed is refused here); a READER ignores unknown fields, refuses a higher schema and treats a missing or null value as unknown, never as 0.
 */
export type TestingExport1 = Fleet | RepoDoc | Manifest | Hello | FindingsDoc | CasesDoc | LinksDoc;
export type Schema = "testing-export/1";
export type Plugin = "testing.nvim";
/**
 * local: for a process on this machine (the hub), it carries the absolute `root`; export: for a folder, a web page or a panel, no absolute path anywhere.
 */
export type Form = "local" | "export";
export type Time = string;
export type Rev = string;
export type Digest = string;
export type Capabilities = string[];
/**
 * Absolute path of this machine: only in the local form.
 */
export type Root = string;
/**
 * <basename>-<12 hex of sha256(basename, newline, root commit)>: the same for every clone of the repository wherever it lives; no path of this machine goes into it.
 */
export type Key = string;
/**
 * The checkout now. null: not a git checkout, or git could not be asked.
 */
export type Head = null | {
  sha: string | null;
  branch: TextOrNull;
  dirty: boolean | null;
};
export type TextOrNull = string | null;
/**
 * The last local result (last.json, merged over partial runs). null: no result recorded.
 */
export type Local = null | {
  run_id: TextOrNull;
  ts: TimeOrNull;
  verdict: "green" | "green-partial" | "red";
  summary: Summary;
  cases: Count;
  files: Count;
  partial: boolean;
  /**
   * Spec files whose result is outdated (changed, gone or without a result since).
   */
  stale: number;
  /**
   * The commit of the run when the last green record is this run; null: unknown.
   */
  commit: string | null;
};
export type TimeOrNull = Time | null;
export type Count = number;
export type LastGreen = null | {
  run_id: string;
  ts: Time;
  sha: TextOrNull;
};
/**
 * The last local pipeline run (ci.json of `testing ci`). null: none recorded.
 */
export type CiLocal = null | {
  verdict: "green" | "green-partial" | "red" | "error" | "infra";
  profile: TextOrNull;
  partial: boolean | null;
  commit: TextOrNull;
  tree: TextOrNull;
  dirty: boolean | null;
  first_red: TextOrNull;
  time: TimeOrNull;
};
/**
 * The youngest kept result of `testing ci commit` (ci-commit/ of the state directory: quick or full, any base, also from WSL2), by the time it was written. null: none kept, or not read (local_read false). Capability ci_commit; an engine before it writes no such field (unknown).
 */
export type CiCommit = null | {
  verdict: "clean" | "flaky" | "known-red" | "regression" | "unclassified" | "docs-only" | "empty" | "nothing-affected";
  sha: string;
  base: TextOrNull;
  quick: boolean;
  profile: TextOrNull;
  origin: CiOrigin;
  system: CiSystem;
  time: TimeOrNull;
};
/**
 * Where a kept result was checked: snapshot (a worktree of the commit on this system; ci commit and ci --snapshot never run in the working tree), wsl (ci commit --wsl, brought back from WSL2).
 */
export type CiOrigin = "snapshot" | "wsl";
/**
 * The system a kept result speaks for. null: unknown.
 */
export type CiSystem = ("windows" | "linux" | "macos") | null;
/**
 * The youngest proof of a tree (ci-proofs/ of the state directory: a green, complete run of ci --snapshot, a clean ci commit, or one from WSL2), by the time it was written. null: none kept, or not read (local_read false). Capability ci_commit.
 */
export type CiProof = null | {
  tree: string;
  commit: TextOrNull;
  profile: TextOrNull;
  origin: CiOrigin;
  system: CiSystem;
  time: TimeOrNull;
};
/**
 * The latest GitHub Actions run of the CI workflow for the head of origin (testing ci remote), as of the document's generated_at. null: not asked; asked without a record of the adapter: state unknown with a note.
 */
export type CiRemote = null | {
  state: RemoteState;
  repo: TextOrNull;
  sha: TextOrNull;
  branch: TextOrNull;
  workflow: TextOrNull;
  os: {
    ubuntu: Cell;
    windows: Cell;
    macos: Cell;
  };
  run: null | {
    id: number | null;
    url: GithubUrl;
    status: TextOrNull;
    conclusion: TextOrNull;
    created_at: TextOrNull;
    updated_at: TextOrNull;
    event: TextOrNull;
    attempt: number | null;
  };
  note: TextOrNull;
  /**
   * Only when the runner guard refused every job of the run (docs/RUNNER-GUARD.md): no test ran, the commit waits for its release. `state` is `failure` then; absent in every other case.
   */
  guard?: "refused";
  /**
   * Only beside `guard`: why the runner guard refused the run, as the one word it wrote into the job's log. `unreviewed`: the commit is not released (a release helps); `no_answer`: GitHub did not answer the guard (a re-run helps, a release does not); `pull_request`, `event`, `actor`: the guard never runs this (no release helps); `no_facts`: the hook got nothing to decide on; `other`: a refusal without a word of its own; `unknown`: the log could not be read or names no word (an older guard), nothing is guessed. Absent from an engine that does not read the log.
   */
  guard_why?: "no_facts" | "pull_request" | "event" | "actor" | "unreviewed" | "no_answer" | "other" | "unknown";
};
export type RemoteState =
  | "failure"
  | "rejected"
  | "cancelled"
  | "no_runner"
  | "unknown"
  | "waiting_runner"
  | "queued"
  | "running"
  | "success"
  | "skipped"
  | "no_run"
  | "no_github";
export type Cell = null | {
  state: RemoteState;
  url: GithubUrl;
  job: TextOrNull;
};
export type GithubUrl = string | null;
export type Counts = null | {
  fail: Count;
  flaky: Count;
};
/**
 * Whether the local results of this machine were read. false on the workstation (NVIM_MACHINE_ROLE=workstation), where nothing runs: local, last_green, ci_local and counts are then null (unknown); cases_red and cases_omitted stay integers of version 1 and are 0, which a client reads as unknown when local_read is false.
 */
export type LocalRead = boolean;
export type Status = "pass" | "fail" | "error" | "skip" | "xfail" | "xpass" | "timeout" | "crash";
/**
 * The fingerprint of a finding: the same for the same failure, whatever the commit or the line.
 */
export type Fp = string;

export interface Fleet {
  schema: Schema;
  plugin: Plugin;
  kind: "fleet";
  form: Form;
  generated_at: Time;
  engine: Engine;
  rev: Rev;
  digest: Digest;
  capabilities: Capabilities;
  root?: Root;
  repos: Row[];
  /**
   * How many repositories were left out (vaults, excludes); their names are not in the document.
   */
  excluded: number;
  /**
   * The repositories left out by reason, never by name: selection (vaults, excludes), private and unclassified (the data classes of this device, fail-closed). null: the data classes were not asked (the local form, a document that stays on this machine; the export form always asks them). Capability data_classes.
   */
  excluded_by?: {
    selection: Count;
    private: number | null;
    unclassified: number | null;
  };
  /**
   * Whether the data classes were asked, and why nothing (or less) could be released: no areas.json on this device, an unusable one. Capability data_classes.
   */
  classes?: {
    checked: boolean;
    problem: TextOrNull;
  };
  /**
   * What the heavy runs of the repositories of this document cost on this machine together: the part metrics of a repository, from the lines of all of them (a repository left out is not counted), the pushes summed over their checkouts. Capability fleet_metrics; an engine without it leaves the field out. null: no line of any of them, or the local results were not read (the workstation).
   */
  metrics?: null | Metrics;
  local_read?: LocalRead;
  remote: RemoteInfo;
}
export interface Engine {
  version: string;
  git: string;
  nvim: string;
}
export interface Row {
  key: Key;
  name: string;
  root?: Root;
  head: Head;
  local: Local;
  last_green: LastGreen;
  ci_local: CiLocal;
  ci_commit?: CiCommit;
  ci_proof?: CiProof;
  ci_remote: CiRemote;
  counts: Counts;
}
export interface Summary {
  pass: Count;
  fail: Count;
  error: Count;
  skip: Count;
  xfail: Count;
  xpass: Count;
  timeout: Count;
  crash: Count;
}
/**
 * What the heavy runs of this repository cost on this machine (`testing stats`, docs/CI.md "Metrics"), from the lines of metrics.jsonl whose repo is the directory name. The days end at the last run, not at the clock, and the pushes are counted from the day of the first run on, so an export without a new run or push stays the same. Capability metrics.
 */
export interface Metrics {
  runs: Count;
  /**
   * Machine minutes of all runs.
   */
  minutes: number;
  first: Time;
  last: Time;
  /**
   * Lines entered afterwards (a measurement from before the metrics were written), part of runs.
   */
  backfilled: number;
  /**
   * Per kind of run, sorted by kind. other: a kind this version does not know.
   */
  kinds: MetricsKind[];
  /**
   * The days with a run of the 90 days that end at the last run, oldest first. green and red (since 2026-12-08; an older export has neither): the runs of the day with a green verdict (green, green-partial, clean, landed) and with a red one (red, regression); every other verdict counts in neither, so green + red is at most runs.
   */
  days: {
    day: string;
    runs: Count;
    minutes: number;
    green?: Count;
    red?: Count;
    /**
     * Minutes the runs of the day waited in the queue of heavy runs.
     */
    wait_minutes?: number;
    waited?: Count;
    /**
     * Runs of the day with a verdict red or regression, without the narrow runs (suite-partial).
     */
    new_red?: number;
    /**
     * The same for known-red.
     */
    known_red?: number;
    /**
     * The same for flaky.
     */
    flaky?: number;
  }[];
  /**
   * The spec files of the whole runs (suite, and the suite step of ci, ci-commit, ci-commit-quick): selected, taken from the cache, run. hit_rate in percent, null without a selected file. by_kind: the same per kind of run, also suite-partial, which the sums leave out.
   */
  cache: {
    selected: Count;
    cached: Count;
    ran: Count;
    hit_rate: null | number;
    by_kind?: {
      kind: "suite" | "suite-partial" | "ci" | "ci-commit" | "ci-commit-quick";
      selected: Count;
      cached: Count;
      ran: Count;
    }[];
  };
  /**
   * Machine minutes per step of the checks (lines of ci, ci-commit, ci-commit-quick that name their steps), sorted by step. At most 20 steps, those that cost the most; the rest, and a step name that is no short word, is other.
   */
  steps?: {
    step: string;
    minutes: number;
    runs: Count;
  }[];
  /**
   * Pushes of main since the day of the first run (the reflog of origin/main of this checkout); null: not known.
   */
  pushes: null | Count;
  runs_per_push: null | number;
}
export interface MetricsKind {
  kind: "suite" | "suite-partial" | "ci" | "ci-commit" | "ci-commit-quick" | "land" | "other";
  runs: Count;
  minutes: number;
  median_s: number;
  /**
   * Minutes waited in the queue of heavy runs.
   */
  wait_minutes: number;
  /**
   * Runs that waited.
   */
  waited: number;
  /**
   * How often each verdict, sorted. other: a verdict that is no short word.
   */
  verdicts: {
    verdict: string;
    n: Count;
  }[];
}
export interface RemoteInfo {
  asked: boolean;
  error: TextOrNull;
}
export interface RepoDoc {
  schema: Schema;
  plugin: Plugin;
  kind: "repo";
  form: Form;
  generated_at: Time;
  engine: Engine;
  rev: Rev;
  digest: Digest;
  capabilities: Capabilities;
  root?: Root;
  repo: Row;
  /**
   * The red cases of the last result (fail, error, timeout, crash, xpass), by file and line, redacted.
   */
  cases: Case[];
  /**
   * All red cases of the last result. An integer in every document of version 1: 0 when the local results were not read (local_read false, capability data_classes), which a client reads as unknown.
   */
  cases_red: number;
  /**
   * Red cases not listed because of the size limit (0 when the local results were not read).
   */
  cases_omitted: number;
  /**
   * What is known of each spec file that is still there, by name (capability spec_files; an engine without it leaves the field out). A spec file without an entry is unknown, never green. Empty when the local results were not read.
   */
  spec_files?: SpecFile[];
  /**
   * Spec files not listed because of a size limit; the red ones are listed first.
   */
  spec_files_omitted?: number;
  /**
   * The log of the runs of this repository (`testing history`), newest first: what ran when with which result. The statistics end at the last run, so an export without a new run stays the same. null: the local results were not read (the workstation).
   */
  history: null | History;
  /**
   * What the heavy runs of this repository cost on this machine (capability metrics; an engine without it leaves the field out). null: no run recorded for it, or the local results were not read (the workstation).
   */
  metrics?: null | Metrics;
  /**
   * The findings of this repository in the export folder (capability findings): each `fp` is a file `findings/<fp>.json` (testing-finding/1). Only in an export folder; an engine without it leaves the field out. null: unknown (the local results were not read, the workstation).
   */
  findings?: null | FindingsHere;
  /**
   * Why a source of the state could not be used (redacted).
   */
  notes: string[];
  local_read?: LocalRead;
  remote: RemoteInfo;
}
export interface Case {
  id: string;
  file: string;
  line: number | null;
  status: Status;
  name: TextOrNull;
  describe: string[];
  duration_ms: number;
  flaky: boolean;
  message: TextOrNull;
  expected: TextOrNull;
  actual: TextOrNull;
  fails: Fail[];
  fails_total: number | null;
}
export interface Fail {
  line: number | null;
  msg: TextOrNull;
}
export interface SpecFile {
  file: string;
  /**
   * The worst status of its cases (crash, timeout, error, fail, xpass, skip, xfail, pass). A case that does not apply on this machine does not count; a file with nothing else is skip.
   */
  status: "pass" | "fail" | "error" | "skip" | "xfail" | "xpass" | "timeout" | "crash";
  /**
   * Not proven for the file as it is now: it changed since, never ran as a whole, or its last whole run was not green while the cases seen since are.
   */
  stale: boolean;
  /**
   * When the last run that ran the whole file started; a source changed after it is not tested. null: unknown.
   */
  ts: Time | null;
}
export interface History {
  /**
   * @maxItems 100
   */
  runs: HistoryRun[];
  /**
   * Runs in the log that are not listed.
   */
  runs_omitted: number;
  stats: HistoryStats;
}
export interface HistoryRun {
  ts: Time;
  run: string;
  /**
   * run: testing run, scripts/test.sh. ci: testing ci.
   */
  kind: "run" | "ci";
  /**
   * partial: a selection, no statement about the whole suite.
   */
  scope: "full" | "partial";
  verdict: string;
  ms: null | number;
  sha: TextOrNull;
  dirty: null | boolean;
  profile: TextOrNull;
  /**
   * Ids of the red cases, at most 20.
   */
  red: string[];
  /**
   * Red cases not named.
   */
  red_more: number;
  /**
   * The slowest cases that ran, at most 5, slowest first (a case from the cache did not run). Absent: not known.
   */
  slowest?: HistorySlow[];
  /**
   * Reason -> number of cases skipped or not applicable there: the 10 most frequent reasons, the rest as other. Absent: none, or not known.
   */
  skips?: {
    [k: string]: number;
  };
}
export interface HistorySlow {
  id: string;
  ms: number;
}
/**
 * The whole runs of the suite (scope full, kind run) of the period that ends at the last run, against the period before it. flaky: red in one whole run of a commit and not in another of the same commit.
 */
export interface HistoryStats {
  period_days: Count;
  n: Count;
  green: Count;
  red: Count;
  previous: {
    n: Count;
    green: Count;
    red: Count;
  };
  ms_median: null | number;
  ms_p90: null | number;
  /**
   * The days of the period that have a run, oldest first; all runs, also partial ones.
   */
  days: {
    day: string;
    n: Count;
    green: Count;
    red: Count;
    /**
     * The whole runs of the suite among them (kind run, scope full).
     */
    full_n?: number;
    full_green?: Count;
    full_red?: Count;
  }[];
  flaky: string[];
  red_top: {
    id: string;
    n: Count;
    /**
     * How many of the n were whole runs of the suite.
     */
    n_full?: number;
  }[];
  red_since: TimeOrNull;
}
export interface FindingsHere {
  /**
   * The findings that are in the folder, sorted.
   */
  fps: Fp[];
  /**
   * Findings that are not in the folder: more than the limit (50 findings or 64 KiB per repository), one that still held a path of this machine, or one whose file was in the way.
   */
  omitted: number;
}
export interface Manifest {
  schema: Schema;
  plugin: Plugin;
  kind: "manifest";
  form: "export";
  generated_at: Time;
  engine: Engine;
  rev: Rev;
  digest: Digest;
  capabilities: Capabilities;
  files: File[];
}
export interface File {
  /**
   * Relative to the export folder, forward slashes.
   */
  path: string;
  sha256: string;
  bytes: Count;
}
/**
 * What the engine is and which versions of the contract it speaks (`testing call hello`), for a hub that asks it before its first question. It describes the engine, not a state: no form, rev or digest.
 */
export interface Hello {
  schema: Schema;
  plugin: Plugin;
  kind: "hello";
  generated_at: Time;
  engine: Engine;
  /**
   * The versions of testing-export this engine writes, as numbers.
   *
   * @minItems 1
   */
  schemas: [number, ...number[]];
  capabilities: Capabilities;
}
/**
 * The findings of the last run of one repository in one document (`testing call finding --params`), for a hub that reads one document per question. No finding is an empty list. Never in an export folder.
 */
export interface FindingsDoc {
  schema: Schema;
  plugin: Plugin;
  kind: "findings";
  form: "export";
  generated_at: Time;
  engine: Engine;
  rev: Rev;
  digest: Digest;
  capabilities: Capabilities;
  repo: Key;
  /**
   * The findings, sorted by `fp`. Each is a document of `testing-finding/1` (its own schema, schemas/testing-finding/1/; contract/check.mjs checks the golden against it).
   */
  findings: {
    schema: "testing-finding/1";
    fp: string;
    kind: string;
  }[];
}
/**
 * The files of `TESTS/cases` of one repository that differ from its last commit (`testing call cases`), so that an editor can mark them without running git itself. Read from `git status` (read-only); a directory outside git gives an empty list. Only names below the folder, never an absolute path. Never in an export folder.
 */
export interface CasesDoc {
  schema: Schema;
  plugin: Plugin;
  kind: "cases";
  form: "export";
  generated_at: Time;
  engine: Engine;
  rev: Rev;
  digest: Digest;
  capabilities: Capabilities;
  repo: Key;
  /**
   * The files that differ, sorted by `file`; a file not listed is as committed (or ignored). None is an empty list.
   */
  files: {
    /**
     * The path below `TESTS/cases`, with `/` (`sign-in.case.json`, `flows/a.case.json`).
     */
    file: string;
    /**
     * Against the last commit: `modified` (differs, a conflict too), `new` (not in it: untracked or only added to the index), `deleted` (gone from the worktree or the index). A renamed file is its old name deleted and its new name new.
     */
    state: "modified" | "new" | "deleted";
  }[];
  /**
   * The last result of each case below `TESTS/cases` that `testing sheets run` ran on this machine (`--all`, `--sheet`, `--list`), sorted by `file`; kept in the state directory, not in the repository, so it outlives the run and a restart of the client. A later run replaces the result of each case it ran. A case that never ran is not listed; none is an empty list. Missing in documents of an engine that does not keep results.
   */
  results?: {
    /**
     * The path below `TESTS/cases`, with `/`, as in `files`.
     */
    file: string;
    /**
     * The id of the case (its result in the IR is `sheet:<id>`).
     */
    id: string;
    /**
     * `pass`, `fail`, or `skip` (it could not run here: a missing browser, a sheet that needs --live).
     */
    status: "pass" | "fail" | "skip";
    ts: Time;
    /**
     * The first line of the first failure (`fail`) or why it did not run (`skip`); redacted as every free text of the export form (no absolute path, no secret). Missing on `pass`.
     */
    message?: string;
    /**
     * How long the run of the case took, in milliseconds.
     */
    duration_ms: number;
  }[];
  /**
   * The functionalities a case can name in its field `feature`: the catalog `TESTS/sheets/features.lua` in its order. Missing when the repository has none, when it does not load, or in documents of an engine that does not say it.
   */
  features?: {
    id: string;
    /**
     * What the functionality is, one line; redacted as every free text of the export form.
     */
    title: string;
  }[];
}
/**
 * The tasks that name the findings of an export folder (`links.json`). The vault is the source: this is what it said at the last whole export.
 */
export interface LinksDoc {
  schema: Schema;
  plugin: Plugin;
  kind: "links";
  form: "export";
  generated_at: Time;
  engine: Engine;
  rev: Rev;
  digest: Digest;
  capabilities: Capabilities;
  /**
   * What became of the question at the last whole export. vault: the vault answered; not_asked: there was no such export with a finding yet; nothing: there is no finding; no_vault: no vault is named; timeout, failed: it did not answer. In every case but vault the entries are those of the export before.
   */
  answer: "vault" | "not_asked" | "nothing" | "no_vault" | "timeout" | "failed";
  /**
   * One entry per finding the vault was asked about, sorted by `fp`. A finding of the folder without an entry was never asked about: unknown, not without a task.
   */
  links: {
    fp: Fp;
    /**
     * The tasks in areas that are public or internal on the device that exported, sorted by `id`.
     */
    tasks: {
      /**
       * `<area>/<slug>`
       */
      id: string;
      /**
       * The status in the vault (open, doing, done, ...); unknown when it is no word.
       */
      status: string;
      location: "open" | "done";
    }[];
    /**
     * How many more tasks name it, in areas that are not released: never named.
     */
    private: number;
  }[];
}
