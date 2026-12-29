---@module 'testing.ci.hook'
---@brief `testing ci hook install|remove|status`: a `pre-push` hook that asks `testing ci verify` first and runs a profile only when needed.
---@description
--- ```
--- testing ci hook install [--run=<profile>] [--verify=<profile>] [--auto-trust] [--no-snapshot] [--root=<dir>]
--- testing ci hook install --all --repos-root=<dir> [--run=<profile>] [--verify=<profile>] [--auto-trust]
--- testing ci hook remove [--root=<dir>]
--- testing ci hook status [--root=<dir>]
--- testing ci hook status --all --repos-root=<dir>
--- ```
---
--- The hook (`<git hooks dir>/pre-push`, wherever git keeps it: a worktree, `core.hooksPath`) does two things and
--- computes no verdict of its own:
---
---   1. `testing ci verify [--profile=<verify>]`: a state that is already proven ends the hook with exit 0
---      (a tenth of a second, no step runs);
---   2. otherwise `testing ci --profile=<run> --snapshot --rev=<sha>` (default `fast`) for every commit the push names
---      on a branch: its exit code is the hook's, so a red pipeline blocks the push. `git push --no-verify` skips the
---      hook. A tag or a deletion checks nothing.
---
--- The snapshot is the default since 2026-12-07: a hook in the working tree (`--no-snapshot`, then
--- `testing ci --profile=<run> --reuse` in the checkout) lets uncommitted changes decide, those of another session in
--- a shared checkout too, and checks HEAD when the push names another commit. `status` calls a hook that runs in the
--- working tree without having been asked to (an install before that day) out of date.
---
--- A push of `testing ci land` (its check branch, main after green, a deletion) passes at step 1 in either kind:
--- `testing ci verify` answers `landed`, the hosted CI is the check. Only with the mark land writes for that one push
--- (`testing.ci.land_mark`), which the guard matches with the pushed refs: the variable `TESTING_LAND_PUSH` alone is
--- refused by the guard.
---
--- It finds testing.nvim without any Neovim configuration: `$TESTING_NVIM_DIR` (an absolute path), else the checkout
--- the install ran from (install warns when that is a linked worktree: once it is removed, the hook blocks and says
--- so). That one asks whether the repository is trusted (`testing trust check`), and only then the repository's own
--- runner takes over: the repository itself when it is a checkout of testing.nvim (a worktree of it checks with its
--- own state, not with the one of the checkout the install ran from), `<repo>/.deps/testing.nvim`, or
--- `<repo>/../testing.nvim`. Without trust the installed one goes on. A hook that is not ours is never overwritten
--- or removed; the hook of `:MyPlugins ci hook` (mark `# MyPlugins ci pre-push hook`) is recognised and replaced. A
--- foreign hook that leads on to the repository's own `hooks/pre-push` (a global hook, or a Husky hook that runs that
--- global hook) stays, and ours goes to the end of its chain (`M.resolve`).
---
--- `install --all --repos-root=<dir>` (repeatable) does that for every repository below the root whose `.testing.lua`
--- has a `ci` section (the repositories `testing ci --repos` finds) and prints one line per repository: `installed`,
--- `unchanged` (it was there with the same text), `replaced` (the hook of `:MyPlugins ci`) or `skipped` (a hook that
--- is not ours, a profile the repository does not have). Exit 0 when nothing was skipped, 1 otherwise. The hook is only
--- a file in the hooks folder: no step runs, and the first push is the hand test.
---
--- The hook is a text that no longer follows this file once it is written, so a fixed hook stays broken in every earlier
--- install. `status` compares it with what this version writes for the same options (read from the hook itself), says
--- which `install` renews it, and changes nothing: exit 0 when nothing is out of date, 1 otherwise. A hook that is not
--- ours is not out of date.

local testing_paths = require("testing.paths")
local M = {}

M.EXIT_OK, M.EXIT_REFUSED, M.EXIT_USAGE, M.EXIT_INFRA = 0, 1, 2, 3

---First line (after the shebang) of the hook we write; `remove` only deletes a file that carries it.
M.MARK = "# testing ci pre-push hook"
---The mark of the hook this one replaces (nvim-config, `:MyPlugins ci hook install`).
M.LEGACY_MARK = "# MyPlugins ci pre-push hook"

M.DEFAULT_RUN = "fast"

---The line a hook installed with `--no-snapshot` carries: it runs in the working tree on purpose, so `status` does
---not call it out of date for that (an install before the snapshot was the default has no such line).
M.NO_SNAPSHOT_MARK = "# --no-snapshot: the profile runs in the working tree"

---The environment variable `testing ci land` sets for each of its pushes: the nonce of its mark (`testing.ci.land_mark`).
M.LAND_PUSH_ENV = "TESTING_LAND_PUSH"
---The environment variable that lets a direct push of the default branch of a land repository through on purpose.
M.DIRECT_PUSH_ENV = "TESTING_DIRECT_PUSH"
---The branch `testing ci land` lands on (`testing.ci.land`, `--branch` default).
M.LAND_BRANCH = "main"

