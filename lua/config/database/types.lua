-- What kind of database a data source is, by the scheme of its url. The tree,
-- grid and console ask the module of that type for what differs:
--
--   label, sql = true for JDBC, filetype and extension of its console,
--   terminator = what ends a statement
--   connect(root, options, on_done)     on_done(client, result) or (nil, message)
--   load(connection, model, is_current, on_change, on_error)    as schema.load()
--   rows(add, source, connection, ui)   the tree below a connected source
--   children(connection, node, filter, callback)      see tree_nodes.lua
--   prepare(connection, table, callback)              before its data is shown
--   view(tab)               the statement of a table view; nil and why not
--   sorts_rows              a view is sorted here, not by the database
--   refusal(tab, row, column)           why it cannot be edited, or nil
--   typed(tab, row, column, text)       the new value; nil and why not
--   changes(tab)            pending changes: { shown } each; nil and why not
--   arguments(changes)      of the "apply" request
--   to_json(value)          a typed cell for the JSON export
--   complete(ctx, text, offset, callback)             items for blink.cmp
--   statements, statement_at, classify, parameters, bind, locate: see sql.lua
--   is_secret(statement)    keep it out of the history
--
-- A client has request(command, arguments, callback) with "run", "apply", "use",
-- "readonly", ..., cancel(id), close(), and pending = callbacks by id, which get
-- an error when it closes. "run" gets what grid.lua's run() sends. A cell is a
-- string, vim.NIL, or { text, size, binary, type }: without a type it is cut or
-- binary and cannot be edited; type "missing" is a field the document lacks.

local M = {}

local BY_SCHEME = {
  mongodb = "mongo",
  ["mongodb+srv"] = "mongo",
  redis = "redis",
  rediss = "redis",
  http = "elastic",
  https = "elastic",
}
local BY_FILETYPE = { mongodb = "mongo", redis = "redis", elasticsearch = "elastic" }

--- What `a` offers in the database window.
M.TEMPLATES = {
  { "PostgreSQL", "jdbc:postgresql://localhost:5432/%s" },
  { "MySQL", "jdbc:mysql://localhost:3306/%s" },
  { "MariaDB", "jdbc:mariadb://localhost:3306/%s" },
  { "SQL Server", "jdbc:sqlserver://localhost:1433;databaseName=%s;encrypt=false" },
  { "Oracle", "jdbc:oracle:thin:@//localhost:1521/%s" },
  { "H2 file", "jdbc:h2:file:./data/%s" },
  { "SQLite file", "jdbc:sqlite:%s.db" },
  { "MongoDB", "mongodb://localhost:27017/%s" },
  { "Redis", "redis://localhost:6379/0" },
  { "Elasticsearch / OpenSearch", "http://localhost:9200" },
}

--- The type of a data source with this url; JDBC when there is none yet.
function M.of(url)
  return require("config.database." .. (BY_SCHEME[(url or ""):match("^([%w+]+):")] or "jdbc"))
end

--- The type whose statements a buffer has.
function M.of_buffer(buf)
  return require("config.database." .. (BY_FILETYPE[vim.bo[buf].filetype] or "jdbc"))
end

--- The one of `statements` at a 1-based byte offset, else the next one.
function M.statement_at(statements, offset)
  for _, statement in ipairs(statements) do
    if offset <= statement.stop then
      return statement
    end
  end
  return statements[#statements]
end

--- What a cell shows for a field that is not there.
M.MISSING = { text = "", size = 0, type = "missing" }

--- `value` as a cell, cut to `longest` bytes (0: not at all). `kind` nil: a string.
function M.cell(value, kind, longest)
  if longest > 0 and #value > longest then
    return { text = value:sub(1, longest + vim.str_utf_start(value, longest + 1)), size = #value }
  end
  return kind and { text = value, size = #value, type = kind } or value
end

local NUMBER = 8 -- java.sql.Types.DOUBLE, see grid_view.is_numeric()

--- Columns and rows of `documents`, each a list of { name, cell }: a column per
--- name, in the order they first appear.
function M.table_of(documents)
  local columns, index = {}, {}
  for _, document in ipairs(documents) do
    for _, field in ipairs(document) do
      local name, kind = field[1], type(field[2]) == "table" and field[2].type or "string"
      if not index[name] then
        table.insert(columns, { name = name, types = {}, numeric = true })
        index[name] = #columns
      end
      local column = columns[index[name]]
      if field[2] ~= vim.NIL then
        column.numeric = column.numeric and kind == "number"
        if not vim.list_contains(column.types, kind) then
          table.insert(column.types, kind)
        end
      end
    end
  end
  for i, column in ipairs(columns) do
    local numeric = column.numeric and #column.types > 0
    columns[i] = { name = column.name, type = table.concat(column.types, "|"), jdbc = numeric and NUMBER or nil }
  end
  local rows = {}
  for r, document in ipairs(documents) do
    local row = {}
    for c = 1, #columns do
      row[c] = M.MISSING
    end
    for _, field in ipairs(document) do
      row[index[field[1]]] = field[2]
    end
    rows[r] = row
  end
  return columns, rows
end

return M
