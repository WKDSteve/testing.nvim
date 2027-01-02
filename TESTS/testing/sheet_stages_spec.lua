-- TESTS/testing/sheet_stages_spec.lua -- the stages of a target (a list): the first stage that finds exactly one element
-- wins, a later one makes the step green with a warning, no stage at all is red. The list is checked as every target,
-- a module of a test case keeps it, and on a real page the browser runner follows it.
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
  local browser = require("testing.sheet.browser")

  local stages = { "#save", { role = "button", name = "Save" } }
  eq(sheet.check_target(stages, "click"), nil, "check: selectors and targets are stages")
  has(sheet.check_target({ "#a", "" }, "click"), "click[2]", "check: an empty stage")
  has(sheet.check_target({ "#a", { "#b" } }, "click"), "click[2]", "check: no list in a list")
  has(
    sheet.check_target({ "#a", { role = 1 } }, "click"),
    "click[2].role",
    "check: a stage is a target"
  )
  has(
    sheet.check_target({ "#a", role = "button" }, "click"),
    "list of targets",
    "check: nothing beside them"
  )
  eq(sheet.value_text(stages), '#save or role=button "Save"', "value_text: the stages")
  eq(
    sheet.fallback_note({ click = stages }, 3, 2),
    'WARNING: step 3, click: found by fallback stage 2 of 2 (role=button "Save"); update the primary locator (#save)',
    "the note names the step, the stage and the primary locator"
  )

  has(sheet.check_target({}, "click"), "click", "check: an empty list is no target")

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-stages"
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  put(base .. "/.testing.lua", "return { plugin = 'x' }\n")

  -- a module keeps the stages of a target, a step that uses it gets them in their order
  put(
    base .. "/m.module.json",
    vim.json.encode({
      schema = "testing-case/1",
      kind = "module",
      id = "m",
      title = "M",
      engine = "browser",
      targets = { save = stages },
    })
  )
  local doc, err = require("testing.case").to_sheet({
    schema = "testing-case/1",
    kind = "case",
    id = "c.one",
    title = "T",
    engine = "browser",
    steps = { { click = { module = "m", target = "save" } } },
  }, base)
  eq({ err, doc and doc.steps[1].click }, { nil, stages }, "module: the stages, in their order")
  ok(doc ~= nil and sheet.validate(doc) ~= nil, "module: the sheet of it is valid")
  -- the late button: there only after a while, and a second button a fallback stage would take before it
  put(
    base .. "/page.html",
    [[<!doctype html><title>t</title><button id="other" onclick="window.hit='other'">Other</button>
<button class="twin">Twin</button><button class="twin">Twin</button>
<script>setTimeout(() => { const b = document.createElement('button'); b.id = 'late'; b.textContent = 'Late';
  b.onclick = () => { window.hit = 'late'; }; document.body.append(b); }, 300);
setTimeout(() => { const s = document.createElement('p'); s.id = 'slow'; s.textContent = 'Slow';
  s.onclick = () => { window.hit = 'slow'; }; document.body.append(s); }, 1800)</script>]]
  )
  local plugin = vim.fs.dirname(
    vim.fs.dirname(
      vim.fs.dirname(
        vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
      )
    )
  )
  local pw = browser.playwright_dir(plugin)
  local function run(steps)
    return sheet.run(
      assert(sheet.validate({ id = "s.stages", title = "T", engine = "browser", steps = steps })),
      { root = base, out_dir = base .. "/out", playwright_dir = pw }
    )
  end
  local open = { open = "page.html" }

  local first = run({
    open,
    { click = { "#late", "#other" } },
    { expect = "window.hit === 'late'" },
  })
  if first.status == "skip" then
    print("n/a  " .. tostring(first.skipped) .. ": the real page is skipped")
    vim.fn.delete(base, "rf")
    return
  end
  eq(
    { first.status, first.failures },
    { "pass", {} },
    "primary: a late first stage beats one that is there"
  )
  eq(first.notes, nil, "primary: no warning")

  local fallback = run({
    open,
    { click = { "#gone", ".twin", { role = "button", name = "Other" } } },
    { expect = "window.hit === 'other'" },
    { wait = { "#gone", { text = "Other" } } },
  })
  eq({ fallback.status, fallback.failures }, { "pass", {} }, "fallback: green")
  eq(#(fallback.notes or {}), 2, "fallback: one warning per step: " .. vim.inspect(fallback.notes))
  has(fallback.notes[1], "step 2, click: found by fallback stage 3 of 3", "fallback: which stage")
  has(fallback.notes[2], "step 4, wait: found by fallback stage 2 of 2", "fallback: a wait too")

  -- an element that takes its time is still the primary one: the fallback is there from the start
  local slow = run({
    open,
    { click = { "#slow", "#other" } },
    { expect = "window.hit === 'slow'" },
  })
  eq(
    { slow.status, slow.failures, slow.notes },
    { "pass", {} },
    "slow click: the primary, no warning"
  )
  local waited = run({ open, { wait = { "#slow", "#other" }, timeout = 5000 } })
  eq({ waited.status, waited.notes }, { "pass" }, "slow wait: what was there does not end the wait")

  local none = run({ open, { click = { "#gone", ".twin" } } })
  eq(none.status, "fail", "none: red")
  has(none.failures[1], "no stage of #gone or .twin finds exactly one element", "none: says why")
  has(none.failures[1], "matches: 0, 2", "none: with the matches of each stage")
  vim.fn.delete(base, "rf")
end
