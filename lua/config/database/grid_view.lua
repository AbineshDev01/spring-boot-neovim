-- How a result looks: aligned columns, the column header that stays in place,
-- and the winbar. Stateless; grid.lua owns the tabs and handles the clicks.

local edit = require("config.database.grid_edit")

local M = {}

local ns = vim.api.nvim_create_namespace("database-grid")
local MAX_WIDTH = 50
local SEPARATOR = " │ "
local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local NUMERIC =
  { [-6] = true, [-5] = true, [2] = true, [3] = true, [4] = true, [5] = true, [6] = true, [7] = true, [8] = true }

--- Whether a result column holds numbers.
function M.is_numeric(column)
  return NUMERIC[column.jdbc] or false
end

--- Whether sorting `tab` only changes the order of the rows on display.
function M.sorts_rows(tab)
  return not tab.table or tab.connection.type.sorts_rows or false
end

local function width_of(text)
  return text:find("[\128-\255]") and vim.api.nvim_strwidth(text) or #text
end

-- One line, at most MAX_WIDTH cells wide. Returns it with its width.
local function shorten(text)
  if #text > 4 * MAX_WIDTH then
    text = vim.fn.strcharpart(text, 0, MAX_WIDTH + 1)
  end
  text = text:gsub("\r?\n", "↵"):gsub("\t", "→"):gsub("%c", "·")
  local width = width_of(text)
  if width <= MAX_WIDTH then
    return text, width
  end
  local count = MAX_WIDTH
  repeat
    count = count - 1
    local short = vim.fn.strcharpart(text, 0, count) .. "…"
    width = width_of(short)
    if width <= MAX_WIDTH then
      return short, width
    end
  until count == 0
  return "…", 1
end

--- What a cell shows: text and, for what is no plain text, a highlight group.
local function cell_text(value)
  if value == vim.NIL then
    return "<null>", "TestConsoleMuted"
  elseif value == nil then
    return "<default>", "TestConsoleMuted"
  elseif type(value) == "table" then
    return value.text, value.binary and "TestConsoleMuted" or nil
  end
  return value
end

local function pad(text, width, target, right)
  local space = (" "):rep(target - width)
  return right and space .. text or text .. space
end

