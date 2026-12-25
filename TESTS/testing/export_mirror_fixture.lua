-- TESTS/testing/export_mirror_fixture.lua -- what the two specs of `testing export --mirror` share (export_mirror_spec,
-- export_mirror_refused_spec): a bare repository and clones of it that are machines, and the command run through the CLI
-- with the fakes of `export_fixture.lua`. Local repositories only, no network, no `gh` of this machine.

---@diagnostic disable: duplicate-set-field, need-check-nil, param-type-mismatch

local M = {}

---@param tag string The name of the base directory.
function M.new(tag)
  local export = require("testing.export")
  local folder = require("testing.export.folder")
  local mirror = require("testing.export.mirror")
  local cli = require("testing.cli")
  local fixture = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))) .. "/export_fixture.lua"
  )
  local base = fixture.base(tag)
  local fx = fixture.build(base)
  local work = fx.root .. "/../mirror"
  vim.fn.mkdir(work, "p")
  work = vim.fs.normalize(vim.uv.fs_realpath(work))

  local function git(dir, ...)
    local res = vim.system({ "git", "-C", dir, ... }, { text = true }):wait(60000)
    return vim.trim(res.stdout or ""), res.code, vim.trim(res.stderr or "")
  end
  local function must(dir, ...)
    local out, code, err = git(dir, ...)
    assert(code == 0, ("git %s: %s"):format(table.concat({ ... }, " "), err))
    return out
  end
  local function bare(name)
    must(work, "init", "-q", "--bare", "-b", "main", name)
    return work .. "/" .. name
  end
  ---A clone that is the machine `machine` (its name in the clone's own configuration).
  local function clone(of, name, machine)
    must(work, "clone", "-q", of, name)
    local dir = work .. "/" .. name
    must(dir, "symbolic-ref", "HEAD", "refs/heads/main")
    for key, value in pairs({
      ["user.name"] = "t",
      ["user.email"] = "t@example.invalid",
      ["commit.gpgsign"] = "false",
      ["core.hooksPath"] = work .. "/no-hooks",
    }) do
      must(dir, "config", key, value)
    end
    if machine then
      must(dir, "config", mirror.CONFIG_KEY, machine)
    end
    return dir
  end

  ---`testing export <args>` through the CLI with the fixture's fakes; `o.role` is the machine role.
  local function run(args, o)
    o = o or {}
    local out, err = {}, {}
    local restore = fixture.install(o.install)
    local saved_env = vim.env.TASKS_DESKTOP_CONFIG_DIR
    vim.env.TASKS_DESKTOP_CONFIG_DIR = vim.fs.dirname(fx.areas)
    local getenv, hostname, system = folder.deps.getenv, mirror.deps.hostname, mirror.deps.system
    folder.deps.getenv = function(name)
      if name == "NVIM_MACHINE_ROLE" then
        return o.role
      end
      return vim.env[name]
    end
    mirror.deps.hostname = function()
      return "BIGBOX.example.invalid"
    end
    if o.system then
      mirror.deps.system = o.system(system)
    end
    local pass, code = pcall(cli.main, vim.list_extend({ "export" }, args), {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
      state_dir = fx.state,
    })
    folder.deps.getenv, mirror.deps.hostname, mirror.deps.system = getenv, hostname, system
    vim.env.TASKS_DESKTOP_CONFIG_DIR = saved_env
    restore()
    if not pass then
      error(code, 0)
    end
    return { code = code, out = table.concat(out, "\n"), err = table.concat(err, "\n") }
  end
  local function mirror_to(dir, extra, o)
    return run(
      vim.list_extend({ "--mirror=" .. dir, "--repos-root=" .. fx.root, "--remote" }, extra or {}),
      o
    )
  end
  local function commits(repo)
    return tonumber(must(repo, "rev-list", "--count", "main"))
  end
  ---Every file the manifest of `machine` lists is in the repository with its sum, and no other.
  local function true_to_manifest(repo, machine)
    local function blob(path)
      local res = vim.system({ "git", "-C", repo, "show", "main:" .. path }):wait(60000)
      return res.code == 0 and res.stdout or nil
    end
    local m = export.read(blob(machine .. "/" .. export.MANIFEST) or "")
    if not m then
      return false, "no manifest"
    end
    local want = { [machine .. "/" .. export.MANIFEST] = true }
    for _, f in ipairs(m.files) do
      local text = blob(machine .. "/" .. f.path)
      if not text or vim.fn.sha256(text) ~= f.sha256 then
        return false, f.path .. " does not match its sum"
      end
      want[machine .. "/" .. f.path] = true
    end
    for path in vim.gsplit(must(repo, "ls-tree", "-r", "--name-only", "main", machine), "\n") do
      if not want[path] then
        return false, path .. " is not listed"
      end
    end
    return true, m
  end

  return {
    base = base,
    work = work,
    fixture = fixture,
    git = must,
    bare = bare,
    clone = clone,
    run = run,
    to = mirror_to,
    commits = commits,
    true_to_manifest = true_to_manifest,
  }
end

return M
