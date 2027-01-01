-- TESTS/testing/judge_spec.lua -- testing.judge with a stubbed transport: no API call, no cost.

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local judge = require("testing.judge")

  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local items_file = dir .. "/items.json"
  vim.fn.writefile(
    { vim.json.encode({ { id = "a", prompt = "one" }, { id = "b", prompt = "two" } }) },
    items_file
  )

  local function message(text)
    return {
      model = "claude-sonnet-5-6",
      content = { { type = "text", text = text } },
      stop_reason = "end_turn",
      usage = { input_tokens = 1000000, output_tokens = 1000000 },
    }
  end

  ---@param argv string[]
  ---@param env table<string, string>
  ---@param replies (string|false)[] stdout of each call in turn; false fails it
  local function run(argv, env, replies)
    local calls, out, err = {}, {}, {}
    local code = judge.main(argv, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
      vars = env,
      transport = function(args, stdin)
        calls[#calls + 1] = { args = args, body = stdin and vim.json.decode(stdin) }
        if replies[#calls] == false then
          return 1, "", "overloaded"
        end
        return 0, replies[#calls] or "", ""
      end,
      sleep = function() end,
    })
    return code, table.concat(out, "\n"), table.concat(err, "\n"), calls
  end

  -- without --send nothing is asked
  local code, out, _, calls = run({ items_file, "--batch" }, {}, {})
  eq({ code, #calls }, { 0, 0 }, "a dry run calls nothing")
  ok(
    out:find("2 item(s) for claude-haiku-5-5", 1, true) ~= nil,
    "a dry run says what it would send: " .. out
  )

  -- never in CI, even with --send
  code, _, _, calls = run({ items_file, "--send" }, { CI = "true" }, {})
  eq({ code, #calls }, { 2, 0 }, "--send is refused in CI")

  -- the items are checked before anything is sent
  eq(
    judge.check_items({ { id = "a", prompt = "x" }, { id = "a", prompt = "y" } }),
    "item 2: id a is used twice",
    "twice"
  )
  ok(judge.check_items({ { id = "a b", prompt = "x" } }) ~= nil, "an id the API refuses")
  code, _, _, calls = run({ "--batch-id=--profile", "--send" }, {}, {})
  eq({ code, #calls }, { 2, 0 }, "a batch id never becomes an option of ant")

  -- a batch: results come in the other order and are matched by custom_id
  local results = table.concat({
    vim.json.encode({ custom_id = "b", result = { type = "succeeded", message = message("B") } }),
    vim.json.encode({
      custom_id = "a",
      result = { type = "errored", error = { type = "error", error = { message = "too long" } } },
    }),
  }, "\n")
  code, out, _, calls = run({ items_file, "--batch", "--wait", "--send", "--model=sonnet" }, {}, {
    vim.json.encode({ id = "msgbatch_1", processing_status = "in_progress" }),
    vim.json.encode({ processing_status = "in_progress" }),
    vim.json.encode({ processing_status = "ended" }),
    results,
  })
  eq(code, 1, "a failed item is exit 1")
  eq(#calls, 4, "create, two retrieves, results")
  eq(calls[1].body.requests[2].custom_id, "b", "the id of the item is the custom_id")
  eq(calls[1].body.requests[2].params.model, "claude-sonnet-5-6", "--model=sonnet")
  local doc = vim.json.decode(out)
  eq(
    { doc.results[1].id, doc.results[1].ok, doc.results[1].error },
    { "a", false, "too long" },
    "a by its id"
  )
  eq({ doc.results[2].id, doc.results[2].text }, { "b", "B" }, "b by its id")
  eq(doc.usage.usd, 6, "half the price of a batch: (2 + 10) / 2")

  -- a batch fetched later is priced by the model that answered, not by the default
  local late = message("A")
  code, out = run({ "--batch-id=msgbatch_1", "--send" }, {}, {
    vim.json.encode({ processing_status = "ended" }),
    vim.json.encode({ custom_id = "a", result = { type = "succeeded", message = late } }),
  })
  eq({ code, vim.json.decode(out).usage.usd }, { 0, 6 }, "the price of sonnet")

  -- one call per item without --batch; an answer cut off is not a verdict
  local cut = message("half")
  cut.stop_reason = "max_tokens"
  code, out, _, calls = run(
    { items_file, "--send" },
    {},
    { vim.json.encode(message("A")), vim.json.encode(cut) }
  )
  eq({ code, #calls }, { 1, 2 }, "two calls, the cut one fails")
  eq(vim.json.decode(out).results[2].error, "stopped: max_tokens", "why")

  -- a call that fails keeps the answers already paid for
  code, out = run({ items_file, "--send" }, {}, { vim.json.encode(message("A")), false })
  local kept = vim.json.decode(out).results
  eq({ code, kept[1].text, kept[2].ok }, { 1, "A", false }, "the first answer stays")
  ok(
    kept[2].error:find("overloaded", 1, true) ~= nil,
    "the reason of the failed item: " .. kept[2].error
  )

  -- without a stub, ant is taken from $TESTING_ANT only, never from PATH
  local refused = {}
  code = judge.main({ items_file, "--send" }, {
    out = function() end,
    err = function(s)
      refused[#refused + 1] = s
    end,
    vars = { TESTING_ANT = "ant" },
  })
  eq(code, 2, "a relative $TESTING_ANT is refused")

  -- a picture goes before the prompt
  vim.fn.writefile({ "png" }, dir .. "/shot.png", "b")
  local params = judge.request(
    { id = "c", prompt = "where is OK?", image = dir .. "/shot.png" },
    "claude-haiku-5-5"
  )
  eq(params.messages[1].content[1].source, {
    type = "base64",
    media_type = "image/png",
    data = vim.base64.encode("png"),
  }, "the picture")
  eq(params.messages[1].content[2].text, "where is OK?", "the prompt")

  vim.fn.delete(dir, "rf")
end
