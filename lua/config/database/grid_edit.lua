-- Pending changes to the rows of a table view, and the SQL that submits them.
--
-- tab.changes: { cells = { [row] = { [column] = value } }, deleted = { [row] =
-- true }, added = { { [column] = value } } }. A value is a string, vim.NIL or, if
-- not SQL, a typed cell (see types.lua).
-- Added rows are numbered after the ones of the result; in them a column
-- without a value gets the database's default.

local schema = require("config.database.schema")

local M = {}

local function changes(tab)
  tab.changes = tab.changes or { cells = {}, deleted = {}, added = {} }
  return tab.changes
end

--- Why the rows of `tab` cannot be edited, or the cell at `row`, `column`; nil if
--- they can.
function M.refusal(tab, row, column)
  if not tab.table then
    return "Only the data of a table can be edited: open one with <CR> in the database window"
  end
  local refusal = tab.connection.type.refusal(tab, row, column)
  if refusal then
    return refusal
  elseif tab.connection.read_only then
    return tab.connection.name .. " is read-only (R in the database window changes that)"
  elseif not (tab.result and tab.result.columns) or tab.running then
    return "Nothing is loaded yet"
  end
end

function M.row_count(tab)
  return #tab.result.rows + (tab.changes and #tab.changes.added or 0)
end

--- The value of a cell, pending changes included, and whether it is changed.
--- nil: the default of a new row.
function M.value(tab, row, column)
  local original = tab.result.rows[row]
  if not tab.changes then
    return original[column], false
  elseif not original then
    return tab.changes.added[row - #tab.result.rows][column], false
  end
  local changed = (tab.changes.cells[row] or {})[column]
  if changed ~= nil then
    return changed, true
  end
  return original[column], false
end

--- The highlight group of a whole row.
function M.row_group(tab, row)
  if not tab.changes then
    return nil
  elseif row > #tab.result.rows then
    return "DiffAdd"
  end
  return tab.changes.deleted[row] and "DiffDelete" or nil
end

--- How many rows have pending changes.
function M.count(tab)
  if not tab.changes then
    return 0
  end
  local rows = vim.tbl_extend("keep", {}, tab.changes.deleted)
  for row in pairs(tab.changes.cells) do
    rows[row] = true
  end
  return vim.tbl_count(rows) + #tab.changes.added
end

function M.set(tab, row, column, value)
  local pending = changes(tab)
  local original = tab.result.rows[row]
  if not original then
    pending.added[row - #tab.result.rows][column] = value
    return
  end
  local cells = pending.cells[row] or {}
  cells[column] = value
  if original[column] == value then
    cells[column] = nil
  end
  pending.cells[row] = next(cells) and cells or nil
end

--- Adds an empty row and returns its number.
function M.add(tab)
  table.insert(changes(tab).added, {})
  return M.row_count(tab)
end

--- Marks a row for deletion, or takes that back; a new row just goes away.
function M.toggle_deleted(tab, row)
  local pending = changes(tab)
  if row > #tab.result.rows then
    table.remove(pending.added, row - #tab.result.rows)
  else
    pending.deleted[row] = not pending.deleted[row] or nil
  end
end

--- `value` as an SQL literal.
function M.literal(dialect, column, value)
  if value == nil or value == vim.NIL then
    return "null"
  elseif type(value) == "table" and value.binary then
    local hex = value.text:sub(3)
    return dialect == "postgresql" and "'\\x" .. hex .. "'"
      or (dialect == "sqlserver" and "0x" .. hex or "X'" .. hex .. "'")
  end
  local text = type(value) == "table" and value.text or value
  if require("config.database.grid_view").is_numeric(column) and text:find("^%-?%d+%.?%d*$") then
    return text
  elseif dialect == "mysql" or dialect == "mariadb" then
    text = text:gsub("\\", "\\\\")
  end
  return "'" .. text:gsub("'", "''") .. "'"
end

--- The pending changes as statements: { sql with ?, parameters = { { jdbc type,
--- value } }, shown = the same with its values filled in }. nil and a message
--- when a row cannot be identified.
function M.statements(tab)
  local model, columns = tab.connection.model, tab.result.columns
  local name = schema.table_name(model, tab.table)
  local index = {}
  for c, column in ipairs(columns) do
    index[column.name] = c
  end
  local statements = {}

  -- `parts` alternates between SQL and { column, value }
  local function add(parts)
    local sql, shown, parameters = "", "", {}
    for _, part in ipairs(parts) do
      if type(part) == "string" then
        sql, shown = sql .. part, shown .. part
      else
        -- H2 would store the text as one JSON string
        local cast = model.dialect == "h2" and columns[part[1]].type == "JSON" and " format json" or ""
        sql = sql .. "?" .. cast
        shown = shown .. M.literal(model.dialect, columns[part[1]], part[2]) .. cast
        table.insert(parameters, { columns[part[1]].jdbc, part[2] })
      end
    end
    table.insert(statements, { sql = sql, shown = shown .. ";", parameters = parameters })
  end
  local function quoted(c)
    return schema.quote(model, columns[c].name)
  end
  local function where(parts, row)
    for i, key in ipairs(tab.table.primary.columns) do
      local c = index[key]
      local value = tab.result.rows[row][c]
      if type(value) == "table" then
        return false
      end
      table.insert(parts, (i == 1 and " where " or " and ") .. quoted(c) .. " = ")
      table.insert(parts, { c, value })
    end
    return true
  end

  for row = 1, #tab.result.rows do
    local cells = tab.changes.cells[row]
    local parts
    if tab.changes.deleted[row] then
      parts = { "delete from " .. name }
    elseif cells then
      parts = { "update " .. name .. " set " }
      for c = 1, #columns do
        if cells[c] ~= nil then
          table.insert(parts, (#parts > 1 and ", " or "") .. quoted(c) .. " = ")
          table.insert(parts, { c, cells[c] })
        end
      end
    end
    if parts then
      if not where(parts, row) then
        return nil, "The primary key of row " .. row .. " is too long or binary"
      end
      add(parts)
    end
  end
  for _, cells in ipairs(tab.changes.added) do
    local names, parts = {}, {}
    for c = 1, #columns do
      if cells[c] ~= nil then
        table.insert(names, quoted(c))
        table.insert(parts, #parts == 0 and "" or ", ")
        table.insert(parts, { c, cells[c] })
      end
    end
    if #names == 0 then
      return nil, "A new row has no values yet"
    end
    table.insert(parts, 1, ("insert into %s (%s) values ("):format(name, table.concat(names, ", ")))
    table.insert(parts, ")")
    add(parts)
  end
  return statements
end

return M
