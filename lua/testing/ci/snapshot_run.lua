---@module 'testing.ci.snapshot_run'
---@brief `testing ci --snapshot`: the pipeline on the snapshot of HEAD, the proof in the state of the real repository.
---@description
--- ```
--- testing ci --snapshot [--rev=<rev>] [--profile=<name>] [--keep-going] [--json=<file>] [--state-dir=<dir>] [--root=<dir>] [-- <suite options>]
--- ```
---
--- The pipeline runs on a detached worktree of HEAD (`testing.ci.snapshot`), not on the working tree: another session's
--- uncommitted edits cannot make the run red or green, and the checkout is not touched. The run's own state is thrown
--- away with the snapshot; what stays is the document `testing-ci/1` of the run, written into the state of the REAL
--- repository (`ci.json`, and `ci-<profile>.json` when the run was complete) with `snapshot = true`.
---
--- That is what `testing ci verify` and the pre-push hook read. The keys of the suite's stamp name the root they were
--- made in, so the stamp of a snapshot cannot be checked from the real root; `verify` therefore takes a snapshot
--- document as the proof of its tree (`HEAD^{tree}`) and skips the stamp, while the tree, the tools, the pipeline, the
--- age and a clean working tree are checked as for any proof (`testing.ci.verify`).
---
--- A green, complete run is kept per git TREE (`<state>/ci-proofs/<tree>-<profile>.json`, the last 24): a commit whose
--- tree has such a proof is not run again (the pre-push hook of a push that was refused for another reason, a second
--- push of the same commit, a commit made again with another message), whatever the working tree looks like. The proof
--- must come from this system and this Neovim and be younger than `testing.ci.verify.DEFAULT_MAX_AGE`; `--force` runs
--- anyway. The tree holds `.testing.lua` too, so the pipeline is the same; the versions of the tools are not asked again
--- (the CI of the host is the gate that runs everything).
---
--- A red, complete run answers for its tree for `RED_KEEP_S` (`<tree>-<profile>.red.json`, with what it printed), unless
--- a red step is the suite, is `volatile` or ran out of time (`M.keep_red`); `--force` runs anyway.
---
--- `--with=<a,b>` lays the named paths of the working tree over the snapshot (`testing.ci.overlay`): the commit plus YOUR
--- changes, without what other sessions have lying uncommitted. Such a run is never a proof: nothing is kept, the document
--- is partial, the sentinel is not printed, and the summary line says how many files came from the working tree.
---
--- `--rev` takes another commit than HEAD (the pre-push hook: what is pushed need not be HEAD). A run that is not green
--- prints what the child printed: the verdict line alone does not say what to fix, and the run's state is gone by then.
---
--- Whole profiles only: `--step` and `--reuse` are refused (a partial run proves nothing; a reused suite would say
--- nothing about the snapshot). The trust gate applies to the repository and to the `.testing.lua` HEAD carries
--- (`testing.trust.check_commit_file`). Refused on the workstation like every run.

local testing_paths = require("testing.paths")
local M = {}

M.EXIT_OK, M.EXIT_FAILED, M.EXIT_USAGE, M.EXIT_INFRA = 0, 1, 2, 3

---Lines of the child's output a run that is not green prints, from the end.
M.MAX_OUTPUT_LINES = 200

M.PROOFS_KEEP = 24

---How long a red run of a tree answers for that tree (seconds): the pre-push hooks of several sessions in a shared
---checkout tried to push the same red tree up to nine times in five minutes (tasks-vault, 2026-11-16 to 11-19), 30 to
---60 s each.
M.RED_KEEP_S = 15 * 60
---The clock of the red record (replaced by specs).
M.now = os.time

---The tree of a commit.
---@param root string
---@param sha string
---@return string|nil
local function tree_of(root, sha)
  local ok, res = pcall(function()
    return require("testing.start")(
      { "git", "-C", root, "rev-parse", sha .. "^{tree}" },
      { text = true }
    ):wait(30000)
  end)
  local tree = ok and res.code == 0 and vim.trim(res.stdout or "") or nil
  return tree and tree:match("^%x+$") and tree or nil
end

