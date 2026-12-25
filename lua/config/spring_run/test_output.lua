-- Process output for the test console and the run window: a buffer that shows
-- lines as they come, or one byte range of a log file, with ANSI colors, underlined stack-trace links and the
-- "Process finished" trailer.

local M = {}

local ns = vim.api.nvim_create_namespace("java-analyzer-test-output")

-- a node with more output than this shows only the end of it
local MAX_BYTES = 4 * 1024 * 1024

-- SGR color -> highlight group; themes rarely define terminal colors, so
-- these follow the groups every theme has
local ANSI = {
  [30] = "Comment",
  [31] = "DiagnosticError",
  [32] = "DiagnosticOk",
  [33] = "DiagnosticWarn",
  [34] = "Function",
  [35] = "Statement",
  [36] = "DiagnosticHint",
  [90] = "Comment",
}
for code = 31, 36 do
  ANSI[code + 60] = ANSI[code]
end

local function apply_sgr(style, params)
  local codes = vim.split(params == "" and "0" or params, ";", { plain = true })
  local i = 1
  while i <= #codes do
    local code = tonumber(codes[i]) or 0
    if code == 0 then
      style.color, style.bold, style.faint = nil, nil, nil
    elseif code == 1 then
      style.bold = "Bold"
    elseif code == 2 then
      style.faint = "Comment"
    elseif code == 22 then
      style.bold, style.faint = nil, nil
    elseif code == 38 or code == 48 then
      -- 256/true color: skip the operands, keep the default color
      i = i + (codes[i + 1] == "5" and 2 or 4)
    elseif code == 39 or ANSI[code] or code == 37 or code == 97 then
      style.color = ANSI[code]
    end
    i = i + 1
  end
end

