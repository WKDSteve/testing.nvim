-- What Neovim itself does with a link to a folder: no plugin. Every line is a fact the other probes rest on.
--   nvim --clean -l win-link-probes/names.lua

local P = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/common.lua")

P.run(function(real, link)
  P.write(real .. "/a.md")
  local function kind(name, path)
    return P.slashes(name) == path and "keeps the link" or "is resolved"
  end
  local _, name = P.open(link .. "/a.md")
  P.say(("#    a buffer opened through the link %s: %s"):format(kind(name, link .. "/a.md"), name))
  local cwd = P.cd(link)
  P.say(("#    getcwd() behind the link %s: %s"):format(kind(cwd, link), cwd))
  cwd = vim.uv.cwd()
  P.say(("#    vim.uv.cwd() behind the link %s: %s"):format(kind(cwd, link), cwd))
  local got = vim.uv.fs_realpath(link .. "/a.md")
  P.case(
    got ~= nil and P.slashes(got) == real .. "/a.md",
    "fs_realpath resolves the link",
    tostring(got),
    real .. "/a.md"
  )
  for _, c in ipairs({ { link, real }, { real, link } }) do
    local buf, opened = P.open(c[1] .. "/a.md")
    local other = c[2] .. "/a.md"
    P.case(
      vim.fn.bufexists(other) == 1 and vim.fn.bufadd(other) == buf,
      "bufexists() and bufadd() find the buffer by the other name",
      opened,
      other,
      vim.fn.bufexists(other)
    )
  end
end)
