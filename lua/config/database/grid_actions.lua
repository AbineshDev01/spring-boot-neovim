-- What the keys and buttons of the result grid do with the tab on display.
-- grid.lua owns the tabs and runs the statements.

local cells = require("config.database.grid_cell")
local edit = require("config.database.grid_edit")
local grid = require("config.database.grid")
local grid_view = require("config.database.grid_view")

local M = {}

local function database()
  return require("config.database")
end

local function sort_rows(tab)
  local result, sort = tab.result, tab.sort
  tab.unsorted = tab.unsorted or result.rows
  result.rows = vim.list_slice(tab.unsorted)
  if not sort then
    return
  end
  local numeric = grid_view.is_numeric(result.columns[sort.column])
  local keys, places = {}, {}
  for i, row in ipairs(result.rows) do
    local value = row[sort.column]
    local text = type(value) == "table" and value.text or value
    keys[row] = value ~= vim.NIL and (numeric and tonumber(text) or tostring(text)) or nil
    places[row] = i
  end
  table.sort(result.rows, function(a, b)
    local x, y = keys[a], keys[b]
    if x == y or type(x) ~= type(y) then
      if (x == nil) ~= (y == nil) then
        return y == nil -- nulls last
      elseif x ~= y then
        return type(x) == "number"
      end
      return places[a] < places[b]
    elseif sort.descending then
      return x > y
    end
    return x < y
  end)
end

--- Sorts by the column under the cursor: ascending, descending, not at all.
function M.sort()
  local tab, _, column = grid.under_cursor()
  if not tab or tab.running or not grid.may_drop(tab) then
    return
  end
  local old = tab.sort
  if old and old.column == column then
    tab.sort = not old.descending and { column = column, name = old.name, descending = true } or nil
  else
    tab.sort = { column = column, name = tab.result.columns[column].name }
  end
  if not grid_view.sorts_rows(tab) then
    tab.offset = 0
    grid.reload(tab)
  else
    sort_rows(tab)
    grid.draw(true)
  end
end

--- Asks for the WHERE of a table view, or what the database has instead.
function M.filter()
  local tab = grid.current()
  if not (tab and tab.table) then
    vim.notify("Only the data of a table can be filtered")
    return
  end
  vim.ui.input({ prompt = tab.connection.type.filter_prompt, default = tab.where }, function(text)
    if text and not tab.running and grid.may_drop(tab) then
      local old = tab.where
      tab.where = text:find("%S") and text or nil
      tab.offset = 0
      if not grid.reload(tab) then
        tab.where = old
      end
    end
  end)
end

function M.show_cell()
  local tab, row, column = grid.under_cursor()
  local value = row and edit.value(tab, row, column)
  if value and value ~= vim.NIL then
    cells.show(tab.result.columns[column], value)
  end
end

local function copy(text, what)
  vim.fn.setreg('"', text)
  if vim.fn.has("clipboard") == 1 then
    vim.fn.setreg("+", text)
  end
  vim.notify(what .. " copied")
end

local function plain(value)
  if value == nil or value == vim.NIL then
    return ""
  end
  return type(value) == "table" and value.text or value
end

function M.copy_cell()
  local tab, row, column = grid.under_cursor()
  if row then
    copy(plain((edit.value(tab, row, column))), "Value")
  end
end

--- Tab-separated, as spreadsheets take it.
function M.copy_row()
  local tab, row = grid.under_cursor()
  if row then
    local values = {}
    for c = 1, #tab.result.columns do
      values[c] = plain((edit.value(tab, row, c)))
    end
    copy(table.concat(values, "\t"), "Row")
  end
end

function M.export()
  local tab = grid.current()
  if not (tab and tab.result and tab.result.columns) then
    return
  end
  require("config.database.grid_export").export(tab, function(callback)
    local cut = vim.iter(tab.result.rows):flatten():any(function(value)
      return type(value) == "table" and not value.type
    end)
    if not tab.reads or not (tab.result.more or tab.offset > 0 or cut) then
      callback(tab.result.rows, tab.result.columns)
      return
    end
    local arguments = vim.list_extend({ tab.sql or tab.statement.text, 0, 0, 0, 1 }, tab.arguments or {})
    tab.connection.client:request("run", arguments, function(result)
      if result.error then
        vim.notify("Not exported: " .. result.error, vim.log.levels.ERROR)
      else
        callback(result.rows, result.columns)
      end
    end)
  end)
end

-- -- Editing ---------------------------------------------------------------

-- The tab, row and column under the cursor if they can be edited; `cell`: that
-- cell and not only the row.
local function editable(cell)
  local tab = grid.current()
  local _, at_row, at_column = grid.under_cursor()
  local refusal = tab and edit.refusal(tab, cell and at_row, cell and at_column)
  if refusal then
    vim.notify(refusal, vim.log.levels.WARN)
    return
  end
  return grid.under_cursor()
end

local function set(tab, row, column, text)
  local value, problem = tab.connection.type.typed(tab, row, column, text)
  if problem then
    vim.notify(problem, vim.log.levels.ERROR)
  else
    edit.set(tab, row, column, value)
    grid.draw(true)
  end
end

