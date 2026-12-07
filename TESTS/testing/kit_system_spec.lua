-- TESTS/testing/kit_system_spec.lua -- `kit.system(script)` (B4): `vim.system` answered from a script until the case
-- (or the kit.scope) ends, also when it raised, with the contract of the real one (the fields of the result, streams,
-- `text`, stdin, `on_exit` later), and the calls recorded.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/child_support.lua")
  local assert_mod = require("testing.core.assert")
  local kit = require("testing.kit")
  local system = vim.system

  ---@param t table
  ---@return string[]
  local function keys(t)
    local out = vim.tbl_keys(t)
    table.sort(out)
    return out
  end

  -- the real one, for the contract: a program that writes to both streams and exits with 3
  local root = S.new_root()
  local probe = root .. "/probe.lua"
  S.write(probe, 'io.stdout:write("out\\n") io.stderr:write("err\\n") os.exit(3)')
  local real = vim
    .system(
      { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", probe },
      { text = true }
    )
    :wait()

  kit.scope(function()
    local calls = kit.system({
      { match = { "git", "cat-file" }, code = 0, stdout = "tree abc\r\n" },
      { match = { "git" }, code = 128, stderr = "fatal: not a git repository" },
      { match = { "gone" }, error = "gone: command not found" },
      { match = { "cat" } },
    })
    ok(vim.system ~= system, "vim.system is replaced")

    -- synchronous, first line that matches wins
    local obj = vim.system({ "git", "cat-file", "-p", "HEAD" }, { cwd = "/repo", text = true })
    eq(obj.code, nil, "the handle has no code, as the real one: it is on the result of wait()")
    ok(type(obj.pid) == "number", "a pid")
    local done = obj:wait()
    eq(keys(done), keys(real), "the fields of the real result")
    eq(
      done,
      { code = 0, signal = 0, stdout = "tree abc\n", stderr = "" },
      "text turns \\r\\n into \\n"
    )
    ok(obj:is_closing(), "closing after wait")
    eq(vim.system({ "git", "status" }):wait().code, 128, "the second line for another git call")
    eq(
      vim.system({ "git", "cat-file" }):wait().stdout,
      "tree abc\r\n",
      "without text the bytes stay"
    )

    -- a program that cannot start: vim.system itself raises
    local okg, errg = pcall(vim.system, { "gone" })
    ok(
      not okg and tostring(errg):find("gone: command not found", 1, true),
      "error raises at the call"
    )
    -- no line matches: an error that names the argv
    local okn, errn = pcall(vim.system, { "unknown", "x" })
    ok(
      not okn and tostring(errn):find('"unknown"', 1, true),
      "no match names the argv: " .. tostring(errn)
    )
    ok(not pcall(vim.system, "git status"), "argv is a list, as for the real one")

    -- asynchronous: on_exit later, on the main loop; streams to a handler: nil in the result
    local exited, chunks = nil, {}
    local o2 = vim.system({ "git", "cat-file" }, {
      stdout = function(_, data)
        chunks[#chunks + 1] = data == nil and "<eof>" or data
      end,
      stderr = false,
    }, function(res)
      exited = res
    end)
    eq(exited, nil, "on_exit has not run yet")
    ok(
      vim.wait(1000, function()
        return exited ~= nil and chunks[#chunks] == "<eof>"
      end),
      "on_exit and the stream end come later"
    )
    eq(
      exited,
      { code = 0, signal = 0 },
      "a stream with a handler or turned off is nil in the result"
    )
    eq(chunks, { "tree abc\r\n", "<eof>" })
    eq(o2:wait().code, 0, "wait works with on_exit too")

    -- stdin
    local o3 = vim.system({ "cat" }, { stdin = true })
    o3:write({ "a", "b" })
    o3:write("c")
    o3:write(nil)
    vim.system({ "cat" }, { stdin = "given" })
    ok(not pcall(function()
      vim.system({ "cat" }):write("x")
    end), "write needs stdin = true")

    eq(
      #calls,
      9,
      "every call is recorded, the ones that raised too (not one refused before it ran)"
    )
    eq(calls[1].argv, { "git", "cat-file", "-p", "HEAD" })
    eq(calls[1].opts.cwd, "/repo")
    eq({ calls[1].line, calls[2].line }, { 1, 2 }, "the line of the script that answered")
    eq(calls[7].stdin, { "a\n", "b\n", "c" }, "written pieces, a list line by line")
    eq(calls[8].stdin, { "given" })
  end)
  ok(vim.system == system, "the scope ended: vim.system is back")

  -- ── also after an error, and on the case of the runner ──
  ok(not pcall(kit.scope, function()
    kit.system({})
    error("the case raises")
  end))
  ok(vim.system == system, "back after an error")
  local a = assert_mod.new({ kit = true })
  a.begin_case({ file = "x", name = "system" })
  kit.system({ { code = 7 } })
  eq(vim.system({ "anything" }):wait().code, 7, "a line without match answers every argv")
  a.end_case()
  ok(vim.system == system, "the case ended: vim.system is back")

  ok(not pcall(kit.system, "x"), "the script is a list")
  -- a wrong value on purpose
  ---@type any
  local not_a_list = "git"
  ok(not pcall(kit.system, { { match = not_a_list } }), "match is a list")
  ok(vim.system == system, "nothing replaced for a refused script")

  -- ── through the runner: a case that raises does not leave the stand-in behind ──
  local spec = table.concat({
    'local kit = require("testing.kit")',
    "local real = vim.system",
    'describe("system", function()',
    '  it("raises with a stand-in", function()',
    "    kit.system({ { code = 1 } })",
    '    error("boom")',
    "  end)",
    '  it("sees vim.system back", function()',
    "    assert.are.equal(real, vim.system)",
    "  end)",
    "end)",
  }, "\n")
  local files = S.project(root, { ["TESTS/s_spec.lua"] = spec }, { "TESTS/s_spec.lua" }, "busted")
  local report = require("testing.run.inproc").run({ root = root, files = files })
  local statuses = {}
  for _, c in ipairs(report.result.cases) do
    statuses[#statuses + 1] = c.name .. ":" .. c.status
  end
  eq(statuses, { "raises with a stand-in:error", "sees vim.system back:pass" })

  -- ── without a runner and without a scope: refused ──
  local script = root .. "/standalone.lua"
  S.write(
    script,
    table.concat({
      ("local repo = %q"):format(S.repo),
      'package.path = repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;" .. package.path',
      'local kit = require("testing.kit")',
      "local real = vim.system",
      "local ok1, e1 = pcall(kit.system, {})",
      "io.write(tostring(ok1), '|', tostring(e1):find('system needs a case', 1, true) and 'said' or tostring(e1),",
      "  '|', tostring(vim.system == real), '\\n')",
    }, "\n")
  )
  local res = system(
    { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", script },
    {
      text = true,
    }
  ):wait()
  has(((res.stdout or "") .. (res.stderr or "")):gsub("\r", ""), "false|said|true\n")

  S.cleanup()
end
