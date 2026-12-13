-- A browser sheet on a real Android phone (task testing.nvim/browser-blaetter-am-echten-android-handy-ueber-adb): Chrome
-- on the phone over adb, a tab of its own, the person's tabs hidden (lua/testing/sheet/android.mjs). Public pages, so
-- no app is needed; a sheet with an app gets its ports through `adb reverse`. Without a phone (adb devices) it is a
-- skip that says why; with the phone in use (another app in front) too.
--   testing sheets run --sheet testing.android-phone
return {
  id = "testing.android-phone",
  feature = "testing.sheets",
  title = "testing.nvim: a browser sheet drives Chrome on an Android phone and goes back in its own tab",
  task = "testing.nvim/browser-blaetter-am-echten-android-handy-ueber-adb",
  engine = "browser",
  device = "android",
  sizes = { { cols = 412, rows = 915 } },
  steps = {
    { open = "https://example.org/", note = "a public page in a tab of the sheet" },
    {
      -- example.org has no heading since 2026 (title and one paragraph): its title is what stays
      wait = "location.hostname === 'example.org' && document.title === 'Example Domain'",
      timeout = 30000,
      note = "it is shown on the phone",
    },
    {
      expect = "matchMedia('(pointer: coarse)').matches",
      note = "a touch screen: the phone, not this machine",
    },
    { open = "https://www.iana.org/help/example-domains", note = "a second page in the same tab" },
    { wait = "location.hostname === 'www.iana.org'", timeout = 30000 },
    { expect = "(history.back(), true)", note = "back, as the back gesture does in the tab" },
    {
      wait = "location.hostname === 'example.org'",
      timeout = 30000,
      note = "the first page again",
    },
  },
}
