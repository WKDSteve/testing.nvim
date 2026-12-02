-- TESTS/testing/check_start_spec.lua -- `testing check-start` and the step `check-start` of the fast run: an app of
-- `sheets.apps` with `check_start` is asked without a window (appkit's `--check-start`, one line
-- `appkit-check-start/1`), each check is a case, and the run says that no render is proven. An app that is not there or
-- answers with no such line is a skip with its reason, never green.
-- It starts editors as stand-ins of an app (they print the line), in fixture projects in the temp directory.
-- @cache-allow spawn
return function(H)
  local eq, ok = H.eq, H.ok
  local cs = require("testing.check_start")
  local cli = require("testing.cli")

  -- the line
  local good = '{"schema":"appkit-check-start/1","ok":true,"version":"1","proves":"no window",'
    .. '"checks":[{"name":"config","ok":true,"detail":"a"},{"name":"engine","ok":true,"detail":"b"}]}'
  local doc = cs.parse("noise\n" .. good .. "\n")
  eq(doc and #doc.checks, 2, "the last line is the answer")
  eq(select(2, cs.parse("")), "no line on stdout", "no line")
  eq(select(2, cs.parse("{ not json")), "the line is no JSON", "not JSON")
  ok(
    (select(2, cs.parse('{"schema":"other/1"}')) or ""):find("not appkit-check-start/1", 1, true)
      ~= nil,
    "another contract is no answer"
  )
  eq(
    select(2, cs.parse('{"schema":"appkit-check-start/1","ok":true,"checks":[]}')),
    "no checks",
    "an answer without checks proves nothing"
  )

  -- a fixture project: apps answered by editors that print a line
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-check-start"
  vim.fn.mkdir(root, "p")
  local function write(rel, text)
    local f = assert(io.open(root .. "/" .. rel, "wb"))
    f:write(text)
    f:close()
  end
  local function app(rel, line, code)
    write(rel, ("io.stdout:write(%q .. '\\n') os.exit(%d)\n"):format(line, code))
  end
  local red_line = '{"schema":"appkit-check-start/1","ok":false,"version":"1","proves":"no window",'
    .. '"checks":[{"name":"config","ok":true,"detail":"a"},{"name":"assets","ok":false,"detail":"missing: app.js"}]}'
  app("good.lua", good, 0)
  app("red.lua", red_line, 1)
  app("mute.lua", "hello", 0)
  local nv = vim.v.progpath:gsub("\\", "/")
  local function project(apps, ci)
    local parts = {}
    for name, script in pairs(apps) do
      parts[#parts + 1] = ([[%s = { run = { %q }, check_start = { exe = %q, args = { "--headless", "-u", "NONE", "-n", "-i", "NONE", "-l", %q } } }]]):format(
        name,
        "app.exe",
        script == "gone" and "bin/gone.exe" or nv,
        script
      )
    end
    write(
      ".testing.lua",
      "return { plugin = 'p', minit = false, guards = { fs = 'off' }, sheets = { apps = { "
        .. table.concat(parts, ", ")
        .. " } }"
        .. (ci and (", ci = " .. ci) or "")
        .. " }\n"
    )
  end
  local function call(argv)
    local out, err = {}, {}
    local code = cli.main(argv, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
      state_dir = root .. "/state",
      cache_dir = root .. "/cache",
      color = false,
    })
    return code, table.concat(out, "\n"), table.concat(err, "\n")
  end

  project({ a = "good.lua" })
  local code, out = call({ "check-start", root })
  eq(code, 0, "every check holds: exit 0 (" .. out .. ")")
  ok(out:find("ok   a/config  a", 1, true) ~= nil, "each check is a case of its own")
  ok(out:find("ok   a/engine  b", 1, true) ~= nil, "... the second too")
  ok(
    out:find("no render is proven", 1, true) ~= nil,
    "the run says what a green answer does not prove"
  )

  project({ a = "good.lua", b = "red.lua" })
  code, out = call({ "check-start", root })
  eq(code, 1, "a red check: exit 1")
  ok(
    out:find("FAIL b/assets  missing: app.js", 1, true) ~= nil,
    "the red check is named with its detail"
  )

  project({ a = "good.lua", c = "mute.lua" })
  code, out = call({ "check-start", root })
  eq(code, cs.EXIT_SKIP, "an app without the line: a skip, not green")
  ok(
    out:find("skip c: not appkit-check-start/1", 1, true) ~= nil
      or out:find("skip c: the line is no JSON", 1, true) ~= nil,
    out
  )

  project({ g = "gone" })
  code, out = call({ "check-start", root })
  eq(code, cs.EXIT_SKIP, "a program that is not there: a skip")
  ok(out:find("bin/gone.exe is not there", 1, true) ~= nil, "... that says why: " .. out)

  -- the app's env goes along, `${temp}` a folder of the question that is gone after it: a build that ignores
  -- `--check-start` starts as in a sheet (off the screens, its config in the run's folder), not as the person's app
  write(
    "envy.lua",
    ([[
local t = os.getenv("CS_TEMP") or "unset"
local f = assert(io.open(%q, "wb"))
f:write(t)
f:close()
local here = vim.uv.fs_stat(vim.fs.dirname(t)) ~= nil
io.stdout:write(vim.json.encode({ schema = "appkit-check-start/1", ok = here, version = "1", proves = "no window",
  checks = { { name = "env", ok = here, detail = os.getenv("CS_FLAG") or "unset" } } }) .. "\n")
os.exit(here and 0 or 1)
]]):format(root .. "/seen.txt")
  )
  write(
    ".testing.lua",
    ([[return { plugin = 'p', minit = false, guards = { fs = 'off' }, sheets = { apps = { e = { run = { "app.exe" },
  env = { CS_FLAG = "1", CS_TEMP = "${temp}/config" },
  check_start = { exe = %q, args = { "--headless", "-u", "NONE", "-n", "-i", "NONE", "-l", "envy.lua" } } } } } }
]]):format(nv)
  )
  code, out = call({ "check-start", root })
  eq(code, 0, "the app's env is set and ${temp} is there while it answers: " .. out)
  ok(
    out:find("ok   e/env  1", 1, true) ~= nil,
    "... the flag of the entry reached the app: " .. out
  )
  local seen = assert(io.open(root .. "/seen.txt", "rb"))
  local temp = seen:read("*a")
  seen:close()
  ok(temp:find("check%-start/config$") ~= nil, "${temp} is a folder of the question: " .. temp)
  eq(vim.uv.fs_stat(vim.fs.dirname(temp)), nil, "... removed after it")
  write(
    ".testing.lua",
    ([[return { plugin = 'p', minit = false, sheets = { apps = { e = { run = { "app.exe" },
  env = { CS_TEMP = "${nope}" }, check_start = { exe = %q } } } } }
]]):format(nv)
  )
  code, out = call({ "check-start", root })
  eq(code, cs.EXIT_SKIP, "an env that does not expand: a skip")
  ok(out:find("env CS_TEMP: unknown ${nope}", 1, true) ~= nil, "... that says why: " .. out)

  write(".testing.lua", "return { plugin = 'p', minit = false }\n")
  code, out = call({ "check-start", root })
  eq(code, cs.EXIT_SKIP, "no app with check_start: a skip")
  ok(out:find("no app of sheets.apps has check_start", 1, true) ~= nil, "... that says so")
  eq(select(1, call({ "check-start", "--frobnicate" })), 2, "an unknown option is usage")

  -- the step of the fast run: green, red, and skipped (never green) as the command says
  local function step(apps)
    project(apps, "{ profiles = { fast = { 'check-start' } }, default = 'fast' }")
    local c, o =
      call({ "ci", "--root=" .. root, "--profile=fast", "--json=" .. root .. "/ci.json" })
    local f = io.open(root .. "/ci.json", "rb")
    local d = f and vim.json.decode(f:read("*a")) or {}
    if f then
      f:close()
    end
    return c, (d.steps or {})[1] or {}, o
  end
  local c1, s1, o1 = step({ a = "good.lua" })
  eq({ c1, s1.name, s1.state }, { 0, "check-start", "green" }, "the step is green: " .. o1)
  local c2, s2 = step({ b = "red.lua" })
  eq({ c2, s2.state }, { 1, "red" }, "the step is red")
  local _, s3 = step({ g = "gone" })
  eq(s3.state, "skipped", "an app that is not there skips the step, never green")
  ok(
    (s3.reason or ""):find("not there", 1, true) ~= nil,
    "... with its reason: " .. tostring(s3.reason)
  )

  vim.fn.delete(root, "rf")
end
