-- @cache-env TESTING_NODE TESTING_TAURI_DRIVER TESTING_MSEDGEDRIVER
---@module 'testing.sheet.webview'
---@brief Engine "webview" of a test sheet: the page inside the WebView2 of an app (Tauri), through WebDriver.
---@description
--- `webview_runner.mjs` (node, no client library) speaks `testing-sheet-driver/1` on its stdin and plain W3C WebDriver
--- to the driver, which starts the app and drives its page: `msedgedriver` itself on Windows (with the switch that
--- gives WebView2 a console window excluded), `tauri-driver` with `msedgedriver` elsewhere. The app comes from
--- `sheets.apps` of `.testing.lua` (built here, started by the driver, with its `env` and `${temp}`). `wait` and
--- `expect` are JavaScript in the page as in the browser engine; `open`, `scheme` and `drag` do not exist here. Without
--- node or msedgedriver (and tauri-driver off Windows; $TESTING_NODE, $TESTING_TAURI_DRIVER, $TESTING_MSEDGEDRIVER,
--- else the PATH) the sheet is a reported skip.

local testing_paths = require("testing.paths")
local M = {}

---@return string
local function runner_path()
  local here = debug.getinfo(1, "S").source:sub(2)
  return vim.fs.dirname(testing_paths.norm(here)) .. "/webview_runner.mjs"
end

---The three programs, or nil and the reason of the skip.
---@param tools? Testing.Tier3.Row[] For specs.
---@return { node: string, tauri_driver: string, msedgedriver: string }|nil found, string|nil why
function M.prerequisites(tools)
  local found = {}
  for _, row in ipairs(tools or require("testing.tier3").tools()) do
    found[row.name] = row.path
  end
  local platform = require("testing.platform")
  if platform.is_macos() then
    return nil, "Tauri has no WebDriver on macOS"
  end
  -- on Windows the runner speaks to msedgedriver itself (`webview_runner.mjs`: tauri-driver cannot exclude the
  -- switch that gives WebView2 a console window), so tauri-driver is not needed there
  local needed = platform.is_windows() and { "node", "msedgedriver" }
    or { "node", "tauri-driver", "msedgedriver" }
  for _, name in ipairs(needed) do
    if not found[name] then
      return nil,
        ("%s is not installed (a webview sheet runs %s)"):format(name, table.concat(needed, ", "))
    end
  end
  return {
    node = found.node,
    tauri_driver = found["tauri-driver"],
    msedgedriver = found.msedgedriver,
  },
    nil
end

---@param s Testing.Sheet
---@param opts table As `testing.sheet.driver_proc`, and for specs `tools` (rows of `testing.tier3`) and
---`tauri_driver_argv` / `msedgedriver_argv` (stand-ins: a program and its first arguments; on Windows the runner
---starts msedgedriver itself, elsewhere tauri-driver) and `webview_start_ms` (how long the driver may take to answer).
---@param ctx Testing.Sheet.DriverContext
---@return table driver See `testing.sheet.driver_rpc`.
function M.driver(s, opts, ctx)
  local found
  return require("testing.sheet.driver_proc").new(s, opts, ctx, {
    label = "webview driver",
    driver_starts_app = true,
    prepare = function()
      -- the hosts of a page are limited in WebView2 only (`testing.sheet.live`)
      if s.live and not require("testing.platform").is_windows() then
        return nil,
          "a live webview sheet runs on Windows only: elsewhere the hosts of its page cannot be limited"
      end
      local why
      found, why = M.prerequisites(opts.tools)
      if not found then
        return nil, why
      end
      return { found.node, runner_path() }, nil
    end,
    options = function(app)
      found = found or M.prerequisites(opts.tools) or {}
      return {
        headed = opts.headed == true,
        tauri_driver = opts.tauri_driver_argv or found.tauri_driver,
        -- how long tauri-driver may take to answer on its port (the runner's default otherwise; specs set it short)
        start_ms = opts.webview_start_ms,
        msedgedriver = opts.msedgedriver_argv or found.msedgedriver,
        cwd = ctx.root,
        application = app and app.argv and app.argv[1],
        args = app and app.argv and vim.list_slice(app.argv, 2) or {},
        env = app and app.env or vim.empty_dict(),
        -- a live sheet: the Chromium switch that keeps the page to its hosts (`options.live_hosts` is set beside)
        resolver_rules = s.live and require("testing.sheet.live").resolver_rules(s.live.hosts)
          or nil,
      }
    end,
  })
end

return M
