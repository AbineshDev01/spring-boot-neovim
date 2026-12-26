-- The result grid in the bottom area: a tab per statement that was run, or the
-- data of a table, which can be sorted, filtered and edited there.
--
-- tab: { connection, title, statement (see sql.lua), arguments, reads, table,
--        where, sort = { column, descending }, offset, running = request id,
--        started, result = { columns, rows, more, count, ms, error }, changes }

local edit = require("config.database.grid_edit")
local grid_view = require("config.database.grid_view")
local output = require("config.spring_run.test_output")
local schema = require("config.database.schema")
local sql = require("config.database.sql")

local M = {}

local PAGE = 500
local LONGEST_CELL = 100000 -- characters; more than that is cut

local tabs, current = {}, nil
local ui = {} -- buf, win, header_buf, header_win
local timer = nil

local function database()
  return require("config.database")
end

local function is_open()
  return ui.win ~= nil and vim.api.nvim_win_is_valid(ui.win)
end

-- -- Drawing ---------------------------------------------------------------

local function draw_header()
  local shown = current and current.header and current.result and current.result.columns
  if not shown then
    if ui.header_win and vim.api.nvim_win_is_valid(ui.header_win) then
      vim.api.nvim_win_close(ui.header_win, true)
    end
    ui.header_win = nil
    return
  end
  local config = {
    relative = "win",
    win = ui.win,
    row = 0,
    col = 0,
    width = vim.api.nvim_win_get_width(ui.win),
    height = 1,
    focusable = false,
    style = "minimal",
    zindex = 20, -- below completion menus and dialogs
  }
  if ui.header_win and vim.api.nvim_win_is_valid(ui.header_win) then
    vim.api.nvim_win_set_config(ui.header_win, config)
  else
    ui.header_buf = ui.header_buf or vim.api.nvim_create_buf(false, true)
    config.noautocmd = true
    ui.header_win = vim.api.nvim_open_win(ui.header_buf, false, config)
    vim.wo[ui.header_win].winhighlight = "Normal:DatabaseGridHeader,NormalFloat:DatabaseGridHeader"
    vim.wo[ui.header_win].wrap = false
  end
  local skip = vim.api.nvim_win_call(ui.win, vim.fn.winsaveview).leftcol
  vim.api.nvim_buf_set_lines(ui.header_buf, 0, -1, false, { grid_view.crop(current.header, skip) })
end

local function draw_winbar()
  if is_open() and current then
    vim.wo[ui.win].winbar = grid_view.winbar(tabs, current, current.connection)
  end
end

-- The seconds of a running statement.
local function animate()
  draw_winbar()
  local busy = vim.iter(tabs):any(function(tab)
    return tab.running ~= nil
  end)
  if busy and not timer then
    timer = vim.uv.new_timer()
    timer:start(120, 120, vim.schedule_wrap(animate))
  elseif not busy and timer then
    timer:stop()
    timer:close()
    timer = nil
  end
end

-- `keep`: leave the cursor in its cell.
local function draw(keep)
  if not is_open() then
    return
  end
  local cursor = keep and vim.api.nvim_win_get_cursor(ui.win) or { 1, 1 }
  local _, _, column = M.under_cursor()
  local result = current.result
  current.header, current.cells = nil, nil
  if result and result.columns and #result.columns == 1 and sql.classify(current.statement).first == "explain" then
    local plan = {}
    for _, row in ipairs(result.rows) do
      vim.list_extend(plan, vim.split(tostring(row[1]), "\n"))
    end
    grid_view.set_lines(ui.buf, plan)
  elseif result and result.columns then
    grid_view.render(ui.buf, current)
    cursor[1] = math.max(cursor[1], 2)
  elseif result and result.error then
    local lines = vim.split(result.error .. "\n\n" .. current.statement.text, "\n")
    grid_view.set_lines(ui.buf, lines, "DiagnosticError")
  elseif result then
    grid_view.set_lines(ui.buf, { ("%d row%s affected"):format(result.count, result.count == 1 and "" or "s") })
  else
    grid_view.set_lines(ui.buf, { "" })
  end
  vim.wo[ui.win][0].wrap = current.header == nil -- messages and plans
  cursor[1] = math.min(cursor[1], vim.api.nvim_buf_line_count(ui.buf))
  local range = keep and column and ((current.cells or {})[cursor[1] - 1] or {})[column]
  if range then -- the column may have moved
    cursor[2] = range[1]
  end
  vim.api.nvim_win_set_cursor(ui.win, cursor)
  draw_header()
  draw_winbar()
