---@module 'testing.conformance.rules.actions'
---@brief Static rule: a foreign GitHub Action is named by a full commit SHA, with its tag in a comment.
---@description
--- A tag or a branch of an action can be moved by whoever owns it, so `uses: owner/repo@v1` runs other code tomorrow
--- than today. Foreign is every reference but `actions/*`, `WKDSteve/*` and a local `./` one. It has to be
--- `owner/repo[/path]@<40 hex digits> # <tag>` (`docker://image@sha256:<64 hex digits> # <tag>` for an image); the
--- same holds for a reusable workflow.
---
--- Read are the workflows (`.github/workflows/*.yml|yaml`), the composite actions below `.github/actions/`, the
--- `action.yml|yaml` in the root and whatever a `./` reference in one of them names. It is a scan of the lines, no
--- YAML parser: `uses:` as a key of a block or of a flow collection (`steps: [{…}]`, also over several lines), its
--- value on the same line or on the next, outside comments and block scalars (`run: |`, `- |`).
---
--- `critical` in every repository: a finding fails K15, and with it a gate (`conformance.gate`, `--gate`). A repository
--- that has to keep one names it in `conformance.waivers`.

local util = require("testing.conformance.util")

local M = {}

---Most items the rule returns before it summarizes the rest.
local MAX_ITEMS = 20

---Owners whose actions are not foreign (lower case: GitHub does not tell the case apart).
local OWN_OWNERS = { actions = true, wkdsteve = true }

---@class Testing.Conformance.Actions.Hit
---@field line integer
---@field ref string What stands behind `uses:`, without quotes.
---@field kind "unpinned"|"untagged" No full SHA, or a full SHA without the tag comment.

