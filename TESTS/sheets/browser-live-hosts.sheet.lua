-- A live browser sheet (task testing.nvim/live-auch-fuer-browser-webview-und-multi-blaetter): a public page of a named
-- host, read in a real browser, with no key. Runs only with
--   testing sheets run --live --sheet testing.browser-live-hosts
-- The page reaches api.github.com, the one host the sheet names; a request to any other host would fail the step that
-- made it (the spec TESTS/testing/sheet_live_spec.lua shows that red case on this machine's closed port).
return {
  id = "testing.browser-live-hosts",
  feature = "testing.sheets",
  title = "testing.nvim: a live browser sheet reads a public page of the one host it names",
  task = "testing.nvim/live-auch-fuer-browser-webview-und-multi-blaetter",
  engine = "browser",
  sizes = { { cols = 1000, rows = 700 } },
  live = {
    env = {},
    hosts = { "api.github.com" },
    cost = "nothing: two pages of a public API without a key",
  },
  steps = {
    { open = "https://api.github.com/zen", note = "a public page of the named host" },
    {
      wait = "document.body && document.body.innerText.trim().length > 0",
      timeout = 20000,
      note = "it shows a line of text",
    },
    -- (a fetch from the page would be refused by the page itself: api.github.com answers with `default-src 'none'`)
    { open = "https://api.github.com/octocat", note = "a second page of the same host" },
    {
      wait = "document.body && document.body.innerText.includes('MMM')",
      timeout = 20000,
      note = "it shows the octocat (drawn with M)",
    },
  },
}
