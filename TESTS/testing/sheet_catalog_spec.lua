-- TESTS/testing/sheet_catalog_spec.lua -- the steps of a sheet as data (`testing.sheet.catalog`, `testing call steps`,
-- `testing-sheet-steps/1`): the catalog and what loading a sheet accepts are one source. Every action of the check is
-- in the catalog and every field of the catalog is a field the check knows, with its type; a step built from the
-- catalog alone loads in every engine the catalog names, and in no other.
return function(H)
  local eq, ok = H.eq, H.ok
  local sheet = require("testing.sheet")
  local catalog = require("testing.sheet.catalog")
  local schema = require("testing.export.schema")
  local cli = require("testing.cli")

  -- one source: the actions and the steps of each engine are the catalog's
  eq(sheet.ACTIONS, catalog.actions(), "the actions of a sheet are the catalog's, in its order")
  eq(sheet.ENGINE_ACTIONS, catalog.engine_actions(), "the steps of each engine are the catalog's")

  -- every field the check knows is in the catalog, with the Lua type the check wants
  local in_catalog = { note = "string", model = "string" }
  for _, s in ipairs(catalog.STEPS) do
    for _, f in ipairs(s.fields) do
      local t = catalog.TYPES[f.type]
      ok(t ~= nil, ("%s.%s: the type %s is described"):format(s.action, f.name, f.type))
      for _, other in pairs(f.by_engine or {}) do
        ok(
          catalog.TYPES[other] ~= nil,
          ("%s.%s: the type %s is described"):format(s.action, f.name, other)
        )
      end
      in_catalog[f.name] = (in_catalog[f.name] and (in_catalog[f.name] .. "|") or "")
        .. (t and t.lua or "?")
    end
  end
  for key, want in pairs(sheet.STEP_KEYS) do
    ok(in_catalog[key] ~= nil, "the field " .. key .. " of the check is in the catalog")
    if in_catalog[key] then
      ok(
        vim.tbl_contains(vim.split(in_catalog[key], "|", { plain = true }), want),
        ("%s: the catalog's type (%s) holds the check's (%s)"):format(key, in_catalog[key], want)
      )
    end
  end
  for key in pairs(in_catalog) do
    ok(sheet.STEP_KEYS[key] ~= nil, "the catalog's field " .. key .. " is one the check knows")
  end

  -- a step built from the catalog alone loads in each of its engines, and is refused in the others
  local SAMPLE = {
    string = "x",
    name = "a",
    var = "a",
    keys = "Enter",
    selector = "#a",
    target = "#a",
    js_or_target = "true",
    element = "Save",
    route = "/api/x/state",
    lua = "true",
    js = "true",
    want = "Save",
    ms = 100,
    integer = 1,
    number = 1,
    boolean = true,
    ["true"] = true,
    selector_or_false = "#f",
    call_target = { require = "x", fn = "y" },
    json = "x",
    json_list = { 1 },
  }
  local TABLES = {
    drag = { from = "#a", to = "#b" },
    hl = { text = "x", group = "Normal" },
    args = { "+q" },
    masks = { "x" },
    process = { "x" },
  }
  local function value(f, engine)
    local t = (f.by_engine and f.by_engine[engine]) or f.type
    if t == "enum" then
      return f.values[1]
    elseif t == "table" then
      return TABLES[f.name]
    end
    return SAMPLE[t]
  end
  local function load(engine, step)
    local s = { id = "s", title = "T", engine = engine, steps = { step } }
    if engine == "webview" or engine == "desktop" then
      s.app = "a"
    end
    return sheet.validate(s)
  end
  for _, s in ipairs(catalog.STEPS) do
    for _, engine in ipairs(catalog.ENGINES) do
      ---@type table<string, any>
      local step = { note = "why" }
      for _, f in ipairs(s.fields) do
        if f.required then
          step[f.name] = value(f, engine)
        end
      end
      local loaded, err = load(engine, step)
      if vim.tbl_contains(s.engines, engine) then
        ok(
          loaded ~= nil,
          ("%s in %s: the catalog's required fields load (%s)"):format(
            s.action,
            engine,
            tostring(err)
          )
        )
        for _, f in ipairs(s.fields) do
          if not f.required then
            local more = vim.deepcopy(step)
            more[f.name] = value(f, engine)
            local l2, e2 = load(engine, more)
            ok(
              l2 ~= nil,
              ("%s in %s: with %s it loads (%s)"):format(s.action, engine, f.name, tostring(e2))
            )
          end
        end
      else
        ok(loaded == nil, ("%s is refused in a %s sheet"):format(s.action, engine))
      end
    end
  end

  -- `testing call steps`: one line, the document, valid against its schema
  local out, err = {}, {}
  local code = cli.main({ "call", "steps" }, {
    out = function(s)
      out[#out + 1] = s
    end,
    err = function(s)
      err[#err + 1] = s
    end,
  })
  eq(code, 0, "call steps: exit 0 (" .. table.concat(err, " ") .. ")")
  eq(#out, 1, "call steps: one line")
  local okd, doc = pcall(vim.json.decode, out[1] or "")
  ok(okd and type(doc) == "table", "call steps: JSON")
  local file = vim.fs.normalize(
    vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))
      .. "/../../schemas/testing-sheet-steps/1/testing-sheet-steps.schema.json"
  )
  local sf = assert(io.open(file, "rb"))
  local sdoc = vim.json.decode(sf:read("*a"))
  sf:close()
  local valid, problems = schema.validate(sdoc, okd and doc or {})
  eq(problems, {}, "call steps: valid against testing-sheet-steps/1")
  ok(valid, "call steps: valid")
  eq(doc and #doc.steps, #catalog.STEPS, "call steps: every action")
  local last = doc and doc.steps[1] and doc.steps[1].fields[#doc.steps[1].fields]
  eq(last and last.name, "note", "call steps: note closes the fields of a step")
  local wait
  for _, s in ipairs(doc and doc.steps or {}) do
    if s.action == "wait" then
      wait = s.fields[1]
    end
  end
  eq(
    wait and wait.by_engine and wait.by_engine.browser,
    "js_or_target",
    "call steps: a wait in a page is JavaScript or a target"
  )

  code = cli.main({ "call", "steps", "x" }, { out = function() end, err = function() end })
  eq(code, 2, "call steps takes no arguments")
  code = cli.main({ "call", "steps", "--params=-" }, { out = function() end, err = function() end })
  eq(code, 2, "call steps takes no parameters")

  -- targets and fill: what loads and what is refused
  local function page(engine, step)
    local s = { id = "p", title = "T", engine = engine, steps = { step } }
    if engine ~= "browser" then
      s.app = "a"
    end
    return sheet.validate(s)
  end
  local function refused(engine, step, needle, msg)
    local s, why = page(engine, step)
    ok(
      s == nil and tostring(why):find(needle, 1, true) ~= nil,
      msg .. " (got " .. tostring(why) .. ")"
    )
  end
  ok(page("browser", { click = { role = "button", name = "Save" } }), "a role target loads")
  ok(page("webview", { hover = { role = "link" } }), "a role without a name loads")
  ok(page("browser", { wait = { text = "Done" } }), "a wait for a text loads")
  ok(page("webview", { fill = "#n", value = "Ada" }), "fill by a selector loads")
  refused(
    "desktop",
    { click = { role = "button" } },
    "must be a string",
    "a target table is for a page only"
  )
  refused(
    "browser",
    { click = { role = "button", text = "x" } },
    "{ text = t }",
    "role and text together"
  )
  refused("browser", { click = { name = "Save" } }, "{ text = t }", "a name without a role")
  refused(
    "browser",
    { click = { label = "x" } },
    "unknown field label",
    "an unknown field of a target"
  )
  refused("browser", { click = { text = "" } }, "non-empty", "an empty text")
  refused("browser", { fill = "#n" }, "takes a value", "fill without a value")
  refused("browser", { fill = "#n", value = 3 }, "the text to enter", "fill with a number")
  refused("desktop", { set = "Volume", value = "3" }, "must be a number", "set with a text")
  refused("browser", { click = "#a", value = "x" }, "takes a value", "a value on a click")
  refused(
    "rpc",
    { fill = "#n", value = "x" },
    "not a step of a rpc sheet",
    "fill is no step of an rpc sheet"
  )
  eq(
    sheet.value_text({ role = "button", name = "Save" }),
    'role=button "Save"',
    "a role target is named"
  )
  eq(sheet.value_text({ text = "Save" }), 'text "Save"', "a text target is named")
end
