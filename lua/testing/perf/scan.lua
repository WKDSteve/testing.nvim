---@module 'testing.perf.scan'
---@brief The places in a repository's Lua that start a process: what a `testing perf` run should reach.
---@description
--- A line scan of `lua/` and `plugin/` (no parser): a line that calls one of the primitives (`vim.system`,
--- `vim.fn.system`/`systemlist`, `jobstart`, `termopen`, `uv.spawn`, `io.popen`, `os.execute`, `vim.lsp.start`, also
--- handed to `pcall` as a value, also wrapped over two lines) or a function of lib.nvim that starts a process is a
--- **site**. Which functions of lib.nvim those are is computed per function (`spawning_modules`): a top-level function
--- whose body calls a primitive, or a function of its own module or of a required one that does (a fixpoint).
--- Comment lines and the text after `--` are left out.
---
--- It is a heuristic on purpose: it finds the candidates, the run proves which were reached. A site is **covered**
--- when a start of the run has it as its `site` or `origin` (`testing.perf.trace`), compared as `file:line` relative
--- to the root. A helper whose call spans lines is reached on the line the call starts, which is the line this scan
--- sees. A definition (`function M.spawn(...)`) is no site: the call inside the wrapper is.

local text_util = require("testing.report.util")
local testing_paths = require("testing.paths")
local M = {}