-- Strips escape sequences; returns the text and { from, to, groups } marks.
local function parse_ansi(line, style)
  line = line:gsub("\r$", "")
  if not line:find("\27", 1, true) and not next(style) then
    return line, {}
  end
  local text, marks, length, pos = {}, {}, 0, 1
  local function push(part)
    if part ~= "" then
      local groups = {}
      for _, key in ipairs({ "faint", "color", "bold" }) do
        table.insert(groups, style[key])
      end
      if #groups > 0 then
        table.insert(marks, { length, length + #part, groups })
      end
      table.insert(text, part)
      length = length + #part
    end
  end
  while true do
    local from, to, params, final = line:find("\27%[([%d;?]*)(%a)", pos)
    if not from then
      break
    end
    push(line:sub(pos, from - 1))
    if final == "m" then
      apply_sgr(style, params)
    end
    pos = to + 1
  end
  push(line:sub(pos))
  return table.concat(text), marks
end

-- Whether a frame's class lives in the project's own source roots.
local function is_own(view, line, file)
  local class = line:match("at%s+(%S+)%.[^%s.(]+%(")
  local package = class and class:gsub("^.*/", ""):match("^(.*)%.[^.]+$")
  local relative = (package and package:gsub("%.", "/") .. "/" or "") .. file
  if view.own[relative] == nil then
    view.own[relative] = false
    for _, root in ipairs(view.source_roots or {}) do
      if vim.uv.fs_stat(root .. "/" .. relative) then
        view.own[relative] = true
        break
      end
    end
  end
  return view.own[relative]
end

-- Appends raw log lines. The bootstrap's protocol lines share the stream;
-- only its error messages are meant for people.
local function append(view, raw)
  local lines, marks = {}, {}
  for _, raw_line in ipairs(raw) do
    local message = raw_line:match("^NEOTEST|ERROR|(.*)$")
    if message or not raw_line:find("^NEOTEST|") then
      local text, colors = parse_ansi(message or raw_line, view.style)
      table.insert(lines, text)
      for _, mark in ipairs(colors) do
        table.insert(marks, { #lines, mark[1], mark[2], mark[3] })
      end
      local from, file, to = text:match("^%s+at%s.-%(()([%w$_]+%.%a+):%d+()%)")
      if from then
        local group = is_own(view, text, file) and "TestConsoleOwnLink" or "TestConsoleLink"
        table.insert(marks, { #lines, from - 1, to - 1, group })
      end
      local problem = text:match("^/.-%.java:%d+()%: ") -- javac
      if problem then
        table.insert(marks, { #lines, 0, problem - 1, "TestConsoleOwnLink" })
      end
    end
  end
  if #lines == 0 then
    return
  end
  local buf = view.buf
  local first = view.empty and 0 or vim.api.nvim_buf_line_count(buf)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, first, -1, false, lines)
  vim.bo[buf].modifiable = false
  view.empty = false
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(buf, ns, first + mark[1] - 1, mark[2], {
      end_col = mark[3],
      hl_group = mark[4],
    })
  end
end

-- Scrolls to the end unless the user is reading further up.
local function follow(view, change)
  local wins = {}
  for _, win in ipairs(vim.fn.win_findbuf(view.buf)) do
    local at_end = vim.api.nvim_win_get_cursor(win)[1] >= vim.api.nvim_buf_line_count(view.buf)
    if at_end then
      table.insert(wins, win)
    end
  end
  change()
  for _, win in ipairs(wins) do
    vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(view.buf), 0 })
  end
end

local function read(view)
  local fd = vim.uv.fs_open(view.path, "r", 438)
  if not fd then
    return
  end
  local size = vim.uv.fs_fstat(fd).size
  local stop = math.min(view.stop or size, size)
  if stop - view.offset > MAX_BYTES then
    view.offset = stop - MAX_BYTES
    append(view, { "… earlier output omitted, all of it is in " .. view.path })
  end
  local data = stop > view.offset and vim.uv.fs_read(fd, stop - view.offset, view.offset) or ""
  vim.uv.fs_close(fd)
  if data ~= "" then
    view.offset = view.offset + #data
    local lines = vim.split(view.pending .. data, "\n", { plain = true })
    view.pending = table.remove(lines)
    append(view, lines)
  end
end

--- Points `buf` at a slice of a log file, replacing what it showed.
--- opts: { path, start, source_roots }
function M.show(buf, opts)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  return {
    buf = buf,
    path = opts.path,
    offset = opts.start or 0,
    source_roots = opts.source_roots,
    pending = "",
    style = {},
    own = {},
    empty = true,
  }
end

--- Appends whatever was written since the last call. `stop` bounds the slice
--- once its end is known.
function M.update(view, stop)
  if view.closed then
    return
  end
  view.stop = stop
  follow(view, function()
    read(view)
  end)
end

--- Appends lines directly, for output that is not read from a file. Returns
--- the 0-based row the first of them landed on.
function M.write(view, lines)
  follow(view, function()
    append(view, lines)
    -- keep long-running output from growing without bound
    if vim.api.nvim_buf_line_count(view.buf) > 50000 then
      vim.bo[view.buf].modifiable = true
      vim.api.nvim_buf_set_lines(view.buf, 0, 10000, false, {})
      vim.bo[view.buf].modifiable = false
    end
  end)
  return math.max(0, vim.api.nvim_buf_line_count(view.buf) - #lines)
end

--- The slice is complete: flushes the last unterminated line and adds the
--- `trailer`, a list of { text, highlight group }.
function M.close(view, trailer)
  if view.closed then
    return
  end
  view.closed = true
  follow(view, function()
    if view.pending ~= "" then
      append(view, { view.pending })
    end
    view.style = {}
    for _, item in ipairs(trailer or {}) do
      append(view, { item[1] })
      if item[2] and item[1] ~= "" then
        local row = vim.api.nvim_buf_line_count(view.buf) - 1
        vim.api.nvim_buf_set_extmark(view.buf, ns, row, 0, { end_col = #item[1], hl_group = item[2] })
      end
    end
  end)
end

-- `at com.example.Foo.bar(Foo.java:42)` -> path under one of the source roots.
-- The class may carry a loader/module prefix (app//, java.base/).
local function frame_location(line, source_roots)
  local class, file, lnum = line:match("at%s+(%S+)%.[^%s.(]+%(([%w$_]+%.java):(%d+)%)")
  if not class then
    return nil
  end
  class = class:gsub("^.*/", "")
  local package = class:match("^(.*)%.[^.]+$")
  local relative = (package and package:gsub("%.", "/") .. "/" or "") .. file
  for _, root in ipairs(source_roots or {}) do
    local candidate = root .. "/" .. relative
    if vim.uv.fs_stat(candidate) then
      return candidate, tonumber(lnum)
    end
  end
  return nil
end

--- Where the stack frame or javac error in `line` points: path, line number.
function M.jump(view, line)
  local source, lnum = line:match("^(/.-%.java):(%d+): ")
  if source then
    return source, tonumber(lnum)
  end
  local file = line:match("%(([%w$_]+%.java):%d+%)")
  if not file then
    return
  end
  if not is_own(view, line, file) then
    vim.notify(file .. " is not in this project's sources", vim.log.levels.INFO)
    return
  end
  return frame_location(line, view.source_roots)
end

--- Shows a file in the editor area rather than in a tool window.
function M.open_source(path, line)
  local target
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local config = vim.api.nvim_win_get_config(win)
    if config.relative == "" and vim.bo[vim.api.nvim_win_get_buf(win)].buftype == "" then
      target = win
      break
    end
  end
  if target then
    vim.api.nvim_set_current_win(target)
  else
    vim.cmd("topleft new")
  end
  if vim.api.nvim_buf_get_name(0) ~= path then
    vim.cmd("edit " .. vim.fn.fnameescape(path))
  end
  -- a decompiled class can be shorter than its original
  vim.api.nvim_win_set_cursor(0, { math.max(1, math.min(line, vim.api.nvim_buf_line_count(0))), 0 })
  vim.cmd("normal! zz^")
end

--- Goes to where the stack frame or javac error in `line` points: the
--- project's own source, or else the library source from the server.
function M.goto_line(view, line)
  local class, file, lnum = line:match("at%s+(%S+)%.[^%s.(]+%(([%w$_]+%.%a+):(%d+)%)")
  if not class or is_own(view, line, file) then
    local path, own_lnum = M.jump(view, line)
    if path then
      M.open_source(path, own_lnum)
    end
    return
  end
  class = class:gsub("^.*/", "") -- loader/module prefix
  require("config.spring_run.lsp").request("java-analyzer/classFile", { binaryName = class }, function(err, result)
    if result and result.uri then
      M.open_source(vim.uri_to_fname(result.uri), tonumber(lnum))
    elseif not err then
      vim.notify("No source found for " .. class, vim.log.levels.INFO)
    end
  end, (view.source_roots or {})[1])
end

--- Makes `win` look like a tool window rather than an editor.
function M.decorate(win)
  for name, value in pairs({
    number = false,
    relativenumber = false,
    signcolumn = "no",
    foldcolumn = "0",
    foldenable = false,
    statuscolumn = "",
    list = false,
    spell = false,
    wrap = false,
    winfixheight = true,
    cursorline = false,
  }) do
    vim.api.nvim_set_option_value(name, value, { scope = "local", win = win })
  end
end

--- Opens a tool window (a split without editor decorations) for `buf`, without
--- focusing it.
function M.open_window(buf, config)
  if config.split == "below" then
    config.height = math.max(8, math.min(18, math.floor(vim.o.lines * 0.35)))
  end
  local win = vim.api.nvim_open_win(buf, false, config)
  M.decorate(win)
  return win
end

return M
