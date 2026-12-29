---@module 'testing.sheet.control'
---@brief A `control` step: a number the app says through its control interface, checked against `min` / `max`.
---@description
--- What a window does not show (dropouts, levels, counters, an app in the tray) the app may say through the control
--- interface of the appkit family: its hub writes `hub.json` (the port) and `control.secret` into its config folder.
--- The sheet stays data: it names a route and a place in the answer,
---
---   { control = "/api/pult/state", at = "dropouts_per_hour", max = 0 }
---
--- and the app's entry in `sheets.apps` says where that folder is (`control = "${temp}"`), so no secret is ever in a
--- sheet. The step pairs like a local program (`POST /api/control/pair` with the secret, `POST /auth/exchange` with the
--- code), then reads the route until the number holds or its `timeout` is over. An app without a `control` folder, or
--- a sheet without an app, has no interface: the step is a reported skip.

local M = {}

---How long one request may take.
M.REQUEST_MS = 5000
---The least time a request is given, also at the end of a step.
M.MIN_REQUEST_MS = 100
---The pause between two readings while the number does not hold yet.
M.POLL_MS = 100
---The longest answer that is read.
M.MAX_BYTES = 4 * 1024 * 1024

---The value at `at` in a decoded answer: keys and list positions (from 1) joined by `.`.
---@param doc any
---@param at string
---@return any value, string|nil err
function M.at(doc, at)
  local here, path = doc, {}
  for part in (at .. "."):gmatch("([^.]*)%.") do
    path[#path + 1] = part
    if type(here) ~= "table" then
      return nil,
        ("%s is not there (%s holds no fields)"):format(at, table.concat(path, ".", 1, #path - 1))
    end
    local n = tonumber(part)
    local v
    if n and vim.islist(here) then
      v = here[n]
    else
      v = here[part]
    end
    if v == nil then
      return nil, ("%s is not there"):format(table.concat(path, "."))
    end
    -- null is there, but no value (a level of silence)
    if v == vim.NIL then
      return nil, ("%s is null"):format(table.concat(path, "."))
    end
    here = v
  end
  return here, nil
end

---Does `at` name a place: parts of letters, digits, `_` and `-`, joined by `.`?
---@param at string
---@return boolean
function M.valid_at(at)
  if at == "" then
    return false
  end
  for part in (at .. "."):gmatch("([^.]*)%.") do
    if not part:match("^[%w_%-]+$") then
      return false
    end
  end
  return true
end

---Is `path` a route of the hub: from `/`, no blanks, no `..`?
---@param path string
---@return boolean
function M.valid_path(path)
  return path:match("^/[%w%-._~/?=&%%]*$") ~= nil and not path:find("%.%.")
end

---The body of an answer with `Transfer-Encoding: chunked`.
---@param body string
---@return string|nil
local function unchunk(body)
  local out, at = {}, 1
  while true do
    local size_hex, next_at = body:match("^(%x+)[^\r\n]*\r\n()", at)
    if not size_hex then
      return nil
    end
    local size = tonumber(size_hex, 16)
    if size == 0 then
      return table.concat(out)
    end
    out[#out + 1] = body:sub(next_at, next_at + size - 1)
    at = next_at + size + 2
  end
end

local unguarded = require("testing.sheet.helper_proc").unguarded

---One HTTP/1.1 request to 127.0.0.1, the connection closed after it.
---@param port integer
---@param method string
---@param path string
---@param headers table<string, string>
---@param body? string
---@param ms? integer
---@return { status: integer, body: string }|nil reply, string|nil err
function M.request(port, method, path, headers, body, ms)
  local lines = {
    ("%s %s HTTP/1.1"):format(method, path),
    ("Host: 127.0.0.1:%d"):format(port),
    "Connection: close",
  }
  for k, v in pairs(headers) do
    lines[#lines + 1] = k .. ": " .. v
  end
  if body then
    lines[#lines + 1] = "Content-Length: " .. #body
  end
  local text = table.concat(lines, "\r\n") .. "\r\n\r\n" .. (body or "")
  local tcp = vim.uv.new_tcp()
  if not tcp then
    return nil, "no socket"
  end
  local chunks, size, done, err = {}, 0, false, nil
  -- the connection is testing.nvim's, to the app of the sheet, not the spec's: outside a guard that is installed (a
  -- sheet run from a spec), as the RPC driver ends a child's processes
  unguarded(function()
    return tcp:connect("127.0.0.1", port, function(cerr)
      if cerr then
        err, done = "cannot connect: " .. cerr, true
        return
      end
      tcp:write(text)
      tcp:read_start(function(rerr, data)
        if rerr then
          err, done = rerr, true
        elseif data then
          size = size + #data
          if size > M.MAX_BYTES then
            err, done = "the answer is too long", true
          else
            chunks[#chunks + 1] = data
          end
        else
          done = true
        end
      end)
    end)
  end)
  local ended = vim.wait(ms or M.REQUEST_MS, function()
    return done
  end, 10)
  if not tcp:is_closing() then
    tcp:close()
  end
  if not ended then
    return nil, "no answer in time"
  end
  if err then
    return nil, err
  end
  local raw = table.concat(chunks)
  local head, rest = raw:match("^(.-)\r\n\r\n(.*)$")
  local status = head and tonumber(head:match("^HTTP/1%.[01] (%d%d%d)"))
  if not status then
    return nil, "not an HTTP answer"
  end
  if head:lower():find("\ntransfer%-encoding:%s*chunked") then
    rest = unchunk(rest)
    if not rest then
      return nil, "a broken chunked answer"
    end
  end
  return { status = status, body = rest }, nil
end

---A small file of the app's folder: nil when it is missing, no regular file or larger than 4096 bytes.
---@param path string
---@return string|nil
local function read_file(path)
  return (require("lib.nvim.fs.read_bounded")(path, 4096))
end

---The hub the folder names: its port and a session token, or nil and why.
---@param dir string The app's config folder (`hub.json`, `control.secret`).
---@param ms? integer How long each request may take (default `M.REQUEST_MS`).
---@return { port: integer, token: string }|nil hub, string|nil err
function M.connect(dir, ms)
  local record_text = read_file(dir .. "/hub.json")
  local secret = read_file(dir .. "/control.secret")
  if not record_text or not secret then
    return nil, "no hub.json and control.secret yet"
  end
  local ok, record = pcall(vim.json.decode, record_text)
  local port = ok and type(record) == "table" and tonumber(record.port) or nil
  if not port then
    return nil, "hub.json names no port"
  end
  local paired, perr = M.request(port, "POST", "/api/control/pair", {
    Authorization = "Bearer " .. vim.trim(secret),
    ["Content-Type"] = "application/json",
  }, "{}", ms)
  if not paired then
    return nil, "pairing: " .. perr
  end
  local okc, code = pcall(vim.json.decode, paired.body)
  if paired.status ~= 200 or not okc or type(code) ~= "table" or type(code.code) ~= "string" then
    return nil, ("pairing was refused (HTTP %d)"):format(paired.status)
  end
  local origin = ("http://127.0.0.1:%d"):format(port)
  local exchanged, eerr = M.request(port, "POST", "/auth/exchange", {
    Origin = origin,
    ["Content-Type"] = "application/json",
  }, vim.json.encode({ code = code.code }), ms)
  if not exchanged then
    return nil, "the exchange of the code: " .. eerr
  end
  local okt, token = pcall(vim.json.decode, exchanged.body)
  if
    exchanged.status ~= 200
    or not okt
    or type(token) ~= "table"
    or type(token.token) ~= "string"
  then
    return nil, ("the code was not exchanged (HTTP %d)"):format(exchanged.status)
  end
  return { port = port, token = token.token }, nil
end

---Why the number does not hold, or nil.
---@param step Testing.Sheet.Step
---@param v any
---@return string|nil
function M.judge(step, v)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
    -- a table is named, never printed: the line of a failure stays one short line
    local what
    if type(v) == "table" then
      what = vim.islist(v) and "a list" or "a table"
    else
      what = vim.inspect(v)
      if #what > 60 then
        what = require("testing.report.util").cap(what, 58) .. "..."
      end
    end
    return ("%s is %s, not a number"):format(step.at, what)
  end
  if step.min and v < step.min then
    return ("%s is %s, below %s"):format(step.at, tostring(v), tostring(step.min))
  end
  if step.max and v > step.max then
    return ("%s is %s, above %s"):format(step.at, tostring(v), tostring(step.max))
  end
  return nil
end

---Whether a sheet has a `control` step.
---@param s Testing.Sheet
---@return boolean
function M.uses(s)
  for _, step in ipairs(s.steps or {}) do
    if type(step) == "table" and step.control ~= nil then
      return true
    end
  end
  return false
end

---Run a `control` step: read the route until the number at `at` holds, or the step's `timeout` is over.
---@param step Testing.Sheet.Step
---@param app Testing.Sheet.App|nil
---@param app_name string|nil The app the sheet names.
---@return { reason?: string, skip?: string, value?: number }
function M.run(step, app, app_name)
  if not app_name then
    return { skip = "the sheet names no app: a control step reads the control interface of its app" }
  end
  if not app or not app.control then
    return {
      skip = ("the app %s has no control interface (no control in sheets.apps[%q])"):format(
        app_name,
        app_name
      ),
    }
  end
  local limit = step.timeout or require("testing.sheet").DEFAULT_WAIT_MS
  local deadline = vim.uv.hrtime() + limit * 1e6
  local hub, why
  -- `why` is what a whole answer of the app said: a later request that the end of the step cuts short says nothing
  -- about the number, and must not replace it with "no answer in time"
  local answered = false
  -- a request takes at most what is left of the step (a hub that never answers ends the step near its timeout)
  local function left()
    return math.max(M.MIN_REQUEST_MS, math.min(M.REQUEST_MS, (deadline - vim.uv.hrtime()) / 1e6))
  end
  repeat
    if not hub then
      hub, why = M.connect(app.control, left())
    end
    if hub then
      local budget = left()
      local reply, rerr = M.request(hub.port, "GET", step.control, {
        Authorization = "Bearer " .. hub.token,
      }, nil, budget)
      answered = reply ~= nil or (answered and budget < M.REQUEST_MS)
      if not reply then
        hub = nil
        why = answered and why or rerr
      elseif reply.status == 401 or reply.status == 403 then
        why, hub = ("HTTP %d: the session was refused"):format(reply.status), nil
      elseif reply.status ~= 200 then
        why = ("%s gave HTTP %d"):format(step.control, reply.status)
      else
        local ok, doc = pcall(vim.json.decode, reply.body, { luanil = { object = false } })
        if not ok then
          why = step.control .. " gave no JSON"
        else
          local v, aerr = M.at(doc, step.at)
          why = aerr or M.judge(step, v)
          if not why then
            return { value = v }
          end
        end
      end
    end
    if vim.uv.hrtime() >= deadline then
      break
    end
    vim.wait(M.POLL_MS)
  until vim.uv.hrtime() >= deadline
  return { reason = ("%s (in %d ms)"):format(tostring(why), limit) }
end

return M
