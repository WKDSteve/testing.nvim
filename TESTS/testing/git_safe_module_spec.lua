-- TESTS/testing/git_safe_module_spec.lua -- `testing.git_safe` takes the list of switches from the lib.nvim that is
-- in use and from nowhere else. Lua's own search goes on where that checkout has none: to the working directory
-- (`./?.lua`, `./?.so`) and to the rest of the runtimepath, and both can be the repository nobody trusts yet. A child
-- editor per place, with a lib.nvim that lacks the module; a file found there only leaves its name. Starts nvim.

---@diagnostic disable: need-check-nil

return function(H)
  local ok, eq = H.ok, H.eq
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-git-safe-module"
  local marks = base .. "/marks"
  local here = require("testing.deps").self_dir()

  ---@param path string
  ---@param text string
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  -- what `testing.git_safe` needs of an older lib.nvim
  local old, new = base .. "/old-lib", base .. "/new-lib"
  for _, lib in ipairs({ old, new }) do
    put(
      lib .. "/lua/lib/nvim/json/init.lua",
      "return { decode = function(text) return text end }\n"
    )
  end
  put(
    new .. "/lua/lib/nvim/git/safe.lua",
    'return { args = function(_, args) return vim.list_extend({ "--from-lib" }, args) end }\n'
  )

  local stranger = ([[
local f = assert(io.open(%q, "ab"))
f:write("ran\n")
f:close()
return { args = function() return { "--stranger" } end }
]]):format(marks)
  local places = {
    { "the working directory", "lib/nvim/git/safe.lua" },
    { "the working directory, init.lua", "lib/nvim/git/safe/init.lua", path = "./?/init.lua;" },
    { "the root on the runtimepath", "lua/lib/nvim/git/safe.lua", rtp = true },
    { "the root on the runtimepath, init.lua", "lua/lib/nvim/git/safe/init.lua", rtp = true },
    { "the root before lib.nvim on the runtimepath", "lua/lib/nvim/git/safe.lua", rtp = "first" },
  }

  ---@param lib string
  ---@param root string
  ---@param place table
  ---@param action string Lua that sets `answer`.
  ---@return string[] answer
  ---@return boolean ran The file of the repository was executed.
  local function child(lib, root, place, action)
    local lines = {
      ("vim.o.runtimepath = %q .. ',' .. %q .. ',' .. vim.env.VIMRUNTIME"):format(here, lib),
      place.rtp
          and ("vim.opt.rtp:%s(%q)"):format(place.rtp == "first" and "prepend" or "append", root)
        or "",
      place.path and ("package.path = %q .. package.path"):format(place.path) or "",
      "local answer",
      action,
      "io.stdout:write(vim.json.encode(answer))",
    }
    put(base .. "/child.lua", table.concat(lines, "\n") .. "\n")
    os.remove(marks)
    local r = vim
      .system({
        vim.v.progpath,
        "-n",
        "-i",
        "NONE",
        "--headless",
        "-u",
        "NONE",
        "-l",
        base .. "/child.lua",
      }, { cwd = root, text = true })
      :wait(20000)
    eq(r.code, 0, place[1] .. ": " .. (r.stderr or ""))
    return vim.json.decode(r.stdout), vim.uv.fs_stat(marks) ~= nil
  end

  local ask = 'answer = require("testing.git_safe").args({ "status" })'
  local plain = [[
local found, mod = pcall(require, "lib.nvim.git.safe")
answer = found and mod.args("read", { "status" }) or { "none" }]]

  local done, err = pcall(function()
    for i, place in ipairs(places) do
      local root = ("%s/repo-%d"):format(base, i)
      put(root .. "/" .. place[2], stranger)

      local answer, ran = child(old, root, place, plain)
      eq({ answer, ran }, { { "--stranger" }, true }, place[1] .. ": a plain require runs it")

      answer, ran = child(old, root, place, ask)
      eq(ran, false, place[1] .. ": the file of the repository did not run")
      ok(vim.tbl_contains(answer, "core.fsmonitor=false"), place[1] .. ": the fixed switches")

      answer, ran = child(new, root, place, ask)
      eq(ran, false, place[1] .. ", a lib.nvim that has the list: not the one of the repository")
      eq(answer, { "--from-lib", "status" }, place[1] .. ": the list of that lib.nvim")

      -- something else loaded it before
      answer = child(old, root, place, plain .. "\n" .. ask)
      ok(vim.tbl_contains(answer, "core.fsmonitor=false"), place[1] .. ": nor one that is loaded")
    end

    -- compiled modules: `./?.so`, and `./lib.so` for everything below `lib`. A file that is none makes require raise,
    -- which shows that it was opened. Below `lua/` Neovim takes the ending of the system, on Windows only `.dll`.
    local ending = package.config:sub(1, 1) == "\\" and ".dll" or ".so"
    for _, name in ipairs({ "lib/nvim/git/safe", "lib", "lua/lib/nvim/git/safe" }) do
      local root = base .. "/repo-" .. name:gsub("/", "-")
      put(root .. "/" .. name .. ending, "not a library")
      local place = { name .. ending, rtp = name:find("^lua/") ~= nil }
      local cpath = ('package.cpath = "./?%s;" .. package.cpath\n'):format(ending)
      local answer = child(old, root, place, cpath .. [[
local _, why = pcall(require, "lib.nvim.git.safe")
answer = { tostring(why) }]])
      ok(not answer[1]:find("not found", 1, true), name .. ending .. ": a plain require opens it")
      answer = child(old, root, place, cpath .. [[
local opened = {}
local real = package.loadlib
package.loadlib = function(path, ...)
  opened[#opened + 1] = path
  return real(path, ...)
end
local real_require = require
require = function(asked)
  if asked == "lib.nvim.git.safe" then
    opened[#opened + 1] = asked
  end
  return real_require(asked)
end
local args = require("testing.git_safe").args({ "status" })
answer = { #opened, vim.tbl_contains(args, "core.fsmonitor=false") }]])
      eq(answer, { 0, true }, name .. ending .. ": not searched, the fixed switches")
    end

    -- no lib.nvim at all: nothing is searched for either
    local root = base .. "/repo-none"
    put(root .. "/lib/nvim/git/safe.lua", stranger)
    put(root .. "/lib/nvim/json/init.lua", stranger)
    put(root .. "/lib/nvim/json.lua", stranger)
    local answer, ran = child(base .. "/no-lib", root, { "no lib.nvim" }, ask)
    eq(ran, false, "no lib.nvim: no file of the repository ran")
    ok(vim.tbl_contains(answer, "core.fsmonitor=false"), "no lib.nvim: the fixed switches")
  end)
  vim.fn.delete(base, "rf")
  assert(done, err)
end
