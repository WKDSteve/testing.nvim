---@module 'testing.kit.tmpdir'
---@brief `kit.tmpdir(tree?)`: a temporary folder with files from a table, gone when the case ends (docs/KIT.md, B1).

local bad_path = require("testing.kit.relpath").problem

---@param path string
---@param text string
local function write(path, text)
  local f, err = io.open(path, "wb")
  if not f then
    error(("testing.kit: tmpdir cannot write %s: %s"):format(path, tostring(err)), 0)
  end
  f:write(text)
  f:close()
end

---A temporary folder, its real path with `/`. `tree` maps a relative path to its content: a string (written as it
---is), a list of lines (each ends with a newline, as `writefile` writes them), or, for a path ending in `/`, an empty
---folder (the value is ignored). Folders on the way are made. The folder is removed when the case ends (`kit.defer`).
---@param tree? table<string, string|string[]|true>
---@return string dir
return function(tree)
  local kit = require("testing.kit")
  if tree ~= nil and type(tree) ~= "table" then
    error("testing.kit: tmpdir(tree) takes a table of path -> content", 2)
  end
  local paths = {}
  for rel, content in pairs(tree or {}) do
    local problem = bad_path(rel)
    if problem then
      error(("testing.kit: tmpdir: %s (%s)"):format(problem, tostring(rel)), 2)
    end
    local is_dir = rel:sub(-1) == "/"
    if not is_dir and type(content) ~= "string" and type(content) ~= "table" then
      error(
        ("testing.kit: tmpdir: the content of %s is a string or a list of lines"):format(rel),
        2
      )
    end
    paths[#paths + 1] = rel
  end
  -- nothing is made that nothing would remove
  if not kit.active() then
    error(
      "testing.kit: tmpdir needs a case of the runner or a kit.scope(fn) around it, to remove the folder again",
      2
    )
  end
  local made = vim.fn.tempname()
  vim.fn.mkdir(made, "p")
  local dir = (vim.uv.fs_realpath(made) or made):gsub("\\", "/"):gsub("/+$", "")
  kit.defer(function()
    vim.fn.delete(dir, "rf")
  end)
  table.sort(paths)
  for _, rel in ipairs(paths) do
    local path = dir .. "/" .. rel:gsub("/$", "")
    if rel:sub(-1) == "/" then
      vim.fn.mkdir(path, "p")
    else
      vim.fn.mkdir(vim.fs.dirname(path), "p")
      local content = (tree or {})[rel]
      if type(content) == "table" then
        content = #content > 0 and (table.concat(content, "\n") .. "\n") or ""
      end
      -- checked above: a path without a trailing / holds a string or a list of lines
      ---@cast content string
      write(path, content)
    end
  end
  return dir
end
