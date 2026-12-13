-- TESTS/testing/git_worktree_spec.lua -- `testing.git_worktree.main_checkout` reads the main checkout of a linked
-- worktree from the files git writes (absolute and relative links, CRLF), and is nil for a main checkout, a plain
-- folder, a bare repository and an unreadable link. `linked_main` and `git_agrees` (the decision of workspace trust:
-- files first, git only for a trusted main checkout) are covered with a real `git worktree add` by
-- trust_worktree_spec.

return function(H)
  local gw = require("testing.git_worktree")
  local eq = H.eq

  local base = vim.fs.normalize(vim.fn.fnamemodify(vim.fn.tempname(), ":p")) .. "-gw"
  vim.fn.mkdir(base, "p")

  ---@param path string
  ---@param text string
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  local ok_all, err = pcall(function()
    local main = base .. "/main"
    vim.fn.mkdir(main .. "/.git/worktrees/wt", "p")
    local wt = base .. "/wt"
    put(wt .. "/.git", "gitdir: " .. main .. "/.git/worktrees/wt\n")
    put(main .. "/.git/worktrees/wt/commondir", "../..\n")
    eq(gw.main_checkout(wt), main, "an absolute gitdir: the main checkout")

    -- relative links (`worktree.useRelativePaths`) and CRLF
    vim.fn.mkdir(main .. "/.git/worktrees/wt2", "p")
    local wt2 = base .. "/wt2"
    put(wt2 .. "/.git", "gitdir: ../main/.git/worktrees/wt2\r\n")
    put(main .. "/.git/worktrees/wt2/commondir", "../..\r\n")
    eq(gw.main_checkout(wt2), main, "relative links with CRLF: the main checkout")

    eq(gw.main_checkout(main), nil, "a main checkout (.git is a directory): nil")
    vim.fn.mkdir(base .. "/plain", "p")
    eq(gw.main_checkout(base .. "/plain"), nil, "a folder outside git: nil")
    eq(gw.main_checkout(main .. "/sub"), nil, "a subdirectory of a checkout: nil")

    -- a bare repository has no checkout of its own
    vim.fn.mkdir(base .. "/repo.git/worktrees/x", "p")
    local bare_wt = base .. "/bare-wt"
    put(bare_wt .. "/.git", "gitdir: " .. base .. "/repo.git/worktrees/x\n")
    put(base .. "/repo.git/worktrees/x/commondir", "../..\n")
    eq(gw.main_checkout(bare_wt), nil, "a worktree of a bare repository: nil")

    -- unreadable links
    local broken = base .. "/broken"
    put(broken .. "/.git", "gitdir: " .. base .. "/nowhere\n")
    eq(gw.main_checkout(broken), nil, "a gitdir without commondir: nil")
    put(broken .. "/.git", "not a link\n")
    eq(gw.main_checkout(broken), nil, "a .git file that is no gitdir link: nil")
    put(broken .. "/.git", "gitdir: " .. string.rep("x", gw.MAX_LINK_BYTES + 1) .. "\n")
    eq(gw.main_checkout(broken), nil, "an oversized .git file: nil")

    -- a symlink in the path (macOS: the temp folder `/var` is `/private/var`; Windows: a junction): main_checkout
    -- answers lexically in the spelling it was asked in, linked_main compares every side resolved
    local link = base .. "-link"
    local made = vim.uv.fs_symlink(base, link, { junction = true, dir = true })
    eq(made, true, "a symlink (junction) to the base")
    eq(
      gw.main_checkout(link .. "/wt2"),
      link .. "/main",
      "through a symlink, a relative link: the main checkout in the asked spelling"
    )
    eq(gw.main_checkout(link .. "/wt"), main, "through a symlink, an absolute link: as written")
    local trust = require("testing.trust")
    local is_win = require("testing.platform").is_windows()
    local paths = {
      key = trust.key,
      same = function(a, b)
        return is_win and a:lower() == b:lower() or a == b
      end,
    }
    put(main .. "/.git/worktrees/wt/gitdir", wt .. "/.git\n")
    put(main .. "/.git/worktrees/wt2/gitdir", "../../../../wt2/.git\n")
    local got = gw.linked_main(trust.key(link .. "/wt"), paths)
    eq(got, trust.key(main), "linked_main through a symlink: the resolved main checkout")
    got = gw.linked_main(trust.key(link .. "/wt2"), paths)
    eq(
      got,
      trust.key(main),
      "linked_main through a symlink, relative links: the resolved main checkout"
    )
    eq(
      gw.linked_main(trust.key(base .. "/plain"), paths),
      nil,
      "linked_main: a plain folder is none"
    )
  end)
  local link = base .. "-link"
  if not vim.uv.fs_unlink(link) then
    vim.uv.fs_rmdir(link)
  end
  vim.fn.delete(base, "rf")
  if not ok_all then
    error(err, 0)
  end
end
