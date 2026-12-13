-- TESTS/testing/rpc_descendants_spec.lua -- what a timed-out child was waiting on (testing.rpc.descendant_names), on a
-- faked process table: children and grandchildren by name, each once, without the console host; a "child" that
-- started before its parent is a stranger whose parent id names an ended process with the same pid (hosted windows
-- CI 2026-12-12: "it was waiting on csrss.exe, winlogon.exe, ...") and is not named, nor is anything below it; a start
-- that cannot be read counts as before.

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local rpc = require("testing.rpc")

  -- pid -> { name, start, kids }
  local function sys(tree)
    return {
      children = function(pid)
        return tree[pid] and tree[pid].kids or {}
      end,
      info = function(pid)
        return tree[pid] and { name = tree[pid].name } or nil
      end,
      started = function(pid)
        return tree[pid] and tree[pid].start
      end,
    }
  end

  local tree = {
    [100] = { name = "nvim.exe", start = 1000, kids = { 200, 300, 400 } },
    [200] = { name = "git.exe", start = 1001, kids = { 210 } },
    [210] = { name = "git-remote-https.exe", start = 1002, kids = {} },
    [300] = { name = "conhost.exe", start = 1001, kids = {} },
    -- a stranger: an older process whose parent id is the pid an ended smss.exe had, now the child's
    [400] = { name = "csrss.exe", start = 10, kids = { 410 } },
    [410] = { name = "winlogon.exe", start = 11, kids = {} },
  }
  eq(
    rpc.descendant_names(100, sys(tree)),
    { "git.exe", "git-remote-https.exe" },
    "a process older than its parent is not its child, nor anything below it"
  )

  -- the start of the stranger cannot be read: it counts, as without the check
  tree[400].start = nil
  eq(
    rpc.descendant_names(100, sys(tree)),
    { "git.exe", "git-remote-https.exe", "csrss.exe", "winlogon.exe" },
    "a start that cannot be read leaves the process in"
  )

  -- a start that raises is one that cannot be read
  local raising = sys(tree)
  raising.started = function()
    error("no access")
  end
  eq(#rpc.descendant_names(100, raising), 4, "a start that raises leaves the process in")

  -- the real table: this process has no child that started before it
  eq(type(rpc.descendant_names(vim.uv.os_getpid())), "table", "the real table answers a list")
end