---Where the kept run of a tree and a profile lives.
---@param root string
---@param state_dir string|nil
---@param tree string
---@param profile string
---@return string dir
---@return string path
local function proof_path(root, state_dir, tree, profile)
  local dir = require("testing.state").dir(root, { state_dir = state_dir }) .. "/ci-proofs"
  return dir, ("%s/%s-%s.json"):format(dir, tree:sub(1, 20), (profile:gsub("[^%w_%-]", "_")))
end

---Can a run in WSL2 prove this profile for Windows? Yes unless a step of the profile is Windows-specific: its `os`
---names windows and not linux, so WSL2 never ran it. Decided 2026-11-21 (`testing.nvim/entscheidung-pre-push-hook-wsl-
---beweis`): the windows leg of the hosted CI checks what is Windows-specific (rule CI-06).
---@param pipeline Testing.Ci.Pipeline|nil
---@param profile string|nil
---@return boolean
function M.wsl_can_prove(pipeline, profile)
  return M.wsl_cannot_prove(pipeline, profile) == nil
end

---Why a run in WSL2 cannot prove this profile for Windows (`wsl_can_prove`): the first Windows-specific step, named
---(`step browser runs on Windows only`), or that the profile is not in the pipeline; nil when it can.
---@param pipeline Testing.Ci.Pipeline|nil
---@param profile string|nil
---@return string|nil why
function M.wsl_cannot_prove(pipeline, profile)
  local names = pipeline and pipeline.profiles and profile and pipeline.profiles[profile]
  if type(names) ~= "table" or not pipeline then
    return ("profile %s is not in the pipeline of the checkout"):format(tostring(profile))
  end
  for _, name in ipairs(names) do
    local step = pipeline.steps and pipeline.steps[name]
    local only = step and step.os
    if type(only) == "table" and only.windows and not only.linux then
      return ("step %s runs on Windows only"):format(name)
    end
  end
  return nil
end

---Is this a proof `testing ci commit --wsl` brought from WSL2 (`from_wsl`, made on Linux), read on Windows?
---@param doc table
---@return boolean
function M.wsl_proof(doc)
  return type(doc) == "table"
    and doc.from_wsl == true
    and doc.os == "linux"
    and require("testing.ci").internal.this_os() == "windows"
end

---Is there a green, complete run of this tree that is still good? A proof from WSL2 counts on Windows when
---`accept_wsl` says the profile has no Windows-specific step; its system and Neovim are then WSL2's, not asked.
---@param path string
---@param tree string
---@param accept_wsl? boolean
---@return table|nil doc
local function kept_proof(path, tree, accept_wsl)
  local text = require("lib.nvim.fs.read")(path)
  local okd, doc = pcall(vim.json.decode, text or "")
  if not okd or type(doc) ~= "table" then
    return nil
  end
  local ci = require("testing.ci")
  local verify = require("testing.ci.verify")
  local max_age = require("testing.stamp").parse_age(verify.DEFAULT_MAX_AGE) --[[@as integer]]
  local age = verify._age_of(doc.time)
  local from_wsl = accept_wsl == true and M.wsl_proof(doc)
  if
    doc.schema ~= ci.SCHEMA
    or doc.verdict ~= "green"
    or doc.partial == true
    or doc.snapshot ~= true
    or doc.tree ~= tree
    or (not from_wsl and doc.os ~= ci.internal.this_os())
    or (not from_wsl and doc.nvim ~= tostring(vim.version()))
    or age == nil
    or age < -300
    or age > max_age
  then
    return nil
  end
  return doc
end

