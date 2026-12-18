// testing-solo-check/1: what `testing ci runner-guard solo-check <owner/repo> --json` prints
// (schemas/testing-solo-check/1/testing-solo-check.schema.json, docs/RUNNER-GUARD.md). A look: it writes nothing.

export type SoloList = 'collaborator' | 'contributor' | 'pull request by';

export interface SoloAccount {
  /** Lower case. */
  login: string;
  /** The lists the account is on. */
  from: SoloList[];
  /** On the ignore list (`solo-ignore`): does not count as somebody else. */
  ignored: boolean;
}

export interface TestingSoloCheck {
  schema: 'testing-solo-check/1';
  /** `owner/name` as asked. */
  repo: string;
  /** Lower case. */
  owner: string;
  /** Every account but the owner that is on a list, sorted by login. */
  accounts: SoloAccount[];
  /** `solo`: the guard lets the owner's jobs run; `foreign`: the hook would end solo mode. */
  verdict: 'solo' | 'foreign';
  /** `solo: runs` or `would end solo mode: <signals>`. */
  would: string;
}
