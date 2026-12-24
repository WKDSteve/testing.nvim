-- TESTS/testing/conformance_action_pins_spec.lua -- the static rule ACT-01 (`testing.conformance.rules.actions`): a
-- foreign GitHub Action without a full commit SHA or without the tag comment is reported by K15 as a hint (info),
-- which leaves the check passing; own and local actions, comments and block scalars are left alone.
-- @cache-inputs lua/

return function(H)
  local eq, ok = H.eq, H.ok
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/conformance/support.lua")
  local conformance = require("testing.conformance")
  local rule = require("testing.conformance.rules.actions")

  local sha = ("a"):rep(40)
  local digest = ("b"):rep(64)

  ---@param src string[]
  ---@return string[] hits `<line> <kind> <ref>`
  local function scan(src)
    return vim.tbl_map(function(h)
      return ("%d %s %s"):format(h.line, h.kind, h.ref)
    end, rule.scan(src))
  end

  -- ── found ──────────────────────────────────────────────────────────────────────────────────────────
  local red = {
    { "a tag", "      - uses: someone/tag@v1", "unpinned someone/tag@v1" },
    {
      "a branch",
      "        uses: someone/branch@stable # stable",
      "unpinned someone/branch@stable",
    },
    { "a short SHA", "      - uses: someone/short@abc1234 # v1", "unpinned someone/short@abc1234" },
    {
      "41 digits",
      "      - uses: someone/long@" .. sha .. "a # v1",
      "unpinned someone/long@" .. sha .. "a",
    },
    { "no ref at all", "      - uses: someone/bare", "unpinned someone/bare" },
    { "no comment", "      - uses: someone/x@" .. sha, "untagged someone/x@" .. sha },
    { "an empty comment", "      - uses: someone/x@" .. sha .. " #", "untagged someone/x@" .. sha },
    {
      "a `#` glued to the SHA",
      "      - uses: someone/x@" .. sha .. "#v1",
      "untagged someone/x@" .. sha,
    },
    { "double quotes", '      - uses: "someone/q@v2" # v2', "unpinned someone/q@v2" },
    { "single quotes", "      - uses: 'someone/q@v2'", "unpinned someone/q@v2" },
    { "a quoted key", '      - "uses": someone/q@v2', "unpinned someone/q@v2" },
    { "a flow mapping, first key", "      - {uses: someone/flow@v2}", "unpinned someone/flow@v2" },
    {
      "a flow mapping, later key",
      '      - { name: x, uses: "someone/flow@v2" }',
      "unpinned someone/flow@v2",
    },
    {
      "a reusable workflow",
      "    uses: someone/repo/.github/workflows/x.yml@main",
      "unpinned someone/repo/.github/workflows/x.yml@main",
    },
    { "an image", "      - uses: docker://alpine:3", "unpinned docker://alpine:3" },
    { "a left over CR", "      - uses: someone/tag@v1\r", "unpinned someone/tag@v1" },
    {
      "an owner that only starts like ours",
      "      - uses: actions-rs/x@v1",
      "unpinned actions-rs/x@v1",
    },
  }
  for _, case in ipairs(red) do
    eq(scan({ case[2] }), { "1 " .. case[3] }, "found: " .. case[1])
  end

  -- ── left alone ─────────────────────────────────────────────────────────────────────────────────────
  local green = {
    { "pinned", "      - uses: someone/x@" .. sha .. " # v1" },
    { "pinned, quoted", '      - uses: "someone/x@' .. sha .. '" # v1' },
    { "pinned, flow mapping", "      - { uses: someone/x@" .. sha .. " } # v1" },
    { "pinned image", "      - uses: docker://alpine@sha256:" .. digest .. " # 3.20" },
    { "actions/*", "      - uses: actions/checkout@v5" },
    { "actions/* in capitals", "      - uses: Actions/cache@v4" },
    { "our own", "      - uses: WKDSteve/thing@main" },
    { "local", "      - uses: ./.github/actions/local" },
    { "a local reusable workflow", "    uses: ./.github/workflows/x.yml" },
    { "a comment", "      # - uses: someone/commented@v1" },
    { "another key", "      reuses: someone/x@v1" },
    { "in a value", '      name: "uses: someone/x@v1"' },
  }
  for _, case in ipairs(green) do
    eq(scan({ case[2] }), {}, "left alone: " .. case[1])
  end

  eq(
    scan({
      "      - run: | # writes a workflow",
      "          cat <<EOF",
      "          uses: someone/in-a-script@v1",
      "",
      "          - uses: someone/in-a-script@v1",
      "          EOF",
      "        uses: someone/after@v1",
      "      - name: >-",
      "          uses: someone/folded@v1",
      "      - uses: someone/next@v1",
    }),
    { "7 unpinned someone/after@v1", "10 unpinned someone/next@v1" },
    "a block scalar is text, the key behind it is not"
  )

  -- SEC-30: a long line of blanks is read in linear time
  local started = vim.uv.hrtime()
  rule.scan(vim.fn["repeat"]({ (" "):rep(2000) .. "x" }, 200))
  ok((vim.uv.hrtime() - started) / 1e6 < 5000, "200 long blank lines are read quickly")

  -- ── through K15 ────────────────────────────────────────────────────────────────────────────────────
  S.run(function()
    local function k15(root)
      local report = conformance.run(root, { only = { "K15" }, settings = {} })
      return S.check(report, "K15")
    end

    local root = S.new_repo()
    eq(
      k15(root).rule_status["ACT-01"],
      { status = "pass", count = 0 },
      "no workflow, nothing to say"
    )

    local unpinned = "      - uses: someone/tag@v1"
    local files = {
      ".github/workflows/a.yml",
      ".github/workflows/b.yaml",
      ".github/actions/one/action.yml",
      ".github/actions/two/deep/action.yaml",
      "action.yml",
    }
    for _, rel in ipairs(files) do
      S.write(root .. "/" .. rel, "steps:\r\n" .. unpinned .. "\r\n")
    end
    S.write(root .. "/.github/workflows/notes.md", unpinned .. "\n")
    S.write(root .. "/.github/other.yml", unpinned .. "\n")

    local check = k15(root)
    local seen = {}
    for _, f in ipairs(check.findings) do
      if f.rule == "ACT-01" then
        eq(f.level, "info", "a hint: " .. f.file)
        eq(f.line, 2, "the line: " .. f.file)
        ok(f.message:find("someone/tag@v1", 1, true) ~= nil, "the reference is named")
        seen[#seen + 1] = f.file
      end
    end
    table.sort(seen)
    table.sort(files)
    eq(seen, files, "every workflow and action file, and no other")
    eq(check.status, "pass", "a hint fails nothing and warns nothing")
    eq(check.rule_status["ACT-01"], { status = "pass", count = #files }, "counted")
  end)
end
