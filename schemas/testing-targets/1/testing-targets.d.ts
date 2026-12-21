/**
 * testing-targets/1 (`testing call targets`): the functions, methods and classes of a Lua repository that a test can
 * name, with the specs that touch each one and their last result. A reader ignores unknown fields and refuses a
 * higher schema.
 */
export interface TestingTargets {
  schema: "testing-targets/1";
  plugin: "testing.nvim";
  root: string;
  languages: "lua"[];
  spec_files: number;
  targets: Target[];
}

export interface Target {
  /** `<module>#<name>`, with `:<line>` when a module defines a name twice. */
  id: string;
  file: string;
  line: number;
  line_end: number;
  kind: "function" | "method" | "class";
  language: "lua";
  /** The name `require` takes. */
  module: string;
  name: string;
  /** A member of the table the module returns and not `---@internal`. */
  public: boolean;
  params: { name: string; type?: string; optional: boolean }[];
  /** The specs that require the module and name the target. */
  specs: { file: string; last?: { status: "pass" | "fail" | "skip"; ts?: number; stale: boolean } }[];
}
