-- Regenerates the golden document of `testing-usage/1` from the invented telemetry of TESTS/testing/usage_fixture.lua.
--
--   nvim -n -i NONE --headless -u NONE -l TESTS/golden/regenerate_usage.lua
--
-- A change of it is a change of the contract: run this on purpose, read `git diff TESTS/golden`, and commit the file
-- together with the code change. TESTS/testing/usage_spec.lua compares it.

local here = vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
local plugin_root = vim.fs.dirname(vim.fs.dirname(here))
vim.opt.rtp:prepend(plugin_root)

local deps = require("testing.deps")
local lib = deps.resolve("lib.nvim", plugin_root)
if not lib then
  io.stderr:write("regenerate_usage: lib.nvim was not found\n")
  os.exit(3)
end
vim.opt.rtp:append(lib.dir)

local fixture = dofile(plugin_root .. "/TESTS/testing/usage_fixture.lua")
if not fixture.ready() then
  io.stderr:write("regenerate_usage: docmap.nvim and runtime-analysis.nvim are needed\n")
  os.exit(3)
end
local base = vim.fs.normalize(vim.fn.tempname()) .. "-usage-golden"
local fx = fixture.build(base)
local doc, err = require("testing.usage").document(fx.root, {
  state_dir = fx.state,
  telemetry = fx.telemetry,
  host = fixture.HOST,
})
vim.fn.delete(base, "rf")
if not doc then
  io.stderr:write("regenerate_usage: " .. tostring(err) .. "\n")
  os.exit(1)
end
local text = fixture.golden_text(doc)
fixture.write(fixture.GOLDEN, text)
io.stdout:write(("wrote %s (%d bytes)\n"):format(vim.fs.basename(fixture.GOLDEN), #text))
