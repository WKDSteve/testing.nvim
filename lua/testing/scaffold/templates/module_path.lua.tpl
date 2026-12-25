-- The working directory can be a repository nobody trusts, so no module comes from there: the relative entries leave
-- the search paths before the first `require` (testing.module_path; the same lines in every script).
local search = { path = package.path, cpath = package.cpath }
do
  local windows = package.config:sub(1, 1) == "\\"
  local function absolute(entry)
    if windows then
      return entry:find("^%a:[/\\]") ~= nil or entry:find("^[/\\][/\\][^/\\]") ~= nil
    end
    return entry:sub(1, 1) == "/"
  end
  local function filter(text, separator)
    local kept, all = {}, true
    for entry in text:gmatch("[^" .. separator .. "]+") do
      if absolute(entry) then
        kept[#kept + 1] = entry
      else
        all = false
      end
    end
    return table.concat(kept, separator), all
  end
  package.path, package.cpath = filter(search.path, ";"), filter(search.cpath, ";")
  for _, option in ipairs({ "runtimepath", "packpath" }) do
    -- a comma in a directory name is written `\,`
    local text, all = filter(vim.o[option]:gsub("\\,", "\1"), ",")
    if not all then
      vim.o[option] = text:gsub("\1", "\\,")
    end
  end
end
