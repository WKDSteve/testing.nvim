-- TESTS/testing/conformance_module_path_spec.lua -- the static rule MODPATH-01 (`testing.conformance.rules.module_path`):
-- a script that carries the lines of the template has them unchanged and before its first `require`. A script without
-- them is left alone. The scripts of this repository are compared with the template too.

return function(H)
  local eq = H.eq
  local rule = require("testing.conformance.rules.module_path")
  local template = rule.template()

  ---@param text string
  ---@return string|nil `<line> <kind>`
  local function scan(text)
    local hit = rule.scan(text, template)
    return hit and ("%d %s"):format(hit.line, hit.kind) or nil
  end

  local head = "-- a script; it may say require('x') here\n\n"
  local tail = '\nlocal m = require("m")\n'
  eq(scan(head .. template .. tail), nil, "a copy before the first require")
  eq(scan((head .. template .. tail):gsub("\n", "\r\n")), nil, "with the line ends of Windows")
  eq(scan(head .. tail), nil, "a script without the lines is not reported")
  eq(
    scan(template .. "\nlocal required = 1\n"),
    nil,
    "a script that loads nothing, with a longer name"
  )
  eq(scan('local m = require("m")\n' .. template), "1 late", "a require before them")
  eq(scan("local ok = pcall(require, 'm')\n" .. template), "1 late", "with pcall as well")
  local _, lines = template:match("^(.-)local search"):gsub("\n", "")
  for name, change in pairs({
    ["one option less"] = { '"runtimepath", "packpath"', '"runtimepath"' },
    ["another test for Windows"] = { [["^%a:[/\\]"]], [["^%a:"]] },
    ["cut short"] = { template:sub(-40), "" },
  }) do
    local from, to = template:find(change[1], 1, true)
    assert(from, name)
    local text = template:sub(1, from - 1) .. change[2] .. template:sub(to + 1)
    eq(scan(head .. text .. tail), (lines + 3) .. " differs", name)
  end

  local function run(sources)
    ---@diagnostic disable-next-line: missing-fields
    return assert(rule.rules[1].run({
      sources = function(dir)
        return sources[dir] or {}
      end,
    }))
  end
  local bad = (template:gsub("packpath", "path"))
  local items = run({
    scripts = { { rel = "scripts/a.lua", text = bad }, { rel = "scripts/b.lua", text = template } },
    lua = { { rel = "lua/a.lua", text = bad } },
  })
  eq(#items, 1, "the scripts are read, and only they")
  eq({ items[1].file, items[1].level }, { "scripts/a.lua", "warn" }, "an item")
  H.has(items[1].message, "module_path.lua.tpl", "the message names the original")

  local own, carry = require("testing.deps").self_dir() .. "/scripts", {}
  for name in vim.fs.dir(own) do
    if name:find("%.lua$") then
      local f = assert(io.open(own .. "/" .. name, "rb"))
      local text = f:read("*a"):gsub("\r\n", "\n")
      f:close()
      eq(scan(text), nil, name .. ": as in the template")
      carry[#carry + 1] = text:find(template, 1, true) and name or nil
    end
  end
  table.sort(carry)
  eq(carry, { "bench-median.lua", "mcp.lua", "testing.lua" }, "the scripts that carry it")

  local armed = require("testing.conformance.rules").index()["MODPATH-01"]
  H.ok(armed, "K15 runs the rule")
  eq(armed.severity, "recommended", "it fails no gate")
end
