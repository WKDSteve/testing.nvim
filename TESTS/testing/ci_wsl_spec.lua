-- TESTS/testing/ci_wsl_spec.lua -- `testing ci commit --wsl` (testing.ci.wsl): the mirror in WSL is synced from the
-- Windows checkouts (the dependencies at their HEAD), the inner `ci commit` gets its own options BEFORE the given ones
-- (after a `--` they would be the suite's), the queue and the metrics stay on the Windows side, the document comes
-- back and is reported as without --wsl. WSL itself is a fake here.

---@diagnostic disable: need-check-nil, missing-fields, duplicate-set-field

return function(H)
  local ok = H.ok
  local function eq(a, b, msg)
    return ok(
      vim.deep_equal(a, b),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(b), vim.inspect(a))
    )
  end
  local function has(s, part, msg)
    return ok(
      type(s) == "string" and s:find(part, 1, true) ~= nil,
      ("%s: %s not in %s"):format(msg, part, vim.inspect(s))
    )
  end
  local wsl = require("testing.ci.wsl")
  local commit = require("testing.ci.commit")

  eq(wsl.wsl_path("E:/repos/x.nvim"), "/mnt/e/repos/x.nvim", "a Windows path as WSL sees it")

  -- scripts/wsl-tools.sh installs the tools at the versions of the workflow table: one source for both
  do
    local this = vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))
    local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(this)))
    local f = assert(io.open(repo .. "/scripts/wsl-tools.sh", "rb"))
    local text = f:read("*a")
    f:close()
    local tools = require("testing.ci.workflow").TOOLS
    eq(text:match('STYLUA_VERSION="([^"]+)"'), tools.stylua, "wsl-tools.sh: stylua as in TOOLS")
    eq(
      text:match('LUACHECK_VERSION="([^"]+)"'),
      tools.luacheck,
      "wsl-tools.sh: luacheck as in TOOLS"
    )
    -- pnpm for the Node repositories (wkd): without it WSL2 found only the Windows shim below /mnt/c
    ok(text:match('PNPM_VERSION="%d+%.%d+%.%d+"') ~= nil, "wsl-tools.sh: pnpm at a pinned version")
    ok(
      text:find('"$BIN/npm" install --global', 1, true) ~= nil
        and text:find('--prefix "$HOME/.local" "pnpm@$PNPM_VERSION"', 1, true) ~= nil,
      "wsl-tools.sh: pnpm by the Linux npm into ~/.local (its command in ~/.local/bin), no sudo"
    )
  end
  eq(wsl.wsl_path("C:\\Users\\a b\\t"), "/mnt/c/Users/a b/t", "backslashes and a blank")

  -- the script
  local script = wsl.script({
    repo = "x.nvim",
    root = "E:/repos/x.nvim",
    deps = { ["lib.nvim"] = "E:/repos/lib.nvim", ["testing.nvim"] = "E:/repos/testing.nvim" },
    argv = { "abc1234", "--quick", "--", "--cached" },
    json = "C:/T/out.json",
  })
  has(
    script,
    "head_of 'lib.nvim' '/mnt/e/repos/lib.nvim' 9>&- ||",
    "script: a dependency at its HEAD"
  )
  local hb = script:match("head_of%(%) {\n(.-)\n}")
  ok(
    hb and hb:find("rev-parse HEAD", 1, true) < hb:find('sync "$1"', 1, true),
    "script: HEAD is read before the fetch (another session may commit in between)"
  )
  has(script, '"+HEAD:refs/remotes/win/HEAD"', "script: a detached HEAD is fetched too")
  has(script, 'export PATH="$HOME/.local/bin:$PATH"', "script: tools in ~/.local/bin are found")
  has(
    script,
    'XDG_CONFIG_HOME="$M/.xdg-config" nvim ',
    "script: the run sees no nvim configuration of the distribution (its lua/lib shadowed lib.nvim)"
  )
  has(script, "head_of 'x.nvim' '/mnt/e/repos/x.nvim' 9>&- ||", "script: the repository itself")
  has(script, "core.autocrlf=false", "script: no CRLF in the mirror")

  -- a broken mirror (fzf-lua, "possible repository corruption") is cloned again, the check goes on: the shell
  -- functions of the script, run for real against a mirror whose objects are gone
  do
    local bash = vim.fn.has("win32") == 1 and "C:/Program Files/Git/bin/bash.exe"
      or vim.fn.exepath("bash")
    if bash == "" or vim.fn.executable(bash) ~= 1 then
      print("n/a  no bash to run the mirror functions")
    else
      local fns = script:match("(fetch_win%(%) {\n.-\n}\nsync%(%) {\n.-\n})")
      ok(fns ~= nil, "script: fetch_win and sync")
      local base = vim.fs.normalize(vim.fn.tempname()) .. "-mirror"
      local src, mirror = base .. "/src", base .. "/M"
      vim.fn.mkdir(src, "p")
      vim.fn.mkdir(mirror, "p")
      local function git(dir, ...)
        return vim
          .system({ "git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", ... }, { text = true })
          :wait()
      end
      git(src, "init", "-q")
      git(src, "commit", "-q", "--allow-empty", "-m", "one")
      local sh = base .. "/run.sh"
      local f = assert(io.open(sh, "wb"))
      f:write('M="$1"\n' .. (fns or "") .. '\nsync dep "$2" || { echo FAILED; exit 3; }\necho OK\n')
      f:close()
      local function run()
        return vim.system({ bash, sh, mirror, src }, { text = true }):wait(60000)
      end
      local first = run()
      has(first.stdout, "OK", "sync: a fresh mirror is cloned (" .. tostring(first.stderr) .. ")")
      git(src, "commit", "-q", "--allow-empty", "-m", "two")
      vim.fn.delete(mirror .. "/dep/.git/objects", "rf")
      local broken = run()
      has(
        broken.stdout,
        "OK",
        "sync: a mirror without its objects is cloned again, not 'cannot mirror'"
      )
      has(broken.stderr, "could not fetch: cloned again", "sync: ... and it says so")
      local head = vim.trim(git(src, "rev-parse", "HEAD").stdout or "")
      eq(
        vim.trim(git(mirror .. "/dep", "rev-parse", "refs/remotes/win/HEAD").stdout or ""),
        head,
        "sync: the new mirror has the source's newest commit"
      )
      vim.fn.delete(base, "rf")
    end
  end
  -- a commit the inner check names is fetched by its id: `--base=origin/main` resolved on Windows to a commit that is on
  -- no branch there (origin/main fetched, main not pulled) was an "unknown revision" in the mirror (hover.nvim)
  do
    local a, b = ("a"):rep(40), ("b"):rep(40)
    eq(
      wsl.commit_ids({
        a,
        "--base=" .. b,
        "--range=" .. a .. ".." .. b,
        "--quick",
        "--",
        ("c"):rep(40),
      }),
      { a, b },
      "commit_ids: revisions, --base and --range, each once, not after --"
    )
    eq(wsl.commit_ids({ ("a"):rep(41), "abc1234" }), {}, "commit_ids: only whole ids")
    local s = wsl.script({
      repo = "x.nvim",
      root = "E:/repos/x.nvim",
      deps = {},
      argv = { a, "--base=" .. b },
      json = "C:/o",
    })
    local have_at =
      s:find(("have 'x.nvim' '/mnt/e/repos/x.nvim' '%s' 9>&- || exit 3"):format(b), 1, true)
    local repo_at = s:find("head_of 'x.nvim'", 1, true)
    ok(
      have_at and repo_at and repo_at < have_at,
      "script: the base is fetched by its id, after the repository"
    )
    local wt_s = wsl.script({
      repo = "x.nvim",
      root = "E:/repos/x.nvim-wt",
      deps = {},
      argv = { "--base=" .. b },
      json = "C:/o",
      worktrees = { ["x.nvim"] = { src = "E:/repos/x.nvim/.git", head = a } },
    })
    has(
      wt_s,
      ("have 'x.nvim' '/mnt/e/repos/x.nvim/.git' '%s'"):format(b),
      "script: a worktree's base comes from the shared repository"
    )
    local bash = vim.fn.has("win32") == 1 and "C:/Program Files/Git/bin/bash.exe"
      or vim.fn.exepath("bash")
    if bash == "" or vim.fn.executable(bash) ~= 1 then
      print("n/a  no bash to run the mirror functions")
    else
      local fns = s:match("(fetch_win%(%) {\n.-\n}\nsync%(%) {\n.-\n})")
      local have_fn = s:match("(have%(%) {\n.-\n})")
      ok(fns ~= nil and have_fn ~= nil, "script: fetch_win, sync and have")
      local dir = vim.fs.normalize(vim.fn.tempname()) .. "-have"
      local src, mirror = dir .. "/src", dir .. "/M"
      vim.fn.mkdir(src, "p")
      vim.fn.mkdir(mirror, "p")
      local function g(...)
        local res = vim
          .system({
            "git",
            "-C",
            src,
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "-c",
            "commit.gpgsign=false",
            ...,
          }, {
            text = true,
          })
          :wait()
        return vim.trim(res.stdout or "")
      end
      g("init", "-q")
      g("commit", "-q", "--allow-empty", "-m", "one")
      -- a commit on a remote-tracking ref only, as `git fetch` leaves origin/main ahead of main
      local ahead = g("commit-tree", "-p", "HEAD", "-m", "ahead", g("rev-parse", "HEAD^{tree}"))
      g("update-ref", "refs/remotes/origin/main", ahead)
      local sh = dir .. "/run.sh"
      local f = assert(io.open(sh, "wb"))
      f:write(
        'M="$1"\n'
          .. (fns or "")
          .. "\n"
          .. (have_fn or "")
          .. '\nsync dep "$2" || { echo FAILED; exit 3; }\nhave dep "$2" "$3" || { echo MISSING; exit 3; }\necho OK\n'
      )
      f:close()
      local res = vim.system({ bash, sh, mirror, src, ahead }, { text = true }):wait(60000)
      has(
        res.stdout,
        "OK",
        "have: a commit only on origin/main is fetched (" .. tostring(res.stderr) .. ")"
      )
      local gone = ("0"):rep(39) .. "1"
      local miss = vim.system({ bash, sh, mirror, src, gone }, { text = true }):wait(60000)
      has(miss.stdout, "MISSING", "have: a commit the checkout lacks ends the run")
      has(miss.stderr, "git fetch there, or check with --no-wsl", "have: ... and says what to do")
      vim.fn.delete(dir, "rf")
    end
  end

  -- the mirrors of other repositories are brought to the HEAD of their checkouts before the run: the run reads them
  -- through REPOS_DIR, and wkd's build read plugin mirrors days old (red `dist-words` on texts long fixed, 2026-12-09)
  do
    local s = wsl.script({
      repo = "wkd",
      root = "E:/repos/wkd",
      deps = { ["lib.nvim"] = "E:/repos/lib.nvim" },
      argv = {},
      json = "C:/o",
    })
    local refresh_at = s:find("refresh_others 'lib.nvim wkd' 9>&-", 1, true)
    local repo_at = s:find("head_of 'wkd'", 1, true)
    local run_at = s:find("ci commit --root=", 1, true)
    ok(
      refresh_at and repo_at and run_at and repo_at < refresh_at and refresh_at < run_at,
      "script: the other mirrors are brought up after the repository, before the run"
    )
    -- a quick run lints and runs the specs the diff reaches: it reads no other mirror, and one rev-parse per mirror
    -- over the slow mount would cost it seconds (review of b814d4c)
    local quick_s = wsl.script({
      repo = "wkd",
      root = "E:/repos/wkd",
      deps = {},
      argv = { "--quick" },
      json = "C:/o",
    })
    ok(
      not quick_s:find("refresh_others '", 1, true),
      "script: a quick run does not bring the other mirrors up"
    )
    -- an end without a verdict names its phase
    has(s, wsl.PHASE_SYNC, "script: the phase of the mirror sync is said")
    has(s, wsl.PHASE_CHECK, "script: the phase of the check is said")
    eq(wsl.phase_of(""), "waiting for the lock", "phase: nothing said yet")
    eq(wsl.phase_of(wsl.PHASE_SYNC .. "\nmirror x brought"), "mirror sync", "phase: the sync")
    eq(
      wsl.phase_of(wsl.PHASE_SYNC .. "\n" .. wsl.PHASE_CHECK .. " (x)\n"),
      "check",
      "phase: the check"
    )
    local said = {}
    wsl.forward_waiting(
      "testing: wsl: mirror ui.nvim brought from aaaaaaa to bbbbbbb (x)\nother\n",
      {
        write = function(_, line)
          said[#said + 1] = line
        end,
      }
    )
    eq(
      said,
      { "testing: wsl: mirror ui.nvim brought from aaaaaaa to bbbbbbb (x)\n" },
      "forward_waiting: the mirror lines are shown while the run lasts"
    )
    local bash = vim.fn.has("win32") == 1 and "C:/Program Files/Git/bin/bash.exe"
      or vim.fn.exepath("bash")
    if bash == "" or vim.fn.executable(bash) ~= 1 then
      print("n/a  no bash to run the mirror functions")
    else
      local fns = s:match("(fetch_win%(%) {\n.-\n}\nsync%(%) {\n.-\n})")
      local head_at = s:match("(head_at%(%) {\n.-\n})")
      local refresh = s:match("(refresh_others%(%) {\n.-\n  done\n.-\n})")
      ok(fns and head_at and refresh, "script: fetch_win, sync, head_at and refresh_others")
      local dir = vim.fs.normalize(vim.fn.tempname()) .. "-others"
      local src, mirror = dir .. "/ui.nvim", dir .. "/M"
      vim.fn.mkdir(src, "p")
      vim.fn.mkdir(mirror, "p")
      local function g(cwd, ...)
        local res = vim
          .system({
            "git",
            "-C",
            cwd,
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "-c",
            "commit.gpgsign=false",
            ...,
          }, { text = true })
          :wait()
        return vim.trim(res.stdout or "")
      end
      g(src, "init", "-q")
      g(src, "commit", "-q", "--allow-empty", "-m", "one")
      local old = g(src, "rev-parse", "HEAD")
      -- the mirrors as an earlier check left them: ui.nvim (another repository), lib.nvim (mirrored by this run)
      g(mirror, "clone", "-q", src, mirror .. "/ui.nvim")
      g(mirror, "clone", "-q", src, mirror .. "/lib.nvim")
      g(mirror, "clone", "-q", src, mirror .. "/gone.nvim")
      g(mirror .. "/gone.nvim", "remote", "set-url", "origin", dir .. "/nowhere")
      -- a copy of another session's worktree: not brought up to date (a run did some hundred of them, 75 min)
      g(mirror, "clone", "-q", src, mirror .. "/ui.nvim-wt-other")
      g(src, "commit", "-q", "--allow-empty", "-m", "two")
      local new = g(src, "rev-parse", "HEAD")
      local sh = dir .. "/run.sh"
      local f = assert(io.open(sh, "wb"))
      f:write(
        ('M="$1"\n%s\n%s\n%s\nrefresh_others "lib.nvim wkd"\necho OK\n'):format(
          fns or "",
          head_at or "",
          refresh or ""
        )
      )
      f:close()
      local res = vim.system({ bash, sh, mirror }, { text = true }):wait(60000)
      has(res.stdout, "OK", "refresh_others: runs (" .. tostring(res.stderr) .. ")")
      eq(
        g(mirror .. "/ui.nvim", "rev-parse", "HEAD"),
        new,
        "refresh_others: a mirror behind its checkout is brought to the checkout's HEAD"
      )
      has(
        res.stderr,
        ("testing: wsl: mirror ui.nvim brought from %s to %s"):format(old:sub(1, 7), new:sub(1, 7)),
        "refresh_others: ... and it says so"
      )
      eq(
        g(mirror .. "/lib.nvim", "rev-parse", "HEAD"),
        old,
        "refresh_others: a mirror this run syncs itself is left to it"
      )
      eq(
        g(mirror .. "/ui.nvim-wt-other", "rev-parse", "HEAD"),
        old,
        "refresh_others: the copy of a worktree (*-wt-*) is not fetched"
      )
      has(
        res.stderr,
        "1 mirror(s) of worktree copies (*-wt-*) are not brought up to date",
        "refresh_others: ... and the count is said"
      )
      has(
        res.stderr,
        "testing: wsl: mirror(s) whose checkout cannot be read stay as they are: gone.nvim at "
          .. old:sub(1, 7),
        "refresh_others: a mirror whose checkout is gone is named with its state, in one line"
      )
      local again = vim.system({ bash, sh, mirror }, { text = true }):wait(60000)
      ok(
        not (again.stderr or ""):find("mirror ui.nvim", 1, true),
        "refresh_others: a mirror at its checkout's HEAD is not fetched again"
      )
      ok(
        not (again.stderr or ""):find("gone.nvim", 1, true),
        "refresh_others: ... and a mirror already named is not named again"
      )
      vim.fn.delete(dir, "rf")
    end
  end

  -- the pinned third-party checkouts of `ci.workflow.checkouts` are laid out at their pins and handed to the run as
  -- `$<NAME>_DIR`: WSL had none or old ones (filetree.nvim's neo-tree suites n/a, gitsuite.nvim's gitsigns of June)
  do
    local pin_a, pin_b = ("1"):rep(40), ("2"):rep(40)
    local dir = vim.fs.normalize(vim.fn.tempname()) .. "-pins"
    vim.fn.mkdir(dir, "p")
    local f = assert(io.open(dir .. "/.testing.lua", "wb"))
    f:write(([[return {
  ci = { workflow = { name = "x", checkouts = {
    { repo = "nvim-neo-tree/neo-tree.nvim", ref = "%s", why = "pinned" },
    { repo = "WKDSteve/open.nvim", ref = "ci-verified", why = "the owner's" },
    { repo = "lewis6991/gitsigns.nvim", ref = "%s" },
  } } },
}
]]):format(pin_a, pin_b:upper()))
    f:close()
    eq(wsl.pins(dir), {
      { repo = "nvim-neo-tree/neo-tree.nvim", ref = pin_a, name = "neo-tree.nvim" },
      { repo = "lewis6991/gitsigns.nvim", ref = pin_b, name = "gitsigns.nvim" },
    }, "pins: the 40-hex checkouts, not ci-verified")
    eq(wsl.pins(dir .. "/none"), {}, "pins: none without a .testing.lua")
    local saved = wsl.run_bash
    local got
    local function capture_bash(s)
      got = s
      return 3, "", "fake"
    end
    wsl.run_bash = capture_bash
    wsl.run(dir, {}, { ["lib.nvim"] = "E:/repos/lib.nvim" })
    wsl.run_bash = saved
    has(
      got,
      ("pin 'nvim-neo-tree/neo-tree.nvim' '%s' 9>&- && export NEO_TREE_NVIM_DIR=\"$M/.pins/nvim-neo-tree/neo-tree.nvim@%s\" ||"):format(
        pin_a,
        pin_a
      ),
      "run: a pin is laid out and handed to the run as $<NAME>_DIR"
    )
    has(got, "export GITSIGNS_NVIM_DIR=", "run: every pin")
    has(got, "could not be fetched; the check runs without it", "run: a failed pin is said")
    ok(not (got or ""):find("open.nvim", 1, true), "run: no checkout at ci-verified")
    local pin_at, run_at = got:find("pin 'nvim", 1, true), got:find("env TESTING_WSL_RUN=", 1, true)
    ok(pin_at and run_at and pin_at < run_at, "run: the pins before the run")
    vim.fn.delete(dir, "rf")

    -- the shell function for real: cloned once from the base, a worktree per pin, the next check from the cache
    local bash = vim.fn.has("win32") == 1 and "C:/Program Files/Git/bin/bash.exe"
      or vim.fn.exepath("bash")
    if bash == "" or vim.fn.executable(bash) ~= 1 then
      print("n/a  no bash to run the mirror functions")
    else
      local pin_fn = got:match("(pin%(%) {\n.-\n})")
      ok(pin_fn ~= nil, "script: pin")
      local base = vim.fs.normalize(vim.fn.tempname()) .. "-pinbase"
      local up, mirror = base .. "/gh/o/dep.nvim", base .. "/M"
      vim.fn.mkdir(up, "p")
      vim.fn.mkdir(mirror, "p")
      local function g(...)
        local res = vim
          .system({
            "git",
            "-C",
            up,
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "-c",
            "commit.gpgsign=false",
            ...,
          }, { text = true })
          :wait()
        return vim.trim(res.stdout or "")
      end
      g("init", "-q")
      g("commit", "-q", "--allow-empty", "-m", "one")
      local one = g("rev-parse", "HEAD")
      g("commit", "-q", "--allow-empty", "-m", "two")
      local two = g("rev-parse", "HEAD")
      local sh = base .. "/run.sh"
      local fh = assert(io.open(sh, "wb"))
      fh:write(
        'M="$1"\n'
          .. (pin_fn or "")
          .. '\npin o/dep.nvim "$2" && git -C "$M/.pins/o/dep.nvim@$2" rev-parse HEAD\n'
      )
      fh:close()
      local function run(sha)
        return vim
          .system(
            { bash, sh, mirror, sha },
            { text = true, env = { TESTING_WSL_PIN_BASE = base .. "/gh" } }
          )
          :wait(60000)
      end
      local r1 = run(one)
      eq(
        vim.trim(r1.stdout or ""),
        one,
        "pin: the checkout at the pin (" .. tostring(r1.stderr) .. ")"
      )
      local r2 = run(two)
      eq(vim.trim(r2.stdout or ""), two, "pin: a second pin of the same repository beside it")
      vim.fn.delete(base .. "/gh", "rf")
      local r3 = run(one)
      eq(vim.trim(r3.stdout or ""), one, "pin: the next check from the cache, without the source")
      eq(run(("3"):rep(40)).code ~= 0, true, "pin: a pin that cannot be fetched fails")
      vim.fn.delete(base, "rf")
    end
  end

  local lock_at, first_sync = script:find("flock -w ", 1, true), script:find("head_of '", 1, true)
  ok(
    lock_at and first_sync and lock_at < first_sync,
    "script: the mirror is locked before anything is checked out (two checks at once)"
  )
  -- the lock's fd 9 is the shell's alone: no command under it inherits it (an orphaned child held it for an hour)
  has(
    script,
    "head_of 'lib.nvim' '/mnt/e/repos/lib.nvim' 9>&- ||",
    "script: git runs without the lock's fd"
  )
  local run_line = script:match("\n(env TESTING_WSL_RUN=[^\n]*)\n$")
  ok(run_line ~= nil, "script: the run is the last line and carries the run marker")
  ok(run_line and run_line:sub(-5) == " 9>&-", "script: the run starts without the lock's fd")
  has(script, "trap testing_wsl_sweep EXIT", "script: leftovers of the run are ended when it exits")

  -- a run that waits for the lock says so at once on Windows, the rest of its stderr only at the end
  do
    local out = {}
    local sink = {
      write = function(_, s)
        out[#out + 1] = s
      end,
    }
    local rest = wsl.forward_waiting(
      "noise\ntesting: wsl: waiting for the mirror lock /m/.lock (60 s), hel",
      sink
    )
    eq(out, {}, "forward: half a line is kept back")
    rest =
      wsl.forward_waiting(rest .. "d by: 7 T sleep (0 other check(s) waiting)\nmore\npart", sink)
    eq(out, {
      "testing: wsl: waiting for the mirror lock /m/.lock (60 s), held by: 7 T sleep (0 other check(s) waiting)\n",
    }, "forward: the waiting line, whole, and nothing else")
    eq(rest, "part", "forward: the unfinished last line comes back")
  end

  -- the time limit is the run's under the lock, not the wait for it: a check that waited its turn behind full checks
  -- of other sessions for two hours ended at the limit with exit 124 and no verdict (2026-12-07). A real child stands
  -- in for WSL here (the clock must run), saying what the lock lines say.
  do
    local dir = vim.fs.normalize(vim.fn.tempname()) .. "-wsl-clock"
    vim.fn.mkdir(dir, "p")
    local function child(body)
      local file = dir .. "/c" .. tostring(vim.uv.hrtime()) .. ".lua"
      local f = assert(io.open(file, "wb"))
      f:write(
        'local function say(s) io.stderr:write(s .. "\\n") io.stderr:flush() end\n' .. body .. "\n"
      )
      f:close()
      return file
    end
    local saved_spawn = wsl.spawn
    local function fake(file)
      wsl.spawn = function(_, opts, on_exit)
        return vim.system(
          { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", file },
          { text = true, stderr = opts.stderr },
          on_exit
        )
      end
    end
    -- waits 4 s in all (longer than the limit), then runs 0.2 s under the lock
    fake(child(table.concat({
      "for _ = 1, 10 do",
      "  say('testing: wsl: waiting for the mirror lock /m/.lock (60 s), held by: 1 S x (0 other check(s) waiting)')",
      "  vim.uv.sleep(400)",
      "end",
      "say('testing: wsl: lock waited 4000 ms')",
      "vim.uv.sleep(200)",
      "io.stdout:write('done')",
    }, "\n")))
    local saved_out = wsl.waiting_out
    wsl.waiting_out = { write = function() end }
    local code, stdout = wsl.run_bash("", 2000)
    wsl.waiting_out = saved_out
    eq(
      { code, stdout },
      { 0, "done" },
      "run_bash: the wait for the lock does not count against the limit"
    )
    -- past the limit under the lock: ended, 124, and it says why
    fake(child("say('testing: wsl: lock waited 0 ms') vim.uv.sleep(20000)"))
    local t0 = vim.uv.hrtime()
    local code2, _, err2 = wsl.run_bash("", 500)
    eq(code2, 124, "run_bash: a run past the limit under the lock is ended with 124")
    ok((vim.uv.hrtime() - t0) / 1e6 < 15000, "run_bash: ... at the limit, not when it ends")
    has(err2, "held the mirror lock longer than", "run_bash: ... and says why")
    wsl.spawn = saved_spawn
    vim.fn.delete(dir, "rf")
  end
  has(
    script,
    "TESTING_QUEUE=off TESTING_METRICS=off",
    "script: queue and metrics are the Windows side's"
  )
  has(
    script,
    "-u TESTING_EXPORT_DIR -u TESTING_EXPORT_REPOS_ROOT",
    "script: the export is the Windows side's (the WSL state alone would replace it with an empty one)"
  )
  local inner = script:match("ci commit (.-)\n")
  ok(inner ~= nil, "script: the inner ci commit")
  local root_at, dashdash_at = inner:find("--root=.", 1, true), inner:find("'--'", 1, true)
  ok(
    root_at and dashdash_at and root_at < dashdash_at,
    "script: its own options come before -- (" .. inner .. ")"
  )
  has(
    inner,
    "--json=\"$(wslpath -u 'C:/T/out.json')\"",
    "script: the document goes to a Windows path"
  )
  has(inner, "'abc1234' '--quick' '--' '--cached'", "script: the given arguments, quoted, in order")
  has(
    wsl.script({ repo = "r", root = "E:/r", deps = {}, argv = { "it's" }, json = "C:/o" }),
    [['it'\''s']],
    "script: a quote in an argument stays one argument"
  )

  -- a linked worktree (`git worktree add`): its .git is a file naming a Windows path WSL cannot follow, so the mirror
  -- fetches from the shared repository at the HEAD the Windows side read, and an unreachable one is one line
  do
    local wt_script = wsl.script({
      repo = "x.nvim",
      root = "E:/repos/x.nvim-wt",
      deps = { ["lib.nvim"] = "E:/repos/lib.nvim" },
      argv = {},
      json = "C:/o",
      worktrees = { ["x.nvim"] = { src = "E:/repos/x.nvim/.git", head = ("b"):rep(40) } },
    })
    has(
      wt_script,
      ("head_at 'x.nvim' '/mnt/e/repos/x.nvim/.git' '%s' 9>&- ||"):format(("b"):rep(40)),
      "worktree: the shared repository at the Windows HEAD"
    )
    ok(not wt_script:find("head_of 'x.nvim'", 1, true), "worktree: not through its .git file")
    has(
      wt_script,
      "head_of 'lib.nvim' '/mnt/e/repos/lib.nvim' 9>&- ||",
      "worktree: an ordinary checkout as before"
    )
    has(
      wt_script,
      "x.nvim is a worktree of E:/repos/x.nvim/.git, which WSL cannot reach",
      "worktree: an unreachable repository is said in one line"
    )
    local reach_at = wt_script:find("[ -d '/mnt/e/repos/x.nvim/.git' ]", 1, true)
    local head_at = wt_script:find("head_at 'x.nvim'", 1, true)
    ok(reach_at and head_at and reach_at < head_at, "worktree: reachability is checked first")

    -- worktree_of on real git: a linked worktree names the shared repository and its HEAD, a checkout nothing
    local base = vim.fs.normalize(vim.fn.tempname()) .. "-wt"
    local main_dir, linked = base .. "/main", base .. "/linked"
    vim.fn.mkdir(main_dir, "p")
    local function git(dir, args)
      return vim.system(vim.list_extend({ "git", "-C", dir }, args), { text = true }):wait()
    end
    git(main_dir, { "init", "-q" })
    git(
      main_dir,
      { "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "a" }
    )
    git(main_dir, { "worktree", "add", "-q", "--detach", linked })
    git(
      linked,
      { "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "b" }
    )
    local linked_head = vim.trim(git(linked, { "rev-parse", "HEAD" }).stdout or "")
    eq(wsl.worktree_of(main_dir), nil, "worktree_of: an ordinary checkout is none")
    local w = wsl.worktree_of(linked)
    eq(w and w.head, linked_head, "worktree_of: the worktree's own HEAD (a commit on no branch)")
    eq(
      w and vim.uv.fs_realpath(w.src),
      vim.uv.fs_realpath(main_dir .. "/.git"),
      "worktree_of: the shared repository"
    )

    -- wsl.run hands the worktree to the script
    local saved = wsl.run_bash
    local got
    local function capture_bash_a(s)
      got = s
      return 3, "", "fake"
    end
    wsl.run_bash = capture_bash_a
    wsl.run(linked, {}, { ["lib.nvim"] = main_dir })
    wsl.run_bash = saved
    has(got, "head_at 'linked' ", "run: the worktree goes to the mirror through head_at")
    has(got, ("'%s' 9>&- ||"):format(linked_head), "run: ... at its HEAD")
    has(got, "head_of 'lib.nvim'", "run: an ordinary dependency through head_of")

    -- git cannot read a linked worktree (it timed out under load): it was taken for an ordinary checkout, and git in
    -- WSL on its `.git` file ended the check INFRA with "gitfile does not point to a valid repository"
    local saved_git = wsl.git
    local tries = 0
    local function flaky_git()
      tries = tries + 1
      return nil
    end
    wsl.git = flaky_git
    local wt, problem = wsl.worktree_of(linked)
    eq(wt, nil, "worktree_of, git fails: no worktree")
    ok(
      problem and problem:find("is a linked worktree, but git could not read it", 1, true) ~= nil,
      "worktree_of, git fails: a linked worktree says so: " .. tostring(problem)
    )
    eq(tries, 2, "worktree_of, git fails: git is asked once more")
    eq(
      select(2, wsl.worktree_of(main_dir)),
      nil,
      "worktree_of, git fails: an ordinary checkout is no problem"
    )
    got = nil
    local function capture_bash_b(s)
      got = s
      return 3, "", "fake"
    end
    wsl.run_bash = capture_bash_b
    local doc, why = wsl.run(linked, {}, { ["lib.nvim"] = main_dir })
    wsl.run_bash = saved
    wsl.git = saved_git
    eq(doc, nil, "run, worktree unreadable: no document")
    ok(
      why and why:find("linked worktree", 1, true) ~= nil,
      "run, worktree unreadable: the problem names it: " .. tostring(why)
    )
    eq(got, nil, "run, worktree unreadable: WSL is not started")
    vim.fn.delete(base, "rf")
  end

  -- the run: a fake WSL writes the document
  local saved_run = wsl.run_bash
  local seen
  local function record_bash(s)
    seen = s
    local out = s:match("wslpath %-u '([^']+)'")
    local f = assert(io.open(out, "wb"))
    f:write(vim.json.encode({
      schema = "testing-ci-commit/1",
      exit = 0,
      commits = {
        {
          sha = ("a"):rep(40),
          verdict = "clean",
          exit = 0,
          profile = "full",
          steps_head = { { name = "suite", state = "green" } },
          new = {},
          known = {},
          fixed = {},
          problems = {},
          exact = true,
        },
      },
    }))
    f:close()
    -- the lock lines say how long the run waited for the mirror's lock
    return 0, "", "testing: wsl: lock waited 4200 ms\n"
  end
  wsl.run_bash = record_bash
  local doc = wsl.run("E:/repos/x.nvim", { "HEAD" }, { ["lib.nvim"] = "E:/repos/lib.nvim" })
  eq(doc and doc.exit, 0, "run: the document came back")
  ok(seen ~= nil, "run: the script ran")

  -- through ci commit --wsl: the report, the exit code, one metrics line with os wsl
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-wsl"
  vim.fn.mkdir(tmp, "p")
  local lines = {}
  local mfile = { path = tmp .. "/m.jsonl", host = "h" }
  local code = commit.main({ "HEAD", "--wsl", "--no-agent", "--", "--cached" }, {
    out = function(s)
      lines[#lines + 1] = s
    end,
    err = function(s)
      lines[#lines + 1] = s
    end,
    metrics = mfile,
  })
  eq(code, 0, "ci commit --wsl: the exit code of the run in WSL")
  -- a run that left no document has no verdict: said as INFRA in the first verdict line, exit 3, never exit 0
  do
    wsl.run_bash = function()
      return 124,
        "",
        "testing: wsl: the run held the mirror lock longer than 120 min and was stopped\n"
    end
    local said = {}
    local code_none = commit.main({ "HEAD", "--wsl", "--agent" }, {
      out = function(s)
        said[#said + 1] = s
      end,
      err = function() end,
    })
    eq(code_none, commit.EXIT_INFRA, "ci commit --wsl, no document: exit 3")
    local verdict
    for _, s in ipairs(said) do
      if s:match("^ci commit %u") then
        verdict = verdict or s
      end
    end
    has(
      verdict,
      "ci commit INFRA --wsl: the run in WSL left no document (exit 124, in the phase waiting for the lock)",
      "ci commit --wsl, no document: the verdict line"
    )
    has(
      verdict,
      "held the mirror lock longer than 120 min",
      "ci commit --wsl, no document: ... with the reason"
    )
    wsl.run_bash = record_bash
  end
  local text = table.concat(lines, "\n")
  has(text, "in WSL2", "ci commit --wsl: says where it ran")
  has(text, "CLEAN", "ci commit --wsl: the verdict as without --wsl")
  local inner2 = seen:match("ci commit (.-)\n")
  ok(not inner2:find("--wsl", 1, true), "ci commit --wsl: --wsl does not go into WSL")
  ok(
    not inner2:find("'--no-agent'", 1, true),
    "ci commit --wsl: nor the report options of this side"
  )
  -- revisions go as commit ids: in the mirror HEAD, a branch or @{upstream} would name the mirror's own refs
  local head =
    vim.trim(vim.system({ "git", "rev-parse", "HEAD" }, { text = true }):wait().stdout or "")
  has(
    inner2,
    ("'%s' '--' '--cached'"):format(head),
    "ci commit --wsl: the revisions (as ids) and suite options do"
  )
  local function inner_of(argv)
    commit.main(argv, { out = function() end, err = function() end })
    return seen:match("ci commit (.-)\n")
  end
  has(
    inner_of({ "--range=HEAD..HEAD", "--wsl" }),
    ("'--range=%s..%s'"):format(head, head),
    "ci commit --wsl: both ends of --range"
  )
  has(
    inner_of({ "HEAD", "--base", "HEAD", "--wsl" }),
    ("'--base' '%s'"):format(head),
    "ci commit --wsl: --base as a separate value"
  )
  has(
    inner_of({ "no-such-rev-x", "--wsl" }),
    "'no-such-rev-x'",
    "ci commit --wsl: an unknown revision stays as given"
  )
  has(
    wsl.script({ repo = "r", root = "E:/r", deps = {}, argv = {}, json = "C:/o" }),
    "head_of 'r' '/mnt/e/r' 9>&- ||",
    "script: the repository itself at the Windows HEAD"
  )
  -- scripts/test.sh hands down `--state-dir <dir>` and, for --cached, `--cache-dir <dir>`: Windows paths, never into WSL.
  -- Real folders of this spec: a check in WSL2 keeps what it brought back in the state of this side.
  local win_state, win_cache = tmp .. "/S", tmp .. "/K"
  commit.main({
    "HEAD",
    "--wsl",
    "--state-dir",
    win_state,
    "--",
    "--cached",
    "--cache-dir",
    win_cache,
    "--jobs",
    "2",
  }, {
    out = function() end,
    err = function() end,
  })
  local inner3 = seen:match("ci commit (.-)\n")
  ok(
    not inner3:find(win_state, 1, true),
    "ci commit --wsl: no Windows state folder in WSL (" .. inner3 .. ")"
  )
  ok(not inner3:find(win_cache, 1, true), "ci commit --wsl: no Windows cache folder in WSL")
  has(inner3, "'--cached' '--jobs' '2'", "ci commit --wsl: the other suite options stay")
  local entries = require("testing.metrics").read(mfile.path)
  eq(entries[1] and entries[1].os, "wsl", "ci commit --wsl: the metrics line says wsl")
  eq(entries[1] and entries[1].kind, "ci-commit", "ci commit --wsl: ... of kind ci-commit")
  eq(
    { entries[1] and entries[1].lock_wait_ms, entries[1] and entries[1].wait_ms },
    { 4200, nil },
    "ci commit --wsl: the wait for the mirror lock is in the line (no wait in a queue)"
  )
  eq(wsl.lock_wait_ms("x\ntesting: wsl: lock waited 0 ms\n"), 0, "lock_wait_ms: no wait")
  eq(wsl.lock_wait_ms("exit 1"), nil, "lock_wait_ms: a run that did not say")
  eq(
    commit.main({ "--since=1.day.ago", "--repos-root=" .. tmp, "--wsl" }, {
      out = function() end,
      err = function() end,
    }),
    commit.EXIT_USAGE,
    "ci commit --wsl: one repository, not --repos-root"
  )
  wsl.run_bash = saved_run
  vim.fn.delete(tmp, "rf")

  -- a dependency checkout behind what the hosted CI takes (`origin/ci-verified`, else `origin/main`) is named before
  -- the run: the mirror follows its HEAD, and an old dependency made fixed findings look like regressions
  do
    local dir = vim.fs.normalize(vim.fn.tempname()) .. "-behind"
    vim.fn.mkdir(dir, "p")
    local function g(...)
      local res = vim.system({ "git", "-C", dir, ... }, { text = true }):wait()
      assert(res.code == 0, table.concat({ ... }, " ") .. ": " .. (res.stderr or ""))
      return vim.trim(res.stdout or "")
    end
    g("init", "-q")
    g("config", "user.email", "t@example.invalid")
    g("config", "user.name", "t")
    g("config", "commit.gpgsign", "false")
    g("commit", "-q", "--allow-empty", "-m", "one")
    local one = g("rev-parse", "HEAD")
    g("commit", "-q", "--allow-empty", "-m", "two")
    g("commit", "-q", "--allow-empty", "-m", "three")
    local three = g("rev-parse", "HEAD")
    g("update-ref", "refs/remotes/origin/ci-verified", three)
    g("checkout", "-q", "--detach", one)
    local said = wsl.behind({ ["dep.nvim"] = dir })
    eq(#said, 1, "behind: a checkout behind ci-verified is named")
    has(said[1], "dep.nvim is 2 commit(s) behind origin/ci-verified", "behind: ... with the count")
    has(said[1], three:sub(1, 7), "behind: ... and the commit it lacks")
    g("checkout", "-q", "--detach", three)
    eq(wsl.behind({ ["dep.nvim"] = dir }), {}, "behind: a checkout on ci-verified is not")
    -- a checkout with commits of its own ahead is not behind
    g("commit", "-q", "--allow-empty", "-m", "four")
    eq(wsl.behind({ ["dep.nvim"] = dir }), {}, "behind: a checkout ahead of ci-verified is not")
    vim.fn.delete(dir, "rf")
  end
end
