# CI of @@NAME@@: one pipeline, @@KINDS|raw@@.
#
@@INTRO|raw@@#
@@LAYOUT_TEXT|raw@@@@PUBLISH_HEADER|raw@@@@FORK_TEXT|raw@@
name: CI

on:
@@TRIGGERS|raw@@
permissions:
  contents: read

concurrency:
@@CONCURRENCY|raw@@  cancel-in-progress: true

jobs:
@@VERIFIED_JOB|raw@@  pipeline:
    name: testing ci (${{ matrix.name }})
@@PIPELINE_GATE|raw@@    runs-on: ${{ matrix.runs-on }}
@@TIMEOUT_TEXT|raw@@    timeout-minutes: @@TIMEOUT@@
    strategy:
      # One platform failing must not cancel the other.
      fail-fast: false
      matrix:
@@MATRIX_TEXT|raw@@        include: @@MATRIX|raw@@
    defaults:
      run:
        # One shell on every runner: `bash` is the WSL launcher on the self-hosted machine, pwsh is everywhere.
        shell: pwsh
    steps:
      - uses: actions/checkout@@@CHECKOUT_ACTION|raw@@
        with:
          persist-credentials: false
@@CHECKOUTS|raw@@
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
      # @@TOOLS_TEXT|raw@@
      - uses: rhysd/action-setup-vim@@@SETUP_VIM_ACTION|raw@@
        if: matrix.hosted
        with:
          neovim: true
          version: v@@NVIM_VERSION@@
      # The shim was for the action only: specs that find an `unzip` call it with options it does not know (-Z1, -o -d)
      # and fail where they would take tar otherwise.
      - if: matrix.hosted && runner.os == 'Windows'
        run: Remove-Item -Recurse -Force (Join-Path $env:RUNNER_TEMP 'unzip')
      # The action installs stylua on PATH; `--version` only proves it is there, the check itself is the pipeline's.
      - uses: JohnnyMorganz/stylua-action@@@STYLUA_ACTION|raw@@
        if: matrix.hosted && matrix.steps == ''
        with:
          token: ${{ secrets.GITHUB_TOKEN }}
          version: v@@STYLUA_VERSION@@
          args: --version
      # luacheck as the release binary of lunarmodules, its sha256 pinned (checked against the maintainer's signature;
      # the file scripts/wsl-tools.sh of testing.nvim installs): no Lua from www.lua.org, whose download timed out.
      # `std = "luajit"` in .luacheckrc decides what is checked against.
      - if: matrix.hosted && matrix.steps == ''
        shell: bash
        run: |
          curl -fsSL -o "$RUNNER_TEMP/luacheck" "https://github.com/lunarmodules/luacheck/releases/download/v@@LUACHECK_VERSION@@/luacheck"
          echo "@@LUACHECK_SUM@@  $RUNNER_TEMP/luacheck" | sha256sum -c -
          install -D -m 755 "$RUNNER_TEMP/luacheck" "$HOME/.local/bin/luacheck"
          echo "$HOME/.local/bin" >> "$GITHUB_PATH"
@@PACKAGE_STEPS|raw@@@@PLAYWRIGHT_STEP|raw@@@@LUALS_STEP|raw@@@@NODE_STEP|raw@@@@GO_STEP|raw@@@@SETUP_STEPS|raw@@      # macOS: the runner's TMPDIR lies under /var/folders/.../T/, and a Unix socket below the sandbox of a child editor
      # (an RPC server, a pipe of fzf) then exceeds sun_path (104 bytes, ENOTSOCK). /tmp keeps those paths short. An
      # `env.TMPDIR` of ci.workflow still wins: it is the environment of the pipeline step itself.
      - if: runner.os == 'macOS'
        shell: bash
        run: echo "TMPDIR=/tmp" >> "$GITHUB_ENV"
@@CACHE_RESTORE|raw@@      - name: @@SCRIPT|raw@@ ${{ matrix.steps }}
        env:
@@ENV|raw@@          CI_STEPS: ${{ matrix.steps }}
          CI_REPORT: ${{ runner.temp }}/ci-report.json
          CI_IR: ${{ runner.temp }}/suite-ir.json
        run: |
          nvim --version | Select-Object -First 1
          # Git Bash on Windows (never the WSL launcher), bash elsewhere; @@SCRIPT_FILE|raw@@ is a bash script.
          $bash = if ($IsWindows) { Join-Path $env:ProgramFiles 'Git\bin\bash.exe' } else { 'bash' }
          $steps = @($env:CI_STEPS -split ' ' | Where-Object { $_ })
          & $bash @@SCRIPT|raw@@ @steps --keep-going --no-agent "--json=$env:CI_REPORT" -- "--json=$env:CI_IR"@@SUITE_EXTRA|raw@@
          exit $LASTEXITCODE
@@CACHE_SAVE|raw@@      # The report names every step and, for a red one, its findings or last output lines; the suite IR (everything
      # after `--` goes to the suite step) names the failing case and its assertions.
      - uses: actions/upload-artifact@@@UPLOAD_ACTION|raw@@
        if: failure()
        with:
          name: ci-${{ matrix.name }}
          path: |
            ${{ runner.temp }}/ci-report.json
            ${{ runner.temp }}/suite-ir.json
          if-no-files-found: ignore
          retention-days: 14
@@ARTIFACT_STEPS|raw@@@@PUBLISH_JOB|raw@@