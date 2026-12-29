-- TESTS/testing/text_cut_spec.lua -- a text that is too long for its place is cut between two characters. Every place
-- below used to count bytes only: a character of two bytes at the limit left its first byte behind, and the message, the
-- prompt or the trace was no valid UTF-8 any more. The limits themselves stay (report_util_spec has the cut).

return function(H)
  local ok, eq = H.ok, H.eq
  local UMLAUT = "\195\164"

  ---Is every byte of `s` part of a whole character?
  ---@param s string
  ---@return boolean
  local function whole(s)
    local i = 1
    while i <= #s do
      local len = vim.str_utf_end(s, i) + 1
      local lead = s:byte(i)
      if lead >= 0x80 and (len == 1 or lead < 0xC2) then
        return false
      end
      i = i + len
    end
    return true
  end
  ok(
    whole("a" .. UMLAUT) and not whole("a\195...") and not whole("\164a"),
    "the check sees half a character"
  )

  ---`make` puts a text of umlauts into the place. It is asked for both alignments, one of them has a character at the
  ---limit whatever the limit is.
  ---@param name string
  ---@param make fun(text: string): any
  ---@param n? integer number of umlauts
  local function cut_whole(name, make, n)
    for pad = 0, 1 do
      local out = make(("a"):rep(pad) .. UMLAUT:rep(n or 400))
      ok(type(out) == "string" and out:find(UMLAUT, 1, true), name .. ": the place shows the text")
      ok(#out < (n or 400) * 2, name .. ": and cuts it")
      ok(whole(out), ("%s: no half character (%d in front): %s"):format(name, pad, out:sub(-60)))
    end
  end

  -- messages about a configuration ----------------------------------------------------------------
  local project = require("testing.config.project")
  cut_whole("config, a wrong type", function(text)
    local _, problems = project.validate(text)
    return table.concat(problems, "\n")
  end)
  cut_whole("config, a value", function(text)
    local _, problems = project.validate({ timeouts = text })
    return table.concat(problems, "\n")
  end)
  cut_whole("ci.steps", function(text)
    local _, err = require("testing.ci.schema").resolve({ steps = text })
    return type(err) == "table" and table.concat(err, "\n") or err
  end)

  -- the prompt for an agent -----------------------------------------------------------------------
  local prompt = require("testing.sheet.prompt")
  for pad = 0, 1 do
    local out, err = {}, {}
    local code = prompt.draft({ "--from-task", "demo/one", "--repo", vim.fn.getcwd() }, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
    }, {
      call = function()
        return {
          task = { title = "One", slug = "one" },
          body = ("a"):rep(pad) .. UMLAUT:rep(prompt.MAX_BODY),
        }
      end,
      getenv = function() end,
    })
    eq(code, 0, "draft: " .. table.concat(err))
    local text = table.concat(out)
    ok(text:find("(cut at 32768 bytes)", 1, true), "draft: the body is cut and says so")
    ok(whole(text), "draft: the prompt has no half character")
  end

  -- values in assertions, traces and events -------------------------------------------------------
  cut_whole("assert.inspect", require("testing.core.assert").inspect, 9000)
  cut_whole("rpc trace, the arguments", function(text)
    return require("testing.rpc.trace").new():start("nvim_command", { text }).args
  end)
  cut_whole("sheet step", function(text)
    return require("testing.sheet.step").text_line({ event = "error", message = text }, {})
  end)
  cut_whole("stamp, a reason", function(text)
    return require("testing.stamp.collect").clean_reason(text, "")
  end)

  -- the effects ledger ----------------------------------------------------------------------------
  local ledger = require("testing.core.ledger")
  cut_whole("ledger", function(text)
    local l = ledger.new()
    l:add("spawned", text)
    return l:entries("spawned")[1].text
  end)
  for pad = 0, 1 do
    local text = ("a"):rep(pad) .. UMLAUT:rep(400)
    local child = ledger.new()
    child:add("spawned", text)
    local parent = ledger.new()
    parent:add("spawned", text)
    for _ = 1, 2 do
      parent:merge(assert(ledger.deserialize(child:serialize())):serialize())
    end
    local entries = parent:entries("spawned")
    eq(#entries, 1, "a text that was cut before stays the same entry in every merge")
    eq(entries[1].count, 3, "and is counted")
    eq(entries[1].text, child:entries("spawned")[1].text, "with the same text")
  end
  local raw = ledger.new()
  ---@diagnostic disable-next-line: missing-fields -- only what merge reads
  raw:merge({
    version = 1,
    kinds = { { kind = "spawned", entries = { { text = ("b"):rep(400), count = 1 } } } },
  })
  eq(raw:entries("spawned")[1].text, ("b"):rep(300) .. "...", "a merge still cuts what nobody cut")

  -- the report of a failed `call` step, built in the child
  local call = assert(loadstring(require("testing.sheet.driver_rpc").CALL))
  for pad = 0, 1 do
    local long = ("a"):rep(pad) .. UMLAUT:rep(200)
    package.loaded["testing_cut_probe"] = {
      f = function()
        return long
      end,
    }
    local why = call({ require = "testing_cut_probe", fn = "f", matcher = "eq", returns = "x" })
    ok(whole(why) and why:find("...", 1, true) ~= nil, "a `call` step shows whole characters")
  end
  package.loaded["testing_cut_probe"] = nil

  -- the lines of a child run in the editor view
  local editor = require("testing.ci.editor")
  for pad = 0, 1 do
    local shown = {}
    local feed, flush = editor.feeder({
      append = function(lines)
        vim.list_extend(shown, lines)
      end,
    })
    local drained = false
    feed("out")(nil, ("a"):rep(pad) .. UMLAUT:rep(editor.MAX_LINE) .. "\n")
    vim.schedule(function()
      drained = true
    end)
    vim.wait(1000, function()
      return drained
    end)
    flush()
    ok(#shown == 1 and whole(shown[1]), "a long line of the editor view is whole")
  end
end
