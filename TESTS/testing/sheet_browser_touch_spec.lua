-- TESTS/testing/sheet_browser_touch_spec.lua -- a browser sheet with `touch = true` runs on a phone-like touch screen
-- (`(pointer: coarse)`, `(hover: none)`, touch events) and has a `tap` step; without the field it stays a mouse page.
-- The shape check runs everywhere; the real page where node, playwright-core and chromium exist.
-- @cache-allow time processes
---@diagnostic disable: missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local ok = H.ok
  local sheet = require("testing.sheet")
  local browser = require("testing.sheet.browser")

  local function check(extra, steps)
    return sheet.validate(vim.tbl_extend("force", {
      id = "t.touch",
      title = "t",
      engine = "browser",
      steps = steps or { { open = "page.html" } },
    }, extra or {}))
  end

  -- 1. the shape ----------------------------------------------------------------------------------------------------
  local s, err = check(
    { touch = true },
    { { open = "page.html" }, { tap = "#b" }, { tap = { role = "button", name = "Go" } } }
  )
  ok(s ~= nil, "touch = true with tap steps loads: " .. tostring(err))
  s, err = check({ touch = "yes" })
  ok(s == nil, "touch must be a boolean: " .. tostring(err))
  s, err = check({ touch = true, device = "android" })
  ok(
    s == nil and tostring(err):find("device", 1, true),
    "touch does not go with device: " .. tostring(err)
  )
  s, err = sheet.validate({
    id = "t.pty",
    title = "t",
    engine = "pty",
    touch = true,
    steps = { { keys = "x" } },
  })
  ok(s == nil, "touch belongs to a browser sheet: " .. tostring(err))
  s, err = check({ touch = true }, { { open = "page.html" }, { tap = "" } })
  ok(
    s == nil and tostring(err):find("must not be empty", 1, true),
    "an empty tap target is refused: " .. tostring(err)
  )
  ok(vim.tbl_contains(sheet.ACTIONS, "tap"), "tap is a step of the catalog")
  ok(
    sheet.ENGINE_ACTIONS.browser.tap and not sheet.ENGINE_ACTIONS.rpc.tap,
    "tap is a browser step only"
  )

  -- 2. the plan carries the field only when it is set ----------------------------------------------------------------
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-browser-touch"
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  put(base .. "/.testing.lua", "return { plugin = 'x' }\n")
  put(
    base .. "/page.html",
    [[<!doctype html><html><head><title>t</title></head><body>
<button id="b" onclick="document.getElementById('out').textContent = 'tapped'">Go</button>
<p id="out"></p>
<script>
  window.touchSeen = false
  document.addEventListener('touchstart', () => { window.touchSeen = true })
</script></body></html>]]
  )
  put(base .. "/pw/node_modules/playwright-core/package.json", '{"name":"playwright-core"}')
  local function planned(touch)
    local seen
    sheet.run(assert(check(touch and { touch = true } or {})), {
      root = base,
      node = "node",
      playwright_dir = base .. "/pw",
      run = function(argv)
        seen = vim.json.decode(table.concat(vim.fn.readfile(argv[#argv]), "\n"))
        return {
          code = 0,
          stdout = vim.json.encode({ failures = {}, shots = {}, steps = {} }),
          stderr = "",
        }
      end,
    })
    return seen
  end
  ok(planned(true).touch == true, "the plan of a touch sheet says touch")
  ok(planned(false).touch == nil, "the plan of a plain sheet has no touch field")

  -- 3. a real page ---------------------------------------------------------------------------------------------------
  local pw_dir = browser.playwright_dir(
    vim.fs.dirname(
      vim.fs.dirname(
        vim.fs.dirname(
          vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
        )
      )
    )
  )
  local touch_steps = {
    { open = "page.html" },
    { expect = "matchMedia('(pointer: coarse)').matches", note = "coarse pointer" },
    { expect = "matchMedia('(hover: none)').matches", note = "no hover" },
    { expect = "'ontouchstart' in window", note = "touch events exist" },
    { tap = "#b" },
    {
      expect = "document.getElementById('out').textContent === 'tapped'",
      note = "the tap clicked",
    },
    { expect = "window.touchSeen === true", note = "a touchstart came" },
  }
  local real = sheet.run(
    assert(check({ touch = true }, touch_steps)),
    { root = base, playwright_dir = pw_dir }
  )
  if real.status == "skip" then
    print("n/a  " .. tostring(real.skipped) .. ": the real page is skipped")
    vim.fn.delete(base, "rf")
    return
  end
  ok(real.ok, "the touch page: " .. table.concat(real.failures, "; "))

  -- without the field: a mouse page, as before
  local mouse = sheet.run(
    assert(check({}, {
      { open = "page.html" },
      { expect = "matchMedia('(pointer: fine)').matches", note = "fine pointer" },
      { expect = "!('ontouchstart' in window)", note = "no touch events" },
      { click = "#b" },
      { expect = "window.touchSeen === false", note = "a click is no touch" },
    })),
    { root = base, playwright_dir = pw_dir }
  )
  ok(mouse.ok, "the mouse page: " .. table.concat(mouse.failures, "; "))

  -- a tap on a page without touch support is a red step that says so (no silent click)
  local notouch = sheet.run(
    assert(check({}, { { open = "page.html" }, { tap = "#b" } })),
    { root = base, playwright_dir = pw_dir }
  )
  ok(
    not notouch.ok and tostring(notouch.failures[1]):find("tap", 1, true) ~= nil,
    "a tap without touch = true is red: " .. vim.inspect(notouch.failures)
  )

  vim.fn.delete(base, "rf")
end
