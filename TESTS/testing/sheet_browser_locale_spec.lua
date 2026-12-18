-- TESTS/testing/sheet_browser_locale_spec.lua -- the language of the browser (testing.sheet.browser, `locale`): a scan and
-- a run of the same repository start the browser in the same language, `sheets.browser.locale` of `.testing.lua` or
-- `en-US`, never the machine's. The plan of a run and of a scan carry it; on a real page that reads `navigator.language`
-- the target a scan finds is the target a run finds.
-- @cache-allow time processes
---@diagnostic disable: missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local sheet = require("testing.sheet")
  local browser = require("testing.sheet.browser")
  local scan = require("testing.sheet.scan")

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-browser-locale"
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function project(name, locale)
    local root = base .. "/" .. name
    put(
      root .. "/.testing.lua",
      ("return { plugin = 'x', sheets = { browser = { %s } } }\n"):format(
        locale and ("locale = '" .. locale .. "'") or ""
      )
    )
    -- the text of the page is in the language of the browser
    put(
      root .. "/page.html",
      [[<!doctype html><html><head><title>t</title></head><body><button id="b">?</button>
<script>document.getElementById('b').textContent = navigator.language.slice(0, 2) === 'de' ? 'Speichern' : 'Save'</script>
</body></html>]]
    )
    return root
  end

  ---The plan file a fake runner is handed: `{ plan = <decoded>, argv = argv }` (the file is gone after the call).
  local function capture()
    local seen = {}
    return seen,
      function(argv)
        local path = argv[#argv]
        seen.plan = vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
        return {
          code = 0,
          stdout = vim.json.encode({ url = "x", title = "t", elements = {}, problems = {} }),
          stderr = "",
        }
      end
  end

  local pw = browser.playwright_dir(
    vim.fs.dirname(
      vim.fs.dirname(
        vim.fs.dirname(
          vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
        )
      )
    )
  )
  local fake_pw = base .. "/pw"
  put(fake_pw .. "/node_modules/playwright-core/package.json", '{"name":"playwright-core"}')

  -- 1. the plan of a scan and of a run carries the language -------------------------------------------------------------
  eq(browser.locale_for({}), "en-US", "locale_for: a fixed default")
  eq(browser.locale_for({ locale = "  " }), "en-US", "locale_for: blank is the default")
  eq(browser.locale_for({ locale = "de-DE" }), "de-DE", "locale_for: the caller's")

  for _, case in ipairs({
    { "plain", nil, "en-US" },
    { "german", "de-DE", "de-DE" },
  }) do
    local root = project(case[1], case[2])
    local seen, run = capture()
    browser.scan(root, {
      open = "page.html",
      size = { cols = 800, rows = 600 },
      node = "node",
      playwright_dir = fake_pw,
      run = run,
    })
    eq(seen.plan and seen.plan.locale, case[3], case[1] .. ": the scan plan names the language")

    seen, run = capture()
    sheet.run(
      assert(sheet.validate({
        id = "p",
        title = "p",
        engine = "browser",
        steps = { { open = "page.html" } },
      })),
      { root = root, node = "node", playwright_dir = fake_pw, run = run }
    )
    eq(
      seen.plan and seen.plan.locale,
      case[3],
      case[1] .. ": the plan of a run names the same language"
    )
  end

  -- 2. a real page that reads navigator.language: scan and run find the same target ---------------------------------------
  local function scan_doc(root)
    local out, err = {}, {}
    local code = scan.main({ "--open", "page.html", "--root", root }, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
    }, {
      scan = function(r, opts)
        opts.playwright_dir = pw
        return browser.scan(r, opts)
      end,
    })
    return code, table.concat(out, "\n"), table.concat(err, "\n")
  end
  for _, case in ipairs({
    { "real-en", nil, "Save", "en-US" },
    { "real-de", "de-DE", "Speichern", "de-DE" },
  }) do
    local root = project(case[1], case[2])
    local code, out, err = scan_doc(root)
    if code == 3 then
      print("n/a  " .. err .. ": the real page is not scanned")
      vim.fn.delete(base, "rf")
      return
    end
    eq(code, 0, case[1] .. ": scanned: " .. err)
    local doc = vim.json.decode(out)
    eq(doc.locale, case[4], case[1] .. ": the document names the language")
    local button
    for _, e in ipairs(doc.elements) do
      if e.role == "button" then
        button = e
      end
    end
    eq(
      button and button.target,
      { role = "button", name = case[3] },
      case[1] .. ": the scan's target is in that language"
    )
    local ran = sheet.run(
      assert(sheet.validate({
        id = "real",
        title = "real",
        engine = "browser",
        steps = { { open = "page.html" }, { click = button and button.target } },
      })),
      { root = root, playwright_dir = pw }
    )
    ok(
      ran.ok,
      case[1] .. ": a run finds the target of the scan: " .. table.concat(ran.failures, "; ")
    )
  end

  vim.fn.delete(base, "rf")
end
