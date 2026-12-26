-- TESTS/testing/scan_edges_spec.lua -- the edges at which a faster scan could answer differently: comment markers in
-- strings and string delimiters in comments, long brackets, CRLF, unterminated constructs, and inputs that are
-- spelled so that a search by a literal word could miss them. The answers go into the cache key: a different one
-- would let an old green verdict stand for changed code, or drop one that still holds.

---@diagnostic disable: missing-fields

-- @cache-allow env
-- @cache-allow time
-- @cache-env A B C D HOME
-- (the fixtures of this spec spell out reads of the environment; nothing of it is read)
return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local lua_text = require("testing.discover.lua_text")
  local scan = require("testing.affected.scan")

  -- ---------------------------------------------------------------- the three readings of a source
  -- { text, without comments, code only, { { first, last, content } of every string } }
  local cases = {
    {
      "a = \"x -- y [[z\" .. '--[[' -- c",
      "a = \"x -- y [[z\" .. '--[['  ",
      "a = \"          \" .. '    '     ",
      { { 5, 16, "x -- y [[z" }, { 21, 26, "--[[" } },
    },
    { "a --[==[ one\n]] still ]==] b", "a   b", "a           \n              b", {} },
    { "t[u[v[1]]] - -x - 1 [2]", "t[u[v[1]]] - -x - 1 [2]", "t[u[v[1]]] - -x - 1 [2]", {} },
    {
      "x = [=[ a ]] -- b ]=] y [==z",
      "x = [=[ a ]] -- b ]=] y [==z",
      "x = [=[           ]=] y [==z",
      { { 5, 21, " a ]] -- b " } },
    },
    { "a = 1 --[[ open\nsecond", "a = 1  ", "a = 1          \n      ", {} },
    {
      "s = [[ open\nsecond",
      "s = [[ open\nsecond",
      "s = [[     \n      ",
      { { 5, 18, " open\nsecond" } },
    },
    {
      's = "open\nnext = 1 -- c',
      's = "open\nnext = 1  ',
      's = "    \nnext = 1     ',
      { { 5, 10, "open\n" } },
    },
    {
      "s = 'ends in a backslash\\",
      "s = 'ends in a backslash\\",
      "s = '                    ",
      { { 5, 25, "ends in a backslash\\" } },
    },
    {
      's = "a\\z  \r\n\n  b" t = "c\\\r\nd"',
      's = "a\\z  \r\n\n  b" t = "c\\\r\nd"',
      's = "      \n\n   " t = "   \n "',
      { { 5, 17, "a\\z  \r\n\n  b" }, { 23, 29, "c\\\r\nd" } },
    },
    {
      "a --x\r\nb = [[\r\n]] --[[\r\n]] c",
      "a  \nb = [[\r\n]]   c",
      "a     \nb = [[ \n]]      \n   c",
      { { 12, 17, "\r\n" } },
    },
    {
      "[[[ ]] --[ [ no long ]]\n--[=x\ny[=",
      "[[[ ]]  \n \ny[=",
      "[[  ]]                 \n     \ny[=",
      { { 1, 6, "[ " } },
    },
    { "-", "-", "-", {} },
    { "[", "[", "[", {} },
  }
  for _, case in ipairs(cases) do
    local text, nocomment, code, strings = case[1], case[2], case[3], case[4]
    local shown = vim.inspect(text)
    eq(lua_text.strip_comments(text), nocomment, "strip_comments " .. shown)
    eq(lua_text.code_only(text), code, "code_only " .. shown)
    local got = {}
    for _, s in ipairs(lua_text.strings(text)) do
      got[#got + 1] = { s.s, s.e, s.content }
    end
    eq(got, strings, "strings " .. shown)
  end

  -- ---------------------------------------------------------------- hidden inputs
  ---@param text string
  ---@return string[] hits The names of the markers that are set.
  local function marks(text)
    local m = scan.analyze(text).markers
    local hits = {}
    for _, k in ipairs({
      "time",
      "random",
      "spawn",
      "net",
      "io",
      "dirscan",
      "dynload",
      "eol",
      "env_computed",
      "env_whole",
    }) do
      if m[k] then
        hits[#hits + 1] = k
      end
    end
    return hits
  end
  local expected = {
    { "local o = os", { "time" } },
    { "local o =\r\n\t  os", { "time" } },
    { "f(x, os)", { "time" } },
    { "t = { os = 1 }", {} },
    { "local os_name = a.os", {} },
    { "local f = vim.fn", { "time" } },
    { "f(\n  vim.loop )", { "time" } },
    { "local x = vim.uv.cwd", {} },
    { "os . time()", {} },
    { "x.now ()", { "time" } },
    { "uptime()", { "time" } },
    { 'vim.cmd("!ls")', {} },
    { "s:source()", { "io" } },
    { "vim.fs.dirname(p)", {} },
    { "vim.fs.dir(p)", { "io", "dirscan" } },
    { "x = '\\13'", { "eol" } },
    { "x = '\\\\r'", {} },
    { "local EOL = 1", { "eol" } },
    { "vim.fn['environ']()", { "time", "env_whole" } },
    { "call('environ')", { "env_whole" } },
    { "local e = vim.env\nreturn e", { "env_whole" } },
    { "environ()", { "env_whole" } },
    { "ctx.environ()", {} },
    { "local g = os.getenv", { "env_computed" } },
    { "vim.fn.call('getenv', name)", { "env_computed" } },
    { "-- os.getenv(n)\n--[[ os.time() ]]", {} },
  }
  for _, case in ipairs(expected) do
    eq(marks(case[1]), case[2], "markers of " .. vim.inspect(case[1]))
  end
  -- a literal name, in every spelling that searches for the word `getenv` in another way
  for _, text in ipairs({
    "os['getenv']('A')",
    "vim.fn.call('getenv', { 'A' })",
    'nvim_call_function("getenv", { "A" })',
    "os.getenv'A'",
    "pcall(os.getenv, 'A')",
    "getenv( 'A' )",
    "local v = vim.env.A",
    "local v = vim.env[ 'A' ]",
  }) do
    eq(scan.analyze(text).markers.env, { "A" }, "names of " .. text)
  end

  -- ---------------------------------------------------------------- an alias of a wrapper, as a whole word only
  local function wrapped(text)
    return scan.analyze(text).wrapped
  end
  eq(
    wrapped("local w = require('lib.w')\nw.load('a.b')\nxw = 1 wx = 2 foo.w = 3 w_ = 4\n"),
    { ["lib.w"] = { members = { "load" }, names = { "a.b" } } },
    "the alias only as a word"
  )
  eq(wrapped("local w = require('lib.w')\nw.load('a.b')\nf(w)\n"), {}, "passed on")
end
