---@module 'testing.kit.buf'
---@brief B7: a scratch buffer with lines, gone when the case ends (docs/KIT.md).

local M = {}

---A scratch buffer (no file, no swap file) holding `lines`; by default the current buffer, with the cursor on
---`opts.cursor`. `opts.ft` sets the filetype (its autocommands run), `opts.name` a name (no file is written). The buffer
---is wiped when the case ends.
---@param lines? string[]
---@param opts? { ft?: string, name?: string, cursor?: integer[], current?: boolean }
---@return integer buf
function M.buf(lines, opts)
  if lines ~= nil and type(lines) ~= "table" then
    error("testing.kit: buf(lines, opts): lines is a list of strings", 2)
  end
  opts = opts or {}
  if opts.cursor ~= nil and (type(opts.cursor) ~= "table" or #opts.cursor ~= 2) then
    error("testing.kit: buf: cursor is { row, col } (row from 1, col from 0)", 2)
  end
  if opts.cursor ~= nil and opts.current == false then
    error("testing.kit: buf: a cursor needs the buffer in the current window (current = true)", 2)
  end
  local kit = require("testing.kit")
  if not kit.active() then
    error(
      "testing.kit: buf needs a case of the runner or a kit.scope(fn) around it, to wipe the buffer again",
      2
    )
  end
  local buf = vim.api.nvim_create_buf(false, true)
  kit.defer(function()
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end)
  if lines and #lines > 0 then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  end
  if opts.name then
    vim.api.nvim_buf_set_name(buf, opts.name)
  end
  if opts.current ~= false then
    vim.api.nvim_set_current_buf(buf)
  end
  if opts.ft then
    vim.bo[buf].filetype = opts.ft
  end
  if opts.cursor then
    vim.api.nvim_win_set_cursor(0, opts.cursor)
  end
  return buf
end

---All lines of a buffer (default: the current one).
---@param buf? integer
---@return string[]
function M.lines(buf)
  return vim.api.nvim_buf_get_lines(buf or 0, 0, -1, false)
end

return M
