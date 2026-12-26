-- Results as CSV, JSON or INSERT statements.

local edit = require("config.database.grid_edit")
local grid_view = require("config.database.grid_view")
local schema = require("config.database.schema")

local M = {}

local function text_of(value)
  return type(value) == "table" and value.text or value
end

local function csv(_, rows, columns)
  local function field(value)
    if value == vim.NIL or value.type == "missing" then
      return "" -- an empty string gets quotes
    end
    local text = text_of(value)
    return (text == "" or text:find('[",\r\n]') or text:find("^%s") or text:find("%s$"))
        and '"' .. text:gsub('"', '""') .. '"'
      or text
  end
  local lines = {}
  local names = vim.tbl_map(function(column)
    return field(column.name)
  end, columns)
  table.insert(lines, table.concat(names, ","))
  for _, row in ipairs(rows) do
    table.insert(lines, table.concat(vim.tbl_map(field, row), ","))
  end
  return table.concat(lines, "\n") .. "\n"
end

local BOOLEAN = 16 -- java.sql.Types

local function is_json_number(text)
  local whole = text:match("^%-?(%d+)$") or text:match("^%-?(%d+)%.%d+$")
  return whole and (whole == "0" or not whole:find("^0"))
end

local function json(tab, rows, columns)
  local objects = {}
  for _, row in ipairs(rows) do
    local fields = {}
    for c, value in ipairs(row) do
      local text = text_of(value)
      -- as it is: a Lua number would lose digits
      local raw = value ~= vim.NIL
        and (
          grid_view.is_numeric(columns[c]) and is_json_number(text)
          or columns[c].jdbc == BOOLEAN and (text:lower() == "true" or text:lower() == "false")
        )
      if type(value) == "table" and value.type then
        raw = tab.connection.type.to_json(value) -- nil for a missing field
      else
        raw = raw and text:lower() or vim.json.encode(text)
      end
      table.insert(fields, raw and vim.json.encode(columns[c].name) .. ": " .. raw)
    end
    table.insert(objects, "  {" .. table.concat(fields, ", ") .. "}")
  end
  return "[\n" .. table.concat(objects, ",\n") .. "\n]\n"
end

local function inserts(tab, rows, columns)
  local model = tab.connection.model
  local names = vim.tbl_map(function(column)
    return schema.quote(model, column.name)
  end, columns)
  local target = tab.table and schema.table_name(model, tab.table) or "table_name"
  local start = ("insert into %s (%s) values ("):format(target, table.concat(names, ", "))
  local lines = {}
  for _, row in ipairs(rows) do
    local values = {}
    for c, value in ipairs(row) do
      values[c] = edit.literal(model.dialect, columns[c], value)
    end
    table.insert(lines, start .. table.concat(values, ", ") .. ");\n")
  end
  return table.concat(lines)
end

M.FORMATS = { CSV = csv, JSON = json, ["INSERT statements"] = inserts }
local EXTENSIONS = { CSV = "csv", JSON = "json", ["INSERT statements"] = "sql" }

--- Asks for a format and a file. `load(callback)` gets all rows, not only the
--- page on display.
function M.export(tab, load)
  local formats = { "CSV", "JSON", tab.connection.type.sql and "INSERT statements" or nil }
  vim.ui.select(formats, { prompt = "Export as:" }, function(format)
    if not format then
      return
    end
    local name = (tab.table and tab.table.name:lower():gsub("[^%w._-]+", "_") or "result") .. "." .. EXTENSIONS[format]
    vim.ui.input({ prompt = "Export to: ", default = vim.uv.cwd() .. "/" .. name, completion = "file" }, function(path)
      if not path or path == "" then
        return
      end
      path = vim.fs.normalize(path)
      if vim.uv.fs_stat(path) and vim.fn.confirm(path .. " exists.", "&Overwrite\n&Cancel", 2) ~= 1 then
        return
      end
      load(function(rows, columns)
        if require("config.database.files").write(path, M.FORMATS[format](tab, rows, columns)) then
          vim.notify(("%d rows exported to %s"):format(#rows, path))
        end
      end)
    end)
  end)
end

return M