---The judgement about one reference and what follows it on the line.
---@param ref string
---@param text string
---@param behind integer Where in `text` the reference has ended.
---@return "unpinned"|"untagged"|nil
local function judge(ref, text, behind)
  local owner = (ref:match("^([^/]+)/") or ""):lower()
  if ref:sub(1, 2) == "./" or OWN_OWNERS[owner] then
    return nil
  end
  local pin, want
  if ref:match("^docker://") then
    pin, want = ref:match("^docker://.+@sha256:(%x+)$"), 64
  else
    pin, want = ref:match("@(%x+)$"), 40
  end
  if not (pin and #pin == want) then
    return "unpinned"
  end
  -- a YAML comment needs a blank in front of its `#`
  if not text:find("%s#%s*%S", behind) then
    return "untagged"
  end
  return nil
end

---Where a key can start on a line, and how deep in a flow collection (`{ }`, `[ ]`) the line ends. A flow
---collection opens at the start of the line or right behind its first `:`; a brace or a comma anywhere else is text.
---One pass over the characters, quoted scalars and the comment left out.
---@param body string The line without the blanks and dashes in front.
---@param depth integer Depth at the start of the line.
---@return integer[] starts
---@return integer depth
local function key_starts(body, depth)
  local starts = { 1 }
  local quote, prev ---@type string?, string?
  local colons, i = 0, 1
  while i <= #body do
    local c = body:sub(i, i)
    if quote then
      if c == "\\" and quote == '"' then
        i = i + 1
      elseif c == "'" and quote == "'" and body:sub(i + 1, i + 1) == "'" then
        i = i + 1
      elseif c == quote then
        quote, prev = nil, c
      end
    elseif c == "#" and (i == 1 or body:sub(i - 1, i - 1):match("%s")) then
      break
    elseif (c == '"' or c == "'") and (prev == nil or prev:match("[:{%[,%?%-]")) then
      quote = c
    elseif
      (c == "{" or c == "[") and (depth > 0 or prev == nil or (prev == ":" and colons == 1))
    then
      depth, prev = depth + 1, c
      starts[#starts + 1] = i + 1
    elseif (c == "}" or c == "]") and depth > 0 then
      depth, prev = depth - 1, c
    elseif c == "," and depth > 0 then
      prev = c
      starts[#starts + 1] = i + 1
    elseif not c:match("%s") then
      colons = colons + (c == ":" and 1 or 0)
      prev = c
    end
    i = i + 1
  end
  return starts, depth
end

---The value of the key `uses:` whose line is `n` and whose key stands in column `column`, when nothing but a block
---indicator follows the colon: the next line with content, if it is indented below the key and is no key itself.
---@param lines string[]
---@param n integer
---@param column integer
---@return string|nil
local function value_below(lines, n, column)
  for i = n + 1, #lines do
    local blanks, content = lines[i]:gsub("\r", ""):match("^(%s*)(.*)$")
    if content ~= "" and content:sub(1, 1) ~= "#" then
      local is_key = content:match("^[^%s]+:%s") or content:match(":$")
      if #blanks > column and not is_key and content:sub(1, 2) ~= "- " then
        return content
      end
      return nil
    end
  end
  return nil
end

---The column a block scalar opened by this line has to be indented beyond, or nil when the line opens none.
---@param lead string Blanks and list dashes in front.
---@param body string
---@return integer|nil
local function block_column(lead, body)
  if body:sub(1, 1) == "#" then
    return nil
  end
  local header = body:gsub("%s#.*$", "")
  -- an anchor or a tag in front of the indicator (`run: !!str |`)
  header = header:gsub("([:])%s+[&!]%S+(%s+[|>])", "%1%2")
  if header:match(":%s+[|>][%+%-%d]*%s*$") then
    return #lead
  end
  -- the scalar is the list item itself (`- |`), or stands alone below its key
  if header:match("^[|>][%+%-%d]*%s*$") then
    local dash = lead:match("^.*()%-")
    return dash and dash - 1 or #lead - 1
  end
  return nil
end

---The `uses:` references of one workflow or action file that break the rule, and the local ones (`./`).
---@param lines string[] Without terminators; a left over `\r` is ignored.
---@return Testing.Conformance.Actions.Hit[]
---@return string[] locals
function M.scan(lines)
  local out, locals = {}, {}
  local block -- column a block scalar is indented beyond
  local depth = 0 -- open flow collections
  for n, raw in ipairs(lines) do
    local line = raw:gsub("\r", "")
    -- the blanks and list dashes in front are cut off first: patterns with several `%s*` in a row are
    -- cubic on a long line of blanks (SEC-30)
    local lead = line:match("^[%s%-]*")
    local body = line:sub(#lead + 1)
    -- the blanks alone decide: a line of a script may start with a dash
    local inside = block ~= nil and (line:match("^%s*$") ~= nil or #line:match("^%s*") > block)
    if not inside then
      local starts
      starts, depth = key_starts(body, depth)
      for _, start in ipairs(starts) do
        local at = body:find("%S", start)
        -- an anchor in front of the key (`- &step uses:`)
        local _, anchor = body:find("^&%S+%s+", at or start)
        at = anchor and anchor + 1 or at
        local _, colon = body:find("^[\"']?uses[\"']?%s*:%s*", at or #body + 1)
        if colon then
          -- the line is matched where it is: a copy of its rest for every key, or a search for the blanks in front
          -- of a comment, is quadratic on a long line (SEC-30)
          local text, from = body, colon + 1
          -- nothing but a comment or a block indicator: only the last key of a line can be like that, so one
          -- hostile line cannot make the lines below be read over and over (SEC-30)
          if
            from > #body
            or body:find("^#", from)
            or body:find("^[|>][%+%-%d]*%s*$", from)
            or body:find("^[|>][%+%-%d]*%s+#", from)
          then
            text, from = value_below(lines, n, #lead + at - 1) or "", 1
          end
          local ref, behind = text:match("^[\"']?([^%s\"'#,}%]]+)[\"']?()", from)
          if ref and ref:sub(1, 2) == "./" then
            locals[#locals + 1] = ref
          end
          local kind = ref and judge(ref, text, behind)
          if kind then
            out[#out + 1] = { line = n, ref = ref, kind = kind }
          end
        end
      end
      block = block_column(lead, body)
    end
  end
  return out, locals
end

---The files a local reference can mean: a workflow by its name, or the action file of a folder. A `..` in it
---cannot lead out of the repository: `ctx.fs` reads nothing outside its root.
---@param ref string Starts with `./`.
---@return string[]
local function local_files(ref)
  local rel = ref:sub(3):gsub("/+$", "")
  if rel:match("%.ya?ml$") then
    return { rel }
  end
  local dir = rel == "" and "" or rel .. "/"
  return { dir .. "action.yml", dir .. "action.yaml" }
end

---The workflow and action files of the repository.
---@param ctx Testing.Conformance.Ctx
---@return string[]
local function action_files(ctx)
  local out = {}
  for _, e in ipairs(ctx.fs:list(".github/workflows")) do
    if e.type == "file" and (e.name:match("%.yml$") or e.name:match("%.yaml$")) then
      out[#out + 1] = ".github/workflows/" .. e.name
    end
  end
  for _, rel in ipairs(ctx.fs:walk(".github/actions")) do
    local name = rel:match("[^/]+$")
    if name == "action.yml" or name == "action.yaml" then
      out[#out + 1] = rel
    end
  end
  for _, rel in ipairs({ "action.yml", "action.yaml" }) do
    if ctx.fs:is_file(rel) then
      out[#out + 1] = rel
    end
  end
  return out
end

---@type Testing.Conformance.Rule[]
M.rules = {
  {
    id = "ACT-01",
    title = "a foreign GitHub Action is pinned to a full commit SHA, with its tag as comment (scan)",
    gate = "REVIEW",
    severity = "critical",
    run = function(ctx)
      local items, total = {}, 0
      local files, seen = action_files(ctx), {}
      for _, rel in ipairs(files) do
        seen[rel] = true
      end
      local i = 1
      while files[i] do
        local rel = files[i]
        i = i + 1
        local hits, locals = M.scan(ctx.fs:lines(rel) or {})
        -- a local action can live in any folder: what a `./` reference names is read as well
        for _, ref in ipairs(locals) do
          for _, target in ipairs(local_files(ref)) do
            if not seen[target] and ctx.fs:is_file(target) then
              seen[target] = true
              files[#files + 1] = target
            end
          end
        end
        for _, hit in ipairs(hits) do
          total = total + 1
          if #items < MAX_ITEMS then
            local why = hit.kind == "untagged"
                and "foreign action pinned without its tag as comment"
              or "foreign action not pinned to a full commit SHA"
            items[#items + 1] = {
              message = ("%s: %s (owner/repo@<40 hex digits> # <tag>)"):format(
                why,
                util.show(hit.ref, 120)
              ),
              file = rel,
              line = hit.line,
            }
          end
        end
      end
      if total > MAX_ITEMS then
        items[#items + 1] = { message = ("... and %d more"):format(total - MAX_ITEMS) }
      end
      return items
    end,
  },
}

return M
