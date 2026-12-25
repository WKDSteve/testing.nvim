---@module 'testing.child.clipboard'
---@brief An in-memory `+`/`*` clipboard for a throwaway editor: a spec that writes `+` never reaches the system clipboard.
---@description
--- A child starts with `-u NORC` / `--clean` and no `g:clipboard`. On the first access of `+` or `*` the
--- editor probes for a clipboard tool and finds one on every developer machine (`win32yank.exe` ships
--- with the Windows build; `pbcopy`, `xclip`, `wl-copy` elsewhere): from then on every `setreg("+", ...)`,
--- `"+y`, `:%y+` and `lib.nvim.cross.copy_to_clipboard` of a spec overwrites the USER'S clipboard. Seen
--- on 2026-10-30, on two machines: a marker of lib.nvim's copy_to_clipboard_spec came out of Ctrl+V in a
--- browser while suites were running in the background.
---
--- `install()` sets `vim.g.clipboard` to a provider that keeps the lines in this process (`:h g:clipboard`;
--- the pattern a few minimal inits of the fleet carried on their own). It runs BEFORE the project's minit
--- in every child (`testing.child.boot`, `testing.child.rpc_init`, which a warm pool member starts with too)
--- and before the minit of a headless in-process run (`testing.run.project`), so a minit that sets
--- `g:clipboard` itself still wins. It refuses, and says why:
---
---   * an editor with a UI: it is the user's and must not lose their clipboard (`:Testing` never runs
---     specs there: `testing.bindings.child` starts a headless runner, which gets the fake). Only an rpc child
---     says that it is a throwaway one all the same (`throwaway`): with `ui = "before-enter"` the UI of the runner is
---     attached before its startup files run;
---   * an editor whose `g:clipboard` is set: the project or the user decided;
---   * an editor whose provider already ran (`g:loaded_clipboard_provider`): the editor read `g:clipboard`
---     once and would not look at it again.
---
--- `provider()` is pure (a fresh store per call); `install()` makes the one assignment and reads nothing
--- from the system.

local M = {}

---The `name` of the provider: what `vim.g.clipboard.name` answers in a child.
M.NAME = "testing-fake-clipboard"

---The reason `install()` gives when the editor's provider already ran: the one refusal a caller
---reports (the other two, a UI or a `g:clipboard` somebody set, are expected).
M.ALREADY_RAN = "the clipboard provider already ran"

---A `g:clipboard` provider whose `+` and `*` are two stores in this process. `copy` receives the lines and
---the register type the editor hands a provider; `paste` answers `[lines, regtype]`, so a linewise or
---blockwise yank comes back as it went in.
---@return table provider
function M.provider()
  ---@type table<string, { [1]: string[], [2]: string }>
  local store = { ["+"] = { {}, "v" }, ["*"] = { {}, "v" } }
  local copy, paste = {}, {}
  for _, reg in ipairs({ "+", "*" }) do
    copy[reg] = function(lines, regtype)
      store[reg] = {
        vim.deepcopy(type(lines) == "table" and lines or {}),
        type(regtype) == "string" and regtype or "v",
      }
    end
    paste[reg] = function()
      return { vim.deepcopy(store[reg][1]), store[reg][2] }
    end
  end
  return { name = M.NAME, copy = copy, paste = paste, cache_enabled = 0 }
end

---What `g:clipboard` of a child names, for `M.outside`: a text, the programs of a table that runs commands, or nil. Only
---the variable is read; the provider reads it at the first use of `+` or `*`, not now.
M.READ = [[
local c = vim.g.clipboard
if type(c) ~= "table" then
  return type(c) == "string" and c or nil
end
local words = {}
for _, op in ipairs({ "copy", "paste" }) do
  for _, reg in ipairs({ "+", "*" }) do
    local cmd = type(c[op]) == "table" and c[op][reg] or nil
    if type(cmd) == "table" then
      cmd = cmd[1]
    end
    words[#words + 1] = type(cmd) == "string" and cmd:match("%S+") or nil
  end
end
return words
]]

---Programs of a clipboard besides those of `testing.guard.state`.
local MORE = { "waycopy", "waypaste", "wayclip", "putclip", "getclip", "clip", "tmux" }

---The provider outside the child that its `g:clipboard` names, nil for the fake and for a stand-in of the project. A
---text is always one of Neovim's own; a table is one when it runs a known clipboard program (functions and other
---programs are most likely a recorder of the sheet).
---@param read any What `M.READ` returned.
---@return string|nil
function M.outside(read)
  if type(read) == "string" then
    return read ~= "" and read or nil
  end
  local known = require("testing.guard.state").CLIPBOARD_PROVIDERS
  for _, word in ipairs(type(read) == "table" and read or {}) do
    local name = tostring(word):gsub("\\", "/"):match("[^/]*$"):lower()
    if
      known[name]
      or known[name .. ".exe"]
      or vim.tbl_contains(MORE, (name:gsub("%.exe$", "")))
    then
      return name
    end
  end
  return nil
end

---Install the provider in this editor, when it is a throwaway one and nobody decided before.
---@param opts? { throwaway?: boolean } `throwaway`: the caller knows that this editor is one, a UI is no sign of the user.
---@return boolean installed
---@return string|nil why When not installed: the reason.
function M.install(opts)
  if vim.g.clipboard ~= nil then
    return false, "g:clipboard is set"
  end
  if vim.g.loaded_clipboard_provider ~= nil then
    return false, M.ALREADY_RAN
  end
  if not (opts and opts.throwaway) and #vim.api.nvim_list_uis() > 0 then
    return false, "the editor has a UI"
  end
  vim.g.clipboard = M.provider()
  return true, nil
end

return M