---Keep the run of a tree; the oldest records beyond `PROOFS_KEEP` go.
---@param dir string
---@param path string
---@param doc table
local function keep_proof(dir, path, doc)
  local wrote = require("lib.nvim.fs.write.atomic")(
    path,
    require("lib.nvim.json.canonical").encode(doc) .. "\n",
    { mkdirp = true }
  )
  if not wrote then
    return
  end
  local files = {}
  for name, kind in testing_paths.dir(dir) do
    local st = kind == "file" and vim.uv.fs_stat(dir .. "/" .. name) or nil
    if st and name:match("%.json$") then
      files[#files + 1] = { path = dir .. "/" .. name, time = st.mtime.sec }
    end
  end
  table.sort(files, function(a, b)
    return a.time > b.time
  end)
  for i = M.PROOFS_KEEP + 1, #files do
    pcall(os.remove, files[i].path)
  end
end

---Keep a green, complete run as the proof of its tree (`testing ci commit` writes it too: its run at the commit is a
---snapshot run like this one). A run that is red, partial or names no tree or profile is not kept.
---@param root string The real repository.
---@param state_dir string|nil
---@param doc table A `testing-ci/1` document.
---@return boolean kept
function M.keep(root, state_dir, doc)
  if
    type(doc) ~= "table"
    or doc.verdict ~= "green"
    or doc.partial == true
    or type(doc.tree) ~= "string"
    or not doc.tree:match("^%x+$")
    or type(doc.profile) ~= "string"
  then
    return false
  end
  local kept = vim.deepcopy(doc)
  kept.snapshot = true
  local dir, path = proof_path(root, state_dir, doc.tree, doc.profile)
  keep_proof(dir, path, kept)
  return true
end

---Where the red record of a tree and a profile lives (beside its proof).
---@param proof string The path of the proof.
---@return string
local function red_path(proof)
  return (proof:gsub("%.json$", ".red.json"))
end

---Remember a red, complete run of a tree for `RED_KEEP_S`, with what it printed. Not when a red step is the suite or
---ran out of time or declares itself `volatile` (it reads state outside the tree): those can be red from load alone (a flake), and a remembered flake would refuse every push of the
---tree for a quarter of an hour. A lint, a gate or a check of files is red again on the same tree.
---@param proof string The path of the proof of the tree.
---@param doc table A `testing-ci/1` document.
---@param shown string|nil What the run printed (its tail).
---@return boolean kept
function M.keep_red(proof, doc, shown)
  if type(doc) ~= "table" or doc.verdict ~= "red" or doc.partial == true then
    return false
  end
  local red = {}
  for _, s in ipairs(doc.steps or {}) do
    if s.state == "red" then
      if
        s.name == "suite"
        or s.volatile == true
        or (type(s.reason) == "string" and s.reason:find("timed out", 1, true))
      then
        return false
      end
      red[#red + 1] = s.name
    end
  end
  if #red == 0 then
    return false
  end
  local ci = require("testing.ci")
  return require("lib.nvim.fs.write.atomic")(
    red_path(proof),
    require("lib.nvim.json.canonical").encode({
      tree = doc.tree,
      profile = doc.profile,
      os = ci.internal.this_os(),
      nvim = tostring(vim.version()),
      time = M.now(),
      red = red,
      shown = shown,
    }) .. "\n",
    { mkdirp = true }
  ) and true or false
end

---A red record of this tree that still answers: the same system and Neovim, younger than `RED_KEEP_S`.
---@param proof string The path of the proof of the tree.
---@param tree string
---@return table|nil record
function M.kept_red(proof, tree)
  local text = require("lib.nvim.fs.read")(red_path(proof))
  local okd, rec = pcall(vim.json.decode, text or "")
  if not okd or type(rec) ~= "table" or type(rec.time) ~= "number" then
    return nil
  end
  local age = M.now() - rec.time
  if
    rec.tree ~= tree
    or rec.os ~= require("testing.ci").internal.this_os()
    or rec.nvim ~= tostring(vim.version())
    or age < -300
    or age > M.RED_KEEP_S
  then
    return nil
  end
  rec.age = math.max(0, age)
  return rec
end

---A kept proof of ANOTHER profile that covers this one: the same pipeline (`pipeline_sha`), and every step of the
---profile is in that run and green. A green `full` therefore proves `fast` when `fast` is a part of it.
---@param root string
---@param state_dir string|nil
---@param tree string
---@param pipeline Testing.Ci.Pipeline The pipeline of the working tree; used only when its digest is the run's.
---@param profile string
---@return table|nil doc
function M.covering_proof(root, state_dir, tree, pipeline, profile)
  local wanted = pipeline and pipeline.profiles and pipeline.profiles[profile]
  if type(wanted) ~= "table" or #wanted == 0 then
    return nil
  end
  local sha = vim.fn.sha256(require("lib.nvim.json.canonical").encode(pipeline.digest_input))
  local dir = proof_path(root, state_dir, tree, profile)
  local prefix = tree:sub(1, 20) .. "-"
  local ok, iter = pcall(testing_paths.dir, dir)
  if not ok then
    return nil
  end
  for name, kind in iter do
    if kind == "file" and name:sub(1, #prefix) == prefix and name:match("%.json$") then
      local doc = kept_proof(dir .. "/" .. name, tree, M.wsl_can_prove(pipeline, profile))
      if doc and doc.pipeline_sha == sha then
        local green = {}
        for _, s in ipairs(doc.steps or {}) do
          if s.state == "green" then
            green[s.name] = true
          end
        end
        local covered = true
        for _, step in ipairs(wanted) do
          covered = covered and green[step] == true
        end
        if covered then
          return doc
        end
      end
    end
  end
  return nil
end

---The end of what the child printed.
---@param text string
---@return string|nil
local function output_tail(text)
  local lines = vim.split(vim.trim(text), "\r?\n", { trimempty = true })
  if #lines == 0 then
    return nil
  end
  local first = math.max(1, #lines - M.MAX_OUTPUT_LINES + 1)
  local tail = table.concat(vim.list_slice(lines, first), "\n")
  return first > 1 and ("... %d lines above\n%s"):format(first - 1, tail) or tail
end

---Run it.
---@param args Testing.Ci.Args
---@param root string The repository (absolute, normalized).
---@param sv table `out`, `err`, `state_dir`.
---@return integer exit_code
function M.main(args, root, sv)
  local out, err = sv.out, sv.err
  local snapshot = require("testing.ci.snapshot")
  local commit = require("testing.ci.commit")
  if args.steps then
    err("testing ci --snapshot: --step is a partial run; a snapshot proof covers a whole profile")
    return M.EXIT_USAGE
  end
  if args.reuse then
    err("testing ci --snapshot: --reuse is for the working tree; a snapshot always runs the suite")
    return M.EXIT_USAGE
  end
  local state_dir = args.state_dir and testing_paths.root(args.state_dir) or sv.state_dir
  local refused = require("testing.trust").check(root)
  if refused then
    err("testing ci --snapshot: " .. refused)
    return M.EXIT_USAGE
  end
  local sha, problem = snapshot.resolve(root, args.rev or "HEAD")
  if not sha then
    err("testing ci --snapshot: " .. tostring(problem))
    return M.EXIT_USAGE
  end
  refused = require("testing.trust").check_commit_file(root, commit.testing_lua_at(root, sha))
  if refused then
    err(("testing ci --snapshot: %s: %s"):format(sha:sub(1, 12), refused))
    return M.EXIT_USAGE
  end

  -- a green run of this very tree is kept: nothing to run again
  local tree = tree_of(root, sha)
  local profile = args.profile
  local pipeline = require("testing.ci.schema").load(root)
  if not profile then
    profile = pipeline and pipeline.default or nil
  end
  local proofs, proof
  if tree and profile then
    proofs, proof = proof_path(root, state_dir, tree, profile)
    local kept = not args.force
      and not args.with
      and (
        kept_proof(proof, tree, M.wsl_can_prove(pipeline, profile))
        or (pipeline and M.covering_proof(root, state_dir, tree, pipeline, profile))
      )
    if kept then
      out(
        ("ci --snapshot %s green exit 0 (profile %s, kept: tree %s was green%s)"):format(
          sha:sub(1, 7),
          profile,
          tree:sub(1, 8),
          kept.profile ~= profile and (" in profile " .. tostring(kept.profile)) or ""
        )
      )
      out(require("testing.ci").SENTINEL)
      return M.EXIT_OK
    end
    -- a red run of this very tree a few minutes ago (a push of a shared checkout tried again): the same answer at once
    local red = not args.force and not args.with and M.kept_red(proof, tree)
    if red then
      if type(red.shown) == "string" and red.shown ~= "" then
        out(red.shown)
      end
      out(
        ("ci --snapshot %s red exit 1 (profile %s, kept: tree %s was red %d s ago in %s; run it again with: testing ci --snapshot --rev=%s --profile=%s --force)"):format(
          sha:sub(1, 7),
          profile,
          tree:sub(1, 8),
          red.age,
          table.concat(type(red.red) == "table" and red.red or {}, ", "),
          sha:sub(1, 12),
          profile
        )
      )
      return M.EXIT_FAILED
    end
  end

  pcall(snapshot.sweep, root, { state_dir = state_dir })
  -- a full disk below the snapshots ends the run inside a build instead of before it (as in `ci commit`); the pre-push
  -- hook runs this too
  local ok_s, space = pcall(snapshot.space_problem, { state_dir = state_dir })
  if ok_s and space then
    err(("testing ci --snapshot: %s: %s"):format(sha:sub(1, 12), space))
    return M.EXIT_INFRA
  end
  -- the warm snapshot of the repository first (only the changed files are written); a fresh one while another run
  -- holds it
  local snap, why = snapshot.warm(root, sha, { state_dir = state_dir })
  if not snap then
    snap, why = snapshot.create(root, sha, { state_dir = state_dir })
  end
  if not snap then
    err(("testing ci --snapshot: cannot check %s out: %s"):format(sha:sub(1, 12), tostring(why)))
    return M.EXIT_INFRA
  end
  local laid
  if args.with then
    local why_with
    laid, why_with = require("testing.ci.overlay").apply(root, snap.tree, args.with)
    if not laid then
      pcall(snapshot.remove, snap)
      err("testing ci --snapshot: --with: " .. tostring(why_with))
      return M.EXIT_USAGE
    end
  end
  local extra = {}
  if args.profile then
    extra[#extra + 1] = "--profile=" .. args.profile
  end
  local ok, code, doc, tail, output = pcall(commit.run_ci, snap, root, extra, args.suite_args)
  pcall(snapshot.remove, snap)
  if not ok then
    err("testing ci --snapshot: " .. tostring(code))
    return M.EXIT_INFRA
  end
  if not doc then
    err("testing ci --snapshot: the run on " .. sha:sub(1, 12) .. " ended without a document")
    if tail ~= "" then
      err(tail)
    end
    return M.EXIT_INFRA
  end

  doc.snapshot = true
  if laid then
    -- not the commit alone: no proof of the commit, nothing in the state
    doc.partial = true
    if args.json then
      pcall(
        require("lib.nvim.fs.write.atomic"),
        vim.fn.fnamemodify(args.json, ":p"),
        require("lib.nvim.json.canonical").encode(doc) .. "\n",
        { mkdirp = true }
      )
    end
  end
  local notes = laid and {} or require("testing.ci").write_proof(doc, root, args.json, state_dir)
  for _, n in ipairs(notes) do
    err("testing ci --snapshot: " .. n)
  end
  if code ~= M.EXIT_OK then
    -- both streams: a step prints to stdout, a problem of the run itself (a missing dependency) only to stderr
    local shown = output_tail(output or "")
    if shown then
      out(shown)
    end
    if tail ~= nil and tail ~= "" then
      err(tail)
    end
    if code == M.EXIT_FAILED and not laid and proof then
      pcall(M.keep_red, proof, doc, shown)
    end
  elseif proof and not laid then
    -- green now (`--force` after a fix of a tool): the red record no longer answers; a run `--with` proves no tree
    pcall(os.remove, red_path(proof))
  end
  local verdict = type(doc.verdict) == "string" and doc.verdict or "?"
  out(
    ("ci --snapshot %s%s %s exit %d%s%s"):format(
      sha:sub(1, 7),
      laid and (" + %d file(s) of the working tree"):format(laid) or "",
      verdict,
      code,
      type(doc.profile) == "string" and (" (profile " .. doc.profile .. ")") or "",
      laid and ", no proof" or ""
    )
  )
  if #notes > 0 then
    return M.EXIT_INFRA
  end
  if code == M.EXIT_OK and not doc.partial then
    if proofs and proof and doc.verdict == "green" then
      keep_proof(proofs, proof, doc)
    end
    out(require("testing.ci").SENTINEL)
  end
  return code
end

return M
