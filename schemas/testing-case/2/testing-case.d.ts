// testing-case/2: a module whose targets may lie inside iframes. Cases and lists stay testing-case/1.

/** A target as testing-case/1 has it: a selector, `{ role, name }` / `{ text }`, or a list of stages. */
export type TestingCaseTarget = string | Record<string, unknown> | Array<string | Record<string, unknown>>;

/** An element inside iframes (`browser`, `webview`). */
export interface TestingCaseFramedTarget {
  /** CSS selectors of the iframes from the top document to the element, outermost first. */
  frames: string[];
  /** The target inside the innermost frame. */
  target: TestingCaseTarget;
}

export interface TestingCaseModuleFramed {
  schema: "testing-case/2";
  kind: "module";
  id: string;
  title?: string;
  engine: "rpc" | "browser" | "desktop" | "webview";
  targets: Record<string, TestingCaseTarget | TestingCaseFramedTarget>;
  [field: string]: unknown;
}
