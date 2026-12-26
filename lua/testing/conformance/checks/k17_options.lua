---@module 'testing.conformance.checks.k17_options'
---@brief K17: every option of `config/DEFAULTS.lua` is on the configuration page of the plugin (DOKU-08).
---@description
--- Static: `DEFAULTS.lua` and the page are read as text (`testing.conformance.lua_tables`), nothing of the
--- repository is loaded or executed. Three findings, all warnings (the check is report-only):
---
---   missing    an option path of `DEFAULTS.lua` that the page does not name IN ITS TABLE: in a Lua block
---              (`setup({ smart = { limit = .. } })`, `opts = {..}`, a fragment `smart = {..}`), as a dotted
---              name in backticks (`smart.limit`, or a suffix of at least two parts), or as a single name
---              under a heading that names the table. A whole table that is missing is one finding.
---   deviating  a default the page writes as a Lua value that differs from the code. Only blocks that LIST
---              defaults are compared (they cover at least three quarters of the options, or at least four
---              values of which three quarters are the defaults), so an example that sets another value is
---              no finding. A value that is no literal (a call, a variable) is not compared.
---   unknown    a key a `setup()` / `opts` block sets that the plugin no longer has: not in `DEFAULTS.lua`,
---              in a table of named options (not a data map or an empty table), and the word appears nowhere
---              in `lua/`.
---
--- The page is `conformance.config_docs` of `.testing.lua`, else the first of `M.PAGES` that exists.

local util = require("testing.conformance.util")
local lua_tables = require("testing.conformance.lua_tables")

local M = {
  id = "K17",
  title = "every option of DEFAULTS is on the configuration page",
  rules = { "DOKU-08" },
  kind = "static",
  level = "warn",
  report_only = true,
}

---Pages tried in this order when `.testing.lua` names none.
M.PAGES = {
  "docs/configuration.md",
  "docs/CONFIGURATION.md",
  "docs/config.md",
  "docs/CONFIG.md",
  "docs/FEATURES/CONFIGURATION.md",
}

---Most findings of one kind before the rest is summarized.
local MAX_PER_KIND = 20

---Most tokens the tables of one page are read with: nested braces would otherwise be read over and over
---(SEC-30). A real configuration page needs a few thousand.
M.MAX_TOKENS = 500000

---Most option paths read from one `DEFAULTS.lua`. Locals that hold each other twice give 2^n paths from n
---lines, and `M.again = M` gives no end at all (SEC-30).
M.MAX_OPTIONS = 2000

---@class Testing.Conformance.Option
---@field path string
---@field table boolean A table of named options.
---@field value? string Canonical literal, when the default is one.

---A table of functions only is a map (named directories, handlers): its keys are the user's to add.
---@param node Testing.Conformance.LuaNode
---@return boolean
local function callbacks(node)
  for _, e in ipairs(node.entries) do
    if e.node.t ~= "opaque" or not e.node.func then
      return false
    end
  end
  return true
end

