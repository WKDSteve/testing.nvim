-- TESTS/testing/dap_client.lua -- a minimal client of the Debug Adapter Protocol, run as its own process by
-- debug_spec.lua (the network stays out of the spec's editor):
--
--   nvim -n -i NONE --headless -u NONE -l TESTS/testing/dap_client.lua <port> <file> <line>
--
-- It attaches to osv on 127.0.0.1:<port>, sets one breakpoint at <file>:<line>, finishes the configuration and
-- waits for the debuggee to stop. Then it prints one line `STOPPED <reason> <line> <path>` (or `NO-STOP`), lets the
-- debuggee go on and disconnects. Not a spec (no `_spec` in the name).

local port = assert(tonumber(arg[1]), "usage: <port> <file> <line>") --[[@as integer]]
local file, line = arg[2], tonumber(arg[3])
local out = function(s)
  io.stdout:write(s .. "\n")
  io.stdout:flush()
end

local tcp = assert(vim.uv.new_tcp())
local buf, msgs = "", {}
local state = { connected = false, err = nil }
tcp:connect("127.0.0.1", port, function(err)
  if err then
    state.err = err
    return
  end
  state.connected = true
  tcp:read_start(function(rerr, chunk)
    if rerr or not chunk then
      return
    end
    buf = buf .. chunk
    while true do
      local hdr_end = buf:find("\r\n\r\n", 1, true)
      if not hdr_end then
        break
      end
      local len = tonumber(buf:sub(1, hdr_end):match("Content%-Length: (%d+)"))
      if not len or #buf < hdr_end + 3 + len then
        break
      end
      local body = buf:sub(hdr_end + 4, hdr_end + 3 + len)
      buf = buf:sub(hdr_end + 4 + len)
      local ok, decoded = pcall(vim.json.decode, body)
      if ok then
        msgs[#msgs + 1] = decoded
      end
    end
  end)
end)
vim.wait(10000, function()
  return state.connected or state.err ~= nil
end, 10)
if not state.connected then
  out("NO-CONNECT " .. tostring(state.err))
  os.exit(1)
end

local seq = 0
local function send(command, arguments)
  seq = seq + 1
  local body = vim.json.encode({
    seq = seq,
    type = "request",
    command = command,
    arguments = arguments or vim.empty_dict(),
  })
  tcp:write(("Content-Length: %d\r\n\r\n%s"):format(#body, body))
  return seq
end
local function wait_for(pred, ms)
  local found
  vim.wait(ms, function()
    for _, m in ipairs(msgs) do
      if pred(m) then
        found = m
        return true
      end
    end
    return false
  end, 10)
  return found
end
local function response(req)
  return wait_for(function(m)
    return m.type == "response" and m.request_seq == req
  end, 10000)
end

send("initialize", { adapterID = "nlua", clientID = "testing-spec" })
send("attach", {})
response(send("setBreakpoints", { source = { path = file }, breakpoints = { { line = line } } }))
send("configurationDone", {})
local stopped = wait_for(function(m)
  return m.type == "event" and m.event == "stopped"
end, 30000)
if not stopped then
  out("NO-STOP")
else
  local thread = stopped.body and stopped.body.threadId or 1
  local trace = response(send("stackTrace", { threadId = thread }))
  local top = trace and trace.body and trace.body.stackFrames and trace.body.stackFrames[1] or {}
  out(
    ("STOPPED %s %s %s"):format(
      tostring(stopped.body and stopped.body.reason),
      tostring(top.line),
      tostring(top.source and top.source.path)
    )
  )
  send("continue", { threadId = thread })
end
vim.wait(300)
send("disconnect", {})
vim.wait(200)
pcall(tcp.read_stop, tcp)
tcp:close()
os.exit(stopped and 0 or 1)
