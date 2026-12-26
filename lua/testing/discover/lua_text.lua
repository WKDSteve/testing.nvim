---@module 'testing.discover.lua_text'
---@brief Lua source text helpers for sniffing: comments and string contents removed, offsets kept.
---@description
--- A small scanner, not a parser. `code_only` returns the text with every comment and the CONTENT of
--- every string literal replaced by spaces (newlines are kept), so the result has the same length
--- and the same line structure as the input: a position found in it is a position in the original.
--- Sniffing on that text cannot be fooled by `-- describe("x", ...)` or by a string that mentions
--- `H.eq`. The delimiters of a string stay, so `describe("name"` is still recognisably a call with a
--- string argument.
---
--- Pure Lua, no editor API.

local M = {}

---What can open a string literal or a comment, as plain text. Everything between two of them is taken over in one
---piece: a scanner that steps through a source byte by byte is what the cache key spends its time in.
local OPENERS = { '"', "'", "--", "[[", "[=" }

---The position of the next opener of `text` at or behind a position (`#text + 1` when there is none). The positions
---asked from must not go down: each opener is then searched for once over the whole text.
---@param text string
---@return fun(from: integer): integer
local function opener_finder(text)
  local none = #text + 1
  local at = {}
  for k = 1, #OPENERS do
    at[k] = 0
  end
  return function(from)
    local best = none
    for k = 1, #OPENERS do
      local p = at[k]
      if p < from then
        p = text:find(OPENERS[k], from, true) or none
        at[k] = p
      end
      if p < best then
        best = p
      end
    end
    return best
  end
end

