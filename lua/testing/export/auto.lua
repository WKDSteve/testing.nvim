---@module 'testing.export.auto'
-- @cache-allow env
-- (`from_env` takes the environment as an argument and is tested with a fake one; only the command-line entry hands
-- it `os.getenv`, and what it arms runs after the run, so a spec never sees it)
---@brief After a final check (`ci commit` of a whole tree, `ci land`) or a plain suite run, write the export folder the hubs read.
---@description
--- hub-desktop's monitor, testing-desktop and testing-web read a folder that `testing export --out` writes; written by
--- hand, it was 15 days old on 2026-11-20. With `TESTING_EXPORT_DIR` set, the command-line entry
--- (`scripts/testing.lua`) arms this module (`M.from_env`, handed down as `sv.export_after`), and after
--- `testing ci commit` without `--quick` (the final check before a push) and after `testing ci land` the export of
--- the fleet below `TESTING_EXPORT_REPOS_ROOT` (else `REPOS_DIR`, else the folder above the repository) is written there:
--- `testing export --out <dir> --repos-root=<root>`, the same code and the same data classes.
---
--- After `ci commit` and a suite run only the entry of the repository that ran is made anew (`testing.export.update`);
--- the documents of the others stay as they are in the folder. Every repository is exported by `testing export` and,
--- without anyone asking, after `ci land`. A folder that does not fit (`testing.export.update` says when) stays as it is
--- after `ci commit` and a suite run: the line names the reason and the command that puts it right.
---
--- Never under a CI service (`CI` set), never for a library call (nothing armed), never for `--quick`,
--- `--before-land`, `--help` or `--repos-root` of `ci commit`. The export never changes the verdict or the exit code of the run: one line says what
--- became of it. Nothing is committed or pushed (`testing-results/export.sh` does that by hand).

local testing_paths = require("testing.paths")
local M = {}

---The folder to write; unset or empty: off.
M.DIR_ENV = "TESTING_EXPORT_DIR"
---The repositories root of the export (default: `REPOS_DIR`, else the folder above the repository that ran).
M.ROOT_ENV = "TESTING_EXPORT_REPOS_ROOT"

---@class Testing.ExportAuto
---@field dir string The export folder.
---@field repos_root? string The repositories root.

---What the command-line entry arms.
---@param getenv fun(name: string): string|nil
---@return Testing.ExportAuto|nil
function M.from_env(getenv)
  local function value(name)
    local v = getenv(name)
    return (v and v ~= "") and v or nil
  end
  local dir = value(M.DIR_ENV)
  -- `TESTING_QUEUE=off` is what a suite hands its children (testing.queue.quiet_children): a spec that starts
  -- `scripts/testing.lua` is no run of the user's, its state is a spec's own
  if not dir or value("CI") or value("TESTING_QUEUE") == "off" then
    return nil
  end
  return { dir = dir, repos_root = value(M.ROOT_ENV) or value("REPOS_DIR") }
end

