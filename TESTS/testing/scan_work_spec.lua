-- TESTS/testing/scan_work_spec.lua -- what the static scan costs, COUNTED and not timed: the bytes its string
-- functions look at or copy. The scan is what the first cache key of a run spends its time in (every
-- module of the project and of its dependencies is read), so it has to stay linear in the size of a file, and a search
-- that can only answer "not here" must not be a pattern search over the whole file.

return function(H)
  local ok = H.ok
  local scan = require("testing.affected.scan")

  local NAMES = { "find", "match", "gmatch", "gsub", "sub" }

  ---Run `fn` with the string functions counted. A search is charged the bytes from where it starts to where it stops
  ---(a miss: to the end), an anchored one a single byte, a copy its length. A search of the pattern engine is counted
  ---a second time on its own: it tries the pattern at every byte, a plain search skips to the first byte of the word.
  ---@param fn fun()
  ---@return integer bytes All searches and copies.
  ---@return integer calls
  ---@return integer pattern_bytes The searches of the pattern engine alone.
  local function work(fn)
    -- the table behind `text:find` (the global `string`)
    local lib = getmetatable("").__index
    local real = {}
    for _, name in ipairs(NAMES) do
      real[name] = lib[name]
    end
    local len, sub, byte = string.len, real.sub, string.byte
    local bytes, calls, pattern_bytes = 0, 0, 0
    local function charge(n, engine)
      calls = calls + 1
      bytes = bytes + math.max(1, n)
      if engine then
        pattern_bytes = pattern_bytes + math.max(1, n)
      end
    end
    local function searched(s, pattern, init, stop, plain)
      if not plain and byte(pattern, 1) == 94 then -- ^
        return charge(1, true)
      end
      charge((stop or len(s)) - (init or 1) + 1, not plain)
    end
    lib.find = function(s, pattern, init, plain)
      local from, to, a, b = real.find(s, pattern, init, plain)
      searched(s, pattern, init, to, plain)
      return from, to, a, b
    end
    lib.match = function(s, pattern, init)
      searched(s, pattern, init)
      return real.match(s, pattern, init)
    end
    lib.gmatch = function(s, pattern)
      charge(len(s), true)
      return real.gmatch(s, pattern)
    end
    lib.gsub = function(s, pattern, repl, n)
      charge(len(s), true)
      return real.gsub(s, pattern, repl, n)
    end
    lib.sub = function(s, i, j)
      local out = sub(s, i, j)
      charge(len(out))
      return out
    end
    local good, err = pcall(fn)
    for _, name in ipairs(NAMES) do
      lib[name] = real[name]
    end
    assert(good, err)
    return bytes, calls, pattern_bytes
  end

  ---@param block string
  ---@param times integer
  local function cost(block, times)
    local text = block:rep(times)
    local bytes, calls, pattern_bytes = work(function()
      scan.analyze(text)
    end)
    return bytes, calls, pattern_bytes, #text
  end

  -- ---------------------------------------------------------------- four times the text, four times the work
  local shapes = {
    { "plain code", "local alpha = beta + gamma\n" },
    { "brackets and minus signs", "t[k] = u[v[w]] - 1 - -x\n" },
    { "strings", [[local s = "one\"two" .. 'three' .. [==[four]==] .. "a/b.lua"]] .. "\n" },
    { "comments", "local a = 1 -- os.time()\n--[[ getenv ]]\n--[=[ x ]=]\n" },
    { "no line break", "x=y;" },
    { "near misses", "close(os_name) ; vim.api.nvim_buf(self.random_id, nowhere)\n" },
    { "environment reads", 'local v = os.getenv("A") or vim.env.B or getenv(name)\n' },
    { "requires", 'require("a.b").c("d")\n' },
  }
  for _, shape in ipairs(shapes) do
    local name, block = shape[1], shape[2]
    local small = cost(block, 200)
    local big = cost(block, 800)
    ok(
      big <= 4.6 * small,
      ("%s: 4 x the text costs %.1f x the work (%d -> %d)"):format(name, big / small, small, big)
    )
  end

  -- ---------------------------------------------------------------- many aliases are not one search of the file each
  -- every `local a = require("x")` is followed to its uses (`testing.affected.wrapped`): the blocks above repeat one
  -- name, so this shape needs names of its own
  ---@param times integer
  local function aliases(times)
    local lines = {}
    for i = 1, times do
      lines[i] = ('local a%d = require("m%d")\na%d.f("x")\n'):format(i, i, i)
    end
    local text = table.concat(lines)
    local found
    local bytes = work(function()
      found = scan.analyze(text).wrapped
    end)
    return bytes, found
  end
  local few = aliases(200)
  local many, found = aliases(800)
  ok(
    many <= 4.6 * few,
    ("aliases: 4 x the text costs %.1f x the work (%d -> %d)"):format(many / few, few, many)
  )
  -- the walk still reads the uses: a module that is used as `alias.member("literal")` only is listed
  ok(next(found) ~= nil, "aliases: the modules used as a wrapper are listed")

  -- ---------------------------------------------------------------- code that holds nothing is not searched over and over
  local _, calls, pattern_bytes, size = cost("local alpha = beta + gamma\n", 800)
  ok(
    pattern_bytes <= 10 * size,
    ("plain code: %.0f bytes of pattern search per byte of text"):format(pattern_bytes / size)
  )
  -- the lexers jump from one string or comment to the next; they do not step through the source
  ok(calls <= 1000, ("plain code of %d bytes: %d string calls"):format(size, calls))

  -- ---------------------------------------------------------------- the counter restores what it replaces
  ok(("abc"):find("b", 1, true) == 2 and ("abc"):sub(2) == "bc", "string functions are back")
end
