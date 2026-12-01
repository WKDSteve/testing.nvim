---@module 'testing.kit.relpath'
---@brief Whether a path of a file tree stays inside its folder (`kit.tmpdir`, the `files` of a sheet).

local M = {}

---A path of the tree that stays inside the folder: relative, `/` only, no `..`, no drive, no empty segment. A path
---ending in `/` is a folder.
---@param rel any
---@return string|nil problem
function M.problem(rel)
  if type(rel) ~= "string" or rel == "" then
    return "a path is a non-empty string"
  end
  if rel:find("\\", 1, true) then
    return "paths use / only"
  end
  if rel:sub(1, 1) == "/" or rel:match("^%a:") then
    return "a path is relative to the folder"
  end
  local body = rel:gsub("/$", "")
  for seg in (body .. "/"):gmatch("([^/]*)/") do
    if seg == "" or seg == "." or seg == ".." then
      return "a path has no empty, . or .. segment"
    end
  end
  return nil
end

return M
