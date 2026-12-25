-- TESTS/testing/pty_watch_spec.lua -- `testing.pty_watch` starts its script, which ends with `rm -rf <folder>`, for the
-- private folder of a tmux socket and for nothing else. The script never runs here: `vim.uv.spawn` is a stand-in that
-- counts, so nothing is removed, also where a path is let through.

return function(H)
  local ok = H.ok
  if require("testing.platform").is_windows() then
    print("n/a  the script is not used on Windows (tmux runs in WSL)")
    return
  end
  local watch = require("testing.pty_watch")
  local base = vim.uv.fs_realpath(vim.fs.dirname(vim.fn.tempname())) .. "/pty-watch-spec"

  ---@param path string
  ---@return string path
  local function folder(path)
    vim.fn.mkdir(path, "p")
    return path
  end

  ---Does `start` get as far as the script?
  ---@param socket any
  ---@param dir any
  ---@return boolean
  local function starts(socket, dir)
    local real, count = vim.uv.spawn, 0
    vim.uv.spawn = function()
      count = count + 1
      return nil
    end
    local fine, res = pcall(watch.start, socket, dir)
    vim.uv.spawn = real
    ok(fine, "start does not raise: " .. tostring(res))
    ok(res == nil, "no watch without a script")
    return count > 0
  end

  local good = folder(base .. "/testing-tmux-abc123")
  ok(starts(good .. "/s", good), "the private folder of a socket gets its script")

  local plain = folder(base .. "/plain")
  local full = folder(base .. "/testing-tmux-full")
  vim.fn.writefile({ "x" }, full .. "/of-somebody")
  local link = base .. "/testing-tmux-link"
  assert(vim.uv.fs_symlink(good, link))
  local file = base .. "/testing-tmux-file"
  vim.fn.writefile({ "x" }, file)
  local newline = folder(base .. "/a\nb/testing-tmux-abc123")
  folder(good .. "/../testing-tmux-other")
  local name = vim.fs.basename(good)

  for _, case in ipairs({
    { "an empty folder", "/s", "" },
    { "the root", "/s", "/" },
    { "the root twice", "//s", "//" },
    { "no folder", good .. "/s", nil },
    { "no socket", nil, good },
    { "neither", nil, nil },
    { "a table", { good .. "/s" }, { good } },
    { "a relative folder", name .. "/s", name },
    { "a relative folder with a dot", "./" .. name .. "/s", "./" .. name },
    { "a slash at the end", good .. "/s", good .. "/" },
    { "a slash at the end of both", good .. "//s", good .. "/" },
    { "a double slash", base .. "//" .. name .. "/s", base .. "//" .. name },
    { "`..` in the path", plain .. "/../" .. name .. "/s", plain .. "/../" .. name },
    { "`..` at the end", good .. "/../s", good .. "/.." },
    { "`.` in the path", base .. "/./" .. name .. "/s", base .. "/./" .. name },
    { "a line break in the folder", newline .. "/s", newline },
    { "a line break in the socket", good .. "/s\n/", good },
    { "a link", link .. "/s", link },
    { "a file", file .. "/s", file },
    { "a folder that is not there", base .. "/testing-tmux-none/s", base .. "/testing-tmux-none" },
    { "a folder with something in it", full .. "/s", full },
    { "a folder that is no private one", plain .. "/s", plain },
    { "a socket elsewhere", plain .. "/s", good },
    { "a socket further down", good .. "/deep/s", good },
    { "a socket beside a folder of the same beginning", good .. "4/s", good },
    { "a socket that is the folder", good, good },
    { "a socket without a name", good .. "/", good },
    { "a socket `..`", good .. "/..", good },
  }) do
    ok(not starts(case[2], case[3]), "refused: " .. case[1])
  end
  vim.fn.delete(base, "rf")
end
