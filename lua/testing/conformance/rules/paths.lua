---@module 'testing.conformance.rules.paths'
---@brief Static rule: a real path is not handed to a function that resolves `$NAME` and `~` in it.
---@description
--- `vim.fs.normalize` replaces `$NAME` by the variable and a leading `~` by the home directory; `vim.fs.dir`, `find`,
--- `root` and `relpath` do the same with their argument and have no switch for it. A file or directory really called
--- `$NAME` is then another one. The rule asks for a decision at each call:
---
---   * `vim.fs.normalize(p, { expand_env = false })` for a real name, `{ expand_env = true }` for a typed one (options in
---     a `local` table of the file are followed);
---   * another function for the four others (`testing.paths.dir`, `uv.fs_scandir`);
---   * `-- literal-paths: <reason>` on the line of the call, or in the comment right above it, where the call stays.
---
--- It follows aliases (`local normalize = vim.fs.normalize`, `local fs = vim.fs`), calls over several lines and the
--- function handed on as a value (`pcall(vim.fs.dir, d)`). It is a scan of the text without comments and strings, no
--- parser: an alias counts from its line to the next `local` of the same name, whatever block that is in.
---
--- A warning in every repository (K15); testing.nvim holds itself to no hit at all
--- (`TESTS/testing/conformance_literal_paths_spec.lua`).

local lua_text = require("testing.discover.lua_text")
local util = require("testing.conformance.util")

local M = {}

---The functions of `vim.fs` that resolve; `normalize` alone can be told not to.
local RESOLVES = { normalize = true, dir = true, find = true, root = true, relpath = true }

---Most items the rule returns before it summarizes the rest (as in `testing.conformance.rules.hygiene`).
local MAX_ITEMS = 20

local MARK = "%-%-+%s*literal%-paths:%s*(.-)%s*$"

---@class Testing.Conformance.Paths.Hit
---@field line integer
---@field fn string `normalize`, `dir`, `find`, `root` or `relpath`.
---@field kind "call"|"value"|"unreasoned" Called, handed on as a value, or exempt without a reason.
---@field s integer Offset of the name in the text.
---@field e integer Offset of its last character.

