---@module 'testing'
---@brief Public facade of testing.nvim.
---@description
--- `setup(opts)` merges the options (see `testing.config`), registers `:Testing` and the keymap
--- actions. The runner itself lives in `testing.run.*` and is driven by the CLI (`testing.cli`) and by
--- `:Testing`; this facade offers `run`, `scaffold` and the config accessors.

local M = {}

---Merge options, register the command and the keymaps. Safe to call twice.
---@param opts? Testing.ConfigOptions
---@return Testing.Module
function M.setup(opts)
  local config = require("testing.config")
  local problems = config.setup(opts)
  if #problems > 0 then
    require("testing.notify").get().warn("setup(): " .. table.concat(problems, "; "))
  end
  require("testing.bindings.usrcmds").register()
  require("testing.bindings.keymaps").register(config.get())
  -- the check on save (`lint.on_save`): installed, or removed again by a later setup() without it
  require("testing.lint.editor").setup(config.get().lint)
  -- Soft in both directions: no hover.nvim is a machine without the optional half.
  pcall(function()
    require("testing.hover").setup()
  end)
  -- The last result in a tree view (a badge on spec files, the view `tests`): entries at lib.nvim's registry,
  -- read by filetree.nvim's own tree when there is one. Nothing is loaded for them before a tree asks.
  pcall(function()
    local tree = config.get().tree
    if tree == false then
      require("testing.integrations.tree").unregister()
    else
      require("testing.integrations.tree").register(type(tree) == "table" and {
        keys = tree.keys,
        compress_describes = tree.compress_describes,
        findings = tree.findings,
      } or nil)
    end
  end)
  -- The entries in ui.nvim's context menu (`testing.integrations.menu`): registered once per session when ui.nvim is
  -- there; `integrations = { ui_menu = false }` is read when the menu opens, so a later setup() needs no unregister.
  pcall(function()
    require("testing.integrations.menu").register()
  end)
  return M
end

---The effective configuration (a reference, do not mutate).
---@return Testing.Config
function M.get_config()
  return require("testing.config").get()
end

---Generate the test setup of a plugin repository (what `:Testing init` does): `.testing.lua`,
---`TESTS/minimal_init.lua`, `scripts/test.sh`, a CI workflow. Never overwrites unless `opts.force`.
---@param root string
---@param opts? Testing.Scaffold.Opts
---@return Testing.Scaffold.Result
function M.scaffold(root, opts)
  return require("testing.scaffold").init(root, opts)
end

---Run the specs of a project in a headless child nvim and show the result (notification and a
---quickfix list of the failures). Returns at once; `on_done` receives the verdict.
---@param opts? { root?: string, flags?: Testing.Child.Flags }
---@param on_done? fun(verdict: Testing.Child.Verdict)
---@return boolean started
---@return string|nil err
function M.run(opts, on_done)
  opts = opts or {}
  local usrcmds = require("testing.bindings.usrcmds")
  local child_opts = { root = usrcmds.resolve_root(opts.root), flags = opts.flags }
  local ok, err = require("testing.bindings.child").start("run", child_opts, on_done)
  if ok then
    usrcmds.last_run = { sub = "run", opts = child_opts }
  end
  return ok, err
end

---@type Testing.Module
return M