---The lines of a file as `f:lines()` gives them: split on "\n", a "\r" before it stays, a last line without a line
---break counts, a final line break adds no empty line. nil when the file cannot be read.
---@param path string
---@return string[]|nil
function M.file_lines(path)
  local text = require("lib.nvim.fs.read")(path)
  if not text then
    return nil
  end
  local lines, pos, len = {}, 1, #text
  while pos <= len do
    local nl = text:find("\n", pos, true)
    if not nl then
      lines[#lines + 1] = text:sub(pos)
      break
    end
    lines[#lines + 1] = text:sub(pos, nl - 1)
    pos = nl + 1
  end
  return lines
end

---@class Testing.Perf.Site
---@field file string relative to the root, `/` separators
---@field line integer
---@field what string the name that matched
---@field text string the line, trimmed and cut
---@field span? integer lines the site covers (2 for a call wrapped onto the next line)
---@field tail_local? boolean the tail call's function is local: only an unqualified call in its own file reaches it
---@field conditional? string the library function starts only on some paths (why): an unreached site is not counted
---@field tail_fn? string a tail call (`return f(...)`): the name of the function around it; its frame is gone at run
---time, so the site counts as reached when a caller of that function is on a start's stack

---The primitives: a line with one of them starts a process itself.
M.PATTERNS = {
  { "vim%.system%s*%(", "vim.system" },
  { "vim%.fn%.systemlist%s*%(", "vim.fn.systemlist" },
  { "vim%.fn%.system%s*%(", "vim.fn.system" },
  { "jobstart%s*%(", "jobstart" },
  { "termopen%s*%(", "termopen" },
  { "%f[%w_]uv%.spawn%s*%(", "uv.spawn" },
  { "%f[%w_]loop%.spawn%s*%(", "uv.spawn" },
  { "io%.popen%s*%(", "io.popen" },
  { "os%.execute%s*%(", "os.execute" },
  { "vim%.lsp%.start%s*%(", "vim.lsp.start" },
  -- a primitive handed to pcall as a value: `pcall(vim.system, argv)`, `pcall(fn.jobstart, cmd, opts)`
  { "x?pcall%s*%(%s*[%w_.]*%.system%s*[,%)]", "pcall(system)" },
  { "x?pcall%s*%(%s*[%w_.]*%.systemlist%s*[,%)]", "pcall(systemlist)" },
  { "x?pcall%s*%(%s*[%w_.]*jobstart%s*[,%)]", "pcall(jobstart)" },
  { "x?pcall%s*%(%s*[%w_.]*termopen%s*[,%)]", "pcall(termopen)" },
  { "x?pcall%s*%(%s*[%w_.]*%f[%w_]uv%.spawn%s*[,%)]", "pcall(uv.spawn)" },
  { "x?pcall%s*%(%s*io%.popen%s*[,%)]", "pcall(io.popen)" },
  { "x?pcall%s*%(%s*os%.execute%s*[,%)]", "pcall(os.execute)" },
}

M.DIRS = { "lua", "plugin" }

---Ex commands that start a process (`:terminal`, `:make`, `:grep`), by every abbreviation Vim accepts; `!` (a shell
---command, a filter, `:r !`, `:w !`) is found apart.
M.EX_STARTS = {
  ter = "terminal",
  term = "terminal",
  termi = "terminal",
  termin = "terminal",
  termina = "terminal",
  terminal = "terminal",
  mak = "make",
  make = "make",
  lmak = "make",
  lmake = "make",
  gr = "grep",
  gre = "grep",
  grep = "grep",
  lgr = "grep",
  lgre = "grep",
  lgrep = "grep",
  grepa = "grep",
  grepadd = "grep",
  lgrepa = "grep",
  lgrepadd = "grep",
}

---Modifiers in front of an Ex command (`silent !x`, `botright vsplit | terminal`).
M.EX_MODIFIERS = {
  "sil!?",
  "silent!?",
  "noa",
  "noautocmd",
  "keepalt",
  "keepj",
  "keepjumps",
  "lockmarks",
  "keepmarks",
  "keeppatterns",
  "vert",
  "vertical",
  "hor",
  "horizontal",
  "bo",
  "botright",
  "to",
  "topleft",
  "abo",
  "aboveleft",
  "bel",
  "belowright",
  "tab",
  "%d*tab",
}

---What an Ex command line starts: `terminal`, `make`, `grep`, `!`, or nil. Each part between `|` counts (a `!` takes
---the rest of the line).
---@param ex string
---@return string|nil
function M.ex_kind(ex)
  for part in (ex .. "|"):gmatch("([^|]*)|") do
    local c = part:gsub("^[%s:]+", "")
    local stripped = true
    while stripped do
      stripped = false
      for _, m in ipairs(M.EX_MODIFIERS) do
        local rest = c:match("^" .. m .. "%s+(.*)$")
        if rest then
          c, stripped = rest, true
          break
        end
      end
    end
    -- a range in front (`%!sort`, `'<,'>!fmt`, `1,5!x`), then `!`; `r !x`, `w !x`
    if c:match("^[%%%d,.;$'<>+%-]*%s*!") or c:match("^r%a*%s*!") or c:match("^w%a*%s*!") then
      if not c:match("^[%a]+!") then -- `w!` / `q!` force, not a shell
        return "!"
      end
    end
    local word = c:match("^(%a+)")
    if word and M.EX_STARTS[word] then
      return M.EX_STARTS[word]
    end
  end
  return nil
end

---What a line starts through an Ex command, or nil: `vim.cmd("terminal")`, `vim.cmd([[!make]])`, `vim.cmd "grep x"`,
---`vim.api.nvim_command("...")`, `vim.cmd.terminal()`, `vim.cmd({ cmd = "make" })`. Looks at the text of the string, so
---it runs on the code before its strings are blanked.
---@param code string
---@return string|nil what `vim.cmd(terminal)`, `vim.cmd(!)`, ...
function M.ex_start(code)
  local fn = code:match("vim%.cmd%.([%a]+)%s*%(")
  if fn and M.EX_STARTS[fn] then
    return ("vim.cmd(%s)"):format(M.EX_STARTS[fn])
  end
  local table_cmd = code:match("vim%.cmd%s*%(%s*{.-%f[%w_]cmd%s*=%s*[\"']([%a!]+)[\"']")
  if table_cmd then
    local kind = table_cmd == "!" and "!" or M.EX_STARTS[table_cmd]
    if kind then
      return ("vim.cmd(%s)"):format(kind)
    end
  end
  for _, call in ipairs({ "vim%.cmd", "nvim_command", "vim%.api%.nvim_exec2?" }) do
    local texts = {}
    -- a quoted string (`vim.cmd("x")`, `vim.cmd 'x'`) and a long one (`vim.cmd([[x]])`, to its end or the line's)
    for quote, rest in code:gmatch(call .. "%s*%(?%s*([\"'])(.*)") do
      texts[#texts + 1] = rest:match("^(.-)" .. quote) or rest
    end
    for rest in code:gmatch(call .. "%s*%(?%s*%[=*%[(.*)") do
      texts[#texts + 1] = rest:match("^(.-)%]=*%]") or rest
    end
    for _, text in ipairs(texts) do
      local kind = M.ex_kind(text)
      if kind then
        return ("vim.cmd(%s)"):format(kind)
      end
    end
  end
  return nil
end

---Why a clipboard access is only a hint: Neovim's clipboard provider starts a program for `+` and `*` only when the
---machine's provider is one (win32yank, pbcopy, xclip, wl-copy; not `g:clipboard` with Lua functions, not OSC 52).
M.CLIPBOARD_LITERAL =
  "starts a program only through a clipboard provider that runs one (win32yank, pbcopy, xclip)"
M.CLIPBOARD_VARIABLE =
  "register from a variable: starts a program only when it is + or * and the provider runs one"

---A register access that may start the clipboard provider, or nil: `vim.fn.getreg("+")`, `fn.setreg("*", x)`,
---`pcall(vim.fn.getreg, name)`, `vim.cmd('normal! "+y')`. A register named by a literal other than `+`/`*` (or no
---register) is none; one named by a variable is a hint. Returns the call and why it is only conditional.
---@param code string the code of the line, strings kept
---@param tables? table<string, boolean> names of `vim.fn` in the file (`local fn = vim.fn`)
---@return string|nil what, string|nil why
function M.clipboard(code, tables)
  -- most lines have neither: skip the string blanking (it runs on every line without a site)
  if not code:find("etreg", 1, true) and not code:find("norm", 1, true) then
    return nil
  end
  local bare = M.strip_strings(code)
  local args = {}
  for _, fn in ipairs({ "getreg", "setreg" }) do
    -- `vim.fn.getreg(` / `fn.getreg(`: the first argument up to `,` or `)`
    local from = 1
    while true do
      local s, e, prefix = bare:find("%f[%w_]([%w_]+)%." .. fn .. "%s*%(", from)
      if not s then
        break
      end
      if prefix == "fn" or (tables or {})[prefix] then
        args[#args + 1] = { fn, vim.trim(code:sub(e + 1):match("^([^,%)]*)")) }
      end
      from = e + 1
    end
    -- handed to pcall: `pcall(vim.fn.getreg, name)`, `pcall(fn.setreg, "+", lines)`
    local s, e = bare:find("x?pcall%s*%(%s*[%w_.]*%f[%w_]fn%." .. fn .. "%s*,")
    if s then
      args[#args + 1] = { fn, vim.trim(code:sub(e + 1):match("^([^,%)]*)")) }
    end
  end
  local hint
  for _, a in ipairs(args) do
    local fn, arg = a[1], a[2]
    local lit = arg:match("^[\"']([^\"']*)[\"']$") or arg:match("^%[%[(.-)%]%]$")
    if lit == "+" or lit == "*" then
      return ("clipboard %s(%s)"):format(fn, lit), M.CLIPBOARD_LITERAL
    elseif not lit and arg ~= "" and not arg:match("^%d+$") then
      hint = hint or { ("clipboard %s(%s)"):format(fn, arg), M.CLIPBOARD_VARIABLE }
    end
  end
  -- a Normal-mode command on a clipboard register inside an Ex command: `normal! "+y`, `norm "*p`
  for _, call in ipairs({ "vim%.cmd", "nvim_command", "vim%.api%.nvim_exec2?" }) do
    if bare:find(call) then
      local reg = code:match(call .. '.-norm%a*!?%s+\\?["]([%+%*])')
      if reg then
        return ("clipboard normal(%s)"):format(reg), M.CLIPBOARD_LITERAL
      end
    end
  end
  if hint then
    return hint[1], hint[2]
  end
  return nil
end

---A comment in a library above a function that starts a process only on some paths (an option, a data path, a
---factory whose object starts later, a fallback): `-- testing-perf: conditional: only without silent = true`.
---An unreached call of it is listed apart, not as a gap of the sheets.
M.CONDITIONAL = "^%s*%-%-+%s*testing%-perf:%s*conditional:?%s*(.-)%s*$"
---Files read at most (a vendored tree must not make the scan endless).
M.MAX_FILES = 5000

---The code part of a line: nil for a comment line, the text before a `--` that is not inside a string otherwise.
---@param line string
---@return string|nil
function M.code_of(line)
  local trimmed = vim.trim(line)
  if trimmed == "" or trimmed:sub(1, 2) == "--" then
    return nil
  end
  -- cut at the first `--` outside a quoted string (good enough for one line; long strings are not followed)
  local quote
  local i = 1
  while i <= #line do
    local c = line:sub(i, i)
    if quote then
      if c == "\\" then
        i = i + 1
      elseif c == quote then
        quote = nil
      end
    elseif c == '"' or c == "'" then
      quote = c
    elseif c == "-" and line:sub(i + 1, i + 1) == "-" then
      return line:sub(1, i - 1)
    end
    i = i + 1
  end
  return line
end

---A line with the contents of its string literals blanked (the quotes stay): `"vim.system() failed"` in a message is
---no call.
---@param code string
---@return string
function M.strip_strings(code)
  local out, quote, i = {}, nil, 1
  while i <= #code do
    local c = code:sub(i, i)
    if quote then
      if c == "\\" then
        out[#out + 1] = "  "
        i = i + 1
      elseif c == quote then
        quote = nil
        out[#out + 1] = c
      else
        out[#out + 1] = " "
      end
    else
      if c == '"' or c == "'" then
        quote = c
      end
      out[#out + 1] = c
    end
    i = i + 1
  end
  return table.concat(out)
end

---The alias a line binds to a module: `local git = require("m")` or `local ok, git = pcall(require, "m")`.
---@param code string
---@return string|nil alias, string|nil module
function M.alias_of(code)
  local alias, name =
    code:match("local%s+([%w_]+)%s*=%s*require%s*%(?%s*[\"']([%w_%.@%-]+)[\"']%s*%)?%s*$")
  if alias then
    return alias, name
  end
  return code:match(
    "local%s+[%w_]+%s*,%s*([%w_]+)%s*=%s*pcall%s*%(%s*require%s*,%s*[\"']([%w_%.@%-]+)[\"']"
  )
end

---An alias handed on to another name: `x = mod` or `local x = mod` after `local ok, mod = pcall(require, "m")` (the
---soft dependency of gopath.nvim: `local x; do local ok, mod = pcall(require, ...); if ok then x = mod end end`, then
---`x(path)`). Adds `x` to `aliases` with the module of `mod`, until nothing new comes (a chain).
---@param lines string[]
---@param aliases table<string, string> alias -> module, filled in place
function M.rebound(lines, aliases)
  local changed = true
  local rounds = 0
  while changed and rounds < 5 do
    changed, rounds = false, rounds + 1
    for _, line in ipairs(lines) do
      local code = M.code_of(line)
      if code then
        local lhs, rhs = code:match("^%s*local%s+([%w_]+)%s*=%s*([%w_]+)%s*$")
        if not lhs then
          lhs, rhs = code:match("^%s*([%w_]+)%s*=%s*([%w_]+)%s*$")
        end
        if lhs and rhs and lhs ~= rhs and aliases[rhs] and not aliases[lhs] then
          aliases[lhs] = aliases[rhs]
          changed = true
        end
      end
    end
  end
end

---The names a file gives `vim.fn` and its process functions: `local fn = vim.fn` (`tables.fn`: `fn.system(` and
---`fn.systemlist(` start a process) and `local system = vim.fn.system` (`funcs.system = "vim.fn.system"`: `system(`
---does). The patterns of `M.PATTERNS` know `vim.fn.system(` only in full (mdview.nvim, reposcope.nvim).
---@param lines string[]
---@return { tables: table<string, boolean>, funcs: table<string, string> }
function M.vim_fn_aliases(lines)
  local out = { tables = {}, funcs = {} }
  for _, line in ipairs(lines) do
    local code = M.code_of(line)
    if code then
      local tbl = code:match("^%s*local%s+([%w_]+)%s*=%s*vim%.fn%s*$")
      if tbl then
        out.tables[tbl] = true
      end
      local name, fn = code:match("^%s*local%s+([%w_]+)%s*=%s*vim%.fn%.(system[%w]*)%s*$")
      if name and (fn == "system" or fn == "systemlist") then
        out.funcs[name] = "vim.fn." .. fn
      end
      -- `local system = vim.system`, `local system = (opts.system or vim.system)`, `... = a or vim.system`
      local sys = code:match("^%s*local%s+([%w_]+)%s*=%s*vim%.system%s*$")
        or code:match("^%s*local%s+([%w_]+)%s*=%s*%(?[%w_.%s]-%f[%w_]or%s+vim%.system%s*%)?%s*$")
      if sys then
        out.funcs[sys] = "vim.system"
      end
    end
  end
  return out
end

---What a line starts, or nil: a primitive, a call on an alias of a spawning module (`git.run_async(`), a call on
---such a module required in place (`require("lib.nvim.git").run_async(`).
---@param line string
---@param ctx? { aliases?: table<string, string>, spawning?: table<string, table<string, boolean>>, funcs?: table<string, string>, fields?: table<string, string>, tables?: table<string, boolean> }
---@return string|nil what
function M.match(line, ctx)
  local code = M.code_of(line)
  if not code then
    return nil
  end
  -- a definition (`function M.spawn(`, `local function jobstart(`) is no call: its signature is left out
  code =
    code:gsub("^%s*local%s+function%s+[%w_]+%s*%b()", ""):gsub("^%s*function%s+[%w_.:]+%s*%b()", "")
  local bare = M.strip_strings(code)
  for _, p in ipairs(M.PATTERNS) do
    if bare:find(p[1]) then
      return p[2]
    end
  end
  local ex = M.ex_start(code)
  if ex then
    return ex
  end
  if not ctx then
    return nil
  end
  -- `vim.fn` under a name of the file (`M.vim_fn_aliases`): `fn.system(`, `fn.systemlist(`
  for tbl in pairs(ctx.tables or {}) do
    local t = tbl:gsub("%p", "%%%0")
    for _, fn in ipairs({ "systemlist", "system" }) do
      if bare:find("%f[%w_.:]" .. t .. "%." .. fn .. "%s*%(") then
        return "vim.fn." .. fn
      end
    end
  end
  -- a spawning function bound to a name of the plugin: `local resolve = path.resolve` -> `resolve(`, a field
  -- `M.request = helper.request` -> `.request(` / `:request(`
  for name, what in pairs(ctx.funcs or {}) do
    if bare:find("%f[%w_]" .. name .. "%s*%(") and not bare:find("[%.:]" .. name .. "%s*%(") then
      return what
    end
    -- the name handed to pcall as a value: `pcall(system, argv, ...)`
    if bare:find("x?pcall%s*%(%s*" .. name .. "%s*[,%)]") then
      return what
    end
  end
  for key, what in pairs(ctx.fields or {}) do
    -- `M.request = helper.request`: a call `M.request(` / `M:request(` on that table, not `client:request(`
    local tbl, name = key:match("^([%w_]+)%.([%w_]+)$")
    if tbl and bare:find("%f[%w_]" .. tbl .. "[%.:]" .. name .. "%s*%(") then
      return what
    end
  end
  local spawning = ctx.spawning or {}
  for name, rest in code:gmatch("require%s*%(?%s*[\"']([%w_%.@%-]+)[\"']%s*%)?%s*([%.%(:][^%)]*)") do
    -- `require("m").f(` (f starts a process) or `require("m")(` (the module is callable and does); a field read
    -- (`require("m").f` alone) is no call
    local fns = spawning[name]
    if fns then
      local fn = rest:match("^[%.:]([%w_]+)%s*%(")
      if (fn and fns[fn]) or (rest:match("^%(") and fns.__call) then
        return name .. (fn and ("." .. fn) or "")
      end
    end
  end
  for alias, mod in pairs(ctx.aliases or {}) do
    local fns = spawning[mod] or {}
    local a = alias:gsub("%p", "%%%0")
    -- `git.run_async(` when run_async starts a process; `open_default(` when the module is callable and does
    for fn in bare:gmatch("%f[%w_]" .. a .. "[%.:]([%w_]+)%s*%(") do
      if fns[fn] then
        return mod .. "." .. fn
      end
    end
    -- handed to pcall as a value: `pcall(curl.fetch_json, url, opts, cb)` (ai.nvim's transport)
    for fn in bare:gmatch("x?pcall%s*%(%s*" .. a .. "%.([%w_]+)%s*[,%)]") do
      if fns[fn] then
        return mod .. "." .. fn
      end
    end
    if fns.__call and bare:find("%f[%w_]" .. a .. "%s*%(") then
      return mod
    end
  end
  return nil
end

---Whether a line is a tail call: `return f(...)`, also after a signature on the same line.
---@param line string
---@return boolean
function M.is_tail(line)
  local code = M.code_of(line)
  if not code then
    return false
  end
  code =
    code:gsub("^%s*local%s+function%s+[%w_]+%s*%b()", ""):gsub("^%s*function%s+[%w_.:]+%s*%b()", "")
  local rest = code:match("^%s*return%s+(.*)$")
  if not rest then
    return false
  end
  -- the returned expression must be one call: `return f(args)`. A chain (`f(x):wait()`: the method is the tail call
  -- and the site keeps its frame) or an operator (`cmd and f(cmd)`) is none. `require("m").f(` is one callee.
  rest = M.strip_strings((rest:gsub("require%s*%(?%s*[\"'][^\"']*[\"']%s*%)?", "require_m")))
  local callee, after = rest:match("^([%w_%.:]+)%s*%b()(.*)$")
  if not callee then
    -- a call whose arguments go on over the next lines: nothing after it can be seen on this one
    return rest:match("^[%w_%.:]+%s*%(") ~= nil and not rest:find("%b()")
  end
  after = after:gsub("%s*end%s*$", "")
  return after:match("^%s*;?%s*$") ~= nil
end

---The module name of a file below `lua/`: `lua/lib/nvim/git/init.lua` -> `lib.nvim.git`.
---@param rel string
---@return string|nil
function M.module_of(rel)
  local inner = rel:match("^lua/(.+)%.lua$")
  if not inner then
    return nil
  end
  inner = inner:gsub("/init$", "")
  return (inner:gsub("/", "."))
end

local spawning_cache = {}

---A line joined with the next when a call is wrapped after `(` or after `vim` (stylua's `vim\n.system(`).
---@param lines string[]
---@param n integer
---@return string
function M.joined(lines, n)
  local line = lines[n]
  local nxt = lines[n + 1]
  if nxt and (line:match("%(%s*$") or line:match("%f[%w_]vim%s*$")) then
    return (line:gsub("%s+$", "")) .. vim.trim(nxt)
  end
  return line
end

---The top-level functions of a file (stylua: a definition at column 0, its `end` at column 0) with what their bodies
---call. `exported` are the names the module returns (`function M.x`, `M.x = function`, `M.x = local_fn`).
---@param lines string[]
---@return { fns: table<string, { direct: boolean, locals: table<string, boolean>, ext: { mod: string, fn: string }[] }>, exported: table<string, string>, callable: string|nil }
local function analyse(lines)
  local aliases, modvar = {}, "M"
  for i = #lines, 1, -1 do
    local r = lines[i]:match("^return%s+([%w_]+)%s*$")
    if r then
      modvar = r
      break
    end
  end
  for _, line in ipairs(lines) do
    local code = M.code_of(line)
    if code then
      local alias, name = M.alias_of(code)
      if alias then
        aliases[alias] = name
      end
    end
  end
  M.rebound(lines, aliases)
  local mv = modvar:gsub("%p", "%%%0")
  local fn_al = M.vim_fn_aliases(lines)
  local fn_ctx = { tables = fn_al.tables, funcs = fn_al.funcs }
  local fns, exported, callable = {}, {}, nil
  local cur
  -- `-- testing-perf: conditional: <why>` in the comments right above a definition (`M.CONDITIONAL`)
  local pending
  for n, line in ipairs(lines) do
    local mark = line:match(M.CONDITIONAL)
    if mark then
      pending = vim.trim(mark) ~= "" and vim.trim(mark) or "starts a process only sometimes"
    end
    local exp = line:match("^function%s+" .. mv .. "[%.:]([%w_]+)%s*%(")
      or line:match("^" .. mv .. "%.([%w_]+)%s*=%s*function%s*%(")
    local loc = line:match("^local%s+function%s+([%w_]+)%s*%(")
      or line:match("^local%s+([%w_]+)%s*=%s*function%s*%(")
    if line:match("^return%s+function%s*%(") then
      loc, callable = "__call", "__call"
    end
    local body
    if exp or loc then
      local key = exp and ("." .. exp) or loc
      cur = { direct = false, locals = {}, ext = {}, cond = pending }
      fns[key] = cur
      if exp then
        exported[exp] = key
      end
      -- what follows the signature on the same line (`function M.go(a) return vim.system(a) end`)
      body = line:gsub("^.-%b()", "", 1)
    elseif line == "end" or line:match("^end[%s%)]") then
      cur = nil
    elseif cur then
      body = M.joined(lines, n)
    end
    if not mark and not line:match("^%s*%-%-") then
      pending = nil -- only the comment block right above a definition carries it
    end
    if cur and body then
      local code = M.code_of(body)
      if code then
        for _, p in ipairs(M.PATTERNS) do
          if code:find(p[1]) then
            cur.direct = true
          end
        end
        if not cur.direct and M.ex_start(code) then
          cur.direct = true
        end
        -- `vim.fn` under a name of the file (`local fn = vim.fn`, `local system = vim.fn.system`)
        if not cur.direct and M.match(body, fn_ctx) then
          cur.direct = true
        end
        local bare = M.strip_strings(code)
        for at, fname in bare:gmatch("()%f[%w_]([%w_]+)%s*%(") do
          local before = at > 1 and bare:sub(at - 1, at - 1) or ""
          if before ~= "." and before ~= ":" then
            cur.locals[fname] = true
          end
        end
        for fname in code:gmatch("%f[%w_]" .. mv .. "[%.:]([%w_]+)%s*%(") do
          cur.locals["." .. fname] = true
        end
        for alias, fname in code:gmatch("%f[%w_]([%w_]+)[%.:]([%w_]+)%s*%(") do
          if aliases[alias] then
            cur.ext[#cur.ext + 1] = { mod = aliases[alias], fn = fname }
          end
        end
        for mod, fname in
          code:gmatch("require%s*%(?%s*[\"']([%w_%.@%-]+)[\"']%s*%)?%s*[%.:]([%w_]+)%s*%(")
        do
          cur.ext[#cur.ext + 1] = { mod = mod, fn = fname }
        end
      end
      if (exp or loc) and line:match("%send%s*$") then
        cur = nil -- a definition on one line
      end
    end
    -- `M.x = helper`: an export of a local function
    local ex, target = line:match("^" .. mv .. "%.([%w_]+)%s*=%s*([%w_]+)%s*$")
    if ex and target ~= "function" then
      exported[ex] = target
    end
    -- a re-export: `M.x = require("m").f`, `M.x = alias.f`
    local rx, rmod, rfn = line:match(
      "^" .. mv .. "%.([%w_]+)%s*=%s*require%s*%(?%s*[\"']([%w_%.@%-]+)[\"']%s*%)?%.([%w_]+)%s*$"
    )
    if not rx then
      local ralias
      rx, ralias, rfn = line:match("^" .. mv .. "%.([%w_]+)%s*=%s*([%w_]+)%.([%w_]+)%s*$")
      rmod = ralias and aliases[ralias]
    end
    if rx and rmod then
      fns["=" .. rx] = { direct = false, locals = {}, ext = { { mod = rmod, fn = rfn } } }
      exported[rx] = "=" .. rx
    end
  end
  -- a module that returns a table: `return { run = run, find = M.find }` (on one line or over several)
  for i = #lines, 1, -1 do
    if lines[i]:match("^return%s*{") then
      local text = {}
      for j = i, #lines do
        text[#text + 1] = lines[j]
        if lines[j]:match("}%s*$") then
          break
        end
      end
      for k, v in table.concat(text, " "):gmatch("([%w_]+)%s*=%s*([%w_%.]+)%s*[,}]") do
        if v ~= "function" then
          local tbl, f = v:match("^([%w_]+)%.([%w_]+)$")
          if tbl == modvar then
            exported[k] = exported[f] or ("." .. f)
          elseif tbl and aliases[tbl] then
            fns["=" .. k] =
              { direct = false, locals = {}, ext = { { mod = aliases[tbl], fn = f } } }
            exported[k] = "=" .. k
          elseif not tbl then
            exported[k] = v
          end
        end
      end
      break
    end
  end
  return { fns = fns, exported = exported, callable = callable }
end

---The functions of a library's modules that start processes: `spawning[module][fn] = true` (`__call` for a callable
---module). A function spawns when its body calls a primitive, a spawning function of its own module, or one of a
---required module (a fixpoint). A function that starts only on some paths (`-- testing-perf: conditional: <why>`
---above its definition, or one that spawns only through such a function) has the reason instead of `true`.
---Cached per root for the life of this editor.
---@param lib_root string
---@return table<string, table<string, true|string>>
function M.spawning_modules(lib_root)
  lib_root = testing_paths.norm(lib_root):gsub("/+$", "")
  if spawning_cache[lib_root] then
    return spawning_cache[lib_root]
  end
  local mods = {}
  for _, rel in ipairs(M.lua_files(lib_root, { "lua" })) do
    local mod = M.module_of(rel)
    if mod and not mod:find("@", 1, true) then
      local lines = M.file_lines(lib_root .. "/" .. rel)
      if lines then
        mods[mod] = analyse(lines)
      end
    end
  end
  -- spawns[mod][key]: key is a local name or "." .. exported name
  local spawns = {}
  for mod, a in pairs(mods) do
    spawns[mod] = {}
    for key, fn in pairs(a.fns) do
      if fn.direct then
        spawns[mod][key] = true
      end
    end
  end
  local function exported_spawns(mod, fname)
    local a = mods[mod]
    if not a then
      return false
    end
    local key = a.exported[fname]
    return key ~= nil and spawns[mod][key] == true
  end
  for _ = 1, 10000 do -- monotone: it ends when nothing grows (the bound only guards a mistake)
    local grew = false
    for mod, a in pairs(mods) do
      for key, fn in pairs(a.fns) do
        if not spawns[mod][key] then
          local yes = false
          for name in pairs(fn.locals) do
            local target = name
            if name:sub(1, 1) == "." then
              target = a.exported[name:sub(2)] or name
            end
            if spawns[mod][target] then
              yes = true
              break
            end
          end
          if not yes then
            for _, e in ipairs(fn.ext) do
              if exported_spawns(e.mod, e.fn) then
                yes = true
                break
              end
            end
          end
          if yes then
            spawns[mod][key], grew = true, true
          end
        end
      end
    end
    if not grew then
      break
    end
  end
  -- strong[mod][key]: starts on every path the scan can see, i.e. without a function marked conditional on the way
  -- (`-- testing-perf: conditional: <why>`); a spawning function that is not strong is conditional, with the reason
  -- of the marked function it goes through
  local strong, why = {}, {}
  for mod, a in pairs(mods) do
    strong[mod], why[mod] = {}, {}
    for key, fn in pairs(a.fns) do
      if fn.cond then
        why[mod][key] = fn.cond
      elseif fn.direct then
        strong[mod][key] = true
      end
    end
  end
  local function callees(mod, a, fn)
    local out = {}
    for name in pairs(fn.locals) do
      local target = name
      if name:sub(1, 1) == "." then
        target = a.exported[name:sub(2)] or name
      end
      out[#out + 1] = { mod, target }
    end
    for _, e in ipairs(fn.ext) do
      local ea = mods[e.mod]
      local key = ea and ea.exported[e.fn]
      if key then
        out[#out + 1] = { e.mod, key }
      end
    end
    return out
  end
  for _ = 1, 10000 do
    local grew = false
    for mod, a in pairs(mods) do
      for key, fn in pairs(a.fns) do
        if spawns[mod][key] and not fn.cond then
          for _, c in ipairs(callees(mod, a, fn)) do
            local cm, ck = c[1], c[2]
            if not strong[mod][key] and strong[cm] and strong[cm][ck] then
              strong[mod][key], grew = true, true
            end
            if not why[mod][key] and why[cm] and why[cm][ck] then
              why[mod][key], grew = why[cm][ck], true
            end
          end
        end
      end
    end
    if not grew then
      break
    end
  end
  local function value(mod, key)
    if not spawns[mod][key] then
      return nil
    end
    if strong[mod][key] then
      return true
    end
    return why[mod][key] or "starts a process only sometimes"
  end
  local out = {}
  for mod, a in pairs(mods) do
    local fns
    for ex, key in pairs(a.exported) do
      local v = value(mod, key)
      if v then
        fns = fns or {}
        fns[ex] = v
      end
    end
    if a.callable and spawns[mod].__call then
      fns = fns or {}
      fns.__call = value(mod, "__call")
    end
    out[mod] = fns
  end
  spawning_cache[lib_root] = out
  return out
end

---@param root string
---@param dirs? string[] default `M.DIRS`
---@return string[] files relative to the root
function M.lua_files(root, dirs)
  local out = {}
  for _, dir in ipairs(dirs or M.DIRS) do
    local base = root .. "/" .. dir
    if vim.uv.fs_stat(base) then
      for name, kind in testing_paths.dir(base, { depth = 20 }) do
        if kind == "file" and name:match("%.lua$") then
          out[#out + 1] = dir .. "/" .. name:gsub("\\", "/")
          if #out >= M.MAX_FILES then
            return out
          end
        end
      end
    end
  end
  table.sort(out)
  return out
end

---The sites of a repository. `spawning` (`spawning_modules` of lib.nvim) adds the calls into the library.
---@param root string
---@param spawning? table<string, table<string, true|string>>
---@return Testing.Perf.Site[]
function M.sites(root, spawning)
  root = testing_paths.norm(root):gsub("/+$", "")
  local out = {}
  for _, rel in ipairs(M.lua_files(root)) do
    local lines = M.file_lines(root .. "/" .. rel)
    if lines then
      -- first the aliases of the file: `local git = require("lib.nvim.git")`
      local aliases, funcs, fields = {}, {}, {}
      for _, line in ipairs(lines) do
        local code = M.code_of(line)
        if code then
          local alias, name = M.alias_of(code)
          if alias and spawning and spawning[name] then
            aliases[alias] = name
          end
        end
      end
      M.rebound(lines, aliases)
      -- a spawning function bound to a name: `local x = git.status`, `M.x = git.status`,
      -- `local x = require("m").f` (no call on that line)
      for _, line in ipairs(lines) do
        local code = M.code_of(line)
        if code and spawning then
          local lhs, mod, fn = code:match("^%s*local%s+([%w_]+)%s*=%s*([%w_]+)%.([%w_]+)%s*$")
          local field
          if not lhs then
            local tbl
            tbl, field, mod, fn = code:match("^%s*([%w_]+)%.([%w_]+)%s*=%s*([%w_]+)%.([%w_]+)%s*$")
            field = field and (tbl .. "." .. field)
          end
          local target = mod and aliases[mod]
          if not lhs and not field then
            lhs, target, fn = code:match(
              "^%s*local%s+([%w_]+)%s*=%s*require%s*%(?%s*[\"']([%w_%.@%-]+)[\"']%s*%)?%.([%w_]+)%s*$"
            )
          end
          if target and fn and spawning[target] and spawning[target][fn] then
            if lhs then
              funcs[lhs] = target .. "." .. fn
            elseif field then
              fields[field] = target .. "." .. fn
            end
          end
        end
      end
      local fn_al = M.vim_fn_aliases(lines)
      for name, what in pairs(fn_al.funcs) do
        funcs[name] = funcs[name] or what
      end
      local ctx = {
        aliases = aliases,
        spawning = spawning or {},
        funcs = funcs,
        fields = fields,
        tables = fn_al.tables,
      }
      local fn_name, fn_local -- the function the current line is in (the nearest definition above), and its kind
      for n, line in ipairs(lines) do
        local loc = line:match("^local%s+function%s+([%w_]+)%s*%(")
          or line:match("^local%s+([%w_]+)%s*=%s*function%s*%(")
        local def = loc
          or line:match("^function%s+[%w_.:]-([%w_]+)%s*%(")
          or line:match("^[%w_.]-([%w_]+)%s*=%s*function%s*%(")
        if def then
          fn_name, fn_local = def, loc ~= nil
        end
        local what = M.match(line, ctx)
        local wrapped = false
        local joined = M.joined(lines, n)
        if
          not what
          and joined ~= line
          and M.code_of(line)
          and not M.match(lines[n + 1] or "", ctx)
        then
          -- a call wrapped after `(` or `vim`: only the primitives, on the line where the call starts
          what = M.match(joined)
          wrapped = what ~= nil
        end
        local cond
        if not what then
          -- a register access that may start the clipboard provider: a hint, counted apart like a conditional site
          local code = M.code_of(line)
          if code then
            what, cond = M.clipboard(code, fn_al.tables)
          end
        end
        if what then
          local text = vim.trim(line)
          local cmod, cfn = what:match("^(.*)%.([%w_]+)$")
          local sp = spawning or {}
          if cmod and sp[cmod] and type(sp[cmod][cfn]) == "string" then
            cond = sp[cmod][cfn]
          elseif sp[what] and type(sp[what].__call) == "string" then
            cond = sp[what].__call
          end
          out[#out + 1] = {
            file = rel,
            line = n,
            what = what,
            -- a library function that starts a process only on some paths: unreached, it is no gap of the sheets
            conditional = cond,
            text = #text > 120 and (text_util.cap(text, 117) .. "...") or text,
            -- a wrapped call may be reported on its next line at run time
            span = wrapped and 2 or nil,
            tail_fn = M.is_tail(line) and fn_name or nil,
            tail_local = M.is_tail(line) and fn_name and fn_local or nil,
          }
        end
      end
    end
  end
  return out
end

---`file:line` of a trace place relative to the root, or nil when it lies elsewhere. Case-insensitive on Windows.
---@param place string|nil `C:/x/repo/lua/a.lua:12`
---@param root string
---@param ci? boolean
---@return string|nil
function M.relative(place, root, ci)
  if not place then
    return nil
  end
  local p = place:gsub("\\", "/")
  local r = testing_paths.norm(root):gsub("/+$", "") .. "/"
  local head = p:sub(1, #r)
  if (ci and head:lower() == r:lower()) or head == r then
    return p:sub(#r + 1)
  end
  return nil
end

---A frame in a COPY of the project (`<somewhere>/lua/<mod>/x.lua` outside the root, the same file as the root's
---`lua/<mod>/x.lua`): the root's file. A sheet minit that copies `lua/` and `plugin/` to a temp folder (so that
---`plugin/` writes no `doc/tags` into the checkout) ran the plugin from there, and no site counted as reached
---(color_my_ascii.nvim). Only a file with the same content: another state would put the lines elsewhere. The folder of
---the copy goes into `copies` (for a note), `cache` keeps what was compared.
---@param place string|nil `file:line`
---@param root string
---@param copies table<string, boolean>
---@param cache table<string, string|false>
---@return string|nil rel `lua/<mod>/x.lua:<line>`
function M.copy_relative(place, root, copies, cache)
  if not place then
    return nil
  end
  local p = place:gsub("\\", "/")
  local file, line = p:match("^(.*):(%d+)$")
  if not file then
    return nil
  end
  local base, rel = file:match("^(.*)/(lua/.+)$")
  if not base then
    base, rel = file:match("^(.*)/(plugin/.+)$")
  end
  if not base then
    return nil
  end
  local key = file
  if cache[key] == nil then
    local r = testing_paths.norm(root):gsub("/+$", "")
    local read = require("lib.nvim.fs.read")
    local own = read(r .. "/" .. rel)
    local theirs = own and read(file)
    cache[key] = (own and theirs and own == theirs) and rel or false
    if cache[key] then
      copies[base] = true
    end
  end
  return cache[key] and (cache[key] .. ":" .. line) or nil
end

---The line of a file below the root, or of a file outside it named by its absolute path (cached for one coverage).
local function line_at(cache, root, rel, n)
  if cache[rel] == nil then
    local absolute = rel:match("^%a:/") or rel:sub(1, 1) == "/"
    cache[rel] = M.file_lines(absolute and rel or (root .. "/" .. rel)) or {}
  end
  return cache[rel][n]
end

---Which sites the starts reached: a site is reached when any frame of a start's stack lies on it (its `site`,
---`origin` and every caller up to `MAX_STACK`), or a reach record's (an in-process LSP client); a tail-call site when
---a frame on a stack calls the function it is in.
---@param sites Testing.Perf.Site[]
---@param spawns Testing.Perf.Spawn[]
---@param root string
---@param ci? boolean case-insensitive paths (Windows)
---@param reaches? { stack: string[] }[]
---@param outside? boolean the calls on frames outside the root count too (absolute paths), never as a hit: a library's
---tail-call site is reached through the caller in a consumer (`lib_coverage`)
---@return { covered: Testing.Perf.Site[], missing: Testing.Perf.Site[], conditional?: Testing.Perf.Site[], ratio: number|nil, copies?: string[] }
function M.coverage(sites, spawns, root, ci, reaches, outside)
  local hit, frames = {}, {}
  local seen = {}
  local copies, copy_cache = {}, {}
  local function take(place)
    local rel = M.relative(place, root, ci) or M.copy_relative(place, root, copies, copy_cache)
    if rel and not seen[rel] then
      seen[rel] = true
      hit[ci and rel:lower() or rel] = true
      local file, n = rel:match("^(.*):(%d+)$")
      if file then
        frames[#frames + 1] = { file = file, line = tonumber(n) }
      end
    elseif not rel and outside and place then
      local p = place:gsub("\\", "/")
      local file, n = p:match("^(.*):(%d+)$")
      if file and (file:match("^%a:/") or file:sub(1, 1) == "/") and not seen[p] then
        seen[p] = true
        frames[#frames + 1] = { file = file, line = tonumber(n) }
      end
    end
  end
  for _, s in ipairs(spawns) do
    take(s.site)
    take(s.origin)
    for _, place in ipairs(s.stack or {}) do
      take(place)
    end
  end
  for _, r in ipairs(reaches or {}) do
    for _, place in ipairs(r.stack or {}) do
      take(place)
    end
  end
  -- the calls on the lines of the frames: what a tail-call site needs. An unqualified call (`f(`) reaches a local
  -- function of its own file; a qualified one (`x.f(`, `x:f(`) a field function of the module `x` stands for: an alias
  -- `local x = require("<module>")` of the caller's file, the module table of the caller's own file, or
  -- `require("<module>").f(` in place. `vim.ui.open(` is no call of a plugin's `M.open`.
  local qualified, plain, cache, file_aliases, file_bound = {}, {}, {}, {}, {}
  local base = testing_paths.norm(root):gsub("/+$", "")
  local function aliases_of(file)
    if not file_aliases[file] then
      local t = {}
      line_at(cache, base, file, 1)
      for _, l in ipairs(cache[file] or {}) do
        local c = M.code_of(l)
        if c then
          local a, m = M.alias_of(c)
          if a then
            t[a] = m
          end
        end
      end
      local own = M.module_of(file)
      if own then
        -- the module table of the file itself (`M.f(` inside it), whatever it is called
        for i = #(cache[file] or {}), 1, -1 do
          local r = cache[file][i]:match("^return%s+([%w_]+)%s*$")
          if r then
            t[r] = own
            break
          end
        end
        t.M = t.M or own
      end
      -- names bound to a module function (`local f = require("m").f`, `local f = alias.f`, `require("m")["f"]`):
      -- `f(` is a call of `m.f` (reposcope.nvim's `safe_execute_shell_async`)
      local bound = {}
      for _, l in ipairs(cache[file] or {}) do
        local c = M.code_of(l)
        if c then
          local name, mod, fn = c:match(
            "^%s*local%s+([%w_]+)%s*=%s*require%s*%(?%s*[\"']([%w_%.@%-]+)[\"']%s*%)?%s*%.([%w_]+)%s*$"
          )
          if not name then
            name, mod, fn = c:match(
              "^%s*local%s+([%w_]+)%s*=%s*require%s*%(?%s*[\"']([%w_%.@%-]+)[\"']%s*%)?%s*%[%s*[\"']([%w_]+)[\"']%s*%]%s*$"
            )
          end
          if not name then
            local q
            name, q, fn = c:match("^%s*local%s+([%w_]+)%s*=%s*([%w_]+)%.([%w_]+)%s*$")
            mod = q and t[q]
          end
          if name and mod and fn then
            bound[name] = mod .. "\0" .. fn
          end
        end
      end
      file_aliases[file] = t
      file_bound[file] = bound
    end
    return file_aliases[file], file_bound[file]
  end
  ---The qualified calls of a piece of code of `file` (a frame's line, the body of a reached function): `require("m").f(`,
  ---`alias.f(`, `pcall(alias.f, ...)` (tasks.nvim: `pcall(M.spawn, cmd, ...)`), and a bound name `f(`.
  ---@param file string
  ---@param code string
  ---@param add fun(key: string)
  local function calls_in(file, code, add)
    for mod, name in
      code:gmatch("require%s*%(?%s*[\"']([%w_%.@%-]+)[\"']%s*%)?%s*[%.:]([%w_]+)%s*%(")
    do
      add(mod .. "\0" .. name)
    end
    local bare = M.strip_strings(code)
    local al, bound = aliases_of(file)
    for q, name in bare:gmatch("([%w_]+)[%.:]([%w_]+)%s*%(") do
      if al[q] then
        add(al[q] .. "\0" .. name)
      end
    end
    for q, name in bare:gmatch("x?pcall%s*%(%s*([%w_]+)%.([%w_]+)%s*[,%)]") do
      if al[q] then
        add(al[q] .. "\0" .. name)
      end
    end
    for at, name in bare:gmatch("()%f[%w_]([%w_]+)%s*%(") do
      local before = at > 1 and bare:sub(at - 1, at - 1) or ""
      if before ~= "." and before ~= ":" and bound[name] then
        add(bound[name])
      end
    end
  end
  local pending = {}
  local function add_qualified(key)
    if not qualified[key] then
      qualified[key] = true
      pending[#pending + 1] = key
    end
  end
  for _, fr in ipairs(frames) do
    local text = line_at(cache, base, fr.file, fr.line)
    local code = text and M.code_of(text) or ""
    calls_in(fr.file, code, add_qualified)
    local bare = M.strip_strings(code)
    for at, name in bare:gmatch("()%f[%w_]([%w_]+)%s*%(") do
      local before = at > 1 and bare:sub(at - 1, at - 1) or ""
      if before ~= "." and before ~= ":" then
        plain[fr.file .. "\0" .. name] = true
      end
    end
  end
  -- a facade: a reached module function whose body hands on by a tail call (`function M.play(p) return
  -- require("media.core.play").play(p) end`) has no frame of its own either; what it returns into is reached too
  local rounds = 0
  while #pending > 0 and rounds < 1000 do
    rounds = rounds + 1
    local key = table.remove(pending)
    local mod, fn = key:match("^(.-)%z(.*)$")
    for _, rel in ipairs({
      "lua/" .. mod:gsub("%.", "/") .. ".lua",
      "lua/" .. mod:gsub("%.", "/") .. "/init.lua",
    }) do
      line_at(cache, base, rel, 1)
      local lines = cache[rel] or {}
      for i, l in ipairs(lines) do
        local def = l:match("^function%s+[%w_]+[%.:]([%w_]+)%s*%(")
          or l:match("^[%w_]+%.([%w_]+)%s*=%s*function%s*%(")
        if def == fn then
          -- the body: the definition line after its signature, then up to its `end` at column 0
          local body = { (l:gsub("^.-%b()", "", 1)) }
          if not l:match("%send%s*$") then
            for j = i + 1, math.min(#lines, i + 200) do
              if lines[j] == "end" or lines[j]:match("^end[%s%)]") then
                break
              end
              body[#body + 1] = lines[j]
            end
          end
          for _, b in ipairs(body) do
            local code = M.code_of(b) or ""
            for tail in code:gmatch("return%s+(.*)") do
              calls_in(rel, tail, add_qualified)
            end
          end
        end
      end
    end
  end
  local covered, missing, conditional = {}, {}, {}
  for _, site in ipairs(sites) do
    local reached = false
    if site.tail_fn then
      if site.tail_local then
        reached = plain[site.file .. "\0" .. site.tail_fn] == true
      else
        local mod = M.module_of(site.file)
        reached = mod ~= nil and qualified[mod .. "\0" .. site.tail_fn] == true
      end
    end
    for line = site.line, site.line + (site.span or 1) - 1 do
      local key = ("%s:%d"):format(site.file, line)
      reached = reached or hit[ci and key:lower() or key] == true
    end
    if reached then
      covered[#covered + 1] = site
    elseif site.conditional then
      conditional[#conditional + 1] = site
    else
      missing[#missing + 1] = site
    end
  end
  local counted = #covered + #missing
  local copy_list = vim.tbl_keys(copies)
  table.sort(copy_list)
  return {
    covered = covered,
    missing = missing,
    -- unreached calls of a library function that starts only on some paths: listed apart, not counted
    conditional = #conditional > 0 and conditional or nil,
    ratio = counted > 0 and (#covered / counted) or nil,
    copies = #copy_list > 0 and copy_list or nil,
  }
end

---The coverage of a library that has no sheets of its own (lib.nvim), summed up over the runs of its consumers
---(`testing perf --all`): a site of the library counts as reached when a start of any consumer had a frame on it.
---The consumers may run another checkout of the library (`.deps/lib.nvim`, a sibling): a frame there counts for the
---library's file when the content is the same (`copy_relative`).
---@param lib_root string
---@param roots { repo: string, sheets: { spawns: Testing.Perf.Spawn[], reaches?: { stack: string[] }[] }[] }[]
---@param ci? boolean case-insensitive paths (Windows)
---@param sites? Testing.Perf.Site[] the library's sites (default: scanned from `lib_root`)
---@return { root: string, sites: integer, covered: table[], missing: Testing.Perf.Site[], conditional?: Testing.Perf.Site[], ratio: number|nil, consumers: string[] }
function M.lib_coverage(lib_root, roots, ci, sites)
  lib_root = testing_paths.norm(lib_root):gsub("/+$", "")
  sites = sites or M.sites(lib_root, M.spawning_modules(lib_root))
  local by_site, consumers = {}, {}
  for _, rr in ipairs(roots) do
    local spawns, reaches = {}, {}
    for _, sh in ipairs(rr.sheets or {}) do
      vim.list_extend(spawns, sh.spawns or {})
      vim.list_extend(reaches, sh.reaches or {})
    end
    if #spawns > 0 or #reaches > 0 then
      local cov = M.coverage(sites, spawns, lib_root, ci, reaches, true)
      for _, site in ipairs(cov.covered) do
        local key = ("%s:%d"):format(site.file, site.line)
        by_site[key] = by_site[key] or {}
        by_site[key][rr.repo] = true
        consumers[rr.repo] = true
      end
    end
  end
  local covered, missing, conditional = {}, {}, {}
  for _, site in ipairs(sites) do
    local who = by_site[("%s:%d"):format(site.file, site.line)]
    if who then
      local names = vim.tbl_keys(who)
      table.sort(names)
      covered[#covered + 1] = vim.tbl_extend("force", site, { consumers = names })
    elseif site.conditional then
      conditional[#conditional + 1] = site
    else
      missing[#missing + 1] = site
    end
  end
  local names = vim.tbl_keys(consumers)
  table.sort(names)
  local counted = #covered + #missing
  return {
    root = lib_root,
    sites = counted,
    covered = covered,
    missing = missing,
    conditional = #conditional > 0 and conditional or nil,
    ratio = counted > 0 and (#covered / counted) or nil,
    consumers = names,
  }
end

return M