end

--- Something about the connection changed.
function M.refresh()
  draw_winbar()
end

-- -- Window ----------------------------------------------------------------

function M.hide()
  for _, win in ipairs({ ui.header_win or -1, ui.win or -1 }) do
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end
  ui.win, ui.header_win = nil, nil
end

local function ensure_buffer()
  if ui.buf and vim.api.nvim_buf_is_valid(ui.buf) then
    return
  end
  ui.buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(ui.buf, "java-analyzer-database://result")
  vim.bo[ui.buf].bufhidden = "hide"
  vim.bo[ui.buf].modifiable = false
  vim.bo[ui.buf].filetype = "database-grid"
  vim.api.nvim_buf_call(ui.buf, function()
    vim.cmd([[syntax match TestConsoleMuted " │ "]])
  end)
  require("config.database.grid_actions").attach(ui.buf)
  vim.api.nvim_create_autocmd("BufWinLeave", {
    buffer = ui.buf,
    callback = vim.schedule_wrap(function()
      if not is_open() then
        M.hide() -- closed with :q, which leaves the header behind
      end
    end),
  })
end

local function set_highlights()
  require("config.spring_run.test_view").set_highlights()
  vim.api.nvim_set_hl(0, "DatabaseGridHeader", { link = "CursorLine", default = true })
end

--- Shows the grid, in the current tab page.
function M.open(focus)
  if not current then
    vim.notify("Nothing to show yet: run a statement or open a table")
    return
  end
  set_highlights()
  -- one tool window at the bottom
  require("config.spring_run.panel").hide()
  require("config.spring_run.test_console").close()
  if not (is_open() and vim.api.nvim_win_get_tabpage(ui.win) == vim.api.nvim_get_current_tabpage()) then
    M.hide()
    ensure_buffer()
    ui.win = output.open_window(ui.buf, { split = "below", win = -1 })
    vim.wo[ui.win][0].scrolloff = 1 -- the header covers the first line
    vim.wo[ui.win][0].sidescrolloff = 0
    vim.wo[ui.win][0].cursorline = true
    vim.api.nvim_create_autocmd({ "WinScrolled", "WinResized" }, {
      buffer = ui.buf,
      callback = function()
        if is_open() then
          draw_header()
        end
        return not is_open()
      end,
    })
  end
  draw()
  if focus then
    vim.api.nvim_set_current_win(ui.win)
  end
end

-- -- Running ---------------------------------------------------------------

-- Runs what `tab` stands for; `on_done(result)` is optional.
local function run(tab, on_done)
  tab.started = vim.uv.now()
  local arguments = { tab.statement.text, PAGE, tab.offset, LONGEST_CELL, tab.reads and 1 or 0 }
  arguments[1] = tab.sql or arguments[1]
  vim.list_extend(arguments, tab.arguments or {})
  tab.running = tab.connection.client:request("run", arguments, function(result)
    tab.running = nil
    tab.changes, tab.unsorted = nil, nil
    if result.error then
      result.error = result.error:gsub("; SQL statement:.*$", "")
    end
    tab.result = result
    if tab == current then
      draw(true)
    end
    if on_done then
      on_done(result)
    end
  end)
  animate()
end

-- Whether pending changes, if any, may go.
local function may_drop(tab)
  local count = tab and edit.count(tab) or 0
  return count == 0 or vim.fn.confirm(count .. " pending changes are not submitted.", "&Drop them\n&Cancel", 2) == 1
end

-- Whether the tabs can make room for new ones.
local function may_replace()
  for _, tab in ipairs(tabs) do
    if tab.running then
      vim.notify("A statement is still running, <C-c> cancels it", vim.log.levels.WARN)
      return false
    elseif not may_drop(tab) then
      return false
    end
  end
  return true
end

