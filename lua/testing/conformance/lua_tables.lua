---@module 'testing.conformance.lua_tables'
-- @cache-allow outside (the `".."` key below is the Lua concatenation operator, not a path)
---@brief Reads table constructors out of Lua text without running it (K17).
---@description
--- A small tokenizer and a tolerant expression reader: enough to see the keys and literal values of a
--- `DEFAULTS.lua` and of the code blocks of a documentation page. Nothing is loaded or executed, so a
--- hostile repository cannot do anything here. What is not a literal (a call, a variable, a function)
--- is `opaque`: its key is known, its value is not. The readers never fail on broken input (a documentation
--- block is often not valid Lua) and every step moves forward.

local M = {}

---Deepest table nesting that is read; below it a table is opaque.
M.MAX_DEPTH = 40

---@class Testing.Conformance.LuaToken
---@field k "name"|"str"|"num"|"sym"
---@field v string
---@field line integer

---@class Testing.Conformance.LuaSource
---@field tokens Testing.Conformance.LuaToken[]
---@field comments table<integer, string[]> Comment texts by the index of the token that follows them.

---@class Testing.Conformance.LuaNode
---@field t "table"|"lit"|"opaque"|"ref"
---@field v? string `lit`: the canonical spelling of the value; `ref`: the name.
---@field entries? { key: string, node: Testing.Conformance.LuaNode, line: integer }[]
---@field positional? Testing.Conformance.LuaNode[]
---@field commented? string[] Keys of commented-out entries (`-- key = value`).
---@field map? boolean The table has keys that are no identifiers: it holds data, not options.
---@field last? integer `table`: index of the closing brace.
---@field line? integer
---@field func? boolean `opaque`: it is a function.

local ESCAPES = { n = "\n", t = "\t", r = "\r" }

local BLOCK_OPEN = { ["function"] = true, ["if"] = true, ["do"] = true, ["repeat"] = true }
local BRACKET_OPEN = { ["{"] = true, ["("] = true, ["["] = true }
local BRACKET_CLOSE = { ["}"] = true, [")"] = true, ["]"] = true }
local TERMINATOR = { [","] = true, [";"] = true, ["}"] = true, [")"] = true }
local BINARY = {
  ["+"] = true,
  ["-"] = true,
  ["*"] = true,
  ["/"] = true,
  ["%"] = true,
  ["^"] = true,
  [".."] = true,
  ["=="] = true,
  ["~="] = true,
  ["<"] = true,
  [">"] = true,
  ["<="] = true,
  [">="] = true,
  ["and"] = true,
  ["or"] = true,
}

