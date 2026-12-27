-- TESTS/testing/scaffold_link_outside_spec.lua -- `testing init --force` and `init --update --write` replace no file
-- through a link that leads out of the repository: that file is someone else's, and no check of this repository sees it.

---@diagnostic disable: need-check-nil

return function(H)
  local eq, has = H.eq, H.has
  local scaffold = require("testing.scaffold")
  local update = require("testing.scaffold.update")
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-scaffold-link"
  local mine = "my own file\n"

  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function slurp(path)
    local f = assert(io.open(path, "rb"))
    local text = f:read("*a")
    f:close()
    return text
  end

  local done, err = pcall(function()
    local outside = base .. "/outside"
    put(outside .. "/test.sh", mine)
    put(outside .. "/minimal_init.lua", mine)

    -- a linked file, and a linked folder
    local root = base .. "/repo"
    put(root .. "/lua/repo/init.lua", "return {}\n")
    vim.fn.mkdir(root .. "/scripts", "p")
    if not vim.uv.fs_symlink(outside .. "/test.sh", root .. "/scripts/test.sh") then
      print("n/a  no symbolic links here")
      return
    end
    assert(vim.uv.fs_symlink(outside, root .. "/TESTS", { dir = true }))

    local r = scaffold.init(root, { force = true })
    eq(slurp(outside .. "/test.sh"), mine, "init --force: the linked file is as it was")
    eq(
      slurp(outside .. "/minimal_init.lua"),
      mine,
      "init --force: the file behind the linked folder too"
    )
    local said = table.concat(r.errors, "\n")
    has(said, "scripts/test.sh", "init --force: the linked file is named")
    has(said, "TESTS/minimal_init.lua", "init --force: and the one behind the folder")
    has(said, "outside the repository", "with the reason")
    eq(vim.tbl_contains(r.replaced, "scripts/test.sh"), false, "not reported as replaced")

    local plan = update.plan(root, { format = { exe = false } })
    eq(plan.errors, {}, "update: the plan")
    local written, errors, held = update.apply(plan, { force = true, force_comments = true })
    eq(slurp(outside .. "/test.sh"), mine, "update: the linked file is as it was")
    eq(slurp(outside .. "/minimal_init.lua"), mine, "update: the file behind the linked folder too")
    eq(written, {}, "update: nothing reported as written")
    eq(errors, {}, "update: held, not an error")
    local whys = vim.tbl_map(function(h)
      return h.rel .. ": " .. h.why
    end, held)
    has(table.concat(whys, "\n"), "outside the repository", "update: and why")

    -- a link that stays inside the repository is written through, as before
    local inside = base .. "/inside"
    put(inside .. "/lua/inside/init.lua", "return {}\n")
    put(inside .. "/shared/test.sh", mine)
    vim.fn.mkdir(inside .. "/scripts", "p")
    -- a relative target with "/" is a dead link on Windows
    local sep = package.config:sub(1, 1)
    local target = table.concat({ "..", "shared", "test.sh" }, sep)
    assert(vim.uv.fs_symlink(target, inside .. "/scripts/test.sh"))
    r = scaffold.init(inside, { force = true })
    eq(r.errors, {}, "a link inside: no error")
    eq(slurp(inside .. "/shared/test.sh") ~= mine, true, "a link inside: its target is written")
  end)
  -- the links go first: a recursive delete must not follow them
  vim.uv.fs_unlink(base .. "/repo/TESTS")
  vim.fn.delete(base, "rf")
  assert(done, err)
end
