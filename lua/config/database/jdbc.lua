-- Databases with a JDBC driver, as types.lua describes a type.

local client = require("config.database.client")
local edit = require("config.database.grid_edit")
local schema = require("config.database.schema")
local sql = require("config.database.sql")

local M = setmetatable({
  label = "SQL",
  sql = true,
  filetype = "sql",
  extension = "sql",
  terminator = ";",
  filter_prompt = "where ",
  connect = client.connect,
  changes = edit.statements,
  rows = require("config.database.tree_tables").rows,
}, { __index = sql })

function M.load(connection, ...)
  schema.load(connection.client, ...)
end

function M.prepare(connection, tbl, callback)
  if tbl.keys_loaded then
    callback()
  else
    schema.load_keys(connection.client, { tbl }, callback)
  end
end

function M.is_secret(statement)
  return false -- console.lua looks for passwords itself
end

function M.view(tab)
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
  local statements = sql.statements(table.concat(parts, " "), model.dialect)
  if #statements ~= 1 or not sql.classify(statements[1]).reads then
    return nil, "Not a condition: " .. tab.where
  end
  return statements[1]
end

function M.refusal(tab)
  if tab.table.kind == "view" then
    return tab.table.name .. " is a view"
  elseif not tab.table.primary then
    return tab.table.name .. " has no primary key to find a row by"
  end
end

function M.typed(_, _, _, text)
  return text
end

function M.arguments(statements)
  local arguments = {}
  for _, statement in ipairs(statements) do
    vim.list_extend(arguments, { statement.sql, #statement.parameters })
    for _, parameter in ipairs(statement.parameters) do
      vim.list_extend(arguments, parameter)
    end
  end
  return arguments
end

return M