function M.edit_cell()
  local tab, row, column = editable(true)
  if not row then
    return
  end
  local value = edit.value(tab, row, column)
  if type(value) == "table" and not value.type then
    vim.notify(value.binary and "Binary values cannot be edited here" or "This value is too long to be edited here")
    return
  end
  cells.edit(tab.result.columns[column], value, function(text)
    -- the page may have changed meanwhile
    if grid.current() == tab and not tab.running then
      set(tab, row, column, text)
    end
  end)
end

function M.set_null()
  local tab, row, column = editable(true)
  if row then
    set(tab, row, column, vim.NIL)
  end
end

function M.add_row()
  local tab = editable()
  if tab then
    local row = edit.add(tab)
    grid.draw(true)
    vim.api.nvim_win_set_cursor(select(2, grid.current()), { row + 1, 1 })
  end
end

function M.delete_row()
  local tab, row = editable()
  if row then
    edit.toggle_deleted(tab, row)
    grid.draw(true)
  end
end

function M.drop_changes()
  local tab = grid.current()
  if tab and tab.changes then
    tab.changes = nil
    grid.draw(true)
  end
end

--- Shows the pending changes as statements and runs them, all or none, once confirmed.
function M.submit()
  local tab = grid.current()
  if not tab or edit.count(tab) == 0 then
    vim.notify("No pending changes")
    return
  end
  if tab.connection.begun then
    vim.notify("Submitting would end the transaction you began in SQL: commit it (C) or roll it back (U) first")
    return
  end
  local statements, problem = tab.connection.type.changes(tab)
  if not statements then
    vim.notify(problem, vim.log.levels.ERROR)
    return
  end
  local shown = vim.tbl_map(function(statement)
    return statement.shown
  end, statements)
  local pending, connection = tab.changes, tab.connection
  cells.confirm(shown, ("Submit to %s"):format(connection.name), function()
    if connection.read_only or tab.changes ~= pending then
      vim.notify("Not submitted: the tab has changed", vim.log.levels.ERROR)
      return
    end
    connection.client:request("apply", connection.type.arguments(statements), function(result)
      if result.error then
        -- the changes stay, to be corrected or dropped
        vim.notify("Nothing was changed: " .. result.error, vim.log.levels.ERROR)
        return
      end
      connection.dirty = connection.dirty or connection.manual
      vim.notify(("%d changes submitted%s"):format(result.count, connection.dirty and ", not committed yet" or ""))
      if tab.changes == pending then
        tab.changes = nil
        grid.reload(tab)
      end
      database().changed()
    end)
  end, connection.type.filetype)
end

-- -- Keys and buttons ------------------------------------------------------

local function on_connection(action, ...)
  local arguments = { ... }
  return function()
    local tab = grid.current()
    if tab then
      database()[action](tab.connection, unpack(arguments))
    end
  end
end

M.commit = on_connection("end_transaction", "commit")
M.rollback = on_connection("end_transaction", "rollback")

for name, action in pairs({
  rerun = grid.rerun,
  cancel = grid.cancel,
  previous = grid.previous,
  next = grid.next,
  submit = M.submit,
  commit = M.commit,
  rollback = M.rollback,
  export = M.export,
}) do
  -- winbar buttons call these with (minwid, clicks, button, modifiers)
  M["click_" .. name] = function()
    vim.schedule(action)
  end
end

function M.click_tab(index)
  vim.schedule(function()
    grid.select_tab(index)
  end)
end

local KEYS = {
  { "<CR>", M.show_cell, "Show the whole value" },
  { "s", M.sort, "Sort by this column" },
  { "f", M.filter, "Filter (WHERE, a JSON filter or a pattern)" },
  { "]", grid.next, "Next page" },
  { "[", grid.previous, "Previous page" },
  { "y", M.copy_cell, "Copy the value" },
  { "Y", M.copy_row, "Copy the row" },
  { "E", M.export, "Export" },
  { "i", M.edit_cell, "Edit the value" },
  { "N", M.set_null, "Set to NULL" },
  { "o", M.add_row, "New row" },
  { "dd", M.delete_row, "Delete the row" },
  { "W", M.submit, "Submit the changes" },
  { "u", M.drop_changes, "Drop the changes" },
  { "r", grid.rerun, "Run again" },
  { "<C-c>", grid.cancel, "Cancel the statement" },
  { "C", M.commit, "Commit" },
  { "U", M.rollback, "Roll back" },
  { "t", on_connection("toggle_auto_commit"), "Auto-commit on / off" },
  { "R", on_connection("toggle_read_only"), "Read-only on / off" },
  {
    "<Tab>",
    function()
      grid.cycle(1)
    end,
    "Next tab",
  },
  {
    "<S-Tab>",
    function()
      grid.cycle(-1)
    end,
    "Previous tab",
  },
  { "q", grid.hide, "Hide the results" },
}

function M.attach(buf)
  for _, map in ipairs(KEYS) do
    vim.keymap.set("n", map[1], map[2], { buffer = buf, silent = true, nowait = true, desc = map[3] })
  end
  vim.keymap.set("n", "?", function()
    cells.help(KEYS)
  end, { buffer = buf, silent = true, desc = "Help" })
end

return M
