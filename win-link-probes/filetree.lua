-- filetree.nvim, the marks of the own tree (adapter = "native") opened in the working directory:
--   lua/filetree/features/ui/opened_sync/init.lua: the name of an open buffer is the key, taken as it is.
--   lua/filetree/features/lsp/lsp_diagnostics/init.lua: the name of the buffer is taken as it is and resolved, the tree has
--   the name getcwd() reports.
--   nvim --clean -l win-link-probes/filetree.lua <filetree.nvim> <lib.nvim> <ui.nvim>

local P = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/common.lua")
P.load("filetree", { branch = "esp/link-named-buffers", sha = "7971277" }, { "ui" })

P.run(function(real, link)
  local norm = require("filetree.native.fs.list").norm
  local registry = require("filetree.registry")
  local adapter = { name = "native", redraw = function() end, is_open = function() end }
  require("filetree.features.ui.opened_sync").setup({ enabled = true, debounce_ms = 1 }, adapter)
  require("filetree.features.lsp.lsp_diagnostics").setup(
    { enabled = true, debounce_ms = 1 },
    adapter
  )
  local util = require("filetree.util.path")
  local ns = vim.api.nvim_create_namespace("winlink")
  local function badge(kind, path)
    local found
    vim.wait(700, function()
      found = registry.get("decorator", kind).get(path, {})
      return found ~= nil
    end, 10)
    return found
  end
  for i, c in ipairs({ { real, link }, { link, link }, { real, real }, { link, real } }) do
    -- a file of its own per case: no mark is left from the case before
    local tail = ("/%d.md"):format(i)
    P.write(real .. tail)
    local cwd = P.cd(c[2])
    local buf, name = P.open(c[1] .. tail)
    local node = norm(cwd .. tail)
    vim.diagnostic.set(ns, buf, { { lnum = 0, col = 0, message = "m", severity = 1 } })
    -- once more, now that the buffer has its final name
    vim.api.nvim_exec_autocmds("BufWinEnter", { buffer = buf })
    local opened = badge("opened", node)
    P.case(opened ~= nil, "the tree marks the open file", name, node, opened)
    local diagnostic = badge("diagnostics", node)
    P.case(diagnostic ~= nil, "the tree marks the file with an error", name, node, diagnostic)
    local relative = util.relative(name, cwd)
    P.case(
      relative == tail:sub(2),
      "the open file is shown relative to the working directory",
      name,
      cwd,
      relative
    )
    local found = require("filetree.util.buffer").find_by_path(node)
    P.case(found == buf, "the buffer of a node is found", name, node, found)
  end
end)
