-- TESTS/testing/scaffold_keep_block_spec.lua -- `testing init --update` keeps each `testing:keep` block exactly once,
-- where it stood: also a block in the part of TESTS/minimal_init.lua that is carried over as a whole. Nothing of the
-- project runs.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end

  local scaffold = require("testing.scaffold")
  local update = require("testing.scaffold.update")
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-keep"
  local NOFMT = { format = { exe = false } }

  local function slurp(path)
    local fh = assert(io.open(path, "rb"))
    local s = fh:read("a")
    fh:close()
    return (s:gsub("\r\n", "\n"))
  end
  local function put(path, s)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local fh = assert(io.open(path, "wb"))
    fh:write(s)
    fh:close()
  end
  local function project(name)
    local root = base .. "/" .. name
    vim.fn.mkdir(root .. "/lua/" .. name:gsub("%.nvim$", ""), "p")
    eq(scaffold.init(root).errors, {}, name .. ": scaffold")
    return root
  end
  local function file(plan, rel)
    for _, f in ipairs(plan.files) do
      if f.rel == rel then
        return f
      end
    end
  end
  local function count(s, needle)
    local n, at = 0, 1
    while true do
      local from, to = s:find(needle, at, true)
      if not from then
        return n
      end
      n, at = n + 1, to + 1
    end
  end

  -- a block after the runtimepath part of minimal_init
  local root = project("gate.nvim")
  local path = root .. "/TESTS/minimal_init.lua"
  local block = table.concat({
    "-- testing:keep begin no swap files",
    "vim.o.swapfile = false",
    "-- testing:keep end",
  }, "\n")
  local tail = "return { root = root, deps = found }"
  local text = slurp(path)
  local from = assert(text:find(tail, 1, true))
  put(path, text:sub(1, from - 1) .. block .. "\n\n" .. text:sub(from))
  local f = file(update.plan(root, NOFMT), "TESTS/minimal_init.lua")
  eq(count(f.after, "vim.o.swapfile = false"), 1, "a block in the carried part is there once")
  eq(count(f.after, "testing:keep begin"), 1, "... with its markers once")
  eq(f.risks, {}, "... and nothing is held back")

  -- two blocks one after the other in scripts/test.sh
  local two = project("two.nvim")
  local sh = two .. "/scripts/test.sh"
  local first = "# testing:keep begin one\nONE=1\n# testing:keep end"
  local second = "# testing:keep begin two\nTWO=2\n# testing:keep end"
  local both =
    slurp(sh):gsub("(\nset %-euo pipefail\n)", "%1" .. first .. "\n" .. second .. "\n", 1)
  put(sh, both)
  f = file(update.plan(two, NOFMT), "scripts/test.sh")
  eq(f.risks, {}, "two blocks: both are placed")
  eq(f.changed, false, "two blocks: and the file is as it was")
  eq(f.after, both, "two blocks: byte for byte")

  vim.fn.delete(base, "rf")
end
