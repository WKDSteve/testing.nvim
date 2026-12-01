-- TESTS/sheets/words.sheet.lua -- `:Testing` with an unknown subcommand names it, read with the shared check words of
-- the child (`setup = { module = "testing.sheet.words" }`: `noted`, `forget`, ... as globals, no `_helpers.lua`).
return {
  id = "testing.words",
  title = ":Testing names an unknown subcommand (with the shared check words)",
  engine = "rpc",
  sizes = { { rows = 24, cols = 100 } },
  setup = { module = "testing.sheet.words" },
  steps = {
    { input = ":Testing nope<CR>", note = "an unknown subcommand" },
    { prompt = "hit-enter", note = "the message with the usage is longer than the command line" },
    { input = "<CR>" },
    { expect = "noted(\"unknown subcommand 'nope'\")", note = "the message names it" },
    { lua = "forget()" },
    { expect = "not noted('nope')", note = "forgotten" },
  },
}
