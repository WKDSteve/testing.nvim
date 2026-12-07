-- TESTS/testing/kit_buf_spec.lua -- `kit.buf(lines, opts)` and `kit.lines(buf)` (B7): a scratch buffer with lines,
-- filetype, name and cursor, wiped when the case (or the kit.scope) ends, also when it raised.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/child_support.lua")
  local assert_mod = require("testing.core.assert")
  local kit = require("testing.kit")

  local before = vim.api.nvim_get_current_buf()
  local made, other
  kit.scope(function()
    made = kit.buf(
      { "# Title", "", "text" },
      { ft = "markdown", cursor = { 3, 1 }, name = "kit-buf-spec.md" }
    )
    eq(vim.api.nvim_get_current_buf(), made, "the current buffer")
    eq(kit.lines(), { "# Title", "", "text" }, "lines of the current buffer")
    eq(kit.lines(made), { "# Title", "", "text" })
    eq(vim.bo[made].filetype, "markdown")
    eq(vim.bo[made].buftype, "nofile", "a scratch buffer: no file")
    eq(vim.bo[made].swapfile, false)
    eq(vim.api.nvim_win_get_cursor(0), { 3, 1 })
    has(vim.api.nvim_buf_get_name(made), "kit-buf-spec.md")
    other = kit.buf(nil, { current = false })
    eq(vim.api.nvim_get_current_buf(), made, "current = false leaves the window alone")
    eq(kit.lines(other), { "" }, "no lines: an empty buffer")
  end)
  ok(
    not vim.api.nvim_buf_is_valid(made) and not vim.api.nvim_buf_is_valid(other),
    "the scope ended: wiped"
  )
  ok(vim.api.nvim_buf_is_valid(before), "the buffer from before is still there")

  local raised_in
  ok(not pcall(kit.scope, function()
    raised_in = kit.buf({ "x" })
    error("the case raises")
  end))
  ok(not vim.api.nvim_buf_is_valid(raised_in), "wiped after an error")

  local a = assert_mod.new({ kit = true })
  a.begin_case({ file = "x", name = "buf" })
  local in_case = kit.buf({ "y" })
  a.end_case()
  ok(not vim.api.nvim_buf_is_valid(in_case), "the case ended: wiped")

  local count = #vim.api.nvim_list_bufs()
  ok(not pcall(kit.buf, "x"), "lines is a list")
  -- a wrong value on purpose
  ---@type any
  local not_a_pair = 3
  ok(not pcall(kit.buf, {}, { cursor = not_a_pair }), "cursor is { row, col }")
  ok(
    not pcall(kit.buf, {}, { cursor = { 1, 0 }, current = false }),
    "a cursor needs the current window"
  )
  eq(#vim.api.nvim_list_bufs(), count, "nothing made for refused arguments")

  -- without a runner and without a scope: refused
  local root = S.new_root()
  local script = root .. "/standalone.lua"
  S.write(
    script,
    table.concat({
      ("local repo = %q"):format(S.repo),
      'package.path = repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;" .. package.path',
      'local kit = require("testing.kit")',
      "local n = #vim.api.nvim_list_bufs()",
      "local ok1, e1 = pcall(kit.buf, { 'x' })",
      "io.write(tostring(ok1), '|', tostring(e1):find('buf needs a case', 1, true) and 'said' or tostring(e1),",
      "  '|', tostring(#vim.api.nvim_list_bufs() == n), '\\n')",
    }, "\n")
  )
  local res = vim
    .system(
      { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", script },
      { text = true }
    )
    :wait()
  has(((res.stdout or "") .. (res.stderr or "")):gsub("\r", ""), "false|said|true\n")
  S.cleanup()
end
