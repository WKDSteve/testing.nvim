---@module 'testing.judge'
---@brief `testing judge`: asks a Claude model about a list of items, over the Anthropic API (docs/JUDGE.md).
---@description
--- The calls cost money, so nothing leaves the machine without `--send`, and never where `$CI` is set. The transport is
--- the `ant` CLI named by `$TESTING_ANT` (an absolute path: a bare `ant` on PATH is usually Apache Ant, which would run
--- the build file of the current folder). Specs replace the transport; the suite calls no API.
---
--- A batch costs half; its results come back in any order and are matched by `custom_id`, never by position.

local M = {}

M.MODELS = { haiku = "claude-haiku-5-5", sonnet = "claude-sonnet-5-6" }

-- US dollars per million tokens (input, output); a batch costs half. An unknown model has no estimate.
local PRICE = { ["claude-haiku-5-5"] = { 0.10, 0.50 }, ["claude-sonnet-5-6"] = { 2, 10 } }

local MEDIA = {
  png = "image/png",
  jpg = "image/jpeg",
  jpeg = "image/jpeg",
  webp = "image/webp",
  gif = "image/gif",
}

local DEFAULT_MAX_TOKENS = 1024
local POLL_MS = 20000
local WAIT_MS = 60 * 60 * 1000

local USAGE =
  [==[usage: testing judge <items.json> [--model=haiku|sonnet|<id>] [--max-tokens=<n>] [--batch [--wait]] [--send] [--out=<file>]
       testing judge [<items.json>] --batch-id=<id> --send [--wait] [--out=<file>]
Without --send nothing leaves this machine. --send costs money and needs $TESTING_ANT (docs/JUDGE.md).]==]

---@class Testing.Judge.Item
---@field id string 1 to 64 of `A-Z a-z 0-9 _ -`, unique in the list
---@field prompt string
---@field system? string
---@field image? string path of a picture sent before the prompt

---@class Testing.Judge.Result
---@field id string
---@field ok boolean
---@field text? string
---@field error? string
---@field model? string the model that answered
---@field usage? { input_tokens: integer, output_tokens: integer }

---@alias Testing.Judge.Transport fun(args: string[], stdin?: string): integer, string, string

---@param items any
---@return string? problem
function M.check_items(items)
  if type(items) ~= "table" or not vim.islist(items) or #items == 0 then
    return "the items must be a non-empty JSON list"
  end
  local seen = {}
  for i, item in ipairs(items) do
    local id = type(item) == "table" and item.id
    if type(id) ~= "string" or #id > 64 or not id:match("^[A-Za-z0-9_-]+$") then
      return ("item %d: id must be 1 to 64 of A-Z a-z 0-9 _ -"):format(i)
    end
    if seen[id] then
      return ("item %d: id %s is used twice"):format(i, id)
    end
    seen[id] = true
    if type(item.prompt) ~= "string" or item.prompt == "" then
      return ("item %s: prompt is missing"):format(id)
    end
    if item.system ~= nil and type(item.system) ~= "string" then
      return ("item %s: system must be a text"):format(id)
    end
    if item.image ~= nil then
      local ext = type(item.image) == "string" and item.image:match("%.(%a+)$")
      if not (ext and MEDIA[ext:lower()]) then
        return ("item %s: image must be a png, jpg, webp or gif file"):format(id)
      end
    end
  end
end

---The parameters of one `POST /v1/messages`.
---@param item Testing.Judge.Item
---@param model string
---@param max_tokens? integer
---@return table params
function M.request(item, model, max_tokens)
  ---@type string|table[]
  local content = item.prompt
  if item.image then
    local f = assert(io.open(item.image, "rb"), "cannot read " .. item.image)
    local bytes = f:read("*a")
    f:close()
    content = {
      {
        type = "image",
        source = {
          type = "base64",
          media_type = MEDIA[item.image:match("%.(%a+)$"):lower()],
          data = vim.base64.encode(bytes),
        },
      },
      { type = "text", text = item.prompt },
    }
  end
  return {
    model = model,
    max_tokens = max_tokens or DEFAULT_MAX_TOKENS,
    system = item.system,
    messages = { { role = "user", content = content } },
  }
end

