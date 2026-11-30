---@module 'testing.kit.notifications'
---@brief B3: the messages of `vim.notify` in a list until the case ends (docs/KIT.md).

---@class Testing.Kit.Notification
---@field msg any What was passed (a string as a rule).
---@field level? integer
---@field opts? table

---@class Testing.Kit.Notifications: Testing.Kit.Notification[]
---@field has fun(self: Testing.Kit.Notifications, text: string, level?: integer|string): boolean
---@field texts fun(self: Testing.Kit.Notifications): string[]
---@field clear fun(self: Testing.Kit.Notifications)

---A level by number, or by name (`"WARN"`, `"warn"`).
---@param level integer|string|nil
---@return integer|nil
local function level_of(level)
  if level == nil or type(level) == "number" then
    return level
  end
  local n = vim.log.levels[tostring(level):upper()]
  if n == nil then
    error(
      ("testing.kit: notifications: %s is no level of vim.log.levels"):format(tostring(level)),
      3
    )
  end
  return n
end

local methods = {}

---Is there a message that contains `text` (plain, not a pattern), at `level` when one is given?
---@param text string
---@param level? integer|string
---@return boolean
function methods:has(text, level)
  local want = level_of(level)
  for _, n in ipairs(self) do
    if tostring(n.msg):find(text, 1, true) and (want == nil or n.level == want) then
      return true
    end
  end
  return false
end

---The messages as text, in order.
---@return string[]
function methods:texts()
  local out = {}
  for i, n in ipairs(self) do
    out[i] = tostring(n.msg)
  end
  return out
end

---Forget the messages so far (the list stays the same table).
function methods:clear()
  for i = #self, 1, -1 do
    self[i] = nil
  end
end

local META = { __index = methods }

---@return Testing.Kit.Notifications
return function()
  local kit = require("testing.kit")
  if not kit.active() then
    error(
      "testing.kit: notifications needs a case of the runner or a kit.scope(fn) around it, to put vim.notify back",
      2
    )
  end
  local list = setmetatable({}, META)
  kit.patch(vim, "notify", function(msg, level, opts)
    list[#list + 1] = { msg = msg, level = level, opts = opts }
  end)
  return list
end