---The repository a `ci commit` / `ci land` command line ran for, when its result is final; nil otherwise.
---@param kind "commit"|"land"
---@param argv string[] The arguments after `ci commit` / `ci land`.
---@return string|nil root
---@return string|nil state_dir The `--state-dir` of the command line (`scripts/test.sh` names the real one there).
function M.final_root(kind, argv)
  local ok, args =
    pcall(require(kind == "land" and "testing.ci.land" or "testing.ci.commit").parse, argv)
  if not ok or type(args) ~= "table" or args.help then
    return nil
  end
  -- (`--recall` only reads what is kept: no run, nothing new to export)
  if
    kind == "commit"
    and (args.quick or args.before_land or args.recall or #(args.repos_roots or {}) > 0)
  then
    return nil
  end
  local root = testing_paths.root(args.root or "."):gsub("/$", "")
  local state = args.state_dir and args.state_dir ~= "" and testing_paths.root(args.state_dir)
    or nil
  return root, state
end

---Write the export folder for the run of `root`; one line on `sv.out` either way. Never raises.
---@param auto Testing.ExportAuto
---@param root string The repository that ran.
---@param run_state? string The `--state-dir` of the command line.
---@param sv table The services (`out`, `env`, `state_dir`).
---@param whole? boolean The export of every repository; else only the entry of `root` is made anew.
---@return boolean written
local function write(auto, root, run_state, sv, whole)
  local repos_root = auto.repos_root or vim.fs.dirname(root)
  local said, errs = {}, {}
  local ok, code = pcall(require("testing.export.folder").main, {
    "--out",
    auto.dir,
    "--repos-root=" .. repos_root,
  }, {
    out = function(line)
      said[#said + 1] = line
    end,
    err = function(line)
      errs[#errs + 1] = line
    end,
    env = sv.env,
    only = not whole and root or nil,
    export_vault = sv.export_vault,
    -- the state the run was given: `scripts/test.sh` points `stdpath("state")` at a throwaway folder and names the real
    -- one with `--state-dir` on the command line (never in `sv`); read without it, the export holds no runs, no cases
    state_dir = run_state or sv.state_dir,
  })
  if ok and code == 0 then
    sv.out(("export (%s): %s"):format(M.DIR_ENV, said[#said] or "written"))
    -- a file in the way (left alone, its repository left out) is said, or nobody learns why a repository is missing
    for _, line in ipairs(errs) do
      if line:find("warning: ", 1, true) then
        sv.out(("export (%s): %s"):format(M.DIR_ENV, (line:gsub("^testing export: ", ""))))
      end
    end
    return true
  end
  -- the last line is the reason (a lock held by another run); the lines before it are notes (a repository not below
  -- the root), which once stood in its place
  local why = ok and (errs[#errs] or ("exit " .. tostring(code))) or tostring(code)
  sv.out(("export (%s): not written (%s); the verdict above stands"):format(M.DIR_ENV, why))
  return false
end

---Write the export after a run; one line on `sv.out` either way. Never raises.
---@param kind "commit"|"land"
---@param argv string[] The arguments after `ci commit` / `ci land`.
---@param sv table The services (`export_after`, `out`, `env`, `state_dir`).
---@return boolean|nil written nil when nothing was to be written (not armed, not a final check)
function M.after(kind, argv, sv)
  local auto = sv.export_after
  if type(auto) ~= "table" or type(auto.dir) ~= "string" then
    return nil
  end
  local root, run_state = M.final_root(kind, argv)
  if not root then
    return nil
  end
  -- a land waited minutes for the hosted CI and is the rarer one: it is where the whole export falls due by itself
  return write(auto, root, run_state, sv, kind == "land")
end

---Write the export after a plain suite run (`scripts/test.sh`, `testing fast`): the run recorded its state, the hubs
---read it from the export folder, so a run that leaves the export alone leaves them on an old state. A selected run
---(`--file`, `--filter`, ...) does not write it, it says so: the export of the whole fleet took up to a minute under
---load plus up to a minute for the folder's lock, after every partial run (`scripts/test.sh --filter` lived 106 s
---after its verdict, 2026-12-13); the hubs get the state with the next whole run. Never raises.
---@param root string The repository that ran.
---@param state_dir? string The `--state-dir` of the command line.
---@param sv table The services (`export_after`, `out`, `env`, `state_dir`).
---@param opts? { selected?: boolean } `selected`: the run chose part of the suite (`--file`, `--filter`, ...).
---@return boolean|nil written nil when nothing was armed
function M.after_run(root, state_dir, sv, opts)
  local auto = sv.export_after
  if type(auto) ~= "table" or type(auto.dir) ~= "string" then
    return nil
  end
  local state = state_dir and state_dir ~= "" and testing_paths.root(state_dir) or nil
  if opts and opts.selected then
    sv.out(
      ("export (%s): not written after a selected run (--file, --filter, ...): the next whole run writes it"):format(
        M.DIR_ENV
      )
    )
    return false
  end
  return write(auto, (testing_paths.norm(root):gsub("/$", "")), state, sv)
end

return M
