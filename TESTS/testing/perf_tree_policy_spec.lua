-- TESTS/testing/perf_tree_policy_spec.lua -- the process tree of `testing perf` on Windows starts tree.ps1 under the
-- machine's execution policy (no policy switch), and a refusal by the policy ends up in `error`. `uv.spawn` and
-- `uv.new_pipe` are stand-ins: nothing is started.

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local uv = vim.uv or vim.loop
  local tree = require("testing.perf.tree")

  -- What Windows PowerShell 5.1 writes on a German machine: the text is translated, the category and the id are not.
  local refused_de = table.concat({
    "Die Datei tree.ps1 kann nicht geladen werden, da die Ausfuehrung von Skripts deaktiviert ist.",
    "    + CategoryInfo          : Sicherheitsfehler: (:) [], PSSecurityException",
    "    + FullyQualifiedErrorId : UnauthorizedAccess",
  }, "\r\n")

  -- What PowerShell 7 writes under `Restricted` and `AllSigned`: no category and no error id, only the help topic.
  for _, why in ipairs({
    "cannot be loaded because running scripts is disabled on this system.",
    "cannot be loaded. The file C:\\x\\tree.ps1 is not digitally signed.",
  }) do
    ok(
      tree.is_policy_refusal(
        "File C:\\x\\tree.ps1 "
          .. why
          .. " For more information, see about_Execution_Policies at "
          .. "https:/go.microsoft.com/fwlink/?LinkID=135170."
      ),
      "PowerShell 7 refuses: " .. why
    )
  end

  local function fake_pipe()
    local pipe = {}
    function pipe:read_start(cb)
      self.cb = cb
    end
    function pipe:read_stop() end
    function pipe:close()
      self.closed = true
    end
    return pipe
  end

  ---Run `fn(tree, args, stderr_pipe)` on a tree whose PowerShell is a stand-in.
  local function with_tree(fn)
    local real_spawn, real_pipe = uv.spawn, uv.new_pipe
    local pipes, args = {}, nil
    uv.new_pipe = function()
      pipes[#pipes + 1] = fake_pipe()
      return pipes[#pipes]
    end
    uv.spawn = function(_, opts)
      args = opts.args
      ok(opts.stdio[3] ~= nil, "stderr of the script is piped")
      return {
        kill = function() end,
        close = function() end,
      }, 4711
    end
    local passed, err = pcall(function()
      local T = tree.start({ root = 1, platform = "windows" })
      uv.spawn, uv.new_pipe = real_spawn, real_pipe
      fn(T, args, pipes[2])
      T:stop()
      ok(pipes[2] and pipes[2].closed, "the stderr pipe is closed with the tree")
    end)
    uv.spawn, uv.new_pipe = real_spawn, real_pipe
    if not passed then
      error(err, 0)
    end
  end

  with_tree(function(T, args, stderr)
    local line = table.concat(args, " "):lower()
    ok(not line:find("bypass", 1, true), "no bypass: " .. line)
    ok(not line:find("executionpolicy", 1, true), "no policy switch: " .. line)
    has(line, "-file ", "the script is still run as a file")
    eq(T.error, nil, "no error before PowerShell said anything")
    -- the message arrives in pieces
    stderr.cb(nil, refused_de:sub(1, 90))
    stderr.cb(nil, refused_de:sub(91))
    has(tostring(T.error), "execution policy", "the refusal is said")
  end)

  with_tree(function(T, _, stderr)
    stderr.cb(
      nil,
      "    + FullyQualifiedErrorId : UnauthorizedAccessException,GetCimInstanceCommand"
    )
    stderr.cb(nil, nil)
    eq(T.error, nil, "another error of the script is no refusal")
  end)
end