---May this push go out? In a repository that lands through the hosted CI (its workflow at the pushed commit runs on
---`ci/**`: what `testing ci land` checks too) a push of `main` comes from `testing ci land` after green, not from a
---plain `git push`: a direct one lands unchecked commits (gitsuite, reposcope, terminal on 2026-11-21, stylua-red, and
---every later land of those repositories red until a style commit followed). `refs` is what git hands the hook on
---stdin (`<local ref> <local sha> <remote ref> <remote sha>` per line).
---@param root string
---@param refs string
---@param env table<string, string|nil>
---@param show fun(root: string, sha: string): string|nil The workflow file at a commit (nil when there is none).
---@param read_mark? fun(root: string, value: string): table|nil The mark of land (`testing.ci.land_mark.read`).
---@return integer code
---@return string|nil message
function M.guard(root, refs, env, show, read_mark)
  if env[M.DIRECT_PUSH_ENV] == "1" then
    return M.EXIT_OK
  end
  -- a push of `testing ci land`: only with its mark, and only the push the mark names (main only after green); the
  -- variable alone is no way around the hook (`testing.ci.land_mark`)
  local land = env[M.LAND_PUSH_ENV]
  if land and land ~= "" then
    local lm = require("testing.ci.land_mark")
    local mark = (read_mark or lm.read)(root, land)
    local main_ref = "refs/heads/" .. M.LAND_BRANCH
    if mark and lm.covers(mark, refs) and (mark.ref ~= main_ref or mark.main == true) then
      return M.EXIT_OK
    end
    local why = mark and lm.why_not_covered(mark, refs)
      or read_mark and ("no mark for the value %q"):format(land)
      or lm.why_not(root, land, refs)
    return M.EXIT_REFUSED,
      table.concat({
        ("pre-push: %s is set, but this push is not the one testing ci land announced: refused."):format(
          M.LAND_PUSH_ENV
        ),
        "  why: " .. why,
        "  land it again (a new land writes a new mark for its push); without the variable the hook checks the push as usual",
      }, "\n")
  end
  for line in (refs or ""):gmatch("[^\r\n]+") do
    local _, sha, remote_ref = line:match("^(%S+)%s+(%x+)%s+(%S+)")
    if remote_ref == "refs/heads/" .. M.LAND_BRANCH and sha and sha:find("[^0]") then
      local workflow = show(root, sha)
      if workflow and workflow:find('"ci/**"', 1, true) then
        return M.EXIT_REFUSED,
          table.concat({
            ("pre-push: %s lands through the hosted CI (ci.workflow.land): a direct push of %s is refused."):format(
              vim.fs.basename(root),
              M.LAND_BRANCH
            ),
            ("  land it: testing ci land %s --root=%s"):format(sha:sub(1, 12), root),
            ("  on purpose (an emergency): %s=1 git push ..."):format(M.DIRECT_PUSH_ENV),
          }, "\n")
      end
    end
  end
  return M.EXIT_OK
end

---The workflow file of the generated CI at a commit, through git.
---@param root string
---@param sha string
---@return string|nil
local function show_workflow(root, sha)
  local res = require("testing.start")(
    { "git", "-C", root, "show", sha .. ":.github/workflows/ci.yml" },
    { text = true }
  ):wait()
  return res.code == 0 and res.stdout or nil
end

M.USAGE = table.concat({
  "usage: testing ci hook install [--run=<profile>] [--verify=<profile>] [--auto-trust] [--no-snapshot] [--root=<dir>]",
  "       testing ci hook install --all --repos-root=<dir> [--run=<profile>] [--verify=<profile>] [--auto-trust]",
  "       testing ci hook remove [--root=<dir>]",
  "       testing ci hook status [--root=<dir>]   is the installed hook what this version writes? (changes nothing)",
  "       testing ci hook status --all --repos-root=<dir>",
  "       testing ci hook guard [--root=<dir>]   (the hook's own first step: the pushed refs on stdin; refuses a",
  "                           direct push of main in a land repository, TESTING_DIRECT_PUSH=1 lets it through)",
  "       testing ci hook main-red [--root=<dir>]   (the step of the hook of testing init --hooks: the pushed refs",
  '                           on stdin; names a red CI run of origin/main, refuses only with ci_remote.main_red = "refuse")',
  "  --run=<profile>     the profile the hook runs when the state is not proven (default: fast)",
  "  --verify=<profile>  the profile whose proof is asked first (default: ci.default)",
  "  --auto-trust        after a green hook release the pushed commits for the runner guard when all of them",
  "                      were made here (no merge, none from a remote): testing ci trust --pushed",
  "  --no-snapshot       run the profile in the working tree (testing ci --reuse) instead of on a snapshot of each",
  "                      pushed commit (testing ci --snapshot --rev, the default; --snapshot says it explicitly)",
  "  --root=<dir>        the repository (default: the current directory)",
  "  --all               install, status: every repository below --repos-root=<dir> (repeatable) with a ci section",
  "  `git push --no-verify` skips the hook. A pre-push hook that is not ours is never touched.",
}, "\n")

---The checkout this module was loaded from (its `scripts/testing.lua` is the driver the hook falls back to).
---@return string
local function plugin_root()
  local src = debug.getinfo(1, "S").source:gsub("^@", "")
  return testing_paths.norm(vim.fn.fnamemodify(src, ":p:h:h:h:h"))
end

---A word for a shell script: only the characters a profile name or a path may have, so no quoting is needed.
---@param s string
---@return boolean
local function safe_word(s)
  return s:match("^[%w%._%-/:]+$") ~= nil and s:find("..", 1, true) == nil
end

