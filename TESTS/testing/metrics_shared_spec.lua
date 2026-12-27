-- TESTS/testing/metrics_shared_spec.lua -- two runs that append to one metrics file at the same time lose no line.

return function(H)
  local metrics = require("testing.metrics")
  local dir = vim.fn.tempname() .. "-metrics-shared"
  vim.fn.mkdir(dir, "p")
  local path = vim.fs.normalize(dir .. "/runs.jsonl")
  local script = dir .. "/write.lua"
  local paths = {}
  for _, module in ipairs({ "testing.metrics", "lib.nvim.fs.write.append" }) do
    local file = vim.api.nvim_get_runtime_file("lua/" .. module:gsub("%.", "/") .. "*", false)[1]
    paths[#paths + 1] = vim.fs.normalize(file):match("^(.*)/lua/")
  end
  local f = assert(io.open(script, "wb"))
  f:write(([[
vim.opt.rtp:prepend(%q)
vim.opt.rtp:append(%q)
local metrics = require("testing.metrics")
-- both start together
while vim.uv.fs_stat(%q) == nil do
  vim.uv.sleep(5)
end
for i = 1, 300 do
  metrics.record({ path = %q, host = "h" }, { kind = "run", repo = "r", id = vim.env.WHO .. i })
end
]]):format(paths[1], paths[2], dir .. "/go", path))
  f:close()

  local runs = {}
  for _, who in ipairs({ "a", "b" }) do
    runs[#runs + 1] = vim.system(
      { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", script },
      { env = { WHO = who }, text = true }
    )
  end
  assert(io.open(dir .. "/go", "wb")):close()
  for _, run in ipairs(runs) do
    local res = run:wait(120000)
    H.eq(res.code, 0, "writer: " .. tostring(res.stderr))
  end
  H.eq(#metrics.read(path), 600, "every line of both writers is there")
  vim.fn.delete(dir, "rf")
end
