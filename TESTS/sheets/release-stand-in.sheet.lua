-- TESTS/sheets/release-stand-in.sheet.lua -- `:Testing release` as a person answers it, with a GitHub that is not there
-- (`_github_fixture.lua`): the choice of the repository has the one of the folder first, the review shows what the
-- stand-in for `gh` said, and the question has "Do not release" first. Enter and Esc release nothing: the list of
-- reviewed commits keeps its bytes and no `gh run rerun` is sent. The children `testing ci release ... --json` are the
-- real ones; the log of the stand-in proves that they called it, and what they asked.
-- The answer "release it" is not given here: its step has a spec with a fake child (`release_editor_spec`).

local HEAD = ("c0ffee12"):rep(5)
local OLDER = ("beefcafe"):rep(5)
local REVIEWED = ("abad1dea"):rep(5)

local steps = {
  {
    note = "a repository with origin owner/proj, a stand-in for gh, a list that knows another repository too",
    lua = ([==[
      local HEAD, OLDER, REVIEWED = %q, %q, %q
      local G = dofile(vim.fn.getcwd() .. "/TESTS/sheets/_github_fixture.lua")()
      _G.G = G
      G.commit("one", { ["README.md"] = { "# proj" } })
      _G.LIST = G.runner_root .. "/reviewed.json"
      local entry = { mode = "trusted", shas = { { sha = REVIEWED, at = 1 } } }
      vim.fn.writefile({ vim.json.encode({ v = 1, repos = { ["aaa/first"] = entry, ["owner/proj"] = entry } }) }, _G.LIST)
      _G.LIST_BEFORE = vim.fn.readblob(_G.LIST)
      local function commit(sha, message)
        return { sha = sha, commit = { message = message, author = { name = "Ada", date = "2026-12-01T10:00:00Z" } } }
      end
      G.answer({
        { prog = "gh", find = "api repos/owner/proj/commits?", out = { commit(HEAD, "stand-in: newest"), commit(OLDER, "stand-in: older") } },
        { prog = "gh", find = "api repos/owner/proj/commits/" .. HEAD, out = HEAD .. "\n" },
        { prog = "gh", find = "api repos/owner/proj/compare/" .. REVIEWED, out = {
          status = "ahead",
          total_commits = 1,
          commits = { commit(HEAD, "stand-in: newest") },
          files = {
            { filename = "lua/quiet.lua", status = "modified" },
            { filename = ".github/workflows/ci.yml", status = "modified" },
          },
        } },
      })
      vim.cmd.cd(vim.fn.fnameescape(G.root))
      _G.notes = {}
      vim.notify = function(msg)
        table.insert(_G.notes, tostring(msg))
      end
      function _G.declined()
        return #vim.tbl_filter(function(m)
          return m:find("nothing released", 1, true) ~= nil
        end, _G.notes)
      end
      ---The 1-based screen row that shows `s` (plain), nil when none does.
      function _G.row(s)
        vim.cmd.redraw()
        for r = 1, vim.o.lines do
          local cells = {}
          for c = 1, vim.o.columns do
            cells[c] = vim.fn.screenstring(r, c)
          end
          if table.concat(cells):find(s, 1, true) then
            return r
          end
        end
        return nil
      end
      ---Whether `a` stands on the screen above `b`.
      function _G.above(a, b)
        local ra, rb = _G.row(a), _G.row(b)
        return ra ~= nil and rb ~= nil and ra < rb
      end
      ---Whether nothing was released: the list is what it was, and gh was never told to run anything.
      function _G.untouched()
        if vim.fn.readblob(_G.LIST) ~= _G.LIST_BEFORE then
          return false
        end
        for _, call in ipairs(_G.G.calls("gh")) do
          if not call:find("^api repos/owner/proj/com") then
            return false
          end
        end
        return true
      end
      require("testing").setup({})
    ]==]):format(HEAD, OLDER, REVIEWED),
  },
  { expect = [[_G.G.is_stand_in("gh") and _G.G.is_stand_in("curl")]], note = "gh is the stand-in" },
}

local function add(step)
  steps[#steps + 1] = step
end

---One way through `:Testing release` up to the last question, then `answer`.
local function way(n, picker, answer, note)
  add({ input = ":Testing release<CR>", note = "start it (" .. picker .. ")" })
  add({
    wait = [[_G.above("owner/proj  (this folder)", "aaa/first") and _G.row("which repository?") ~= nil]],
    timeout = 60000,
    note = "the repository of this folder comes first, though aaa/first sorts before it",
  })
  add({ input = picker == "builtin" and "1<CR>" or "<CR>", note = "take the first" })
  add({
    wait = [[_G.above("stand-in: newest", "stand-in: older") and _G.row("which commit of owner/proj?") ~= nil]],
    timeout = 60000,
    note = "the commits are those of the stand-in, the newest first",
  })
  add({ input = picker == "builtin" and "1<CR>" or "<CR>", note = "take the newest" })
  add({
    wait = [[_G.above("Do not release", "Release it for the runner") and _G.row("release c0ffee12c0ff of owner/proj?") ~= nil]],
    timeout = 60000,
    note = "the question: do not release stands first",
  })
  add({
    expect = [[(function()
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[b].filetype == "testing-release" then
          local text = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
          local close, quiet = text:find(".github/workflows/ci.yml", 1, true), text:find("lua/quiet.lua", 1, true)
          return close ~= nil and quiet ~= nil and close < quiet and text:find("Not released", 1, true) == nil
        end
      end
      return false
    end)()]],
    note = "the review names the workflow first, then the other file",
  })
  add({ input = answer, note = note })
  add({
    wait = ("_G.declined() == %d"):format(n),
    timeout = 10000,
    note = "it says that nothing was released",
  })
  add({ expect = [[_G.untouched()]], note = "the list keeps its bytes, gh was only asked to read" })
  add({
    lua = [[for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.bo[b].filetype == "testing-release" then vim.api.nvim_buf_delete(b, { force = true }) end
    end]],
    note = "close the review",
  })
end

way(1, "builtin", "<CR>", "Enter alone on Neovim's own list")
way(2, "builtin", "<Esc>", "Esc")
add({
  lua = [[vim.ui.select = function(items, o, cb)
    require("lib.nvim.ui.kit.select").open({
      items = items,
      title = o.prompt,
      format_item = o.format_item,
      on_select = cb,
      on_cancel = function() cb(nil) end,
    })
  end]],
  note = "from here on a picker takes vim.ui.select: its Enter takes the entry the cursor is on, the first",
})
way(3, "picker", "<CR>", "Enter on the first entry of a picker")
way(4, "picker", "<Esc>", "Esc in the picker")
add({
  expect = [[(function()
    local calls = _G.G.calls("gh")
    -- per way: the commits, the full id and the comparison for the review
    return #calls == 12 or error("the stand-in got " .. #calls .. " calls: " .. table.concat(calls, " | "), 0)
  end)()]],
  note = "the stand-in was called: three questions in each of the four ways",
})

return {
  id = "testing.release-stand-in",
  feature = "testing.runner-guard",
  title = ":Testing release: this folder's repository first, Enter and Esc release nothing (a stand-in for gh)",
  task = "testing.nvim/testing-release-freigabe-assistent-im-editor-repo-commit-aen",
  engine = "rpc",
  prompts = "real",
  sizes = { { rows = 40, cols = 120 } },
  steps = steps,
}