---The part of the hook that chooses the runner. What the repository brings (`$root`, its `.deps`) and what lies beside it
---is code nobody vouched for until the root is trusted, so the runner the install ran from is asked first
---(`testing trust check`, the decision of every other command) and does the work when the answer is no. A
---`$TESTING_NVIM_DIR` with an absolute path is the word of the user and is not asked about; a relative one would name a
---folder of the repository. Nothing is asked where no other runner is there, or where it is the installed one.
---@param driver_dir string
---@return string[]
local function driver_lines(driver_dir)
  return {
    ('installed="%s"'):format(driver_dir),
    'runner_in() { [ -n "$1" ] && [ -f "$1/scripts/testing.lua" ] && [ -d "$1/lua/testing" ]; }',
    'root_is_trusted() { nvim -n -i NONE --headless -u NONE -l "$installed/scripts/testing.lua" trust check </dev/null >/dev/null 2>&1; }',
    'driver=""',
    'named=""',
    'case "${TESTING_NVIM_DIR:-}" in',
    '  /* | [A-Za-z]:[!A-Za-z0-9._]*) if runner_in "$TESTING_NVIM_DIR"; then driver="$TESTING_NVIM_DIR"; fi ;;',
    '  *) named="${TESTING_NVIM_DIR:-}" ;;',
    "esac",
    'if [ -z "$driver" ]; then',
    '  if ! runner_in "$installed"; then',
    '    echo "pre-push: testing.nvim was not found where this hook was installed from ($installed): not checking" >&2',
    '    echo "pre-push: run testing ci hook install again, or set TESTING_NVIM_DIR (git push --no-verify skips the hook)" >&2',
    "    exit 1",
    "  fi",
    '  driver="$installed"',
    -- "$root" first: a checkout of testing.nvim (a worktree of it too) runs its own driver, not the (older) one of the
    -- checkout the install ran from; the lua/testing test keeps out other repositories
    '  for dir in "$named" "$root" "$root/.deps/testing.nvim" "$root/../testing.nvim"; do',
    '    runner_in "$dir" || continue',
    '    if ! [ "$dir" -ef "$installed" ] && root_is_trusted; then driver="$dir"; fi',
    "    break",
    "  done",
    "fi",
  }
end

