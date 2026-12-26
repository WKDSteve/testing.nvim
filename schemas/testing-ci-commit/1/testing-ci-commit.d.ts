/** The result of `testing ci commit` (document testing-ci-commit/1). A reader ignores unknown fields. */
export interface TestingCiCommit {
  schema: "testing-ci-commit/1";
  repo: string;
  /** The worst exit code of all commits. */
  exit: 0 | 1 | 2 | 3;
  /** Commits per verdict. */
  tally: Partial<Record<Verdict, number>>;
  /** UTC, ISO 8601. */
  time: string;
  /** The system the commits were checked on, the only one the verdicts speak for. */
  system?: "windows" | "macos" | "linux";
  /** In the order they were named (a range: oldest first). */
  commits: CommitResult[];
  /** Only with `--repos-root`: one entry per repository, also one that could not be checked. */
  repos?: RepoResult[];
  /** Only with `--recall`: nothing ran; `commits` holds the kept results. */
  recall?: boolean;
  /** Only with `--recall`: the commit ids nothing is kept about (not checked). */
  unknown?: string[];
  /** Only with `--recall`: the kept proofs of the commits' trees. */
  proofs?: RecalledProof[];
}

/** A kept proof of a commit's tree (`ci --snapshot`, a clean `ci commit`, a check in WSL2). */
export interface RecalledProof {
  sha: string;
  tree: string;
  profile?: string | null;
  system?: string | null;
  /** The proof came from a check in WSL2 (`ci commit --wsl`). */
  from_wsl?: boolean;
  time?: string | null;
}

export interface RepoResult {
  name: string;
  root: string;
  commits: number;
  exit: 0 | 1 | 2 | 3;
  /** Why the repository could not be checked (not a repository, not trusted, ...). */
  problem?: string | null;
}

export type Verdict =
  | "clean"
  | "known-red"
  | "flaky"
  /** Not run: a run for a later commit of the same line covers it (`superseded_by`); nothing is kept. */
  | "superseded"
  | "regression"
  | "unclassified"
  | "docs-only"
  | "empty"
  /** Green, and the suite's selection (`--quick`: the diff to the base) reached no spec file: the suite proved nothing. */
  | "nothing-affected"
  | "error"
  | "infra";

export interface CommitResult {
  /** The full commit id. */
  sha: string;
  /** The directory name of the repository (only with `--repos-root`). */
  repo?: string;
  /** What red is compared with: `--base` or the first parent; null for a root commit. */
  base?: string | null;
  verdict: Verdict;
  /** clean, known-red, flaky, docs-only, empty, nothing-affected 0; regression, unclassified 1; error 2; infra 3. */
  exit: 0 | 1 | 2 | 3;
  profile?: string | null;
  suite_args?: string[];
  /** True when the result was kept from an earlier call (nothing ran). */
  reused?: boolean;
  /** Only with verdict `superseded`: the start of the later commit whose run covers this one. */
  superseded_by?: string;
  /** Only with verdict superseded: false while the later run has left no verdict of its own (it may still end without one). */
  superseded_verified?: boolean;
  /** Only with `--recall`: a kept result, read, not run. */
  recalled?: boolean;
  /** The result came from a check in WSL2 (`ci commit --wsl`). */
  from_wsl?: boolean;
  /** Only with `--recall`: the system the kept result speaks for. */
  system?: "windows" | "macos" | "linux";
  /** `--quick`: the suite ran what the diff to the base reaches; a clean quick result is no proof of the tree. */
  quick?: boolean;
  /** False when a list of findings was cut: the rest counts as new. */
  exact: boolean;
  changed_files?: string[];
  docs_only?: boolean;
  /** Red at the commit, not at the base. */
  new: Item[];
  /** Red at the commit and at the base. */
  known: Item[];
  /** Red at the base, not at the commit (only in the steps red at the commit). */
  fixed: Item[];
  /** New at first, green when their spec files ran once more at the commit (red under load only). */
  flaky?: Item[];
  problems: string[];
  /** The worktrees left in place by `--keep`. */
  snapshots?: string[];
  /** How to check it again, keeping the worktrees. */
  rerun: string;
  /** The steps of the run at the commit and at the base. */
  steps_head?: { name: string; state: string }[];
  steps_base?: { name: string; state: string }[];
  /** The testing-ci/1 documents of both runs (null when there was none). */
  head?: object | null;
  base_run?: object | null;
}

export interface Item {
  step: string;
  file: string | null;
  line: number | null;
  col: number | null;
  text: string;
  /** The step is red without findings: the item is the step itself. */
  whole: boolean;
  /** A known suite item whose spec file is red at the base with another failure: the base's text. Absent otherwise. */
  other?: string;
  /** A step compared as a whole: the last lines of its output at the commit. Absent otherwise. */
  tail?: string[];
}