---The arguments of the bracket that opens at `at`, split at their commas.
---@param code string
---@param at integer
---@return string[]
local function arguments(code, at)
  local out, depth, from = {}, 0, at + 1
  for i = at, #code do
    local c = code:sub(i, i)
    if c == "(" or c == "{" or c == "[" then
      depth = depth + 1
    elseif c == ")" or c == "}" or c == "]" then
      depth = depth - 1
      if depth == 0 then
        out[#out + 1] = code:sub(from, i - 1)
        return out
      end
    elseif c == "," and depth == 1 then
      out[#out + 1] = code:sub(from, i - 1)
      from = i + 1
    end
  end
  return out
end

---Does this argument say what happens to `$NAME`: a table with `expand_env`, or the name of such a table?
---@param code string
---@param arg string|nil
---@return boolean
local function decides(code, arg)
  if not arg then
    return false
  end
  if arg:find("%f[%w_]expand_env%s*=") then
    return true
  end
  local name = arg:match("^%s*([%a_][%w_]*)%s*$")
  local body = name and code:match("%f[%w_]local%s+" .. name .. "%s*=%s*(%b{})")
  return body ~= nil and body:find("%f[%w_]expand_env%s*=") ~= nil
end

---The expression list behind a `local ... =` as far as it is made of plain names: `vim.fs.normalize, vim.fs`. A call
---or a comparison is no plain name and ends the list.
---@param code string
---@param at integer
---@return { s: integer, name: string }[]
local function plain_list(code, at)
  local out = {}
  while true do
    local s, e = code:match("^%s*()[%a_][%w_]*()", at)
    if not s then
      return out
    end
    while true do
      local more = code:match("^%s*%.%s*[%a_][%w_]*()", e)
      if not more then
        break
      end
      e = more
    end
    if code:match("^%s*[%(\"'%[{:=~<>]", e) or code:match("^%s*and%f[^%w_]", e) then
      return out
    end
    out[#out + 1] = { s = s, name = (code:sub(s, e - 1):gsub("%s+", "")) }
    at = code:match("^%s*,()", e)
    if not at then
      return out
    end
  end
end

---@class Testing.Conformance.Paths.Ref
---@field s integer
---@field e integer
---@field fn string

---Every use of one of the functions, by its own name or by an alias, in the order of the text. The lines that make an
---alias are no use.
---@param code string
---@return Testing.Conformance.Paths.Ref[]
local function references(code)
  local out, defines = {}, {}
  local function add(s, e, fn)
    local before = code:sub(math.max(1, s - 200), s - 1)
    -- `x.vim.fs` and `self:normalize` are something else, `a .. normalize(b)` is not
    local member = before:match("[%.:]%s*$") and not before:match("%.%.%s*$")
    if RESOLVES[fn] and not member then
      out[#out + 1] = { s = s, e = e, fn = fn }
    end
  end
  for at, names, from in code:gmatch("()%f[%w_]local%s+([%a_][%w_]*[%w_%s,]-)%s*=()") do
    -- `local a` without a value and a `local b = ...` behind it read as one list
    names = names:match(".*%f[%w_]local%s+(.*)$") or names
    local exprs, i = plain_list(code, from), 0
    for name in names:gmatch("[%a_][%w_]*") do
      i = i + 1
      local expr = exprs[i]
      local fn = expr and expr.name:match("^vim%.fs%.([%w_]+)$")
      if expr and (expr.name == "vim.fs" or (fn and RESOLVES[fn])) then
        defines[expr.s] = true
        local stop = code:find("%f[%w_]local%s+" .. name .. "%f[^%w_]", from)
          or code:find("%f[%w_]local%s+function%s+" .. name .. "%f[^%w_]", from)
          or #code + 1
        local use = "()%f[%w_]" .. name .. (fn and "%f[^%w_]()" or "%s*%.%s*([%a_][%w_]*)()")
        for s, x, y in code:sub(1, stop - 1):gmatch(use, at) do
          if s >= from and not fn then
            add(s, y - 1, x)
          elseif s >= from and not code:match("^%s*=[^=]", x) then
            add(s, x - 1, fn)
          end
        end
      end
    end
  end
  for s, fn, e in code:gmatch("()%f[%w_]vim%s*%.%s*fs%s*%.%s*([%a_][%w_]*)()") do
    if not defines[s] then
      add(s, e - 1, fn)
    end
  end
  table.sort(out, function(a, b)
    return a.s < b.s
  end)
  return out
end

---The reason of the exemption for the call on line `n`: the line itself or the comment right above its statement.
---@param lines string[]
---@param n integer
---@return string|nil reason `""` when the mark gives none
local function exemption(lines, n)
  local reason = lines[n]:match(MARK)
  -- `local root =` and `foo(` leave the call to a line of its own
  while
    not reason
    and n > 1
    and lines[n - 1]:match("[=%(,{]%s*$")
    and not util.is_comment(lines[n - 1])
  do
    n = n - 1
    reason = lines[n]:match(MARK)
  end
  while not reason and n > 1 and util.is_comment(lines[n - 1]) do
    n = n - 1
    reason = lines[n]:match(MARK)
  end
  return reason
end

---The places of a Lua text that resolve a path without saying so.
---@param text string
---@param lines? string[] The lines of `text`.
---@return Testing.Conformance.Paths.Hit[]
function M.scan(text, lines)
  local out = {}
  if not text:find("%f[%w_]vim%s*%.%s*fs%f[^%w_]") then
    return out
  end
  lines = lines or vim.split(text, "\n", { plain = true })
  local code = lua_text.code_only(text)
  local line, counted = 1, 1
  for _, r in ipairs(references(code)) do
    local _, breaks = code:sub(counted, r.s - 1):gsub("\n", "")
    line, counted = line + breaks, r.s
    local open = code:match("^%s*()%(", r.e + 1)
    local kind, fine = "call", false
    if open then
      fine = r.fn == "normalize" and decides(code, arguments(code, open)[2])
    elseif not code:match("^%s*[\"'%[{]", r.e + 1) then
      kind = "value"
      -- `if vim.fs.root then` only asks whether there is one
      local asked = code:match("^%s*([%a=~]+)", r.e + 1)
      -- `pcall(vim.fs.normalize, p, { expand_env = false })`
      local before = code:sub(math.max(1, r.s - 200), r.s - 1)
      local called = before:match("()%(%s*$")
      local args = called and arguments(code, r.s - #before + called - 1) or {}
      fine = asked == "then"
        or asked == "and"
        or asked == "=="
        or asked == "~="
        or (r.fn == "normalize" and decides(code, args[3]))
    end
    if not fine then
      local reason = exemption(lines, line)
      if not reason or reason == "" then
        out[#out + 1] =
          { line = line, fn = r.fn, kind = reason and "unreasoned" or kind, s = r.s, e = r.e }
      end
    end
  end
  return out
end

---@type Testing.Conformance.Rule[]
M.rules = {
  {
    id = "PATH-01",
    title = "a real path is not resolved: vim.fs.normalize says expand_env, no vim.fs.dir/find/root/relpath (scan)",
    gate = "REVIEW",
    severity = "recommended",
    run = function(ctx)
      local items, total = {}, 0
      for _, dir in ipairs({ "lua", "plugin", "scripts" }) do
        for _, src in ipairs(ctx.sources(dir)) do
          for _, hit in ipairs(M.scan(src.text, src.lines)) do
            total = total + 1
            if #items < MAX_ITEMS then
              local why = hit.kind == "unreasoned"
                  and "`-- literal-paths:` needs a reason behind it: "
                or ("vim.fs.%s resolves `$NAME` and `~` in a real path (%s): "):format(
                  hit.fn,
                  hit.fn == "normalize" and "say expand_env" or "it has no switch"
                )
              items[#items + 1] = {
                message = why .. util.show(vim.trim(src.lines[hit.line]), 80),
                file = src.rel,
                line = hit.line,
                level = "warn",
              }
            end
          end
        end
      end
      if total > MAX_ITEMS then
        items[#items + 1] =
          { message = ("... and %d more"):format(total - MAX_ITEMS), level = "warn" }
      end
      return items
    end,
  },
}

return M
