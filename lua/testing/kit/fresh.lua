---@module 'testing.kit.fresh'
---@brief B6: load a module fresh, and unload it again when the case ends (docs/KIT.md).

---Is `key` the module `name`, or (with `prefix`) one below it (`name.x`)?
---@param key string
---@param name string
---@param prefix boolean
---@return boolean
local function covers(key, name, prefix)
  return key == name or (prefix and key:sub(1, #name + 1) == name .. ".")
end

---Unload `name` (with `opts.prefix` also every `name.*` module), `require` it again and return it. When the case
---ends, the modules it covers are unloaded again and the entries that were there before come back.
---@param name string
---@param opts? { prefix?: boolean }
---@return any module
return function(name, opts)
  if type(name) ~= "string" or name == "" or name:sub(-1) == "." then
    error("testing.kit: fresh(name, opts): name is a module name (no trailing .)", 2)
  end
  opts = opts or {}
  local kit = require("testing.kit")
  if not kit.active() then
    error(
      "testing.kit: fresh needs a case of the runner or a kit.scope(fn) around it, to unload the module again",
      2
    )
  end
  local prefix = opts.prefix == true
  local before = {}
  for key, value in pairs(package.loaded) do
    if type(key) == "string" and covers(key, name, prefix) then
      before[key] = value
    end
  end
  kit.defer(function()
    for key in pairs(package.loaded) do
      if type(key) == "string" and covers(key, name, prefix) then
        package.loaded[key] = nil
      end
    end
    for key, value in pairs(before) do
      package.loaded[key] = value
    end
  end)
  for key in pairs(before) do
    package.loaded[key] = nil
  end
  return require(name)
end
