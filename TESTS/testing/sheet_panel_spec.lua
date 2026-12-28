-- TESTS/testing/sheet_panel_spec.lua -- `:Testing sheet step`: the panel over a real `testing sheets step` child with a
-- real child editor: what the buffer shows before and after a step, next, until, breakpoints, a failure with its
-- screen, the end, and that closing the buffer ends the run and leaves no editor behind.
-- @cache-allow time processes
---@diagnostic disable: missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local ok = H.ok
  local function has(lines, needle, msg)
    local text = type(lines) == "table" and table.concat(lines, "\n") or tostring(lines)
    return ok(text:find(needle, 1, true) ~= nil, msg .. " (got " .. text:sub(1, 900) .. ")")
  end
  local panel = require("testing.sheet.panel")

  local root = vim.fs.normalize(vim.fn.tempname()) .. "-panel"
  local function write(rel, text)
    local p = root .. "/" .. rel
    vim.fn.mkdir(vim.fs.dirname(p), "p")
    local f = assert(io.open(p, "wb"))
    f:write(text)
    f:close()
  end
  write("TESTS/minimal_init.lua", "vim.o.swapfile = false\n")
  write(
    "TESTS/sheets/walk.sheet.lua",
    ([[return {
  id = "panel.walk",
  title = "A walk",
  steps = {
    { lua = [=[vim.fn.writefile({ tostring(vim.fn.getpid()) }, %q)]=] },
    { lua = "vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'hello panel' })", note = "write the line" },
    { settle = 5000 },
    { expect = "vim.fn.getline(1) == 'hello panel'", note = "it is there" },
    { expect = "false", note = "this one fails" },
    { lua = "vim.g.never = 1", note = "never reached" },
  },
}
]]):format(root .. "/pid")
  )
  local env = { TESTING_AGENT = "0", TESTING_TRUST = "1" }

  local function lines_of(p)
    return vim.api.nvim_buf_get_lines(p.buf, 0, -1, false)
  end
  local function wait(what, cond)
    ok(vim.wait(60000, cond, 20), "in time: " .. what)
  end
  local function paused_at(p, n)
    wait("paused before step " .. n, function()
      return p.paused ~= nil and p.at == n
    end)
  end

  ---A process that was killed is gone a moment later, not in the same instant.
  local function gone(pid)
    vim.wait(10000, function()
      return vim.uv.kill(pid, 0) ~= 0
    end, 50)
    return vim.uv.kill(pid, 0) ~= 0
  end

  -- the option the editor is given for a buffer-local mapping and autocmd: "buffer" is deprecated in
  -- 0.13, which raises no notice for it, so the calls themselves are looked at
  local BUF_KEY = vim.fn.has("nvim-0.13") == 1 and "buf" or "buffer"
  local given = {}
  local set, create = vim.keymap.set, vim.api.nvim_create_autocmd
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.keymap.set = function(mode, lhs, rhs, opts)
    given[#given + 1] = opts
    return set(mode, lhs, rhs, opts)
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.api.nvim_create_autocmd = function(event, opts)
    given[#given + 1] = opts
    return create(event, opts)
  end
  local opened, p = pcall(panel.open, root, "walk", { env = env })
  vim.keymap.set, vim.api.nvim_create_autocmd = set, create
  assert(opened, p)
  local named = vim.tbl_filter(function(o)
    return o[BUF_KEY] == p.buf and (BUF_KEY == "buffer" or o.buffer == nil)
  end, given)
  ok(#given >= 3 and #named == #given, "every buffer-local call uses " .. BUF_KEY)
  ok(vim.bo[p.buf].filetype == "testing-sheet", "its filetype")
  ok(not vim.bo[p.buf].modifiable, "the buffer is for reading")
  paused_at(p, 1)
  local first = lines_of(p)
  has(first[1], "A walk  [rpc]", "the title and the engine")
  has(first[2], "paused before step 1 (80x24)", "where it stands")
  has(first[6], "write the line", "a step shows its note")
  ok(first[5]:find("▷", 1, true) ~= nil, "the next step is marked: " .. first[5])
  ok(not panel.until_step(p, 1), "until needs a later step")

  ok(panel.next(p), "next goes")
  ok(not panel.next(p), "... and a second one waits for the first")
  paused_at(p, 2)
  local pid = tonumber(vim.fn.readfile(root .. "/pid")[1])
  ok(vim.uv.kill(pid, 0) == 0, "the child editor runs while it is paused")
  has(lines_of(p)[5], "✓", "a finished step is ticked")

  panel.toggle_break(p, 4)
  has(lines_of(p)[8], "●", "a breakpoint shows")
  panel.toggle_break(p, 3)
  panel.toggle_break(p, 3)
  ok(lines_of(p)[7]:find("●", 1, true) == nil, "a second press takes it away")
  ok(panel.continue(p), "continue goes to the breakpoint")
  paused_at(p, 4)
  has(lines_of(p), "hello panel", "the child's screen as text in the tile")
  has(lines_of(p), "--- step 3, settle: 5000", "the tile of the last step")

  -- the cursor picks the tile
  vim.api.nvim_set_current_buf(p.buf) -- no UI here, so the panel opened no window of its own
  vim.api.nvim_win_set_cursor(0, { 6, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { [BUF_KEY] = p.buf })
  has(lines_of(p), "--- step 2, lua:", "the tile of the step under the cursor")

  ok(panel.until_step(p, 5), "until the failing step")
  paused_at(p, 5)
  panel.next(p)
  wait("the failure pauses", function()
    return p.paused == "failed"
  end)
  has(lines_of(p)[2], "step 5 failed", "says which")
  has(lines_of(p)[9], "✗", "a failed step is crossed")
  vim.api.nvim_win_set_cursor(0, { 9, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { [BUF_KEY] = p.buf })
  has(lines_of(p), "reason: got false", "the tile says why")
  panel.continue(p)
  wait("the end", function()
    return p.finished ~= nil
  end)
  has(lines_of(p)[2], "finished: fail", "the end")
  has(
    lines_of(p),
    "failed: 80x24 step 5, this one fails (expect false): got false",
    "the failure line"
  )
  ok(gone(pid), "after the end no child editor is left")
  wait("the process ends", function()
    return p.proc == nil
  end)
  ok(not panel.next(p), "after the end nothing goes")
  vim.api.nvim_buf_delete(p.buf, { force = true })

  -- a breakpoint of the panel holds in the next size too, which the child only knows if it was told. The steps are no
  -- `settle = 50`: that needs two quiet probes of the child within 50 ms, which a loaded machine does not give although
  -- the child has nothing to do (as sheet_session_spec, 4731549); the sheet tests the panel, not the speed of the
  -- machine. The first step makes each settle probe of the child slow (40 ms), and the run still goes through.
  write(
    "TESTS/sheets/sizes.sheet.lua",
    [[return {
  id = "panel.sizes",
  title = "Two sizes",
  sizes = { { rows = 24, cols = 80 }, { rows = 30, cols = 100 } },
  steps = {
    {
      lua = "vim.g.sheet_step = 1; local b = require('testing.child.rpc_boot'); local probe = b.settle_state; "
        .. "b.settle_state = function() vim.uv.sleep(40); return probe() end",
    },
    { lua = "vim.g.sheet_step = 2" },
  },
}
]]
  )
  local s = panel.open(root, "sizes", { env = env })
  paused_at(s, 1)
  panel.toggle_break(s, 2)
  ok(panel.continue(s), "on to the breakpoint")
  paused_at(s, 2)
  ok(panel.continue(s), "on to the same step of the next size")
  wait("the next size", function()
    return s.paused ~= nil and s.at == 2 and s.size == "100x30"
  end)
  panel.toggle_break(s, 2)
  ok(panel.continue(s), "a breakpoint taken away")
  wait("the end", function()
    return s.finished ~= nil
  end)
  vim.api.nvim_buf_delete(s.buf, { force = true })

  -- closing the buffer aborts
  local q = panel.open(root, "walk", { env = env })
  paused_at(q, 1)
  panel.next(q)
  paused_at(q, 2)
  local qpid = tonumber(vim.fn.readfile(root .. "/pid")[1])
  local proc = q.proc
  vim.api.nvim_buf_delete(q.buf, { force = true })
  local done = proc:wait(30000)
  ok(done.code == 3, "closing the buffer is an abort: exit " .. tostring(done.code))
  ok(gone(qpid), "... and leaves no child editor")

  -- a command that cannot run: the reason in the buffer
  local bad = panel.open(root, "no.such.sheet", { env = env })
  wait("the end of the process", function()
    return bad.proc == nil and bad.problem ~= nil
  end)
  has(lines_of(bad), "ended without a result: exit 2", "the exit code")
  has(lines_of(bad), "no sheet no.such.sheet", "and what it said")
  vim.api.nvim_buf_delete(bad.buf, { force = true })

  -- with a UI the panel opens a window of its own, 90 columns wide. Where Neovim has `nvim_win_resize` (0.13),
  -- `nvim_win_set_width` is deprecated and must not be called
  do
    local real_uis = vim.api.nvim_list_uis
    local real_set_width = vim.api.nvim_win_set_width
    local real_system = vim.system
    local columns = vim.o.columns
    vim.o.columns = 200
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.api.nvim_list_uis = function()
      return { {} }
    end
    if vim.api.nvim_win_resize then
      ---@diagnostic disable-next-line: duplicate-set-field
      vim.api.nvim_win_set_width = function()
        error("nvim_win_set_width is deprecated here")
      end
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.system = function()
      error("no process: only the window is looked at")
    end
    local with_ui, w = pcall(panel.open, root, "walk", { env = env })
    vim.api.nvim_list_uis = real_uis
    vim.api.nvim_win_set_width = real_set_width
    vim.system = real_system
    ok(with_ui, "the panel opens with a UI: " .. tostring(w))
    if with_ui then
      local win = vim.fn.bufwinid(w.buf)
      ok(win ~= -1, "it has a window")
      ok(win ~= -1 and vim.api.nvim_win_get_width(win) == 90, "90 columns wide")
      vim.api.nvim_buf_delete(w.buf, { force = true })
    end
    vim.o.columns = columns
  end

  -- trusted after the question: the run starts, and the refusal of the first start is gone from the buffer
  do
    local gate = require("testing.bindings.trust_prompt")
    local real_ask = gate.ask
    local tenv = { TESTING_AGENT = "0", TESTING_TRUST = "0", CI = "" }
    local asked
    local function fake_ask(_, answer)
      asked = true
      tenv.TESTING_TRUST = "1"
      answer(true)
    end
    gate.ask = fake_ask
    local t = panel.open(root, "walk", { env = tenv })
    paused_at(t, 1)
    gate.ask = real_ask
    if asked then
      ok(t.problem == nil, "after the question nothing is left of the refusal")
    end
    vim.api.nvim_buf_delete(t.buf, { force = true })
  end

  -- a newer schema is refused, an unknown event is not
  local f = { target = "x", marks = {}, breaks = {}, stderr = {}, running = false }
  panel.on_event(f, { schema = panel.SCHEMA, event = "ask", text = "later" })
  ok(f.problem == nil, "an unknown event is for a newer reader")
  panel.on_event(f, { schema = "testing-sheet-session/2", event = "start" })
  has(tostring(f.problem), "another schema", "a higher schema is refused")

  vim.fn.delete(root, "rf")
end
