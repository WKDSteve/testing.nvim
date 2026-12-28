// testing-windows/1: what `testing sheets scan --windows` writes (schemas/testing-windows/1/testing-windows.schema.json,
// docs/SHEETS.md).

export interface RunningWindow {
  /** What `--window` takes: the process and the handle. Good as long as the window is open. */
  id: string;
  title: string;
  /** The file name of the program; empty when the system does not tell. */
  program: string;
  /** It does not answer until it is shown again. */
  minimized: boolean;
}

export interface TestingWindows {
  schema: 'testing-windows/1';
  /** The front one first. */
  windows: RunningWindow[];
}
