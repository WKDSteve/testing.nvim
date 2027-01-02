-- TESTS/testing/sheet_frames_module_spec.lua -- targets inside iframes (`testing-case/2` modules): the step that uses
-- one enters the frames for itself alone; a module of testing-case/1 runs as before.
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
  local function has(text, part, msg)
    return ok(
      tostring(text):find(part, 1, true) ~= nil,
      ("%s: %s in %s"):format(msg, part, tostring(text))
    )
  end
  local sheet = require("testing.sheet")
  local case = require("testing.case")
  local browser = require("testing.sheet.browser")

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-frames-module"
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function module(id, schema_id, targets, engine)
    put(
      ("%s/%s.module.json"):format(base, id),
      vim.json.encode({
        schema = schema_id,
        kind = "module",
        id = id,
        title = id,
        engine = engine or "browser",
        targets = targets,
      })
    )
  end
  local function sheet_of(steps)
    return case.to_sheet({
      schema = "testing-case/1",
      kind = "case",
      id = "c.frames",
      title = "T",
      engine = "browser",
      steps = steps,
    }, base)
  end
  local function use(m, t)
    return { module = m, target = t }
  end

  local frames = { "iframe#outer", "iframe#inner" }
  module("two", "testing-case/2", {
    deep = { frames = frames, target = { "#gone", { role = "button", name = "Deep" } } },
    other = { frames = { "iframe#outer" }, target = "#mid" },
    top = "#top",
  })
  module("one", "testing-case/1", { top = "#top" })

  local doc, err = sheet_of({ { click = use("two", "deep") }, { click = use("two", "top") } })
  eq(err, nil, "resolves")
  eq(
    { doc.steps[1].frames, doc.steps[1].click, doc.steps[2].frames },
    { frames, { "#gone", { role = "button", name = "Deep" } } },
    "the step of a framed target carries the way there, the next one none"
  )

  -- what is refused
  local function refused(steps, part, msg)
    local d, e = sheet_of(steps)
    if d then
      local _, verr = sheet.validate(d)
      e = verr
    end
    has(e, part, msg)
  end
  module("old", "testing-case/1", { x = { frames = { "iframe" }, target = "#x" } })
  refused({ { click = use("old", "x") } }, "needs schema testing-case/2", "frames in a /1 module")
  module("bad", "testing-case/2", { x = { frames = {}, target = "#x" } })
  refused({ { click = use("bad", "x") } }, "frames: a list", "an empty way")
  module("bare", "testing-case/2", { x = { frames = { "iframe" } } })
  refused({ { click = use("bare", "x") } }, ".target", "no target inside")
  refused(
    { { drag = { from = use("two", "other"), to = "#x" } } },
    "only with a step that takes a target",
    "no drag into a frame"
  )
  refused(
    { { click = use("two", "other"), frames = { "iframe#else" } } },
    "other frames",
    "the step and the module disagree"
  )
  has(
    select(
      2,
      case.decode('{"schema":"testing-case/2","kind":"case","id":"a","title":"t"}', "a.case.json")
    ),
    "testing-case/1",
    "only modules are testing-case/2"
  )

  -- on a real page: a button two iframes deep
  put(base .. "/.testing.lua", "return { plugin = 'x' }\n")
  put(
    base .. "/page.html",
    [[<!doctype html><title>t</title><p id="top" onclick="window.topHit=true">Top</p>
<iframe id="outer" srcdoc="<p id=mid>Mid</p><iframe id=inner srcdoc=&quot;<button onclick='top.hit=1'>Deep</button>&quot;></iframe>"></iframe>]]
  )
  local plugin = vim.fs.dirname(
    vim.fs.dirname(
      vim.fs.dirname(
        vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
      )
    )
  )
  local function run(steps)
    local d = assert(sheet_of(steps))
    return sheet.run(assert(sheet.validate(d)), {
      root = base,
      out_dir = base .. "/out",
      playwright_dir = browser.playwright_dir(plugin),
    })
  end
  local deep = run({
    { open = "page.html" },
    { wait = use("two", "deep"), timeout = 10000 },
    { click = use("two", "deep") },
    { expect = "window.hit === 1" },
    { click = use("one", "top") },
    { expect = "window.topHit === true" },
  })
  if deep.status == "skip" then
    print("n/a  " .. tostring(deep.skipped) .. ": the real page is skipped")
  else
    eq({ deep.status, deep.failures }, { "pass", {} }, "real: into the frames and back")
    has((deep.notes or {})[1], "fallback stage 2 of 2", "real: stages inside a frame")
  end
  vim.fn.delete(base, "rf")
end
