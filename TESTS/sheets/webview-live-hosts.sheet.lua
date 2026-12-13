-- A live webview sheet against a real WebView2 (task testing.nvim/webview-live-blatt-echt-gegen-webview2-pruefen):
-- docmap-desktop as installed on this machine (`sheets.apps["docmap-installed"]` in .testing.lua: nothing is built, its
-- settings and WebView2 profile in a folder of the run). Runs only on Windows and only with
--   testing sheets run --live --sheet testing.webview-live-hosts
-- with msedgedriver of the WebView2 version ($TESTING_MSEDGEDRIVER or the PATH). The window goes to the one host the
-- sheet names, which loads, then to another, which WebView2 does not resolve (`--host-resolver-rules`): the proof that
-- the rule reaches WebView2. A top-level navigation, so docmap's CSP (no connection to other hosts) is not what stops it.
-- Without docmap-desktop installed the app does not start and the sheet fails with that reason.
return {
  id = "testing.webview-live-hosts",
  feature = "testing.sheets",
  title = "testing.nvim: a live webview sheet keeps a real WebView2 to the one host it names",
  task = "testing.nvim/webview-live-blatt-echt-gegen-webview2-pruefen",
  engine = "webview",
  app = "docmap-installed",
  live = {
    env = {},
    hosts = { "example.org" },
    cost = "nothing: one public page without a key",
  },
  steps = {
    {
      wait = "document.readyState === 'complete'",
      timeout = 30000,
      note = "docmap-desktop's own page is up",
    },
    { expect = "(location.href = 'https://example.org/', true)", note = "to the named host" },
    {
      wait = "location.hostname === 'example.org' && document.title === 'Example Domain'",
      timeout = 30000,
      note = "it loads",
    },
    {
      expect = "(location.href = 'https://example.com/', true)",
      note = "to a host the sheet does not name",
    },
    {
      wait = "location.protocol === 'chrome-error:'",
      timeout = 30000,
      note = "WebView2 does not resolve it: an error page, not example.com",
    },
  },
}