---One answer message as a result; anything but a finished answer is a failure.
---@param id string
---@param message table
---@return Testing.Judge.Result
local function answer(id, message)
  local text = {}
  for _, block in ipairs(message.content or {}) do
    if block.type == "text" then
      text[#text + 1] = block.text
    end
  end
  local done = message.stop_reason == "end_turn" or message.stop_reason == "stop_sequence"
  return {
    id = id,
    model = message.model,
    ok = done,
    text = table.concat(text),
    error = not done and ("stopped: " .. tostring(message.stop_reason)) or nil,
    usage = message.usage and {
      input_tokens = message.usage.input_tokens or 0,
      output_tokens = message.usage.output_tokens or 0,
    },
  }
end

---The results file of a batch (JSON lines), by `custom_id`.
---@param jsonl string
---@return table<string, Testing.Judge.Result>
function M.parse_results(jsonl)
  local by_id = {}
  for line in jsonl:gmatch("[^\r\n]+") do
    local row = vim.json.decode(line, { luanil = { object = true, array = true } })
    local id, result = row.custom_id, row.result or {}
    if result.type == "succeeded" then
      by_id[id] = answer(id, result.message)
    else
      local err = result.error and (result.error.error or result.error)
      by_id[id] = { id = id, ok = false, error = (err and err.message) or tostring(result.type) }
    end
  end
  return by_id
end

---The results in the order of the items (an item without a line is a failure); without items, sorted by id.
---@param by_id table<string, Testing.Judge.Result>
---@param items? Testing.Judge.Item[]
---@return Testing.Judge.Result[]
function M.ordered(by_id, items)
  local list = {}
  if items then
    for _, item in ipairs(items) do
      list[#list + 1] = by_id[item.id]
        or { id = item.id, ok = false, error = "no result for this id" }
    end
    return list
  end
  local ids = vim.tbl_keys(by_id)
  table.sort(ids)
  for _, id in ipairs(ids) do
    list[#list + 1] = by_id[id]
  end
  return list
end

---@param results Testing.Judge.Result[]
---@param model? string
---@param batch boolean
---@return { input_tokens: integer, output_tokens: integer, usd?: number }
function M.usage(results, model, batch)
  local sum = { input_tokens = 0, output_tokens = 0 }
  for _, r in ipairs(results) do
    if r.usage then
      sum.input_tokens = sum.input_tokens + r.usage.input_tokens
      sum.output_tokens = sum.output_tokens + r.usage.output_tokens
    end
  end
  local price = PRICE[model or ""]
  if price then
    local usd = (sum.input_tokens * price[1] + sum.output_tokens * price[2]) / 1e6
    sum.usd = batch and usd / 2 or usd
  end
  return sum
end

---@param exe string
---@return Testing.Judge.Transport
local function ant(exe)
  return function(args, stdin)
    local cmd = vim.list_extend({ exe }, args)
    local done = vim.system(cmd, { text = true, stdin = stdin }):wait()
    return done.code, done.stdout or "", done.stderr or ""
  end
end

---@param transport Testing.Judge.Transport
---@param args string[]
---@param body? table
---@return string stdout
local function call(transport, args, body)
  local code, out, err = transport(args, body and vim.json.encode(body))
  if code ~= 0 then
    error(("ant %s failed (%d): %s"):format(args[1], code, vim.trim(err ~= "" and err or out)), 0)
  end
  return out
end

---@param transport Testing.Judge.Transport
---@param args string[]
---@param body? table
---@return table
local function call_json(transport, args, body)
  args = vim.list_extend(args, { "--format", "json" })
  return vim.json.decode(call(transport, args, body), { luanil = { object = true, array = true } })
end

---@param argv string[]
---@return table? opts, string? problem
local function parse(argv)
  local o = {}
  for _, a in ipairs(argv) do
    local key, value = a:match("^%-%-([%w-]+)=(.*)$")
    if a == "--send" or a == "--batch" or a == "--wait" then
      o[a:sub(3)] = true
    elseif key == "model" or key == "out" or key == "batch-id" or key == "max-tokens" then
      if value == "" then
        return nil, "--" .. key .. " needs a value"
      end
      o[key] = value
    elseif a:sub(1, 1) == "-" then
      return nil, "unknown option " .. a
    elseif o.file then
      return nil, "one items file only"
    else
      o.file = a
    end
  end
  if o["max-tokens"] then
    local n = tonumber(o["max-tokens"])
    if not n or n < 1 or n % 1 ~= 0 then
      return nil, "--max-tokens must be a positive whole number"
    end
    o["max-tokens"] = n
  end
  -- the id goes into the argv of ant: one of its own, never an option
  if o["batch-id"] and not o["batch-id"]:match("^msgbatch_[A-Za-z0-9_]+$") then
    return nil, "--batch-id must be an id like msgbatch_..."
  end
  if not o.file and not o["batch-id"] then
    return nil, "no items file"
  end
  return o
end

---@class Testing.Judge.Services
---@field out fun(s: string)
---@field err fun(s: string)
---@field vars? { CI?: string, TESTING_ANT?: string } replaces the two environment variables read (specs)
---@field transport? Testing.Judge.Transport
---@field sleep? fun(ms: integer)

---@param argv string[]
---@param sv Testing.Judge.Services
---@return integer exit 0 all answered (or nothing sent), 1 an item failed, 2 refused, 3 the API call failed
function M.main(argv, sv)
  local function refuse(why)
    sv.err("testing judge: " .. why)
    return 2
  end
  local o, problem = parse(argv)
  if not o then
    sv.err("testing judge: " .. tostring(problem))
    sv.err(USAGE)
    return 2
  end
  local model = M.MODELS[o.model or "haiku"] or o.model
  ---@cast model string
  if not model:match("^claude%-[%w.-]+$") then
    return refuse("--model must be haiku, sonnet or a claude-... id")
  end

  local items
  if o.file then
    local f = io.open(o.file, "rb")
    if not f then
      return refuse("cannot read " .. o.file)
    end
    local ok, decoded =
      pcall(vim.json.decode, f:read("*a"), { luanil = { object = true, array = true } })
    f:close()
    if not ok then
      return refuse(o.file .. " is not JSON")
    end
    local why = M.check_items(decoded)
    if why then
      return refuse(why)
    end
    items = decoded
  end

  if not o.send then
    if o["batch-id"] then
      return refuse("--batch-id asks the API: add --send")
    end
    sv.out(
      ("%d item(s) for %s%s; nothing sent (add --send)"):format(
        #items,
        model,
        o.batch and " as a batch" or ""
      )
    )
    return 0
  end

  -- read by name: a reader handed around would cost every module that loads this one its cache key
  local vars = sv.vars or { CI = vim.env.CI, TESTING_ANT = vim.env.TESTING_ANT }
  local ci = vars.CI
  if ci and ci ~= "" then
    return refuse("$CI is set: paid API calls never run in CI")
  end
  local transport = sv.transport
  if not transport then
    local exe = vars.TESTING_ANT
    if not exe or not (exe:match("^%a:[\\/]") or exe:match("^/")) or not vim.uv.fs_stat(exe) then
      return refuse("set $TESTING_ANT to the absolute path of the ant CLI")
    end
    transport = ant(exe)
  end
  local sleep = sv.sleep or vim.uv.sleep

  local batch = o.batch or o["batch-id"] ~= nil
  local ran, result = pcall(function()
    local by_id = {}
    if not batch then
      for _, item in ipairs(items) do
        -- a failed call fails its item only: the answers before it are paid for
        local sent, message = pcall(
          call_json,
          transport,
          { "messages", "create" },
          M.request(item, model, o["max-tokens"])
        )
        by_id[item.id] = sent and answer(item.id, message)
          or { id = item.id, ok = false, error = tostring(message) }
      end
      return by_id
    end

    local id = o["batch-id"]
    if not id then
      local requests = {}
      for _, item in ipairs(items) do
        requests[#requests + 1] =
          { custom_id = item.id, params = M.request(item, model, o["max-tokens"]) }
      end
      id = call_json(transport, { "messages:batches", "create" }, { requests = requests }).id
      sv.err("batch " .. id .. " sent")
      if not o.wait then
        return nil
      end
    end

    local waited = 0
    while true do
      local state =
        call_json(transport, { "messages:batches", "retrieve", "--message-batch-id", id })
      if state.processing_status == "ended" then
        break
      end
      if not o.wait or waited >= WAIT_MS then
        sv.err(
          ("batch %s is %s; later: testing judge --batch-id=%s --send"):format(
            id,
            state.processing_status,
            id
          )
        )
        return nil
      end
      sleep(POLL_MS)
      waited = waited + POLL_MS
    end
    local lines = call(
      transport,
      { "messages:batches", "results", "--message-batch-id", id, "--format", "jsonl" }
    )
    return M.parse_results(lines)
  end)
  if not ran then
    sv.err("testing judge: " .. tostring(result))
    return 3
  end
  if not result then
    return 0
  end

  local results = M.ordered(result, items)
  -- priced by the model that answered: a batch fetched by its id may have run on another one than --model
  local used
  for _, r in ipairs(results) do
    used = used or r.model
  end
  local doc = vim.json.encode({
    model = used,
    batch = batch,
    results = results,
    usage = M.usage(results, used, batch),
  })
  if o.out then
    local f = io.open(o.out, "wb")
    if not f then
      sv.err("testing judge: cannot write " .. o.out)
      sv.out(doc)
      return 2
    end
    f:write(doc, "\n")
    f:close()
  else
    sv.out(doc)
  end
  local failed = vim.iter(results):any(function(r)
    return not r.ok
  end)
  return failed and 1 or 0
end

return M
