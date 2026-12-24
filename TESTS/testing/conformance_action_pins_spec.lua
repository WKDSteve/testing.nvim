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

  -- ── other shapes of YAML ───────────────────────────────────────────────────────────────────────────
  local shapes = {
    {
      "the value on the next line",
      { "      - uses:", "          someone/below@v1" },
      { "1 unpinned someone/below@v1" },
    },
    {
      "the value on the next line, pinned",
      { "      - uses:", "          someone/x@" .. sha .. " # v1" },
      {},
    },
    {
      "a folded value",
      { "      - uses: >-", "          someone/folded@v1" },
      { "1 unpinned someone/folded@v1" },
    },
    {
      "`uses` as the name of an input",
      { "  uses:", "    description: what it is used for" },
      {},
    },
    {
      "a flow sequence",
      { "    steps: [{ uses: someone/seq@v1 }, {uses: someone/two@v1}]" },
      { "1 unpinned someone/seq@v1", "1 unpinned someone/two@v1" },
    },
    {
      "a flow mapping in a flow mapping",
      { "jobs: { a: { uses: someone/deep@v1 } }" },
      { "1 unpinned someone/deep@v1" },
    },
    {
      "a flow collection over several lines",
      { "    steps: [", "      { name: x,", "        id: y, uses: someone/wrapped@v1 }", "    ]" },
      { "3 unpinned someone/wrapped@v1" },
    },
    {
      "behind the flow collection, a comma is text again",
      { "    with: {a: [b]}", "    run: echo a, uses: someone/x@v1" },
      {},
    },
    { "a comma in a command", { "    run: echo {a}, uses: someone/x@v1" }, {} },
    { "a comma in quotes", { "    with: { a: 'it''s, uses: someone/x@v1' }" }, {} },
    {
      "an anchor",
      { "      - &step uses: someone/anchored@v1" },
      { "1 unpinned someone/anchored@v1" },
    },
    {
      "a block scalar as list item",
      { "  args:", "    - |", "      uses: someone/in-a-text@v1", "    - uses: someone/next@v1" },
      { "4 unpinned someone/next@v1" },
    },
    {
      "a block scalar below its key",
      { "    run:", "      |", "      uses: someone/in-a-script@v1" },
      {},
    },
    {
      "a tag in front of a block indicator",
      { "    run: !!str |", "      uses: someone/in-a-script@v1" },
      {},
    },
    {
      "a dash on an empty line ends a block scalar",
      { "    - |", "      text", "    -", "      uses: someone/after-dash@v1" },
      { "4 unpinned someone/after-dash@v1" },
    },
  }
  for _, case in ipairs(shapes) do
    eq(scan(case[2]), case[3], "shape: " .. case[1])
  end
  eq(
    select(2, rule.scan({ "      - uses: ./tools/act", "    uses: ./.github/workflows/x.yml" })),
    { "./tools/act", "./.github/workflows/x.yml" },
    "the local references are handed back"
  )

  -- SEC-30: a long line of blanks is read in linear time
  local started = vim.uv.hrtime()
  rule.scan(vim.fn["repeat"]({ (" "):rep(2000) .. "x" }, 200))
  ok((vim.uv.hrtime() - started) / 1e6 < 5000, "200 long blank lines are read quickly")
  -- the same behind the value and with many keys on one line (twice the length may not cost four times as much)
  for name, line in pairs({
    ["blanks behind the value"] = "      - uses: someone/x@v1" .. (" "):rep(200000) .. "x",
    ["blanks behind a block indicator"] = "      - uses: |" .. (" "):rep(200000) .. "x",
    ["many keys"] = "    steps: [" .. ("uses: a/b, "):rep(20000) .. "]",
  }) do
    started = vim.uv.hrtime()
    rule.scan({ line })
    ok((vim.uv.hrtime() - started) / 1e6 < 5000, "a long line is read quickly: " .. name)
  end

  -- ── through K15 ────────────────────────────────────────────────────────────────────────────────────
  S.run(function()
    local function k15(root)
      local report = conformance.run(root, { only = { "K15" }, settings = {} })
      return S.check(report, "K15")
    end

    -- a `./` reference with `..` names no file here: it could lead out of the repository
    local outer = S.new_repo()
    S.write(outer .. "/out/action.yml", "      - uses: someone/outside@v1\n")
    S.write(
      outer .. "/repo/.github/workflows/a.yml",
      "      - uses: ./../out\n      - uses: ./x/../../out\n"
    )
    eq(
      k15(outer .. "/repo").rule_status["ACT-01"],
      { status = "pass", count = 0 },
      "a reference that leads out of the repository is not followed"
    )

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
    -- local actions outside `.github/actions`, one naming the next (and itself again)
    S.write(root .. "/.github/workflows/c.yml", "steps:\r\n      - uses: ./tools/act/\r\n")
    S.write(
      root .. "/tools/act/action.yml",
      "steps:\r\n" .. unpinned .. "\r\n      - uses: ./more\r\n"
    )
    S.write(
      root .. "/more/action.yaml",
      "steps:\r\n" .. unpinned .. "\r\n      - uses: ./tools/act\r\n"
    )
    S.write(root .. "/unused/action.yml", unpinned .. "\n")
    vim.list_extend(files, { "tools/act/action.yml", "more/action.yaml" })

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