---@param run string
---@return string
local function spaces(run)
  return string.rep(" ", #run)
end

---@param s string
---@return string
local function blank(s)
  if not s:find("\n", 1, true) then
    return spaces(s)
  end
  return (s:gsub("[^\n]+", spaces))
end

---Offset where the quoted string that opens at `i` (with the quote `c`) ends: its closing quote, or the line break
---that ends an unterminated one (past `n` when the text ends first). One scanner for all callers: a backslash
---escapes the next byte, `\z` skips the blanks and line breaks that follow, a backslash before CRLF is one escaped
---line break.
---@param text string
---@param i integer Offset of the opening quote.
---@param c string The quote character.
---@param n integer Length of `text`.
---@return integer j
local function string_end(text, i, c, n)
  -- the bytes that end the string or escape the next one; the ones in between are jumped over
  local stops = c == '"' and '[\\\n"]' or "[\\\n']"
  local j = i + 1
  while j <= n do
    local at = text:find(stops, j)
    if not at then
      return n + 1
    end
    j = at
    local d = text:sub(j, j)
    if d == "\\" then
      local nxt = text:sub(j + 1, j + 1)
      if nxt == "z" then
        j = text:find("[^%s]", j + 2) or (n + 1)
      elseif nxt == "\r" and text:sub(j + 2, j + 2) == "\n" then
        j = j + 3
      else
        j = j + 2
      end
    else
      break
    end
  end
  return j
end

---Text without comments and string contents, same length and line structure as `text`.
---@param text string
---@return string
function M.code_only(text)
  local out, i, n = {}, 1, #text
  local next_opener = opener_finder(text)
  while i <= n do
    local c = text:sub(i, i)
    if c == '"' or c == "'" then
      local j = string_end(text, i, c, n)
      local stop = math.min(j, n)
      local closed = text:sub(stop, stop) == c and stop > i
      if closed then
        out[#out + 1] = c .. blank(text:sub(i + 1, stop - 1)) .. c
      else
        out[#out + 1] = c .. blank(text:sub(i + 1, stop))
      end
      i = stop + 1
    elseif c == "-" and text:sub(i, i + 1) == "--" then
      local level = text:match("^%-%-%[(=*)%[", i)
      local stop
      if level then
        local _, e = text:find("]" .. level .. "]", i, true)
        stop = e or n
      else
        stop = (text:find("\n", i, true) or n + 1) - 1
      end
      out[#out + 1] = blank(text:sub(i, stop))
      i = stop + 1
    elseif c == "[" and text:match("^%[=*%[", i) then
      local level = text:match("^%[(=*)%[", i)
      local _, e = text:find("]" .. level .. "]", i, true)
      local stop = e or n
      -- keep the brackets, blank the inside: the literal still reads as one string argument
      local open_len = #level + 2
      local inner_end = e and (stop - open_len) or stop
      out[#out + 1] = text:sub(i, i + open_len - 1)
        .. blank(text:sub(i + open_len, inner_end))
        .. (e and text:sub(inner_end + 1, stop) or "")
      i = stop + 1
    else
      -- `c` itself is no opener after all (a lone `-` or `[`), or it is the first byte of a run of plain code
      local nxt = next_opener(i + 1)
      out[#out + 1] = text:sub(i, nxt - 1)
      i = nxt
    end
  end
  return table.concat(out)
end

---Comments only removed (string contents stay, long strings too; each comment leaves one blank): what the spec-list
---scraper of a project runner and the static scan of a harness need.
---@param text string
---@return string
function M.strip_comments(text)
  local out, i, n = {}, 1, #text
  local next_opener = opener_finder(text)
  while i <= n do
    local c = text:sub(i, i)
    if c == '"' or c == "'" then
      local j = string_end(text, i, c, n)
      out[#out + 1] = text:sub(i, j)
      i = j + 1
    elseif c == "[" and text:match("^%[=*%[", i) then
      -- a long string keeps its text, comment markers inside it included
      local level = text:match("^%[(=*)%[", i)
      local _, e = text:find("]" .. level .. "]", i, true)
      out[#out + 1] = text:sub(i, e or n)
      i = (e or n) + 1
    elseif c == "-" and text:sub(i + 1, i + 1) == "-" then
      local level = text:match("^%-%-%[(=*)%[", i)
      local stop
      if level then
        local _, e = text:find("]" .. level .. "]", i, true)
        stop = e or n
      else
        stop = (text:find("\n", i, true) or n + 1) - 1
      end
      out[#out + 1] = " "
      i = stop + 1
    else
      local nxt = next_opener(i + 1)
      out[#out + 1] = text:sub(i, nxt - 1)
      i = nxt
    end
  end
  return table.concat(out)
end

---@class Testing.LuaText.String
---@field s integer Offset of the opening delimiter.
---@field e integer Offset of the closing delimiter (or the last byte of an unterminated string).
---@field content string The raw text between the delimiters (escapes are NOT interpreted).

---Every string literal of `text` outside comments, in source order. A scanner like `code_only`: quoted
---strings end at their quote or at a newline, long strings (`[[...]]`) at their closing bracket.
---@param text string
---@return Testing.LuaText.String[]
function M.strings(text)
  local out, i, n = {}, 1, #text
  local next_opener = opener_finder(text)
  while i <= n do
    local c = text:sub(i, i)
    if c == '"' or c == "'" then
      local j = string_end(text, i, c, n)
      local stop = math.min(j, n)
      local closed = text:sub(stop, stop) == c and stop > i
      out[#out + 1] = {
        s = i,
        e = stop,
        content = text:sub(i + 1, closed and stop - 1 or stop),
      }
      i = stop + 1
    elseif c == "-" and text:sub(i, i + 1) == "--" then
      local level = text:match("^%-%-%[(=*)%[", i)
      local stop
      if level then
        local _, e = text:find("]" .. level .. "]", i, true)
        stop = e or n
      else
        stop = (text:find("\n", i, true) or n + 1) - 1
      end
      i = stop + 1
    elseif c == "[" and text:match("^%[=*%[", i) then
      local level = text:match("^%[(=*)%[", i)
      local open_len = #level + 2
      local close_at, e = text:find("]" .. level .. "]", i + open_len, true)
      local stop = e or n
      out[#out + 1] = {
        s = i,
        e = stop,
        content = text:sub(i + open_len, close_at and close_at - 1 or stop),
      }
      i = stop + 1
    else
      i = next_opener(i + 1)
    end
  end
  return out
end

return M
