-- TESTS/testing/files_lib_fs_spec.lua -- the files of `testing perf` and of the sheet's control step go through
-- lib.nvim.fs: a missing file reads as before (the baseline refused with exit 2, a process gone from /proc skipped, a
-- folder without hub.json "not yet"), the reports are written atomically (the file is replaced by a rename, never
-- truncated in place: an aborted write leaves the old report, not half of one; no temp file stays behind), and the
-- control step reads at most 4096 bytes of the app's folder.

---@diagnostic disable: missing-fields, need-check-nil

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      ("%s: %q not in %s"):format(msg, needle, tostring(haystack):sub(1, 1500))
    )
  end
  local uv = vim.uv or vim.loop
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-libfs"
  vim.fn.mkdir(tmp, "p")
  local function write(rel, text)
    local p = tmp .. "/" .. rel
    vim.fn.mkdir(vim.fs.dirname(p), "p")
    local f = assert(io.open(p, "wb"))
    f:write(text)
    f:close()
    return p
  end
  local function read(p)
    local f = io.open(p, "rb")
    if not f then
      return nil
    end
    local t = f:read("*a")
    f:close()
    return t
  end
  local function names(dir)
    local out = {}
    for name in vim.fs.dir(dir) do
      out[#out + 1] = name
    end
    table.sort(out)
    return out
  end

  -- ── testing perf: the baseline and the reports ───────────────────────
  do
    local perf = require("testing.perf")
    local lines = {}
    local sv = {
      out = function(s)
        lines[#lines + 1] = s
      end,
      err = function(s)
        lines[#lines + 1] = "ERR " .. s
      end,
      trust_check = function()
        return nil
      end,
      run_root = function(root)
        return {
          root = root,
          repo = vim.fs.basename(root),
          sheets = {},
          unloadable = {},
          sites = {},
          coverage = {},
        }
      end,
    }
    local root = tmp .. "/repo"
    vim.fn.mkdir(root, "p")

    eq(
      perf.main({ root, "--baseline", tmp .. "/missing.json" }, sv),
      2,
      "a missing baseline: exit 2"
    )
    has(
      table.concat(lines, "\n"),
      "cannot read the baseline " .. tmp .. "/missing.json",
      "the refusal is said"
    )

    -- the reports land in a folder that does not exist yet
    local out = tmp .. "/out/deep"
    local json, md = out .. "/perf.json", out .. "/perf.md"
    lines = {}
    eq(
      perf.main({ root, "--json", json, "--markdown", md }, sv),
      3,
      "the first run (no sheet ran: exit 3, the reports are written)"
    )
    local doc = vim.json.decode(read(json) or "null")
    eq(
      type(doc) == "table" and doc.schema,
      require("testing.perf.report").SCHEMA,
      "the JSON report"
    )
    ok((read(md) or ""):find("\n", 1, true) ~= nil, "the markdown report")
    local before = { uv.fs_stat(json).ino, uv.fs_stat(md).ino }

    -- written again: replaced by a rename (a new file), not truncated and rewritten in place
    lines = {}
    eq(perf.main({ root, "--json", json, "--markdown", md }, sv), 3, "the second run")
    local after = { uv.fs_stat(json).ino, uv.fs_stat(md).ino }
    ok(before[1] ~= after[1], "the JSON report is a new file (atomic replace)")
    ok(before[2] ~= after[2], "the markdown report is a new file (atomic replace)")
    eq(names(out), { "perf.json", "perf.md" }, "no temp file stays next to the reports")
    -- the baseline written by the first run is read back
    lines = {}
    eq(
      perf.main({ root, "--baseline", json }, sv),
      3,
      "a baseline that exists is read (exit 3, not 2)"
    )

    -- a target that cannot be replaced (a folder): exit 2, the folder stays, no temp file behind
    local blocked = tmp .. "/blocked"
    vim.fn.mkdir(blocked .. "/perf.json", "p")
    lines = {}
    eq(perf.main({ root, "--json", blocked .. "/perf.json" }, sv), 2, "the write fails: exit 2")
    has(
      table.concat(lines, "\n"),
      "cannot write " .. blocked .. "/perf.json",
      "the failure is said"
    )
    eq(uv.fs_stat(blocked .. "/perf.json").type, "directory", "the folder is untouched")
    eq(names(blocked), { "perf.json" }, "the temp file of the failed write is removed")
  end

  -- ── the process tree: a process gone between the scan and the read ───
  do
    local tree = require("testing.perf.tree")
    local proc = tmp .. "/proc"
    write("proc/7/stat", "7 (my (odd) name) S 1 0 0 0 0 0 0 0 0 0 30 20 0 0 0 0 0 0 0 0 5 0\n")
    vim.fn.mkdir(proc .. "/8", "p") -- gone: its folder without a stat
    write("proc/self/stat", "not a pid folder")
    local all = tree.read_proc(proc)
    eq(vim.tbl_keys(all), { 7 }, "only the process with a stat")
    eq({ all[7].ppid, all[7].name, all[7].cpu }, { 1, "my (odd) name", 0.5 }, "its stat")
    local procs = tree.enrich({ all[7] }, proc)
    eq(
      { procs[1].peak, procs[1].cmd },
      { 0, "" },
      "no status and no cmdline: no peak, no command line"
    )
    write("proc/7/status", "Name:\tx\nVmHWM:\t  12 kB\n")
    write("proc/7/cmdline", "nvim\0--headless\0")
    procs = tree.enrich({ all[7] }, proc)
    eq({ procs[1].peak, procs[1].cmd }, { 12 * 1024, "nvim --headless" }, "with both")
    eq(tree.read_proc(tmp .. "/no-proc"), {}, "no /proc at all: no process")
  end

  -- ── the control step: the app's folder ───────────────────────────────
  do
    local control = require("testing.sheet.control")
    local dir = tmp .. "/app"
    vim.fn.mkdir(dir, "p")
    eq(
      { control.connect(dir, 100) },
      { nil, "no hub.json and control.secret yet" },
      "an empty folder"
    )
    write("app/hub.json", '{"port": 0}')
    eq(
      { control.connect(dir, 100) },
      { nil, "no hub.json and control.secret yet" },
      "no secret yet"
    )
    write("app/control.secret", string.rep("s", 4097))
    eq(
      { control.connect(dir, 100) },
      { nil, "no hub.json and control.secret yet" },
      "a secret over 4096 bytes is not read (no cut-off secret)"
    )
    write("app/control.secret", "the-secret\n")
    write("app/hub.json", "{}")
    eq(
      { control.connect(dir, 100) },
      { nil, "hub.json names no port" },
      "both read: the record is judged"
    )
  end

  vim.fn.delete(tmp, "rf")
end
