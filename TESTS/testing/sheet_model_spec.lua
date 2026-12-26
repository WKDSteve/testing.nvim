-- TESTS/testing/sheet_model_spec.lua -- `model` of a sheet and a step: a hint that the order of
-- `testing sheets prompt explain` names, after the rule of the machine where it says "off" or "only".

return function(H)
  local ok = H.ok
  local sheet = require("testing.sheet")
  local model = require("testing.sheet.model")

  local function load(extra, step)
    return sheet.validate(vim.tbl_extend("force", {
      id = "m.demo",
      title = "Model",
      steps = { vim.tbl_extend("force", { keys = "x" }, step or {}) },
    }, extra or {}))
  end

  ok(
    load({ model = "opus" }, { model = "claude-sonnet-5-6" }),
    "a sheet and a step may name a model"
  )
  local _, serr = load({ model = "two words" })
  ok(serr and serr:find("model:", 1, true), "a sheet's model is one word: " .. tostring(serr))
  local _, terr = load(nil, { model = "none" })
  ok(terr and terr:find("steps[1].model", 1, true), "`none` is no model: " .. tostring(terr))

  if not pcall(require, "lib.lua.model_rule") then
    print("n/a  this lib.nvim has no lib.lua.model_rule")
    return
  end

  ---@diagnostic disable-next-line: missing-fields
  local found = model.of_sheet({
    model = "Claude-Opus-5-6",
    steps = { { keys = "x" }, { keys = "y", model = "fable" } },
  })
  ok(
    vim.deep_equal(found, {
      { at = "the sheet", model = "opus" },
      { at = "step 2", model = "fable" },
    }),
    "the recommendations of a sheet: " .. vim.inspect(found)
  )

  local rules = require("lib.lua.model_rule")
  local function state(text)
    return { state = "ok", text = text, rule = rules.parse(text) }
  end
  local function has(line, part, msg)
    ok(line:find(part, 1, true) ~= nil, msg .. ": " .. line)
  end
  has(model.line("fable", state("no Fable")), "turns it off", "`off` goes first")
  has(model.line("opus", state("only Sonnet")), "use `sonnet`", "`only` goes first")
  has(model.line("opus", state("prefer Sonnet")), "allows it", "a preference does not overrule")
  has(model.line("opus", { state = "none" }), "no rule", "no rule")

  -- the order of `prompt explain`, with the rule of the machine given (never this machine's file)
  local root = vim.fn.tempname()
  vim.fn.mkdir(root .. "/TESTS/sheets", "p")
  local function write(name, extra)
    local f = assert(io.open(root .. "/TESTS/sheets/" .. name .. ".sheet.lua", "wb"))
    f:write(
      ('return { id = "%s", title = "T", task = "x/red", %ssteps = { { keys = "x" } } }\n'):format(
        name,
        extra
      )
    )
    f:close()
  end
  local prompt = require("testing.sheet.prompt")
  local function order()
    local outs = {}
    local code = prompt.explain({ "--task", "x/red", "--root", root }, {
      out = function(s)
        outs[#outs + 1] = s
      end,
      err = function() end,
    }, {
      getenv = function()
        return nil
      end,
      trust_check = function()
        return nil
      end,
      run = function()
        return { ok = false, status = "fail", failures = { "step 1 failed" }, snapshots = {} }
      end,
      call = function()
        error("explain must not write")
      end,
      model_rule = function()
        return state("no Fable")
      end,
    })
    ok(code == 0, "prompt explain: " .. tostring(code))
    return table.concat(outs, "\n")
  end
  write("plain", "")
  ok(
    not order():find("Recommended model", 1, true),
    "without a recommendation the order names none"
  )
  write("plain", 'model = "fable", ')
  local text = order()
  has(text, "Recommended model", "the order names the recommendation")
  has(text, "* the sheet: `fable` is recommended, but the rule", "and what the rule says")
  vim.fn.delete(root, "rf")
end