---Text of the hook. No backslashes: it runs in Git Bash and in Linux sh alike.
---@param o { run: string, verify?: string, driver_dir: string, auto_trust?: boolean, snapshot?: boolean }
---@return string
function M.text(o)
  local verify = o.verify and (" --profile=" .. o.verify) or ""
  -- git gives the hook what it pushes on stdin; read once, before a step can take it. A release never blocks a push.
  -- the guard first: a direct push of main in a land repository is refused before any step runs
  local read_refs = {
    'refs="$(cat)"',
    -- A function, not a `case` inside `$(...)`: the bash 3.2 of macOS (its /bin/sh too) takes the `)` of a pattern for
    -- the end of the substitution and refuses the whole hook.
    'pushed_commits() { echo "$refs" | while read -r local_ref local_sha remote_ref remote_sha; do case "$remote_ref" in refs/heads/*) case "$local_sha" in *[!0]*) echo "$local_sha" ;; esac ;; esac; done; }',
    'echo "$refs" | testing_ci hook guard || exit 1',
    -- the workstation runs no check (`testing.machine`), only the guard above: the hosted CI checks what it pushes
    'case "$(printf %s "${NVIM_MACHINE_ROLE:-}" | tr -d "[:space:]" | tr "[:upper:]" "[:lower:]")" in',
    '  workstation) echo "pre-push: on the workstation only the land guard runs; the hosted CI checks the push" >&2; exit 0 ;;',
    "esac",
  }
  if o.auto_trust then
    read_refs[#read_refs + 1] =
      "trust_pushed() { printf '%s\\n' \"$refs\" | testing_ci trust --pushed >&2 || true; }"
  end
  -- the exit code says what kind of "no": only 1 is a red verdict; 2 is a run that could not start (a configuration
  -- or trust problem) and 3 one that ended without a verdict (infrastructure, a timeout of the run, a kill). All of
  -- them were "is red" once, also when the run itself had said something else.
  read_refs[#read_refs + 1] = table.concat({
    "blocked() {",
    ' case "$1" in',
    '  1) w="is red (the failing step and its reason are above, on stderr)" ;;',
    '  2) w="could not run (exit 2: a usage, configuration or trust problem, named above)" ;;',
    '  *) w="ended without a verdict (exit $1: infrastructure, a timeout or a kill, named above)" ;;',
    " esac",
    ' echo "pre-push: testing ci $w, push blocked (git push --no-verify skips it)" >&2; exit 1;',
    "}",
  }, "\n")
  local blocked = "blocked $?;"
  local run_lines
  if o.snapshot then
    -- Every commit the push names on a branch, on a snapshot of its own: the working tree (another session's edits)
    -- has no say, and neither has HEAD when the push names something else. A tag or a deletion checks nothing.
    run_lines = {
      'head="$(git rev-parse HEAD)"',
      'seen=""',
      "for sha in $(pushed_commits); do",
      '  case " $seen " in *" $sha "*) continue ;; esac',
      '  seen="$seen $sha"',
      ('  if [ "$sha" = "$head" ] && testing_ci verify%s; then continue; fi'):format(verify),
      '  echo "pre-push: not proven, running testing ci --profile='
        .. o.run
        .. ' --snapshot --rev=$sha"',
      ('  testing_ci --profile=%s --snapshot --rev="$sha" || { %s }'):format(o.run, blocked),
      "done",
    }
  else
    run_lines = {
      M.NO_SNAPSHOT_MARK,
      -- a push that names no commit on a branch (a deletion, a tag) checks nothing, as in the snapshot hook; no refs
      -- at all (a hand run of the hook) still checks the tree
      'if [ -n "$refs" ] && [ -z "$(pushed_commits)" ]; then exit 0; fi',
      ("testing_ci verify%s && %s"):format(
        verify,
        o.auto_trust and "{ trust_pushed; exit 0; }" or "exit 0"
      ),
      'echo "pre-push: not proven, running testing ci --profile=' .. o.run .. '"',
      ("testing_ci --profile=%s --reuse || { %s }"):format(o.run, blocked),
    }
  end
  local lines = {
    "#!/bin/sh",
    M.MARK .. " (git push --no-verify skips it)",
    'root="$(git rev-parse --show-toplevel)" || exit 1',
    'cd "$root" || exit 1',
    "# git hands a hook the variables of the operation in progress; a spec that runs git must not inherit them",
    "unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_PREFIX GIT_COMMON_DIR GIT_OBJECT_DIRECTORY",
    "unset GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE",
    "unset GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE",
    "@DRIVER@",
    -- a push waits for the hook: its runs keep the normal priority (`testing.priority`). Lowered to BelowNormal, the
    -- gate of the tasks-vault got no CPU while busy processes filled every core (150.9 s for a gate of 9.6 s, as long
    -- as the load lasted) and ran into the 600 s limit of its step (2026-11-29)
    "# a push waits for the hook: its runs keep the normal CPU priority",
    -- everything the run prints goes to stderr: a caller that shows only the error stream of `git push` (`tasks push`)
    -- lost the failing step and its reason, and the line below said "above" over nothing
    'testing_ci() { TESTING_PRIORITY=normal nvim -n -i NONE --headless -u NONE -l "$driver/scripts/testing.lua" ci "$@" >&2; }',
    "@READ_REFS@",
    "@RUN@",
    "@TRUST_LAST@",
    "",
  }
  local out = {}
  for _, line in ipairs(lines) do
    if line == "@DRIVER@" then
      vim.list_extend(out, driver_lines(o.driver_dir))
    elseif line == "@READ_REFS@" then
      vim.list_extend(out, read_refs)
    elseif line == "@RUN@" then
      vim.list_extend(out, run_lines)
    elseif line == "@TRUST_LAST@" then
      out[#out + 1] = o.auto_trust and "trust_pushed" or nil
    else
      out[#out + 1] = line
    end
  end
  return table.concat(out, "\n")
end

---How long one git call of `ci hook` may take, in milliseconds.
M.GIT_WAIT_MS = 10000
---The environment added to the git call whose words are read (`M.hooks_dir`): messages in English.
M.GIT_ENV = { LC_ALL = "C", LANGUAGE = "C" }

---Hook folder of a checkout, as git sees it (a worktree's `.git` is a file, `core.hooksPath` may move it).
---A git that does not answer (killed at `M.GIT_WAIT_MS`, or an end without a word) is no answer about the folder: a
---machine under full load once had `ci hook` call a checkout `not a git checkout` (2026-12-08, 2026-12-13). Only a
---git that says so is one.
---@param dir string
---@param system? fun(cmd: string[], opts: table): table `vim.system` (a fake in the specs)
---@return string|nil hooks
---@return "not_checkout"|"no_answer"|nil why
---@return string|nil detail What git said or did, for the message.
function M.hooks_dir(dir, system)
  -- git in English whatever the machine's language: `not a git repository` is read below (a German git says
  -- `kein Git-Repository`, and that would be taken for no answer)
  local ok, obj = pcall(
    system or require("testing.start"),
    { "git", "-C", dir, "rev-parse", "--git-path", "hooks" },
    { text = true, env = M.GIT_ENV }
  )
  local res = ok and obj and obj:wait(M.GIT_WAIT_MS) or nil
  local out = res and vim.trim(res.stdout or "") or ""
  if not res then
    return nil, "no_answer", ok and "no result" or tostring(obj)
  end
  local said = vim.trim(res.stderr or "")
  if res.code ~= 0 and said:lower():find("not a git repository", 1, true) then
    return nil, "not_checkout", said
  end
  if res.code ~= 0 or out == "" then
    -- killed at the limit (124, a signal), or an end without a word: git did not answer
    return nil,
      "no_answer",
      ("exit %s%s%s"):format(
        tostring(res.code),
        (res.signal or 0) ~= 0 and (", signal " .. res.signal) or "",
        said ~= "" and (": " .. said) or ""
      )
  end
  if out:match("^%a:[/\\]") or out:sub(1, 1) == "/" then
    return out
  end
  return dir .. "/" .. out
end

---@param path string
---@return string|nil
local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  return text
end

---One line of git's answer as a path, a relative one below the checkout; nil when git has none.
---@param dir string
---@param args string[]
---@return string|nil
local function git_path(dir, args)
  local ok, obj =
    pcall(require("testing.start"), vim.list_extend({ "git", "-C", dir }, args), { text = true })
  local res = ok and obj and obj:wait(10000) or nil
  local out = res and res.code == 0 and vim.trim(res.stdout or "") or ""
  if out == "" then
    return nil
  end
  if out:match("^%a:[/\\]") or out:sub(1, 1) == "/" then
    return out
  end
  return dir .. "/" .. out
end

---Does a `pre-push` run the one of the global `core.hooksPath`? A repository with a `core.hooksPath` of its own
---(Husky: `.husky`) shadows the global hooks, and its hook hands over by asking git for them:
---`guard="$(git config --global core.hooksPath)"` and later `exec "$guard/pre-push" "$@"`.
---
---Strict on purpose, the text is somebody else's. Only `exec` counts: without it the exit code of the chain is lost
---to whatever follows, and a refusal of ours blocks nothing. Before it only lines that cannot take the refs from
---stdin are allowed (comments, that assignment, `echo`, an `if [ ... ]; then`): an emptied stdin lets every push
---through. The query git is asked with is built here; nothing but `--path` (what `~` means) is taken from the file,
---or reading a hook could run `git config --unset`.
---@param text string
---@return string[]|nil query The `git config` arguments to ask for the global hooks folder.
local function global_handover(text)
  local var, query
  for raw in text:gmatch("[^\r\n]+") do
    local line = vim.trim(raw)
    local name, flags = line:match('^([%a_][%w_]*)="?%$%(git config ([%w%- ]-)core%.hooksPath%)"?$')
    if name then
      local seen = {}
      for _, flag in ipairs(vim.split(flags, " ", { trimempty = true })) do
        if flag ~= "--global" and flag ~= "--path" and flag ~= "--get" then
          return nil
        end
        seen[flag] = true
      end
      if not seen["--global"] then
        return nil
      end
      var = name
      query = { "config", "--global", "core.hooksPath" }
      if seen["--path"] then
        table.insert(query, 3, "--path")
      end
    elseif line:sub(1, 5) == "exec " then
      for _, path in ipairs(var and { "$" .. var, "${" .. var .. "}" } or {}) do
        local call = 'exec "' .. path .. '/pre-push"'
        if line == call or line == call .. ' "$@"' then
          return query
        end
      end
      return nil
    elseif
      not (
        line == ""
        or line == "fi"
        or line:sub(1, 1) == "#"
        or (line:match("^echo [^|;<`]*$") and not line:find("$(", 1, true))
        or (line:match("^if %[ [^|<`]*%]; then$") and not line:find("$(", 1, true))
      )
    then
      return nil
    end
  end
  return nil
end

---Does a `pre-push` run the one of the repository's own folder next?
---@param text string|nil
---@return boolean
local function runs_repository_hook(text)
  return text ~= nil and text:find("--git-common-dir)/hooks/pre-push", 1, true) ~= nil
end

---A global `core.hooksPath` (a guard against force pushes, say) puts its own `pre-push` where git looks for hooks and
---hands over to the one of the repository, `<git-common-dir>/hooks/pre-push`. Writing ours over that hook is out of
---the question; writing it to the repository's own folder is exactly what the global hook runs next. The same holds
---one step further away: a hook of the repository's `core.hooksPath` that hands over to such a global hook.
---@param dir string The checkout.
---@param hooks string The folder git looks in (`M.hooks_dir`).
---@return string hooks The folder to write to.
---@return string|nil existing The text of the `pre-push` there.
---@return string|nil chain How the hook written there is reached, when it is not where git looks.
function M.resolve(dir, hooks)
  local existing = read(hooks .. "/pre-push")
  if existing and not (M.marked(existing, M.MARK) or M.marked(existing, M.LEGACY_MARK)) then
    local chain
    if runs_repository_hook(existing) then
      chain = "a global hook chains to it"
    else
      local query = global_handover(existing)
      local global = query and git_path(dir, query)
      if global and runs_repository_hook(read(global .. "/pre-push")) then
        chain = ("%s/pre-push hands over to the global hook, which chains to it"):format(hooks)
      end
    end
    local common = chain and git_path(dir, { "rev-parse", "--git-common-dir" })
    if common then
      local own = testing_paths.norm(common) .. "/hooks"
      if own ~= testing_paths.norm(hooks) then
        return own, read(own .. "/pre-push"), chain
      end
    end
  end
  return hooks, existing, nil
end

---Does a hook carry the mark as its second line (right after the shebang)? A foreign hook that merely mentions it does not.
---@param text string|nil
---@param mark string
---@return boolean
function M.marked(text, mark)
  if not text then
    return false
  end
  local second = text:match("^[^\n]*\n([^\n]*)")
  return second ~= nil and second:sub(1, #mark) == mark
end

---@class Testing.Ci.Hook.Args
---@field action "install"|"remove"|"status"|nil
---@field run string
---@field verify? string
---@field auto_trust boolean
---@field snapshot boolean
---@field root string
---@field all boolean
---@field repos_roots string[]
---@field help boolean

---@param argv string[] The arguments after `hook`.
---@return Testing.Ci.Hook.Args|nil args
---@return string|nil problem
function M.parse(argv)
  ---@type Testing.Ci.Hook.Args
  local args = {
    run = M.DEFAULT_RUN,
    root = ".",
    help = false,
    auto_trust = false,
    snapshot = true,
    all = false,
    repos_roots = {},
  }
  -- the options of `install` that were given: `remove` does not know them
  local install_only
  for i, a in ipairs(argv) do
    local key, value = a:match("^%-%-([%w%-]+)=(.*)$")
    if a == "-h" or a == "--help" then
      args.help = true
    elseif
      i == 1
      and (a == "install" or a == "remove" or a == "status" or a == "guard" or a == "main-red")
    then
      args.action = a
    elseif a == "--auto-trust" then
      install_only = install_only or a
      args.auto_trust = true
    elseif a == "--snapshot" then
      install_only = install_only or a
      args.snapshot = true
    elseif a == "--no-snapshot" then
      install_only = install_only or a
      args.snapshot = false
    elseif a == "--all" then
      args.all = true
    elseif key == "repos-root" then
      if value == "" then
        return nil, "--repos-root needs a value"
      end
      table.insert(args.repos_roots, value)
    elseif key == "run" or key == "verify" or key == "root" then
      if value == "" then
        return nil, ("--%s needs a value"):format(key)
      end
      if key ~= "root" and not safe_word(value) then
        return nil, ("--%s: '%s' is not a profile name"):format(key, value)
      end
      if key ~= "root" then
        install_only = install_only or a
      end
      args[key] = value
    else
      return nil, ("unknown argument %s"):format(a)
    end
  end
  if not args.action and not args.help then
    return nil, "say install, remove, status, guard or main-red"
  end
  if args.action == "remove" and install_only and not args.help then
    return nil,
      ("remove does not know %s (it takes --root=<dir> only); nothing done"):format(install_only)
  end
  if args.all and args.action and args.action ~= "install" and args.action ~= "status" then
    return nil, "--all goes with install or status"
  end
  if args.all and #args.repos_roots == 0 then
    return nil, "--all needs --repos-root=<dir>"
  end
  if #args.repos_roots > 0 and not args.all then
    return nil, "--repos-root goes with --all"
  end
  return args
end

---Write the hook of one checkout. `existing` is the text of a hook already there.
---@param root string
---@param hooks string The hooks folder of the checkout.
---@param args Testing.Ci.Hook.Args
---@param existing string|nil
---@return integer code
---@return string message
---@return string|nil state `installed`, `unchanged` or `replaced` (when the code is 0).
function M.install(root, hooks, args, existing)
  local path = hooks .. "/pre-push"
  local ours = M.marked(existing, M.MARK)
  local legacy = M.marked(existing, M.LEGACY_MARK)
  if existing and not (ours or legacy) then
    return M.EXIT_REFUSED, "testing ci hook: a pre-push hook that is not ours exists, left alone"
  end
  -- the profiles must exist, or the first push would fail with a usage error
  local pipeline, problems = require("testing.ci.schema").load(root)
  if not pipeline then
    return M.EXIT_USAGE, "testing ci hook: " .. table.concat(problems or {}, "; ")
  end
  for _, name in ipairs({ args.run, args.verify or pipeline.default }) do
    if not pipeline.profiles[name] then
      return M.EXIT_USAGE, ("testing ci hook: unknown profile %s"):format(name)
    end
  end
  local driver_dir = M._plugin_root()
  if not safe_word(driver_dir) then
    return M.EXIT_USAGE,
      ("testing ci hook: the path %s has characters a hook script cannot take"):format(driver_dir)
  end
  local text = M.text({
    run = args.run,
    verify = args.verify,
    driver_dir = driver_dir,
    auto_trust = args.auto_trust,
    snapshot = args.snapshot,
  })
  if ours and existing == text then
    return M.EXIT_OK,
      "testing ci hook: pre-push hook already installed (git push --no-verify skips it)",
      "unchanged"
  end
  local atomic = require("lib.nvim.fs.write.atomic")
  local ok, err = atomic(path, text, { mkdirp = true })
  if not ok then
    return M.EXIT_INFRA, ("testing ci hook: cannot write %s: %s"):format(path, tostring(err))
  end
  local chmod_ok, chmod_err = vim.uv.fs_chmod(path, tonumber("755", 8))
  if not chmod_ok then
    return M.EXIT_INFRA,
      ("testing ci hook: cannot make %s executable: %s"):format(path, tostring(chmod_err))
  end
  -- the driver baked in is the one the hook asks first: a linked worktree there goes away with its session, and then
  -- every push blocks with "testing.nvim was not found"
  local warn = M.linked_worktree(driver_dir)
      and (
        "; warning: it starts the driver of %s, a linked worktree: once that is removed, every push is blocked; "
        .. "install from the main checkout"
      ):format(driver_dir)
    or ""
  return M.EXIT_OK,
    ("testing ci hook: pre-push hook installed%s (git push --no-verify skips it)%s"):format(
      legacy and ", replacing the one of :MyPlugins ci" or "",
      warn
    ),
    legacy and "replaced" or "installed"
end

---Is the directory in a linked worktree (`git worktree add`): its git directory is not the common one?
---@param dir string
---@return boolean
function M.linked_worktree(dir)
  local own = git_path(dir, { "rev-parse", "--git-dir" })
  local common = git_path(dir, { "rev-parse", "--git-common-dir" })
  if not own or not common then
    return false
  end
  local function norm(p)
    return testing_paths.root(p):gsub("/$", ""):lower()
  end
  return norm(own) ~= norm(common)
end

---The options a hook of ours was installed with, read from its text: what `M.text` writes, in this and in earlier versions.
---@param text string
---`no_snapshot`: the working tree was asked for (`--no-snapshot`, `M.NO_SNAPSHOT_MARK`).
---@return { run: string, verify?: string, auto_trust: boolean, snapshot: boolean, no_snapshot: boolean, driver_dir?: string }
function M.options_of(text)
  return {
    -- the checkout the install ran from (the last place an older hook looks): another one is no older hook
    driver_dir = text:match('\ninstalled="([^"]+)"\n')
      or text:match('"%$root/%.%./testing%.nvim" "([^"]+)"; do'),
    run = text:match("testing_ci %-%-profile=([%w%._%-/:]+) %-%-reuse") or text:match(
      'testing_ci %-%-profile=([%w%._%-/:]+) %-%-snapshot %-%-rev="'
    ) or M.DEFAULT_RUN,
    verify = text:match("testing_ci verify %-%-profile=([%w%._%-/:]+)"),
    auto_trust = text:find("trust_pushed()", 1, true) ~= nil,
    snapshot = text:find("--snapshot --rev=", 1, true) ~= nil,
    no_snapshot = text:find(M.NO_SNAPSHOT_MARK, 1, true) ~= nil,
  }
end

---The options the hook should have: its own, but on a snapshot unless the working tree was asked for.
---@param o table What `M.options_of` read.
---@return { run: string, verify?: string, auto_trust: boolean, snapshot: boolean, driver_dir?: string }
local function wanted(o)
  local w = vim.deepcopy(o)
  w.snapshot = o.snapshot or not o.no_snapshot
  w.no_snapshot = nil
  return w
end

---The line that writes this hook again with the options it has.
---@param o { run: string, verify?: string, auto_trust: boolean, snapshot: boolean }
---@param root string
---@return string
local function renew_line(o, root)
  local words = { "testing ci hook install", "--run=" .. o.run }
  if o.verify then
    words[#words + 1] = "--verify=" .. o.verify
  end
  if o.auto_trust then
    words[#words + 1] = "--auto-trust"
  end
  if not o.snapshot then
    words[#words + 1] = "--no-snapshot"
  end
  words[#words + 1] = "--root=" .. root
  return table.concat(words, " ")
end

---What the hook of a checkout is, against what this version would write.
---@param root string
---@param existing string|nil
---@return "none"|"foreign"|"current"|"outdated"|"legacy" state
---@return string|nil renew The line that renews it, when it is out of date.
function M.state_of(root, existing)
  if not existing then
    return "none"
  end
  if M.marked(existing, M.LEGACY_MARK) then
    return "legacy", renew_line(wanted(M.options_of(existing)), root)
  end
  if not M.marked(existing, M.MARK) then
    return "foreign"
  end
  -- a hook in the working tree that was not asked for (an install before the snapshot was the default) is out of
  -- date: renewing it puts it on a snapshot
  local o = wanted(M.options_of(existing))
  local now = M.text({
    run = o.run,
    verify = o.verify,
    driver_dir = o.driver_dir or plugin_root(),
    auto_trust = o.auto_trust,
    snapshot = o.snapshot,
  })
  if existing == now then
    return "current"
  end
  return "outdated", renew_line(o, root)
end

local STATE_WORDS = {
  none = "no pre-push hook",
  foreign = "a pre-push hook that is not ours, left alone",
  current = "up to date",
  outdated = "out of date",
  legacy = "the hook of :MyPlugins ci, out of date",
}

---What `M.hooks_dir` found instead of a hooks folder, in words.
---@param why string|nil
---@param detail string|nil
---@return string
function M.no_hooks_words(why, detail)
  if why == "not_checkout" then
    return "not a git checkout"
  end
  return ("git did not answer within %d s (a busy machine?%s); nothing changed, try again"):format(
    M.GIT_WAIT_MS / 1000,
    detail and (" " .. detail) or ""
  )
end

---`status --all`: every repository below the roots that has a `ci` section, one line each.
---@param dirs string[]
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer
local function status_all(dirs, sv)
  local stale, worst = 0, M.EXIT_OK
  for _, dir in ipairs(dirs) do
    local name = vim.fs.basename(dir)
    local hooks, why, detail = M.hooks_dir(dir)
    if not hooks then
      sv.out(("%-28s %s"):format(name, M.no_hooks_words(why, detail)))
      if why ~= "not_checkout" then
        worst = M.EXIT_INFRA
      end
    else
      local _, existing = M.resolve(dir, hooks)
      local state, renew = M.state_of(dir, existing)
      sv.out(("%-28s %s%s"):format(name, STATE_WORDS[state], renew and (": " .. renew) or ""))
      if renew then
        stale, worst = stale + 1, math.max(worst, M.EXIT_REFUSED)
      end
    end
  end
  sv.out(
    ("testing ci hook: %d repositor%s, %d out of date"):format(
      #dirs,
      #dirs == 1 and "y" or "ies",
      stale
    )
  )
  return worst
end

---`install --all`: every repository below the roots that has a `ci` section, one line each.
---@param args Testing.Ci.Hook.Args
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer
local function install_all(args, sv)
  local repos = require("testing.ci.repos")
  local dirs = {}
  for _, r in ipairs(args.repos_roots) do
    local root = testing_paths.root(r):gsub("/$", "")
    if vim.fn.isdirectory(root) ~= 1 then
      sv.err(("testing ci hook: --repos-root %s is not a directory"):format(root))
      return M.EXIT_USAGE
    end
    vim.list_extend(dirs, repos.scan(root))
  end
  if #dirs == 0 then
    sv.err("testing ci hook: no repository with a ci section below the roots")
    return M.EXIT_USAGE
  end
  if args.action == "status" then
    return status_all(dirs, sv)
  end
  local skipped, worst = 0, M.EXIT_OK
  for _, dir in ipairs(dirs) do
    local name = vim.fs.basename(dir)
    local hooks, why, detail = M.hooks_dir(dir)
    if not hooks then
      skipped = skipped + 1
      worst = math.max(worst, why == "not_checkout" and M.EXIT_REFUSED or M.EXIT_INFRA)
      sv.out(("%-28s skipped: %s"):format(name, M.no_hooks_words(why, detail)))
    else
      local own, existing, chained = M.resolve(dir, hooks)
      local code, msg, state = M.install(dir, own, args, existing)
      if code == M.EXIT_OK then
        sv.out(
          ("%-28s %s%s"):format(
            name,
            state,
            chained and (" (in the repository's own hooks: %s)"):format(chained) or ""
          )
        )
      else
        skipped = skipped + 1
        worst = math.max(worst, code == M.EXIT_INFRA and code or M.EXIT_REFUSED)
        sv.out(("%-28s skipped: %s"):format(name, (msg:gsub("^testing ci hook: ", ""))))
      end
    end
  end
  sv.out(
    ("testing ci hook: %d repositor%s, %d skipped"):format(
      #dirs,
      #dirs == 1 and "y" or "ies",
      skipped
    )
  )
  return worst
end

---@param argv string[] The arguments after `hook`.
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer exit_code
function M.main(argv, sv)
  local args, problem = M.parse(argv)
  if not args then
    sv.err("testing ci hook: " .. tostring(problem))
    sv.err(M.USAGE)
    return M.EXIT_USAGE
  end
  if args.help then
    sv.out(M.USAGE)
    return M.EXIT_OK
  end
  if args.all then
    return install_all(args, sv)
  end
  local root = testing_paths.root(args.root):gsub("/$", "")
  if args.action == "main-red" then
    -- the hook of `testing init --hooks` (`scripts/hooks/pre-push`) has checks of its own and no land guard: only the
    -- line about a red origin/main, as in the guard step below (`printf '%s\n' "$refs" | testing ci hook main-red`)
    -- the hook refuses on exit 1 only: an error here (a bug, an answer of GitHub nobody expected) must not end with the
    -- exit 1 of `nvim -l` and refuse the push, it is no "refuse" of .testing.lua
    local fine, red = pcall(function()
      return require("testing.ci.main_red").check(root, M.read_refs(), {
        TESTING_LAND_PUSH = vim.uv.os_getenv("TESTING_LAND_PUSH"),
      })
    end)
    if not fine or type(red) ~= "table" then
      sv.err(
        ("pre-push: CI of origin/main not asked (internal error: %s); the push goes on"):format(
          tostring(red):gsub("%s+", " "):sub(1, 200)
        )
      )
      return M.EXIT_INFRA
    end
    if red.line then
      sv.err(red.line)
    end
    return red.refuse and M.EXIT_REFUSED or M.EXIT_OK
  end
  if args.action == "guard" then
    -- what git hands the hook, passed on by it: `echo "$refs" | testing ci hook guard`
    -- the names as literals: a computed name hides from the cache key what a spec loading this module reads
    local refs = M.read_refs()
    local env = {
      TESTING_LAND_PUSH = vim.uv.os_getenv("TESTING_LAND_PUSH"),
      TESTING_DIRECT_PUSH = vim.uv.os_getenv("TESTING_DIRECT_PUSH"),
    }
    local code, msg = M.guard(root, refs, env, show_workflow)
    if msg then
      sv.err(msg)
    end
    if code ~= M.EXIT_OK then
      return code
    end
    -- is the hosted CI of origin/main red already? One line, the push goes on (`testing.ci.main_red`); a refusal only
    -- where the repository's .testing.lua asks for it
    local red = require("testing.ci.main_red").check(root, refs, env)
    if red.line then
      sv.err(red.line)
    end
    return red.refuse and M.EXIT_REFUSED or code
  end
  local hooks, no_hooks, detail
  if vim.fn.isdirectory(root) == 1 then
    hooks, no_hooks, detail = M.hooks_dir(root)
  else
    no_hooks = "not_checkout"
  end
  if not hooks then
    if no_hooks == "not_checkout" then
      sv.err(("testing ci hook: %s is not a git checkout"):format(root))
      return M.EXIT_USAGE
    end
    -- fail closed: no hook is written, removed or judged without the folder git names
    sv.err(("testing ci hook: %s: %s"):format(root, M.no_hooks_words(no_hooks, detail)))
    return M.EXIT_INFRA
  end
  local existing, chained
  hooks, existing, chained = M.resolve(root, hooks)
  local path = hooks .. "/pre-push"
  local ours = M.marked(existing, M.MARK)
  local legacy = M.marked(existing, M.LEGACY_MARK)

  if args.action == "status" then
    local state, renew = M.state_of(root, existing)
    sv.out("testing ci hook: " .. STATE_WORDS[state])
    if renew then
      sv.out("  renew it: " .. renew)
      return M.EXIT_REFUSED
    end
    return M.EXIT_OK
  end

  if args.action == "remove" then
    if not existing then
      sv.out("testing ci hook: no pre-push hook")
      return M.EXIT_OK
    elseif not (ours or legacy) then
      sv.err("testing ci hook: the pre-push hook is not ours, left alone")
      return M.EXIT_REFUSED
    end
    local removed, why = os.remove(path)
    if not removed then
      sv.err(("testing ci hook: cannot remove %s: %s"):format(path, tostring(why)))
      return M.EXIT_INFRA
    end
    sv.out("testing ci hook: pre-push hook removed")
    return M.EXIT_OK
  end

  local code, msg = M.install(root, hooks, args, existing)
  if code ~= M.EXIT_OK then
    sv.err(msg)
    return code
  end
  sv.out(msg .. (chained and (" (in the repository's own hooks: %s)"):format(chained) or ""))
  return M.EXIT_OK
end

M._plugin_root = plugin_root

---What git hands the hook on stdin (the guard step reads it); replaced by a spec.
---@return string
function M.read_refs()
  return io.read("*a") or ""
end

return M