---The option paths of the tree `root`, in the order of the file.
---@param root Testing.Conformance.LuaNode
---@return Testing.Conformance.Option[] list
---@return table<string, Testing.Conformance.Option> by_path
---@return table<string, true> commented Paths of commented-out entries: known, not required.
function M.options(root)
  local list, by_path, commented = {}, {}, {}
  local function walk(node, prefix, depth)
    for _, key in ipairs(node.commented) do
      commented[prefix .. key] = true
    end
    for _, e in ipairs(node.entries) do
      if #list >= M.MAX_OPTIONS then
        return
      end
      local child = e.node
      if lua_tables.is_identifier(e.key) and e.key:sub(1, 1) ~= "_" then
        local path = prefix .. e.key
        local named = child.t == "table"
          and #child.entries > 0
          and not child.map
          and not callbacks(child)
        local option = by_path[path]
        if not option then
          option = { path = path }
          by_path[path] = option
          list[#list + 1] = option
        end
        option.table = named
        option.value = nil
        if not named and (child.t == "lit" or child.t == "table") then
          option.value = child.v
        end
        if named and depth < lua_tables.MAX_DEPTH then
          walk(child, path .. ".", depth + 1)
        end
      end
    end
  end
  local only = #root.entries == 1 and root.entries[1] or nil
  if only and only.key:lower() == "defaults" and only.node.t == "table" then
    root = only.node
  end
  walk(root, "", 1)
  return list, by_path, commented
end

---@param s string
---@return string
local function squash(s)
  return (s:lower():gsub("[%._%-]?nvim$", ""):gsub("[%._%-]", ""))
end

---Where the table that opens at token `i` belongs: the path prefix it describes and whether it is what
---`setup()` is given. nil: not a table of options; false: a table of another plugin, to be passed over whole.
---@param source Testing.Conformance.LuaSource
---@param i integer
---@param depth integer Brace depth of the block at `i`.
---@param node Testing.Conformance.LuaNode
---@param by_path table<string, Testing.Conformance.Option>
---@param plugin string
---@return string|false|nil prefix, boolean|nil setup, Testing.Conformance.LuaNode|nil target
local function anchor(source, i, depth, node, by_path, plugin)
  local tokens = source.tokens
  local function v(j)
    return tokens[j] and tokens[j].v or nil
  end
  local own = squash(plugin)

  -- `setup({..})` and `setup {..}`
  local at = v(i - 1) == "(" and i - 2 or i - 1
  if v(at) == "setup" and v(at - 1) == "." then
    local before = at - 2
    if v(before) == ")" and tokens[before - 1] and tokens[before - 1].k == "str" then
      local module = v(before - 1):match("^[^%.]+")
      if squash(module or "") ~= own then
        return false
      end
    elseif tokens[before] and tokens[before].k == "name" and squash(v(before)) ~= own then
      return false
    end
    return "", true, node
  end

  if v(i - 1) == "=" and tokens[i - 2] and tokens[i - 2].k == "name" then
    local parts, j = { v(i - 2) }, i - 3
    while v(j) == "." and tokens[j - 1] and tokens[j - 1].k == "name" do
      table.insert(parts, 1, v(j - 1))
      j = j - 2
    end
    local name = table.concat(parts, ".")
    if name == "opts" then
      return "", true, node
    end
    if depth == 0 then
      local option = by_path[name]
      if option and option.table then
        return name .. ".", false, node
      end
    end
    return nil
  end

  -- a lazy.nvim spec: `{ "owner/name.nvim", opts = {..} }`
  local repo = node.positional[1] and node.positional[1].v
  local opts
  for _, e in ipairs(node.entries) do
    if e.key == "opts" and e.node.t == "table" then
      opts = e.node
    end
  end
  if repo and repo:match("^s:[^/]+/[^/]+$") then
    if squash(repo:match("/([^/]+)$")) ~= own then
      return false
    end
    if opts then
      return "", true, opts
    end
    return nil -- the plugin's own spec without `opts`: its `config` may call `setup()`
  end
  if depth > 0 then
    return nil
  end
  -- a bare listing: at least half of its keys are options
  local known = 0
  for _, e in ipairs(node.entries) do
    if by_path[e.key] then
      known = known + 1
    end
  end
  if known > 0 and known * 2 >= #node.entries then
    return "", false, node
  end
  if known == 0 and #node.entries >= 3 then
    for path, option in pairs(by_path) do
      if option.table then
        local inside = 0
        for _, e in ipairs(node.entries) do
          if by_path[path .. "." .. e.key] then
            inside = inside + 1
          end
        end
        if inside >= 3 and inside * 3 >= #node.entries * 2 then
          return path .. ".", false, node
        end
      end
    end
  end
  return nil
end

---@class Testing.Conformance.OptionEnv
---@field by_path table<string, Testing.Conformance.Option>
---@field commented table<string, true>
---@field suffixes table<string, string[]> Dotted endings of two and more parts, and the paths that end so.
---@field plugin string
---@field leaves integer Options that are not a table of options.
---@field budget integer Tokens still to be read into tables.

---@class Testing.Conformance.OptionDoc
---@field named table<string, true> Option paths the page names.
---@field listed table<string, { line: integer, value: string, page: string }[]> Values of defaults listings.
---@field unknown { path: string, key: string, line: integer, page: string }[] Keys of `setup()` blocks that are no option.
---@field maps table<string, true> Tables the page types as `table<..>`: their keys are data.

---Read one Lua block into `doc`.
---@param code string
---@param first integer Line of the page before the first line of the block.
---@param page string
---@param env Testing.Conformance.OptionEnv
---@param doc Testing.Conformance.OptionDoc
local function read_block(code, first, page, env, doc)
  local source = lua_tables.tokenize(code)
  local tokens = source.tokens
  local by_path = env.by_path
  local depth, i = 0, 1
  while tokens[i] do
    local t = tokens[i]
    local jump
    if t.v == "{" and t.k == "sym" and env.budget > 0 then
      local node = lua_tables.expr(source, i)
      env.budget = env.budget - ((node.last or i) - i + 1)
      if node.t == "table" then
        local prefix, setup, target = anchor(source, i, depth, node, by_path, env.plugin)
        if prefix == false then
          jump = node.last + 1
        elseif prefix then
          jump = node.last + 1
          local seen, compared, equal, values = 0, 0, 0, {}
          local function walk(tbl, pre)
            for _, key in ipairs(tbl.commented) do
              doc.named[pre .. key] = true
            end
            for _, e in ipairs(tbl.entries) do
              local path = pre .. e.key
              local option = by_path[path]
              if option then
                doc.named[path] = true
                if option.table then
                  if e.node.t == "table" then
                    walk(e.node, path .. ".")
                  end
                else
                  seen = seen + 1
                  local value = (e.node.t == "lit" or e.node.t == "table") and e.node.v or nil
                  if value and option.value then
                    compared = compared + 1
                    if value == option.value then
                      equal = equal + 1
                    end
                    values[#values + 1] = { path = path, value = value, line = first + e.line }
                  end
                end
              elseif setup and not env.commented[path] and lua_tables.is_identifier(e.key) then
                doc.unknown[#doc.unknown + 1] =
                  { path = path, key = e.key, line = first + e.line, page = page }
              end
            end
          end
          walk(target, prefix)
          if
            (seen >= 2 and seen * 4 >= env.leaves * 3)
            or (compared >= 4 and equal * 4 >= compared * 3)
          then
            for _, x in ipairs(values) do
              doc.listed[x.path] = doc.listed[x.path] or {}
              table.insert(doc.listed[x.path], { line = x.line, value = x.value, page = page })
            end
          end
        end
      end
    end
    if not jump then
      if t.v == "{" and t.k == "sym" then
        depth = depth + 1
      elseif t.v == "}" and t.k == "sym" then
        depth = math.max(depth - 1, 0)
      elseif depth == 0 and t.k == "name" and not (tokens[i - 1] and tokens[i - 1].v == ".") then
        -- a fragment without a table: `engine = "auto",` or `native.width = 0.5`
        local parts, j = { t.v }, i + 1
        while tokens[j] and tokens[j].v == "." and tokens[j + 1] and tokens[j + 1].k == "name" do
          parts[#parts + 1] = tokens[j + 1].v
          j = j + 2
        end
        local path = table.concat(parts, ".")
        if tokens[j] and tokens[j].v == "=" and by_path[path] then
          doc.named[path] = true
        end
      end
    end
    i = jump or i + 1
  end
end

---`code` with its commented-out tables (`-- render = {` .. `-- }`) as code, or nil when it has none.
---@param code string
---@return string|nil
local function uncommented(code)
  local lines = vim.split(code, "\n", { plain = true })
  local open, changed = 0, false
  for n, line in ipairs(lines) do
    local body = line:match("^%s*%-%-(.*)$")
    local starts = body and body:match("^%s*[%a_][%w_]*%s*=%s*{")
    if body and (open > 0 or starts) then
      local bare = body:gsub("%-%-.*$", "")
      open = math.max(open + select(2, bare:gsub("{", "")) - select(2, bare:gsub("}", "")), 0)
      lines[n] = body
      changed = true
    else
      open = 0
    end
  end
  return changed and table.concat(lines, "\n") or nil
end

---Mark what a piece of prose names.
---@param text string
---@param context string[] Table paths the headings above name.
---@param env Testing.Conformance.OptionEnv
---@param doc Testing.Conformance.OptionDoc
local function read_name(text, context, env, doc)
  for piece in text:gmatch("[%w_%.]+") do
    piece = piece:gsub("^%.+", ""):gsub("%.+$", "")
    if env.by_path[piece] then
      doc.named[piece] = true -- a full path (a single name: a top-level option)
    end
    for _, path in ipairs(env.suffixes[piece] or {}) do
      doc.named[path] = true
    end
    for _, parent in ipairs(context) do
      if env.by_path[parent .. "." .. piece] then
        doc.named[parent .. "." .. piece] = true
      end
    end
  end
end

---Read one page into `doc`.
---@param lines string[]
---@param page string
---@param env Testing.Conformance.OptionEnv
---@param doc Testing.Conformance.OptionDoc
function M.read_page(lines, page, env, doc)
  local fence, lang, start, code
  local headings = {}
  local context = {}
  for n, line in ipairs(lines) do
    local mark, info = line:match("^%s*(```+)%s*([%w_%-]*)")
    if not mark then
      mark, info = line:match("^%s*(~~~+)%s*([%w_%-]*)")
    end
    if fence then
      if mark and mark:sub(1, 1) == fence:sub(1, 1) and #mark >= #fence and info == "" then
        if lang == "lua" then
          local text = table.concat(code, "\n")
          read_block(text, start, page, env, doc)
          local shown = uncommented(text)
          if shown then
            -- names only: a commented table is no listing and no `setup()` call
            read_block(
              shown,
              start,
              page,
              env,
              { named = doc.named, listed = {}, unknown = {}, maps = {} }
            )
          end
        end
        fence = nil
      else
        code[#code + 1] = line
      end
    elseif mark then
      fence, lang, start, code = mark, info:lower(), n, {}
    else
      local level, title = line:match("^(#+)%s+(.*)$")
      if level then
        for k = #level, 6 do
          headings[k] = nil
        end
        local plain = vim.trim((title:gsub("`", ""))):lower()
        local found = env.by_path[plain] and env.by_path[plain].table and plain or nil
        for span in title:gmatch("`([%w_%.]+)`") do
          if env.by_path[span] and env.by_path[span].table then
            found = span
          end
        end
        headings[#level] = found
        context = {}
        for k = 1, 6 do
          context[#context + 1] = headings[k]
        end
      end
      local here = context
      local first = line:match("^%s*|%s*`([%w_%.]+)`%s*|")
      -- the cell names the table in full, or below the table the heading names
      local named = first and env.by_path[first]
      for _, parent in ipairs(first and context or {}) do
        named = named or env.by_path[parent .. "." .. first]
      end
      if named and named.table then
        first = named.path
        here = vim.list_extend({ first }, context)
        if line:find("table<", 1, true) then
          doc.maps[first] = true
        end
        -- `{ dex = { keywords } }`: the tables the row names hold the other names
        for piece in line:gmatch("[%a_][%w_]*") do
          local child = env.by_path[first .. "." .. piece]
          if child and child.table then
            table.insert(here, child.path)
          end
        end
      end
      for span in line:gmatch("`([^`]+)`") do
        read_name(span, here, env, doc)
      end
      local cell = line:match("^%s*|%s*([%w_%.]+)%s*|")
      if cell then
        read_name(cell, context, env, doc)
      end
    end
  end
  if fence and lang == "lua" then
    read_block(table.concat(code, "\n"), start, page, env, doc)
  end
end

---A canonical literal as a reader would write it.
---@param value string
---@return string
local function spell(value)
  local tag, body = value:sub(1, 2), value:sub(3)
  if tag == "s:" then
    return ('"%s"'):format(body)
  elseif tag == "n:" then
    return body
  elseif tag == "l:" then
    local items, pos = {}, 2
    while true do
      local len, from = body:match("^(%d+):()", pos)
      if not len then
        break
      end
      items[#items + 1] = spell(body:sub(from, from + tonumber(len) - 1))
      pos = from + tonumber(len) + 1
    end
    return #items == 0 and "{}" or "{ " .. table.concat(items, ", ") .. " }"
  end
  return value
end

---@param findings Testing.Conformance.Finding[]
---@param kind string
---@param items { message: string, file: string, line?: integer }[]
local function report(findings, kind, items)
  for i, item in ipairs(items) do
    if i > MAX_PER_KIND then
      findings[#findings + 1] = util.finding(
        "K17",
        "DOKU-08",
        "warn",
        ("... and %d more %s"):format(#items - MAX_PER_KIND, kind)
      )
      break
    end
    findings[#findings + 1] =
      util.finding("K17", "DOKU-08", "warn", item.message, item.file, item.line)
  end
end

---@param ctx Testing.Conformance.Ctx
---@return Testing.Conformance.Outcome
function M.run(ctx)
  if not ctx.plugin then
    return { na = ctx.plugin_problem or "no Lua module root of the plugin" }
  end
  local rel = ("lua/%s/config/DEFAULTS.lua"):format(ctx.plugin)
  if not ctx.fs:is_file(rel) then
    return { na = ("no %s (NEW-07 is reported by K15)"):format(rel) }
  end
  local text, rerr = ctx.fs:read(rel)
  if not text then
    return { error = ("%s cannot be read: %s"):format(rel, tostring(rerr)) }
  end
  local root, why = lua_tables.returned_table(text)
  if not root then
    return { na = ("%s cannot be read as text: %s"):format(rel, tostring(why)) }
  end
  local list, by_path, commented = M.options(root)
  if #list == 0 then
    return { na = rel .. " has no options" }
  end

  local configured = ctx.settings.config_docs
  local pages = {}
  for _, page in ipairs(configured or M.PAGES) do
    if ctx.fs:is_file(page) then
      pages[#pages + 1] = page
      if not configured then
        break
      end
    end
  end
  local findings = {}
  if configured then
    for _, page in ipairs(configured) do
      if not ctx.fs:is_file(page) then
        findings[#findings + 1] = util.finding(
          "K17",
          "DOKU-08",
          "warn",
          ("conformance.config_docs names %s, which does not exist"):format(page)
        )
      end
    end
  end
  if #pages == 0 then
    if #findings == 0 then
      findings[1] = util.finding(
        "K17",
        "DOKU-08",
        "warn",
        ("no configuration page for %d option(s): write %s or name the page in conformance.config_docs"):format(
          #list,
          M.PAGES[1]
        )
      )
    end
    return { findings = findings }
  end

  local leaves, suffixes = 0, {}
  for _, option in ipairs(list) do
    if not option.table then
      leaves = leaves + 1
    end
    local rest = option.path:match("^[^%.]+%.(.+)$")
    while rest and rest:find(".", 1, true) do
      suffixes[rest] = suffixes[rest] or {}
      table.insert(suffixes[rest], option.path)
      rest = rest:match("^[^%.]+%.(.+)$")
    end
  end
  ---@type Testing.Conformance.OptionEnv
  local env = {
    by_path = by_path,
    commented = commented,
    suffixes = suffixes,
    plugin = ctx.plugin,
    leaves = leaves,
    budget = M.MAX_TOKENS,
  }
  ---@type Testing.Conformance.OptionDoc
  local doc = { named = {}, listed = {}, unknown = {}, maps = {} }
  for _, page in ipairs(pages) do
    local lines, lerr = ctx.fs:lines(page)
    if not lines then
      return { error = ("%s cannot be read: %s"):format(page, tostring(lerr)) }
    end
    env.budget = M.MAX_TOKENS
    M.read_page(lines, page, env, doc)
  end
  local where = table.concat(pages, ", ")

  -- a table is named when anything below it is
  local reached = {}
  for path in pairs(doc.named) do
    local parent = path
    while parent do
      reached[parent] = true
      parent = parent:match("^(.*)%.[^%.]+$")
    end
  end

  local missing, silent = {}, {}
  for _, option in ipairs(list) do
    local parent = option.path:match("^(.*)%.[^%.]+$")
    if parent and (silent[parent] or doc.maps[parent]) then
      silent[option.path] = true
    elseif not reached[option.path] then
      local message
      if option.table then
        silent[option.path] = true
        local below = 0
        for _, other in ipairs(list) do
          if not other.table and other.path:sub(1, #option.path + 1) == option.path .. "." then
            below = below + 1
          end
        end
        message = ("table %s (%d option(s)) is not documented in %s"):format(
          option.path,
          below,
          where
        )
      elseif parent then
        message = ("option %s is not documented in %s (in its table %s)"):format(
          option.path,
          where,
          parent
        )
      else
        message = ("option %s is not documented in %s"):format(option.path, where)
      end
      missing[#missing + 1] = { message = message, file = pages[1] }
    end
  end

  local deviating = {}
  for _, option in ipairs(list) do
    local seen = doc.listed[option.path]
    if seen then
      local matches = false
      for _, x in ipairs(seen) do
        matches = matches or x.value == option.value
      end
      if not matches then
        deviating[#deviating + 1] = {
          message = ("default of %s is %s in DEFAULTS.lua, the page says %s"):format(
            option.path,
            spell(option.value --[[@as string]]),
            spell(seen[1].value)
          ),
          file = seen[1].page,
          line = seen[1].line,
        }
      end
    end
  end

  local unknown = {}
  if #doc.unknown > 0 then
    local words = {}
    for _, source in ipairs(ctx.sources("lua")) do
      for word in source.text:gmatch("[%a_][%w_]*") do
        words[word] = true
      end
    end
    local said = {}
    for _, x in ipairs(doc.unknown) do
      local parent = x.path:match("^(.*)%.[^%.]+$")
      local eligible = not parent
        or (by_path[parent] ~= nil and by_path[parent].table and not doc.maps[parent])
      if eligible and not words[x.key] and not said[x.path] then
        said[x.path] = true
        unknown[#unknown + 1] = {
          message = ("documented option %s is unknown to the plugin"):format(x.path),
          file = x.page,
          line = x.line,
        }
      end
    end
  end

  report(findings, "option(s) not documented", missing)
  report(findings, "deviating default(s)", deviating)
  report(findings, "unknown documented option(s)", unknown)
  return {
    findings = findings,
    notes = { ("%d option path(s) of %s compared with %s"):format(#list, rel, where) },
  }
end

return M
