---@module 'testing.bindings.keymaps'
---@brief Global keymaps of testing.nvim: named actions, none with a default key.
---@description
--- The plugin declares its keymaps as named actions (`ACTIONS`) and binds them through
--- `lib.nvim.bindings.keymap.register`, so a user can move or drop each one with
--- `setup({ keymaps = { <action> = "<lhs>" | false } })`, or bind nothing with `keymaps = false`.
--- No action has a default lhs, so nothing is bound until the user names a key for it
--- (`keymaps = { hover = "<leader>th", nearest = "<leader>tn" }`). Each action is the `:Testing` subcommand
--- of the same name.

local M = {}

---@type Testing.KeymapActions
M.ACTIONS = {
  -- No default key: the user opts in with `keymaps = { hover = "<lhs>" }`.
  hover = {
    rhs = function()
      require("testing.hover").show()
    end,
    desc = "last result of the test under the cursor",
  },
}

---@param line string
---@return fun()
local function command(line)
  return function()
    vim.cmd(line)
  end
end

M.ACTIONS.run = { rhs = command("Testing run"), desc = "run the specs of the project" }
M.ACTIONS.nearest = { rhs = command("Testing nearest"), desc = "run the case under the cursor" }
M.ACTIONS.debug = { rhs = command("Testing debug"), desc = "debug the case under the cursor" }
M.ACTIONS.file = { rhs = command("Testing file"), desc = "run the spec of the current buffer" }
M.ACTIONS.last = { rhs = command("Testing last"), desc = "repeat the last run" }
M.ACTIONS.failed = { rhs = command("Testing failed"), desc = "run what failed last time" }
M.ACTIONS.watch = { rhs = command("Testing watch"), desc = "toggle the watch of the project" }

---Bind every declared action that the user has not dropped. A no-op while `ACTIONS` is empty; an action without a default and without a user key binds nothing.
---@param cfg Testing.Config
---@return boolean registered Whether anything was handed to lib.nvim
function M.register(cfg)
  if next(M.ACTIONS) == nil then
    return false
  end
  require("lib.nvim.bindings.keymap").register("testing", {
    prefix = "<leader>t",
    which_key = { group = "Testing" },
    actions = M.ACTIONS,
  }, cfg.keymaps)
  return true
end

return M
