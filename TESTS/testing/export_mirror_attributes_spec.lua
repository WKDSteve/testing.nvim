-- TESTS/testing/export_mirror_attributes_spec.lua -- `testing export --mirror` stops when the line that keeps the bytes
-- of the folder (`info/attributes` of the clone) cannot be written: at the write, or only at the close. Without it a
-- clone with `core.autocrlf` writes files that do not match the manifest's sums. Local repositories, no network.

---@diagnostic disable: duplicate-set-field, need-check-nil, return-type-mismatch
-- luacheck: ignore 122 (io.open is replaced for the length of the call and put back)

return function(H)
  local eq, has = H.eq, H.has
  local m = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/export_mirror_fixture.lua"
  ).new("export-mirror-attributes")
  local origin = m.bare("origin.git")
  local dir = m.clone(origin, "a", "laptop")

  local real_open = io.open
  local done, err = pcall(function()
    for _, fails in ipairs({ "write", "close" }) do
      local hit = false
      io.open = function(path, mode)
        if mode == "ab" and path:find("info/attributes", 1, true) then
          hit = true
          local function full()
            return nil, "No space left on device"
          end
          local function fine()
            return true
          end
          return {
            write = fails == "write" and full or fine,
            close = fails == "close" and full or fine,
          }
        end
        return real_open(path, mode)
      end
      local r = m.to(dir)
      io.open = real_open
      eq(hit, true, fails .. ": the attributes were to be written")
      eq(r.code, 3, fails .. ": a failure: " .. r.err)
      has(r.err, "No space left on device", fails .. ": with the reason")
      has(r.err, "nothing was written", fails .. ": and what it means")
      eq(vim.fn.isdirectory(dir .. "/laptop"), 0, fails .. ": no folder")
      eq(m.git(origin, "for-each-ref"), "", fails .. ": nothing pushed")
    end
    local r = m.to(dir)
    eq(r.code, 0, "once the disk has room: " .. r.err)
  end)
  io.open = real_open
  vim.fn.delete(m.base, "rf")
  assert(done, err)
end