---Split Lua text into tokens and comments.
---@param src string
---@return Testing.Conformance.LuaSource
function M.tokenize(src)
  local tokens, comments = {}, {}
  local pos, line, n = 1, 1, #src

  ---@param to integer Last byte of the piece that is consumed.
  local function advance(to)
    for _ in src:sub(pos, to):gmatch("\n") do
      line = line + 1
    end
    pos = to + 1
  end
  local function push(k, v, to)
    tokens[#tokens + 1] = { k = k, v = v, line = line }
    advance(to)
  end
  ---The content and the end of a long bracket that opens at `at`, or nil.
  local function long(at)
    local eqs = src:match("^%[(=*)%[", at)
    if not eqs then
      return nil
    end
    local from = at + #eqs + 2
    local i, j = src:find("]" .. eqs .. "]", from, true)
    if not i then
      return src:sub(from), n
    end
    return src:sub(from, i - 1), j
  end

  while pos <= n do
    local c = src:sub(pos, pos)
    if c:match("%s") then
      local _, j = src:find("^%s+", pos)
      advance(j --[[@as integer]])
    elseif c == "-" and src:sub(pos + 1, pos + 1) == "-" then
      local body, to = long(pos + 2)
      if not body then
        local nl = src:find("\n", pos, true)
        to = nl and nl - 1 or n
        body = src:sub(pos + 2, to)
      end
      local at = #tokens + 1
      comments[at] = comments[at] or {}
      table.insert(comments[at], body)
      advance(to --[[@as integer]])
    elseif c == "[" and src:match("^%[=*%[", pos) then
      local body, to = long(pos)
      push("str", body, to)
    elseif c == '"' or c == "'" then
      local out, i = {}, pos + 1
      while i <= n do
        local d = src:sub(i, i)
        if d == "\\" then
          local e = src:sub(i + 1, i + 1)
          out[#out + 1] = ESCAPES[e] or e
          i = i + 2
        elseif d == c or d == "\n" then
          break
        else
          out[#out + 1] = d
          i = i + 1
        end
      end
      push("str", table.concat(out), math.min(i, n))
    elseif c:match("[%a_]") then
      local _, j = src:find("^[%w_]+", pos)
      push("name", src:sub(pos, j), j)
    elseif c:match("%d") then
      local _, j = src:find("^0[xX]%x+", pos)
      if not j then
        _, j = src:find("^%d+%.?%d*", pos)
        local _, e = src:find("^[eE][%+%-]?%d+", j + 1)
        j = e or j
      end
      push("num", src:sub(pos, j), j)
    else
      local three = src:sub(pos, pos + 2)
      local two = src:sub(pos, pos + 1)
      local sym = c
      if three == "..." then
        sym = three
      elseif
        two == ".."
        or two == "=="
        or two == "~="
        or two == "<="
        or two == ">="
        or two == "::"
      then
        sym = two
      end
      push("sym", sym, pos + #sym - 1)
    end
  end
  return { tokens = tokens, comments = comments }
end

---A binary operator. A string that spells one (`"-"`, `"and"`) is a value.
---@param t Testing.Conformance.LuaToken|nil
---@return boolean
local function operator(t)
  return t ~= nil and t.k ~= "str" and BINARY[t.v] == true
end

---Does the token `j` start the next statement or entry: a terminator, or a new line that does not go on with
---an operator, a member access or a call chain?
---@param tokens Testing.Conformance.LuaToken[]
---@param j integer
---@return boolean
local function ends(tokens, j)
  local t = tokens[j]
  if not t or (t.k == "sym" and TERMINATOR[t.v]) then
    return true
  end
  local before = tokens[j - 1]
  return t.line > before.line
    and not operator(t)
    and not operator(before)
    and not (t.k == "sym" and (t.v == "." or t.v == ":"))
end

---Index of the token after the expression that starts at `i`. Every step moves forward, and it never reads
---past the statement or entry the expression belongs to.
---@param tokens Testing.Conformance.LuaToken[]
---@param i integer
---@return integer
local function skip(tokens, i)
  local depth = 0
  local j = i
  while tokens[j] do
    local t = tokens[j]
    if depth == 0 and j > i and ends(tokens, j) then
      return j
    end
    if t.k == "sym" then
      if BRACKET_OPEN[t.v] then
        depth = depth + 1
      elseif BRACKET_CLOSE[t.v] then
        depth = depth - 1
        if depth < 0 then
          return j
        end
      end
    elseif t.k == "name" then
      if BLOCK_OPEN[t.v] then
        depth = depth + 1
      elseif t.v == "end" or t.v == "until" then
        depth = depth - 1
      end
    end
    j = j + 1
  end
  return j
end

---The value of a numeric expression (`1024 * 1024`), or nil.
---@param tokens Testing.Conformance.LuaToken[]
---@param from integer
---@param to integer Index after the last token.
---@return number|nil
local function arithmetic(tokens, from, to)
  local i = from
  local function peek()
    return i < to and tokens[i].v or nil
  end
  local sum
  local function atom(depth)
    local t = i < to and tokens[i] or nil
    if not t or depth > 20 then
      return nil
    end
    i = i + 1
    if t.k == "num" then
      return tonumber(t.v)
    end
    if t.v == "-" then
      local v = atom(depth + 1)
      return v and -v
    end
    if t.v == "(" then
      local v = sum(depth + 1)
      if peek() ~= ")" then
        return nil
      end
      i = i + 1
      return v
    end
    return nil
  end
  local function product(depth)
    local v = atom(depth)
    while v and (peek() == "*" or peek() == "/") do
      local op = tokens[i].v
      i = i + 1
      local w = atom(depth)
      if not w then
        return nil
      end
      if op == "*" then
        v = v * w
      else
        v = v / w
      end
    end
    return v
  end
  sum = function(depth)
    local v = product(depth)
    while v and (peek() == "+" or peek() == "-") do
      local op = tokens[i].v
      i = i + 1
      local w = product(depth)
      if not w then
        return nil
      end
      v = op == "+" and v + w or v - w
    end
    return v
  end
  local v = sum(0)
  if i ~= to then
    return nil
  end
  return v
end

---@param s string
---@return boolean
function M.is_identifier(s)
  return s:match("^[%a_][%w_]*$") ~= nil
end

local parse_table

---Read the expression that starts at token `i`.
---@param source Testing.Conformance.LuaSource
---@param i integer
---@param depth? integer
---@return Testing.Conformance.LuaNode node
---@return integer next Index after the expression.
function M.expr(source, i, depth)
  local tokens = source.tokens
  local t = tokens[i]
  depth = depth or 0
  if not t then
    return { t = "opaque" }, i + 1
  end
  if t.k == "sym" and t.v == "{" and depth < M.MAX_DEPTH then
    local node = parse_table(source, i, depth + 1)
    local after = node.last + 1
    if operator(tokens[after]) then
      return { t = "opaque" }, skip(tokens, after)
    end
    return node, after
  end
  if ends(tokens, i + 1) then
    local next_i = i + 1
    if t.k == "str" then
      return { t = "lit", v = "s:" .. t.v }, next_i
    elseif t.k == "num" then
      local n = tonumber(t.v)
      if n then
        return { t = "lit", v = ("n:%.14g"):format(n) }, next_i
      end
    elseif t.v == "true" or t.v == "false" or t.v == "nil" then
      return { t = "lit", v = t.v }, next_i
    elseif t.k == "name" then
      return { t = "ref", v = t.v }, next_i
    end
    return { t = "opaque" }, next_i
  end
  local stop = math.max(skip(tokens, i), i + 1)
  local n = arithmetic(tokens, i, stop)
  if n then
    return { t = "lit", v = ("n:%.14g"):format(n) }, stop
  end
  return { t = "opaque", func = t.v == "function" }, stop
end

---A list of literals is one literal value.
---@param node Testing.Conformance.LuaNode
local function as_list(node)
  if #node.entries > 0 or node.map or #node.commented > 0 then
    return
  end
  local out = {}
  for _, item in ipairs(node.positional) do
    if item.t ~= "lit" and not (item.t == "table" and item.v) then
      return
    end
    out[#out + 1] = ("%d:%s"):format(#item.v, item.v)
  end
  node.v = "l:{" .. table.concat(out, ",") .. "}"
end

---@param source Testing.Conformance.LuaSource
---@param i integer Index of the `{`.
---@param depth integer
---@return Testing.Conformance.LuaNode
parse_table = function(source, i, depth)
  local tokens = source.tokens
  ---@type Testing.Conformance.LuaNode
  local node = { t = "table", entries = {}, positional = {}, commented = {}, line = tokens[i].line }
  local elided = false
  local function comments_at(at)
    for _, c in ipairs(source.comments[at] or {}) do
      elided = elided or c:find("...", 1, true) ~= nil or c:find("\226\128\166", 1, true) ~= nil
      local key = c:match("^%s*([%a_][%w_]*)%s*=[^=]") or c:match("^%s*([%a_][%w_]*)%s*=%s*$")
      if key then
        node.commented[#node.commented + 1] = key
      end
    end
  end
  local function v(j)
    return tokens[j] and tokens[j].v or nil
  end
  local function sym(j, s)
    return tokens[j] ~= nil and tokens[j].k == "sym" and tokens[j].v == s
  end
  local j = i + 1
  while tokens[j] and not sym(j, "}") do
    comments_at(j)
    local t = tokens[j]
    if sym(j, ",") or sym(j, ";") or sym(j, ")") or sym(j, "]") then
      j = j + 1
    else
      local key, line = nil, t.line
      if t.k == "name" and sym(j + 1, "=") then
        key, j = t.v, j + 2
      elseif
        sym(j, "[")
        and tokens[j + 1]
        and tokens[j + 1].k == "str"
        and sym(j + 2, "]")
        and sym(j + 3, "=")
      then
        key, j = v(j + 1), j + 4
        if
          not M.is_identifier(key --[[@as string]])
        then
          node.map = true
        end
      elseif sym(j, "[") then
        local close = skip(tokens, j + 1)
        if sym(close, "]") and sym(close + 1, "=") then
          node.map = true
          j = close + 2
        else
          j = j + 1
        end
      end
      local child, next_j = M.expr(source, j, depth)
      j = math.max(next_j, j + 1)
      if key then
        node.entries[#node.entries + 1] = { key = key, node = child, line = line }
      else
        node.positional[#node.positional + 1] = child
      end
    end
  end
  comments_at(j)
  node.last = j
  if not elided then
    as_list(node)
  end
  return node
end

---The table a `DEFAULTS.lua` returns, with `M.key = value` statements and local tables folded in.
---@param src string
---@return Testing.Conformance.LuaNode|nil root
---@return string|nil why
function M.returned_table(src)
  local source = M.tokenize(src)
  local tokens = source.tokens
  local locals, assigned, picked = {}, {}, {}
  local result
  local function v(j)
    return tokens[j] and tokens[j].v or nil
  end
  ---`vim.deepcopy(<x>)` is `<x>`.
  local function unwrap(j)
    if v(j) == "vim" and v(j + 1) == "." and v(j + 2) == "deepcopy" and v(j + 3) == "(" then
      return j + 4
    end
    return j
  end
  local depth, i = 0, 1
  while tokens[i] do
    local t = tokens[i]
    local jump
    if t.k == "name" then
      if
        depth == 0
        and t.v == "local"
        and tokens[i + 1]
        and tokens[i + 1].k == "name"
        and v(i + 1) ~= "function" -- `local function` opens a block, it is no table
      then
        local j = i + 2
        while v(j) and v(j) ~= "=" and tokens[j].line == t.line do
          j = j + 1
        end
        if v(j) == "=" then
          local at = unwrap(j + 1)
          if v(at) == "{" then
            local node, next_i = M.expr(source, at)
            locals[v(i + 1)] = node
            jump = next_i
          end
        end
      elseif depth == 0 and t.v == "return" then
        local at = unwrap(i + 1)
        if v(at) == "function" then
          -- `return function() return { ... } end`
          while v(at) and v(at) ~= "return" do
            at = at + 1
          end
          at = unwrap(at + 1)
        end
        if v(at) == "{" then
          result = M.expr(source, at)
        elseif v(at) then
          result = locals[v(at)]
          local k = at + 1
          while v(k) == "." and v(k + 1) do
            picked[#picked + 1] = v(k + 1)
            k = k + 2
          end
        end
        break
      elseif depth == 0 and locals[t.v] and v(i + 1) == "." then
        local path, j = {}, i + 1
        while v(j) == "." and tokens[j + 1] and tokens[j + 1].k == "name" do
          path[#path + 1] = tokens[j + 1].v
          j = j + 2
        end
        if v(j) == "=" then
          local node, next_i = M.expr(source, j + 1)
          assigned[#assigned + 1] = { name = t.v, path = path, node = node, line = t.line }
          if node.t == "table" then
            jump = next_i
          end
        end
      end
      if not jump then
        if BLOCK_OPEN[t.v] then
          depth = depth + 1
        elseif t.v == "end" or t.v == "until" then
          depth = math.max(depth - 1, 0)
        end
      end
    elseif t.k == "sym" then
      if BRACKET_OPEN[t.v] then
        depth = depth + 1
      elseif BRACKET_CLOSE[t.v] then
        depth = math.max(depth - 1, 0)
      end
    end
    i = jump or i + 1
  end

  if not result or result.t ~= "table" then
    return nil, "it returns no table constructor"
  end

  -- `M.a.b = value`
  for _, a in ipairs(assigned) do
    local node = locals[a.name]
    for k = 1, #a.path do
      if not node or node.t ~= "table" then
        break
      end
      local found
      for _, e in ipairs(node.entries) do
        if e.key == a.path[k] then
          found = e
        end
      end
      if not found then
        found = {
          key = a.path[k],
          line = a.line,
          node = { t = "table", entries = {}, positional = {}, commented = {} },
        }
        node.entries[#node.entries + 1] = found
        node.v = nil
      end
      if k == #a.path then
        found.node = a.node
      end
      node = found.node
    end
  end

  -- `key = some_local_table`
  local seen = {}
  local function resolve(node)
    if seen[node] then
      return
    end
    seen[node] = true
    for _, e in ipairs(node.entries) do
      if e.node.t == "ref" then
        e.node = locals[e.node.v] or { t = "opaque" }
      end
      if e.node.t == "table" then
        resolve(e.node)
      end
    end
  end
  resolve(result)
  for _, key in ipairs(picked) do
    local found
    for _, e in ipairs(result.entries) do
      if e.key == key then
        found = e.node
      end
    end
    if not found or found.t ~= "table" then
      return nil, "it returns a field that is no table"
    end
    result = found
  end
  return result
end

return M
