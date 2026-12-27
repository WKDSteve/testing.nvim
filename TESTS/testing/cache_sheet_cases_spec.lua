-- TESTS/testing/cache_sheet_cases_spec.lua -- `testing.sheet.files` of a `sheets` folder also runs the editor cases
-- of the folder next to it (`cases/*.case.json`), so a spec that names only the sheets has those cases in its cache
-- key too. A changed, added or removed case must change the key.

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local cache = require("testing.cache")
  local hash = require("testing.cache.hash")

  local root = vim.fs.normalize(vim.fn.tempname()) .. "-cases"
  local function put(rel, text)
    vim.fn.mkdir(vim.fs.dirname(root .. "/" .. rel), "p")
    local fh = assert(io.open(root .. "/" .. rel, "wb"))
    fh:write(text)
    fh:close()
  end
  -- the two ways a plugin's spec names its sheets: the declared input of the template, and only the folder in the code
  put(
    "TESTS/declared_spec.lua",
    "-- @cache-inputs TESTS/sheets/\nreturn function(H) H.ok(true, 'x') end\n"
  )
  put(
    "TESTS/literal_spec.lua",
    'return function(H) H.ok(vim.fn.readdir("TESTS/sheets") ~= nil, "x") end\n'
  )
  put("TESTS/plain_spec.lua", "return function(H) H.ok(true, 'x') end\n")
  put("TESTS/sheets/a.sheet.lua", "return {}\n")

  local cdir = vim.fs.normalize(vim.fn.tempname())
  local function key_of(file)
    local k, why = cache.key({ file = file }, {
      root = root,
      cache_dir = cdir,
      dep_roots = {},
      runner_version = "runner-1",
      nvim = "0.12.0-test",
      config_digest = "cfg-1",
      dialect = "a",
      env_names = {},
      environ = function()
        return {}
      end,
      hasher = hash.new(),
    })
    ok(k ~= nil, file .. " has a key: " .. tostring(why))
    return k
  end

  for _, file in ipairs({ "TESTS/declared_spec.lua", "TESTS/literal_spec.lua" }) do
    vim.fn.delete(root .. "/TESTS/cases", "rf")
    local none = key_of(file)
    put("TESTS/cases/float.case.json", '{"v":1}\n')
    local one = key_of(file)
    ok(one ~= none, file .. ": the first case changes the key")
    put("TESTS/cases/float.case.json", '{"v":2}\n')
    local changed = key_of(file)
    ok(changed ~= one, file .. ": a changed case changes the key")
    put("TESTS/cases/other.case.json", "{}\n")
    ok(key_of(file) ~= changed, file .. ": an added case changes the key")
  end

  local plain = key_of("TESTS/plain_spec.lua")
  put("TESTS/cases/float.case.json", '{"v":3}\n')
  eq(key_of("TESTS/plain_spec.lua"), plain, "a spec that does not name the sheets is not touched")

  vim.fn.delete(root, "rf")
end
