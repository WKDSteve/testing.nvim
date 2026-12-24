---@module 'testing.conformance.rules.actions'
---@brief Static rule: a foreign GitHub Action is named by a full commit SHA, with its tag in a comment.
---@description
--- A tag or a branch of an action can be moved by whoever owns it, so `uses: owner/repo@v1` runs other code tomorrow
--- than today. Foreign is every reference but `actions/*`, `WKDSteve/*` and a local `./` one. It has to be
--- `owner/repo[/path]@<40 hex digits> # <tag>` (`docker://image@sha256:<64 hex digits> # <tag>` for an image); the
--- same holds for a reusable workflow.
---
--- Read are the workflows (`.github/workflows/*.yml|yaml`), the composite actions below `.github/actions/` and the
--- `action.yml|yaml` in the root. It is a scan of the lines, no YAML parser: `uses:` as a key of a block or of a
--- flow mapping that opens the line (or the list item), outside comments and block scalars (`run: |`).
---
--- A hint (`nice-to-have`, info) in every repository: it never fails a gate.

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
---@param tail string
---@return "unpinned"|"untagged"|nil
local function judge(ref, tail)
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
  if not tail:match("%s#%s*%S") then
    return "untagged"
  end
  return nil
end

---The `uses:` references of one workflow or action file that break the rule.
---@param lines string[] Without terminators; a left over `\r` is ignored.
---@return Testing.Conformance.Actions.Hit[]
function M.scan(lines)
  local out = {}
  local block -- column of the key that opened a block scalar
  for n, raw in ipairs(lines) do
    local line = raw:gsub("\r", "")
    -- the blanks and list dashes in front are cut off first: patterns with several `%s*` in a row are
    -- cubic on a long line of blanks (SEC-30)
    local lead = line:match("^[%s%-]*")
    local body = line:sub(#lead + 1)
    local inside = block ~= nil and (body == "" or #lead > block)
    if not inside then
      block = nil
      local rest = body:match("^{?%s*[\"']?uses[\"']?%s*:%s*(.*)$")
        or body:match("^{.-,%s*[\"']?uses[\"']?%s*:%s*(.*)$")
      if rest then
        local ref, tail = rest:match("^[\"']?([^%s\"'#,}]+)[\"']?(.*)$")
        local kind = ref and judge(ref, tail)
        if kind then
          out[#out + 1] = { line = n, ref = ref, kind = kind }
        end
      end
      local header = body:gsub("%s#.*$", "")
      if body:sub(1, 1) ~= "#" and header:match(":%s+[|>][%+%-%d]*%s*$") then
        block = #lead
      end
    end
  end
  return out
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
    severity = "nice-to-have",
    run = function(ctx)
      local items, total = {}, 0
      for _, rel in ipairs(action_files(ctx)) do
        for _, hit in ipairs(M.scan(ctx.fs:lines(rel) or {})) do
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