--- Draws the result of `tab` into `buf`: the header, then a line per row. Keeps
--- the byte range of every cell in `tab.cells`, the header line in `tab.header`.
function M.render(buf, tab)
  local columns, count = tab.result.columns, edit.row_count(tab)
  local widths, headers, rows = {}, {}, {}
  for c, column in ipairs(columns) do
    local arrow = tab.sort and tab.sort.column == c and (tab.sort.descending and " ▼" or " ▲") or ""
    headers[c] = shorten(column.name) .. arrow
    widths[c] = width_of(headers[c])
  end
  for r = 1, count do
    local row = {}
    for c = 1, #columns do
      local text, group = cell_text((edit.value(tab, r, c)))
      local short, width = shorten(text)
      row[c] = { short, width, group }
      widths[c] = math.max(widths[c], width)
    end
    rows[r] = row
  end
  local parts = {}
  for c, header in ipairs(headers) do
    parts[c] = pad(header, width_of(header), widths[c], M.is_numeric(columns[c]))
  end
  tab.header = " " .. table.concat(parts, SEPARATOR) .. " "
  local lines, marks = { tab.header }, {}
  -- the header has its own, as bytes differ where cells are aligned
  tab.cells = { [0] = {} }
  local start = 1
  for c, part in ipairs(parts) do
    tab.cells[0][c] = { start, start + #part }
    start = start + #part + #SEPARATOR
  end
  for r, row in ipairs(rows) do
    local ranges, at = {}, 1
    parts = {}
    for c, cell in ipairs(row) do
      parts[c] = pad(cell[1], cell[2], widths[c], M.is_numeric(columns[c]))
      ranges[c] = { at, at + #parts[c] }
      at = at + #parts[c] + #SEPARATOR
      if cell[3] then
        table.insert(marks, { r, ranges[c], cell[3] })
      end
      local _, changed = edit.value(tab, r, c)
      if changed then
        table.insert(marks, { r, ranges[c], "DiffChange" })
      end
    end
    tab.cells[r] = ranges
    lines[r + 1] = " " .. table.concat(parts, SEPARATOR) .. " "
  end
  M.set_lines(buf, lines)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(buf, ns, mark[1], mark[2][1], { end_col = mark[2][2], hl_group = mark[3] })
  end
  for r = 1, count do
    local group = edit.row_group(tab, r)
    if group then
      vim.api.nvim_buf_set_extmark(buf, ns, r, 0, { line_hl_group = group })
    end
  end
end

function M.set_lines(buf, lines, group)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  if group then
    vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { end_row = #lines, hl_group = group })
  end
end

--- The part of `header` that is visible in a window scrolled right by `skip`.
function M.crop(header, skip)
  if skip == 0 then
    return header
  end
  local from, width = 0, 0
  while width < skip do
    local char = vim.fn.strcharpart(header, from, 1)
    if char == "" then
      return ""
    end
    width, from = width + width_of(char), from + 1
  end
  return (" "):rep(width - skip) .. vim.fn.strcharpart(header, from)
end

-- -- Winbar ----------------------------------------------------------------

local function escape(text)
  return (text:gsub("%%", "%%%%"))
end

local function button(action, symbol, enabled)
  return ("%%#%s#%%@v:lua.require'config.database.grid_actions'.click_%s@ %s %%X"):format(
    enabled and "TestConsoleButton" or "TestConsoleOff",
    action,
    symbol
  )
end

local function duration(ms)
  return ms < 1000 and ms .. " ms" or ("%.1f s"):format(ms / 1000)
end

local function status(tab)
  if tab.running then
    local seconds = (vim.uv.now() - tab.started) / 1000
    return SPINNER[math.floor(vim.uv.now() / 120) % #SPINNER + 1]
      .. (" Running… %.0f s, <C-c> cancels"):format(seconds)
  end
  local result = tab.result
  if not result then
    return "Not run"
  elseif result.error then
    return (result.cancelled and "Cancelled" or "Error") .. " after " .. duration(result.ms or 0)
  elseif not result.columns then
    return ("%d row%s affected  %s"):format(result.count, result.count == 1 and "" or "s", duration(result.ms))
  end
  local rows = #result.rows
  local text = ("%d row%s"):format(rows, rows == 1 and "" or "s")
  if result.more or tab.offset > 0 then
    text = ("rows %d–%d%s"):format(tab.offset + 1, tab.offset + rows, result.more and " of more" or "")
  end
  if tab.sort and M.sorts_rows(tab) and (result.more or tab.offset > 0) then
    text = text .. " (only these sorted)"
  end
  return text .. "  " .. duration(result.ms)
end

--- The winbar for `tabs`; `connection` is that of the current tab.
function M.winbar(tabs, current, connection)
  local parts = {}
  for i, tab in ipairs(tabs) do
    local failed = tab.result and tab.result.error
    table.insert(
      parts,
      ("%%%d@v:lua.require'config.database.grid_actions'.click_tab@%%#%s# %s %%X%%*"):format(
        i,
        failed and "TestConsoleHeadFailedText" or tab == current and "TestConsoleTab" or "TestConsoleMuted",
        tab == current and escape(tab.title) or tostring(i) -- room for the status
      )
    )
  end
  local notes = {}
  if current.where then
    table.insert(notes, connection.type.filter_prompt .. current.where)
  end
  local pending = edit.count(current)
  if pending > 0 then
    table.insert(notes, pending .. " pending (W submits, u drops)")
  end
  if connection.dirty then
    table.insert(notes, "● uncommitted changes")
  end
  if connection.read_only then
    table.insert(notes, "read-only")
  end
  return table.concat(parts, "│")
    .. "%<%="
    .. (#notes > 0 and "%#DiagnosticWarn#" .. escape(table.concat(notes, "  ")) .. "  " or "")
    .. "%#TestConsoleMuted#"
    .. escape(connection.name .. "  " .. status(current))
    .. " "
    .. button("rerun", "\u{f01e}", not current.running)
    .. button("cancel", "\u{f04d}", current.running ~= nil)
    .. button("previous", "\u{f053}", current.offset > 0)
    .. button("next", "\u{f054}", current.result ~= nil and current.result.more == true)
    .. button("submit", "\u{f093}", pending > 0)
    .. button("commit", "\u{f00c}", connection.dirty)
    .. button("rollback", "\u{f0e2}", connection.dirty)
    .. button("export", "\u{f019}", current.result ~= nil and current.result.columns ~= nil)
end

return M
