-- TESTS/testing/user_config_literal_spec.lua -- a user's config below a directory really called `$NAME`, beside the one
-- the variable names: the child starts on the first. Its sandbox is below such a directory too, except on Windows, where
-- `runtimepath` has no way to write that name (`testing.paths.rtp`).
-- @cache-allow processes

return function(H)
  local function eq(actual, expected, msg)
    return H.ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local uc = require("testing.child.user_config")
  local windows = vim.fn.has("win32") == 1
  local literal = { expand_env = false }
  local base = vim.fs.normalize(vim.fn.tempname(), literal) .. "-ucl"
  local VAR, VAL = "TLIT_UC", "tlit_uc_val"
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  vim.uv.os_setenv(VAR, VAL)
  local ran, err = pcall(function()
    for _, name in ipairs({ "$" .. VAR, VAL }) do
      local home = base .. "/" .. name
      write(
        home .. "/nvim/init.lua",
        [[
vim.opt.rtp:prepend(vim.env.UCL_LAZY)
require("lazy").setup({})
local function try(mod)
  local ok, value = pcall(require, mod)
  return ok and value or "none"
end
io.stdout:write(vim.json.encode({ config = try("ucl_config"), site = try("ucl_site"), keep = try("ucl_keep") }))
]]
      )
      write(home .. "/nvim/lua/ucl_config.lua", ("return %q\n"):format(name))
      write(home .. "/nvim-data/site/pack/p/start/px/plugin/px.lua", "\n")
      write(home .. "/keep/lua/ucl_keep.lua", ("return %q\n"):format(name))
      write(home .. "/box/data/nvim/site/lua/ucl_site.lua", ("return %q\n"):format(name))
      write(home .. "/box/config/nvim-of-the-sandbox.txt", "\n")
    end
    -- what lazy.nvim does with the folders it is told to keep
    write(
      base .. "/lazy/lua/lazy/init.lua",
      [[
return {
  setup = function(_, opts)
    for _, dir in ipairs(opts.performance.rtp.paths) do
      vim.opt.rtp:append(dir)
    end
  end,
}
]]
    )

    local mine = base .. "/$" .. VAR
    local user = assert(uc.locate(function(n)
      return ({ TESTING_USER_CONFIG = mine .. "/nvim", TESTING_USER_DATA = mine .. "/nvim-data" })[n]
    end))
    eq(
      { user.config, user.data },
      { mine .. "/nvim", mine .. "/nvim-data" },
      "locate: a directory that exists is taken as it is written"
    )

    local above = windows and (base .. "/plain") or mine
    local box = above .. "/box"
    local dirs = { config = box .. "/config", data = box .. "/data" }
    vim.fn.mkdir(box, "p")
    local prepared = assert(uc.prepare(user, box, dirs, { above .. "/keep" }, windows))
    local env = vim.tbl_extend("force", prepared.env, {
      [VAR] = VAL,
      UCL_LAZY = base .. "/lazy",
      UCL_INIT = prepared.init,
      XDG_CONFIG_HOME = dirs.config,
      XDG_DATA_HOME = dirs.data,
    })
    -- as testing.child.rpc_init does it: `-u` would resolve `$NAME` in the name of the file
    write(base .. "/start.lua", "dofile(vim.env.UCL_INIT)\n")
    local res = vim
      .system(
        { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", base .. "/start.lua", "+qa!" },
        { cwd = base, env = env, text = true }
      )
      :wait(60000)
    local said = (res.stdout or ""):match("{.*}")
    H.ok(said ~= nil, "the child starts on the config (got " .. tostring(res.stderr) .. ")")
    local want = "$" .. VAR
    eq(
      said and vim.json.decode(said),
      windows and { config = want, site = "none", keep = "none" }
        or { config = want, site = want, keep = want },
      "its modules come from the directory called `$NAME`"
    )
  end)
  vim.uv.os_unsetenv(VAR)
  vim.fn.delete(base, "rf")
  if not ran then
    error(err, 0)
  end
end
