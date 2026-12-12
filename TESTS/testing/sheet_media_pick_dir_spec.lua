-- TESTS/testing/sheet_media_pick_dir_spec.lua -- `media` and `pick_dir` of a browser sheet: the fields are checked
-- (browser only, a list of known devices, a folder relative to the root), the plan carries them, and where node,
-- playwright-core and Chromium exist the page gets a fake camera, microphone and screen without a prompt, and
-- window.showDirectoryPicker answers with a throwaway copy of the fixture folder (read, write, IndexedDB, reload),
-- while the fixture itself stays as it was.
-- @cache-allow time processes
-- @cache-inputs TESTS/testing/fixtures/sheet_media_pick/
---@diagnostic disable: missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local ok = H.ok
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      msg .. " (got " .. tostring(haystack):sub(1, 800) .. ")"
    )
  end
  local sheet = require("testing.sheet")
  local browser = require("testing.sheet.browser")
  local case = require("testing.case")
  local here =
    vim.fs.dirname(vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")))
  local repo = vim.fs.dirname(vim.fs.dirname(here))

  local function sheet_of(fields)
    return vim.tbl_extend("force", {
      id = "media.page",
      title = "media and pick_dir",
      engine = "browser",
      steps = { { open = "page.html" } },
    }, fields)
  end

  -- 1. the form ---------------------------------------------------------------------------------------------------------
  ok(sheet.validate(sheet_of({ media = { "camera", "microphone", "screen" } })) ~= nil, "media")
  ok(sheet.validate(sheet_of({ pick_dir = "data" })) ~= nil, "pick_dir")
  local function refused(fields, needle, msg)
    local s, err = sheet.validate(sheet_of(fields))
    ok(s == nil, msg .. ": refused")
    has(err, needle, msg)
  end
  refused({ media = {} }, 'a list of "camera"', "an empty list")
  refused({ media = { "webcam" } }, 'media[1]: "camera"', "an unknown device")
  refused({ media = { "screen", "screen" } }, "media[2]: screen twice", "a device twice")
  refused({ media = { cam = "camera" } }, 'a list of "camera"', "not a list")
  refused({ media = "camera" }, "media must be a table", "not a table")
  refused({ pick_dir = "../data" }, "relative to the project root", "a folder above the root")
  refused({ pick_dir = "/abs" }, "relative to the project root", "an absolute path")
  refused({ pick_dir = "C:/data" }, "relative to the project root", "a drive letter")
  refused({ pick_dir = "" }, "relative to the project root", "empty")
  refused({
    media = { "camera" },
    engine = "rpc",
    steps = { { expect = "true" } },
  }, "media belongs to a browser sheet", "media in an rpc sheet")
  refused({
    pick_dir = "data",
    engine = "webview",
    app = "x",
    steps = { { click = "#a" } },
  }, "pick_dir belongs to a browser sheet", "pick_dir in a webview sheet")
  refused({
    engine = "multi",
    pick_dir = "data",
    targets = { page = { engine = "browser" } },
    steps = { { on = "page", open = "page.html" } },
  }, "pick_dir belongs to a browser sheet", "a multi sheet")

  -- the canonical form of a test case keeps both fields
  local doc = {
    schema = "testing-case/1",
    kind = "case",
    id = "media.page",
    title = "media and pick_dir",
    engine = "browser",
    media = { "camera", "screen" },
    pick_dir = "data",
    steps = { { open = "page.html" } },
  }
  local text = case.encode(doc)
  has(text, '"media": ["camera","screen"]', "a case writes media")
  has(text, '"pick_dir": "data"', "a case writes pick_dir")

  -- 2. the plan carries them ------------------------------------------------------------------------------------------
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-media"
  vim.fn.mkdir(root, "p")
  local fixture = here .. "/fixtures/sheet_media_pick"
  vim.uv.fs_copyfile(fixture .. "/page.html", root .. "/page.html")
  vim.fn.mkdir(root .. "/data/sub", "p")
  vim.uv.fs_copyfile(fixture .. "/data/a.txt", root .. "/data/a.txt")
  vim.uv.fs_copyfile(fixture .. "/data/sub/b.txt", root .. "/data/sub/b.txt")

  local planned
  local s = assert(sheet.validate(sheet_of({ media = { "camera", "screen" }, pick_dir = "data" })))
  browser.run(s, {
    root = root,
    node = "node",
    playwright_dir = root,
    run = function(argv)
      planned = vim.json.decode(table.concat(vim.fn.readfile(argv[#argv]), "\n"))
      return { code = 0, stdout = '{"failures":[],"shots":[]}', stderr = "" }
    end,
  })
  ok(
    planned and vim.deep_equal(planned.media, { "camera", "screen" }),
    "the plan names the devices"
  )
  ok(
    planned and vim.fs.normalize(planned.pick_dir) == vim.fs.normalize(root .. "/data"),
    "the plan names the absolute folder (got " .. tostring(planned and planned.pick_dir) .. ")"
  )

  -- 3. a real Chromium, where node, playwright-core and Chromium exist --------------------------------------------------
  local pw_dir = browser.playwright_dir(repo)
  -- a step that runs an async function of the page and fails with what it answered
  local function answers(fn, want, note)
    return {
      wait = ("(async () => { const v = String(await window.%s()); if (v !== %s) throw new Error(v); return true })()"):format(
        fn,
        vim.json.encode(want)
      ),
      timeout = 20000,
      note = note,
    }
  end
  local media = assert(sheet.validate(sheet_of({
    media = { "camera", "microphone", "screen" },
    steps = {
      { open = "page.html" },
      answers("media", "audio,video,video", "a fake camera, microphone and screen, no prompt"),
    },
  })))
  local real = sheet.run(media, { root = root, playwright_dir = pw_dir })
  if real.status == "skip" then
    print("n/a  " .. tostring(real.skipped) .. ": the real devices are skipped")
  else
    ok(real.ok, "Chromium gave the fake devices: " .. table.concat(real.failures, "; "))

    local picked = assert(sheet.validate(sheet_of({
      pick_dir = "data",
      steps = {
        { open = "page.html" },
        answers(
          "pick",
          "data|true|a.txt:file sub:directory|alpha|beta|sub/b.txt|granted",
          "the picker answers with the folder; read, list, write"
        ),
        { open = "page.html", note = "a reload" },
        answers("again", "data|gamma|true", "the handle comes back out of IndexedDB"),
        answers("escape", "refused", "a path above the folder is refused"),
      },
    })))
    local run = sheet.run(picked, { root = root, playwright_dir = pw_dir })
    ok(run.ok, "the picked folder answered: " .. table.concat(run.failures, "; "))
    ok(vim.uv.fs_stat(root .. "/data/c.txt") == nil, "what the page wrote is not in the fixture")
    local eq_text = vim.fn.readfile(root .. "/data/a.txt")[1]
    ok(eq_text == "alpha", "the fixture is unchanged")

    -- without the fields: no fake device answers, and the real picker is no stand-in
    local without = vim.deepcopy(media)
    without.media = nil
    without.steps[2].timeout = 3000
    ok(
      not sheet.run(without, { root = root, playwright_dir = pw_dir }).ok,
      "without media no device answers"
    )
    local nopick = vim.deepcopy(picked)
    nopick.pick_dir = nil
    nopick.steps[2].timeout = 3000
    ok(
      not sheet.run(nopick, { root = root, playwright_dir = pw_dir }).ok,
      "without pick_dir no folder"
    )
  end
  vim.fn.delete(root, "rf")
end
