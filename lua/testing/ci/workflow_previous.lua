---@module 'testing.ci.workflow_previous'
---@brief The one older form of the generated workflow that `testing init --workflow=public --check` still takes.
---@description
--- Every repository checks its workflow byte for byte against the template of `ci-verified`. A change of the template
--- would turn all of them red at once, and a repository that went first would be red until the template followed. So the
--- check takes the form before the change as well, while the repositories are written anew one after the other. Remove
--- this module, its use in `testing.ci.workflow` and its spec when all of them are.
---
--- The form before: action-setup-vim below v1.6.2 needs an `unzip`, which the Windows image no longer has, so a shim was
--- made before the action and removed after it. And the result cache was saved after a green run only. That form is made
--- from today's text and compared byte for byte: a hand edit, a mixture of both and any older form are a difference as
--- before.

local M = {}

M.SETUP_VIM = "febef33995d6649302e9d88dda81e071b68f16a7 # v1"

M.SHIM = [[
      # action-setup-vim unpacks the Neovim zip with `unzip -q <file>`, which the Windows image no longer has
      # (rhysd/action-setup-vim#84): an unzip.cmd on PATH hands it to the tar.exe of Windows, which unpacks zip.
      - if: matrix.hosted && runner.os == 'Windows'
        run: |
          $dir = Join-Path $env:RUNNER_TEMP 'unzip'
          New-Item -ItemType Directory -Force $dir | Out-Null
          Set-Content -Path (Join-Path $dir 'unzip.cmd') -Encoding ascii -Value @(
            '@echo off',
            'if "%~1"=="-q" shift',
            '"%SystemRoot%\System32\tar.exe" -xf "%~1"'
          )
          Add-Content -Path $env:GITHUB_PATH -Value $dir
]]

M.SHIM_GONE = [[
      # The shim was for the action only: specs that find an `unzip` call it with options it does not know (-Z1, -o -d)
      # and fail where they would take tar otherwise.
      - if: matrix.hosted && runner.os == 'Windows'
        run: Remove-Item -Recurse -Force (Join-Path $env:RUNNER_TEMP 'unzip')
]]

local SAVE_IF = "        if: %s && github.event_name == 'push' && github.ref == 'refs/heads/main'\n"
-- { today, before }; a layout without the result cache has none of them
local CACHE = {
  { "        id: pipeline\n", "" },
  {
    SAVE_IF:format("(success() || (cancelled() && steps.pipeline.outcome == 'cancelled'))"),
    SAVE_IF:format("success()"),
  },
}

---@param want string Today's generated workflow.
---@param setup_vim string Today's pin of action-setup-vim (`ACTIONS.setup_vim`).
---@return string|nil text The same workflow in the form before; nil when `want` has no such step.
function M.before(want, setup_vim)
  local uses = "      - uses: rhysd/action-setup-vim@"
  local at, to = want:find(uses .. setup_vim .. "\n", 1, true)
  local stylua = at and want:find("      # The action installs stylua on PATH;", to, true)
  if not stylua then
    return nil
  end
  -- the comment of the step belongs to it: the shim stood above both
  local head = want:sub(1, at - 1)
  local comment = ""
  while true do
    local line = head:match("\n(      # [^\n]*\n)$")
    if not line then
      break
    end
    head, comment = head:sub(1, -#line - 1), line .. comment
  end
  local text = table.concat({
    head,
    M.SHIM,
    comment,
    uses .. M.SETUP_VIM .. "\n",
    want:sub(to + 1, stylua - 1),
    M.SHIM_GONE,
    want:sub(stylua),
  })
  for _, line in ipairs(CACHE) do
    local from, last = text:find(line[1], 1, true)
    if from then
      text = text:sub(1, from - 1) .. line[2] .. text:sub(last + 1)
    end
  end
  return text
end

return M
