-- TESTS/testing/kit_fresh_spec.lua -- `kit.fresh(name, opts)` (B6): unload a module (with `prefix` its submodules too),
-- load it again, and when the case (or the kit.scope) ends unload what it covers and put the entries from before
-- back, also when it raised.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/child_support.lua")
  local assert_mod = require("testing.core.assert")
  local kit = require("testing.kit")

  -- a throwaway plugin on the package path: each load counts
  local root = S.new_root()
  S.write(
    root .. "/lua/kitfresh/init.lua",
    "_G.KITFRESH_LOADS = (_G.KITFRESH_LOADS or 0) + 1\nreturn { n = _G.KITFRESH_LOADS }\n"
  )
  S.write(root .. "/lua/kitfresh/sub.lua", "return { sub = true }\n")
  local saved_path = package.path
  package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

  _G.KITFRESH_LOADS = 0
  local first = require("kitfresh")
  local sub = require("kitfresh.sub")
  eq(first.n, 1)

  kit.scope(function()
    local again = kit.fresh("kitfresh")
    eq(again.n, 2, "loaded again")
    ok(require("kitfresh") == again, "require gives the fresh one inside the case")
    ok(require("kitfresh.sub") == sub, "without prefix the submodules stay")
  end)
  ok(require("kitfresh") == first, "the scope ended: the entry from before is back")

  kit.scope(function()
    kit.fresh("kitfresh", { prefix = true })
    ok(require("kitfresh.sub") ~= sub, "with prefix the submodules load fresh too")
  end)
  ok(require("kitfresh.sub") == sub, "and are back afterwards")

  -- a module that was not loaded before is unloaded again; also after an error, and on a case of the runner
  package.loaded["kitfresh"] = nil
  ok(not pcall(kit.scope, function()
    kit.fresh("kitfresh")
    error("the case raises")
  end))
  eq(package.loaded["kitfresh"], nil, "unloaded again after an error")
  local a = assert_mod.new({ kit = true })
  a.begin_case({ file = "x", name = "fresh" })
  kit.fresh("kitfresh")
  ok(package.loaded["kitfresh"] ~= nil)
  a.end_case()
  eq(package.loaded["kitfresh"], nil, "the case ended: unloaded again")

  ok(not pcall(kit.fresh, ""), "a name is needed")
  ok(not pcall(kit.fresh, "kitfresh."), "no trailing dot")
  local okm, errm = pcall(kit.scope, function()
    kit.fresh("kitfresh_does_not_exist")
  end)
  ok(
    not okm and tostring(errm):find("kitfresh_does_not_exist", 1, true),
    "a module that cannot load raises"
  )

  package.path = saved_path
  package.loaded["kitfresh"] = nil
  package.loaded["kitfresh.sub"] = nil
  _G.KITFRESH_LOADS = nil

  -- without a runner and without a scope: refused
  local script = root .. "/standalone.lua"
  S.write(
    script,
    table.concat({
      ("local repo = %q"):format(S.repo),
      'package.path = repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;" .. package.path',
      'local kit = require("testing.kit")',
      "local ok1, e1 = pcall(kit.fresh, 'testing.kit')",
      "io.write(tostring(ok1), '|', tostring(e1):find('fresh needs a case', 1, true) and 'said' or tostring(e1), '\\n')",
    }, "\n")
  )
  local res = vim
    .system(
      { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", script },
      { text = true }
    )
    :wait()
  has(((res.stdout or "") .. (res.stderr or "")):gsub("\r", ""), "false|said\n")
  S.cleanup()
end