--- Runs `items`, { statement, arguments, sql } each, one after the other until
--- one fails. `on_result(item, result)` comes for each that ran.
function M.run(connection, items, on_result)
  if not may_replace() then
    return
  end
  tabs = {}
  for i, item in ipairs(items) do
    local statement = item.statement
    tabs[i] = {
      connection = connection,
      title = item.title or (i .. " " .. vim.fn.strcharpart(statement.text:gsub("%s+", " "), 0, 24)),
      statement = statement,
      sql = item.sql,
      arguments = item.arguments,
      reads = sql.classify(statement).reads,
      offset = 0,
    }
  end
  local mine = tabs
  local function step(i)
    if not items[i] or tabs ~= mine then
      return
    end
    current = tabs[i]
    draw()
    run(tabs[i], function(result)
      on_result(items[i], result)
      if not result.error then
        step(i + 1)
      end
    end)
  end
  current = tabs[1]
  M.open()
  step(1)
end

-- The statement of a table view, with its filter and order.
local function table_statement(tab)
  local model = tab.connection.model
  local parts = { "select * from " .. schema.table_name(model, tab.table) }
  if tab.where then
    table.insert(parts, "where (" .. tab.where .. "\n)")
  end
  if tab.sort then
    local direction = tab.sort.descending and " desc" or ""
    table.insert(parts, "order by " .. schema.quote(model, tab.sort.name) .. direction)
  elseif tab.table.primary then
    -- pages need some order
    local keys = vim.tbl_map(function(name)
      return schema.quote(model, name)
    end, tab.table.primary.columns)
    table.insert(parts, "order by " .. table.concat(keys, ", "))
  end
  return table.concat(parts, " ")
end

-- Runs a table view again; false when its filter is no filter.
local function reload(tab)
  if tab.table then
    local statements = sql.statements(table_statement(tab), tab.connection.model.dialect)
    if #statements ~= 1 or not sql.classify(statements[1]).reads then
      vim.notify("Not a condition: " .. tab.where, vim.log.levels.ERROR)
      return false
    end
    tab.statement = statements[1]
  end
  run(tab)
  return true
end

--- Shows the data of a table or view.
function M.open_table(connection, tbl)
  local function show()
    if not may_replace() then
      return
    end
    current = { connection = connection, title = tbl.name, table = tbl, reads = true, offset = 0 }
    tabs = { current }
    M.open(true)
    reload(current)
  end
  if tbl.keys_loaded then
    show()
    return
  end
  schema.load_keys(connection.client, { tbl }, function(err)
    if err then
      vim.notify(err, vim.log.levels.WARN)
    end
    show()
  end)
end

-- -- Actions (on the current tab) ------------------------------------------

-- The tab, row and column under the cursor; row nil outside of the rows.
function M.under_cursor()
  if not (current and current.result and current.result.columns and current.cells) then
    return
  end
  local position = vim.api.nvim_win_get_cursor(ui.win)
  local ranges = current.cells[position[1] - 1]
  for c, range in ipairs(ranges or {}) do
    if position[2] < range[2] + 2 or c == #ranges then
      return current, position[1] > 1 and position[1] - 1 or nil, c
    end
  end
end

function M.rerun()
  if current and not current.running and may_drop(current) then
    local statement = current.statement
    if not database().allowed(current.connection, { statement }) then
      return
    end
    run(current, function(result)
      if not result.error then
        database().ran(current.connection, statement)
        database().changed()
      end
    end)
  end
end

function M.cancel()
  if current and current.running then
    current.connection.client:cancel(current.running)
  end
end

local function turn_page(step)
  local tab = current
  local result = tab and tab.result
  if not (result and result.columns) or tab.running then
    return
  elseif step > 0 and not result.more or step < 0 and tab.offset == 0 then
    vim.notify(step > 0 and "This is the last page" or "This is the first page")
  elseif not tab.reads then
    vim.notify("Only the first " .. PAGE .. " rows: another page would run the statement again")
  elseif may_drop(tab) then
    tab.offset = math.max(0, tab.offset + step * PAGE)
    tab.sort = tab.table and tab.sort or nil
    run(tab)
  end
end

function M.next()
  turn_page(1)
end

function M.previous()
  turn_page(-1)
end

function M.select_tab(index)
  if tabs[index] then
    current = tabs[index]
    draw()
  end
end

function M.cycle(step)
  for i, tab in ipairs(tabs) do
    if tab == current then
      M.select_tab((i - 1 + step) % #tabs + 1)
      return
    end
  end
end

--- The current tab and its window, for grid_actions.lua.
function M.current()
  return current, ui.win
end

M.draw = draw
M.reload = reload
M.may_drop = may_drop

return M
