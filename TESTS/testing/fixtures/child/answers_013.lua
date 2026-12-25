-- TESTS/testing/fixtures/child/answers_013.lua -- gives the parent of an rpc child the answers of Neovim 0.13 around a
-- hit-enter prompt, on whichever Neovim runs the spec (not a spec itself). The child is a real one of this version and
-- stands in no prompt: only what comes back over the wire is changed, the version it names (the boot request) and the
-- mode, by `nvim_get_mode` and by the request that is not fast (`testing.rpc` `MODE_CODE`).

local M = {}

---@class Testing.Fixture.Answers013
---@field mode string|fun(kind: "fast"|"queued"): string The mode the next answers name: `r` is the open prompt.
---@field queued integer How many requests in front of a call, or confirming a prompt, were answered.

---Run `body` while every child it starts answers so; the children keep doing it afterwards.
---@param minor integer The version the child names: `0.<minor>`.
---@param body fun(state: Testing.Fixture.Answers013): any
---@return any
function M.with(minor, body)
  local wire_mod, rpc = require("testing.rpc.wire"), require("testing.rpc")
  local state = { mode = "n", queued = 0 } ---@type Testing.Fixture.Answers013
  local new = wire_mod.new
  ---@diagnostic disable-next-line: duplicate-set-field
  wire_mod.new = function(o)
    local w = new(o)
    local base = getmetatable(w).__index
    local kinds = {}
    function w:request(method, args, on_done)
      local id, err = base.request(self, method, args, on_done)
      if id then
        local code = method == "nvim_exec_lua" and args[1] or ""
        kinds[id] = method == "nvim_get_mode" and "fast"
          or code == rpc.MODE_CODE and "queued"
          or code:find("install(...)", 1, true) and "boot"
          or nil
      end
      return id, err
    end
    function w:_dispatch(msg)
      local kind = msg[1] == 1 and kinds[msg[2]]
      if kind == "boot" and type(msg[4]) == "table" then
        msg[4].nvim = ("0.%d.0"):format(minor)
      elseif kind == "fast" or kind == "queued" then
        state.queued = state.queued + (kind == "queued" and 1 or 0)
        local mode = type(state.mode) == "function" and state.mode(kind) or state.mode
        msg[4] = kind == "queued" and mode or { mode = mode, blocking = false }
      end
      return base._dispatch(self, msg)
    end
    return w
  end
  local ran, result = pcall(body, state)
  wire_mod.new = new
  if not ran then
    error(result, 0)
  end
  return result
end

return M
