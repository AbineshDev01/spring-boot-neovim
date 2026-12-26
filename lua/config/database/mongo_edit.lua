-- Editing documents in the result grid: values that keep their BSON types, and the
-- statements that write the changes. The functions are those of types.lua.

local literal = require("config.database.literal")
local shell = require("config.database.mongo_shell")

local M = {}

function M.refusal(tab, row, column)
  local name = column and tab.result and tab.result.columns[column].name
  if tab.table.kind == "view" then
    return tab.table.name .. " is a view"
  elseif name == "_id" and row and row <= #tab.result.rows then
    return "The _id of a document cannot change"
  elseif name and (name:find(".", 1, true) or name:find("^%$")) then
    return "MongoDB cannot update a field with such a name: " .. name
  end
end

local NUMBERS = { int = "NumberInt", long = "NumberLong", double = "Double", decimal = "NumberDecimal" }
-- by constructor, to tell what the user typed
local TYPED = { NumberInt = "int", Int32 = "int", NumberLong = "long", Long = "long", Double = "double", NumberDecimal = "decimal",
  Decimal128 = "decimal", ISODate = "date", Date = "date", ObjectId = "objectId", UUID = "binData", BinData = "binData" }

--- A cell the way the shell writes its value.
local function written(value)
  if value == vim.NIL then
    return "null"
  elseif type(value) == "string" then
    return vim.json.encode(value)
  elseif value.type == "int" or value.type == "bool" then
    return value.text
  elseif NUMBERS[value.type] then
    return ('%s("%s")'):format(NUMBERS[value.type], value.text)
  elseif value.type == "date" or value.type == "objectId" then
    return ('%s("%s")'):format(value.type == "date" and "ISODate" or "ObjectId", value.text)
  end
  return value.text
end

function M.to_json(value)
  return value.type ~= "missing" and literal.json(literal.parse_all(written(value))) or nil
end

local function is_int(text)
  local number = text:find("^%-?%d+$") and tonumber(text)
  return number and math.abs(number) < 2 ^ 31
end

-- The value of a text the way it is written in the shell; nil if it is none.
local function interpreted(text)
  local node, problem = literal.parse_all(text)
  if not node then
    return nil, problem.message
  elseif node.kind == "string" then
    return node.value
  elseif text:find("^%s*null%s*$") then
    return vim.NIL
  end
  local kind = node.kind
  if kind == "number" then
    kind = is_int(node.json) and "int" or node.json:find("[.eE]") and "double" or "long"
    text = node.json
  elseif node.json == "true" or node.json == "false" then
    kind = "bool"
    text = node.json
  elseif kind == "word" then
    kind = TYPED[text:match("^%s*new%s+(%w+)") or text:match("^%s*(%w+)")] or "value"
    if kind ~= "binData" and kind ~= "value" then
      local extended = vim.json.decode(node.json)
      local _, inner = next(extended)
      text = type(inner) == "table" and inner["$numberLong"] or inner
      if type(text) ~= "string" or (type(inner) == "table" and kind == "date") then
        return nil, "Write the date as text"
      end
    end
  end
  return { text = text, size = #text, type = kind }
end

-- `text` as a value of `kind`; nil when it does not look like one.
local function as_kind(kind, text)
  text = vim.trim(text)
  local fits = kind == "int" and is_int(text)
    or kind == "long" and text:find("^%-?%d+$")
    or (kind == "double" or kind == "decimal") and (tonumber(text) and not text:find("^%-?0x") or text == "NaN")
    or kind == "bool" and (text == "true" or text == "false")
    or kind == "objectId" and text:find("^%x+$") and #text == 24
  if kind == "date" then
    text = literal.iso_date(text)
    fits = text
  end
  return fits and { text = text, size = #text, type = kind } or nil
end

--- What was typed keeps the type of the value it replaces, or of its column. To
--- change the type, a value is written as in the shell: "5", NumberLong(5).
function M.typed(tab, row, column, text)
  if text == vim.NIL then
    return text
  end
  local original = (tab.result.rows[row] or {})[column]
  local known = type(original) == "table" and original.type ~= "missing" and original.type
    or type(original) == "string" and "string"
    or tab.result.columns[column].type
  if known == "string" then
    return text
  end
  if type(original) == "table" and original.text == text and original.type ~= "missing" then
    return original
  end
  local value = as_kind(known, text)
  if value then
    return value
  end
  local problem
  value, problem = interpreted(text)
  if value ~= nil then
    return value
  elseif known == "" or known:find("string", 1, true) then
    return text -- the field was empty or has strings elsewhere
  end
  return nil, ("Not a value of type %s: %s (a text needs quotes here)"):format(known, problem)
end

local function key_text(name)
  return name:find("^[%a_][%w_]*$") and name or vim.json.encode(name)
end

-- { field: value } that only matches what was there before.
local function condition(name, value)
  if type(value) == "table" and value.type == "missing" then
    return key_text(name) .. ": { $exists: false }"
  elseif value == vim.NIL then
    return key_text(name) .. ': { $type: "null" }'
  end
  return ("%s: { $eq: %s }"):format(key_text(name), written(value))
end

function M.changes(tab)
  local columns, list = tab.result.columns, {}
  local target = shell.collection_name(tab.table.database, tab.table.name, tab.connection.model.current)
  local id
  for c, column in ipairs(columns) do
    id = column.name == "_id" and c or id
  end
  local function add(shown, parts)
    parts.db, parts.collection = vim.json.encode(tab.table.database), vim.json.encode(tab.table.name)
    table.insert(list, { shown = target .. shown .. ";", parts = parts })
  end
  local function parsed(text)
    return literal.json(assert(literal.parse_all(text)))
  end
  for row, values in ipairs(tab.result.rows) do
    local cells, deleted = tab.changes.cells[row], tab.changes.deleted[row]
    if cells or deleted then
      if not id or type(values[id]) == "table" and (not values[id].type or values[id].type == "missing") then
        return nil, "Row " .. row .. " has no _id to find it by"
      end
      local filter, set = { "_id: " .. written(values[id]) }, {}
      for c, column in ipairs(columns) do
        if cells and cells[c] ~= nil and not deleted then
          table.insert(filter, condition(column.name, values[c]))
          table.insert(set, key_text(column.name) .. ": " .. written(cells[c]))
        end
      end
      local where = "{ " .. table.concat(filter, ", ") .. " }"
      if deleted then
        add((".deleteOne(%s)"):format(where), { filter = parsed(where) })
      else
        local update = "{ $set: { " .. table.concat(set, ", ") .. " } }"
        add((".updateOne(%s, %s)"):format(where, update), { filter = parsed(where), update = parsed(update) })
      end
    end
  end
  for _, cells in ipairs(tab.changes.added) do
    local fields_of = {}
    for c, column in ipairs(columns) do
      if cells[c] ~= nil then
        table.insert(fields_of, key_text(column.name) .. ": " .. written(cells[c]))
      end
    end
    if #fields_of == 0 then
      return nil, "A new row has no values yet"
    end
    local document = "{ " .. table.concat(fields_of, ", ") .. " }"
    add((".insertOne(%s)"):format(document), { document = parsed(document) })
  end
  return list
end

function M.arguments(changes)
  local parts = vim.tbl_map(function(change)
    local fields_of = {}
    for name, json in vim.spairs(change.parts) do
      table.insert(fields_of, ('"%s":%s'):format(name, json))
    end
    return "{" .. table.concat(fields_of, ",") .. "}"
  end, changes)
  return { '{"changes":[' .. table.concat(parts, ",") .. "]}" }
end

return M
