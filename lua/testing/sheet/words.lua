---@module 'testing.sheet.words'
---@brief The check words of a sheet's child editor (`noted`, `text`, `on_screen`, `floats`, ...): one shared set in
---place of a `_helpers.lua` per repository. Their names, arguments and descriptions are data in
---`testing.sheet.catalog` (`WORDS`, `testing call steps`), which an editor offers as a dropdown.
---@description
--- In a sheet: `setup = { module = "testing.sheet.words" }` puts every word into the child's globals before step 1,
--- so `{ expect = "noted('saved')" }` reads as the dropdown wrote it. Without that nothing changes: a repository's own
--- `_helpers.lua` keeps its names. `require("testing.sheet.words").noted(...)` works without the globals too.
--- `setup({ only = { "noted", ... } })` installs only these; a global the child already has is left alone unless
--- `override = true`.

local M = {}

---The messages of `vim.notify` since `setup` (or the last `forget`).
---@type string[]
local notes = {}
local installed = false

local function install_notify()
  if installed then
    return
  end
  installed = true
  local original = vim.notify
  vim.notify = function(msg, level, opts)
    notes[#notes + 1] = tostring(msg)
    return original(msg, level, opts)
  end
end

---Whether a message so far holds `part` (plain): a `vim.notify` since `setup`, or one in `:messages`.
---@param part string
---@return boolean
function M.noted(part)
  for _, n in ipairs(notes) do
    if n:find(part, 1, true) then
      return true
    end
  end
  local ok, messages = pcall(vim.fn.execute, "messages")
  return ok and messages:find(part, 1, true) ~= nil
end

---Forget the messages so far (the notifications and `:messages`).
---@return true
function M.forget()
  notes = {}
  pcall(vim.api.nvim_command, "messages clear")
  return true
end

---The lines of a buffer (default the current one) as one string, joined by a newline.
---@param buf? integer
---@return string
function M.text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf or 0, 0, -1, false), "\n")
end

---Line `n` of the current buffer (default the cursor's line).
---@param n? integer
---@return string
function M.line(n)
  n = n or vim.api.nvim_win_get_cursor(0)[1]
  return vim.api.nvim_buf_get_lines(0, n - 1, n, false)[1] or ""
end

---The screen as text, one string per row (what the UI of the sheet's size shows).
---@return string[]
local function screen_rows()
  local rows = {}
  for r = 1, vim.o.lines do
    local cells = {}
    for c = 1, vim.o.columns do
      cells[#cells + 1] = vim.fn.screenstring(r, c)
    end
    rows[#rows + 1] = table.concat(cells)
  end
  return rows
end

---Whether the screen shows `part` (plain, within one row).
---@param part string
---@return boolean
function M.on_screen(part)
  for _, row in ipairs(screen_rows()) do
    if row:find(part, 1, true) then
      return true
    end
  end
  return false
end

---@return integer[]
local function float_wins()
  return vim.tbl_filter(function(w)
    return vim.api.nvim_win_get_config(w).relative ~= ""
  end, vim.api.nvim_tabpage_list_wins(0))
end

---How many floating windows the tab has.
---@return integer
function M.floats()
  return #float_wins()
end

---The text of the first floating window, lines joined by a newline ("" when there is none).
---@return string
function M.float_text()
  local w = float_wins()[1]
  if not w then
    return ""
  end
  return M.text(vim.api.nvim_win_get_buf(w))
end

---A new scratch buffer holding the given lines, the cursor on the first one.
---@param ... string
---@return true
function M.fresh(...)
  vim.cmd("enew!")
  vim.bo.buftype = "nofile"
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { ... })
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  return true
end

---`text` holds `part` (plain), or an error that shows the text (the failure line of the sheet names it).
---@param text any
---@param part string
---@return true
function M.has(text, part)
  if not tostring(text):find(part, 1, true) then
    error(("no %s in %s"):format(vim.inspect(part), vim.inspect(text)), 0)
  end
  return true
end

---`got == want` (deep for tables), or an error that says what came instead.
---@param got any
---@param want any
---@return true
function M.eq(got, want)
  if not vim.deep_equal(got, want) then
    error(("got %s, wanted %s"):format(vim.inspect(got), vim.inspect(want)), 0)
  end
  return true
end

---The words this module has, in the catalog's order.
---@return string[]
function M.names()
  local out = {}
  for _, w in ipairs(require("testing.sheet.catalog").WORDS) do
    out[#out + 1] = w.name
  end
  return out
end

---Put the words into the child's globals (`setup = { module = "testing.sheet.words" }` of a sheet) and start
---recording `vim.notify`.
---@param opts? { only?: string[], override?: boolean }
function M.setup(opts)
  opts = opts or {}
  install_notify()
  local names = type(opts.only) == "table" and opts.only or M.names()
  for _, name in ipairs(names) do
    local fn = M[name]
    if type(fn) ~= "function" then
      error(("testing.sheet.words: no word %s"):format(tostring(name)), 0)
    end
    if _G[name] == nil or opts.override == true then
      _G[name] = fn
    end
  end
end

return M
