-- The blink.cmp source for consoles (those that are not SQL: completion_nosql.lua)
-- and .sql buffers: tables, columns, schemas, keywords and
-- join conditions, from the active connection or the schema last seen.

local database = require("config.database")
local schema = require("config.database.schema")
local sql = require("config.database.sql")
local types = require("config.database.types")

local Source = {}
Source.__index = Source

local KIND = { column = 5, table = 7, schema = 9, keyword = 14, condition = 24 } -- LSP CompletionItemKind

-- what the fuzzy matcher adds, so that keywords do not hide the rest
local SCORE = { condition = 20, column = 6, table = 4, schema = 2 }

local function set(words)
  local result = {}
  for _, word in ipairs(words) do
    result[word] = true
  end
  return result
end

local BEFORE_TABLE = set({ "from", "join", "into", "update", "table", "truncate", "describe" })
local CLAUSES =
  set({ "from", "where", "on", "set", "select", "group", "order", "having", "values", "using", "returning" })

local function word(token)
  return token and token.kind == "word" and token.text:lower() or ""
end

local function name_of(token)
  if token and token.kind == "quoted" then
    return token.text:sub(2, -2)
  end
  return token and token.kind == "word" and token.text or nil
end

-- The tables a statement names: { table, alias = as written, at = token index }.
local function table_references(tokens, model)
  local references = {}
  local depth, from_depth = 0, nil
  for i, token in ipairs(tokens) do
    if token.text == "(" then
      depth = depth + 1
    elseif token.text == ")" then
      depth = depth - 1
    elseif word(token) == "from" then
      from_depth = depth
    elseif CLAUSES[word(token)] and from_depth == depth then
      from_depth = nil
    end
    if BEFORE_TABLE[word(token)] or (token.text == "," and from_depth == depth) then
      local at = i + 1
      local name, schema_name = name_of(tokens[at]), nil
      while name and tokens[at + 1] and tokens[at + 1].text == "." and name_of(tokens[at + 2]) do
        schema_name, name, at = name, name_of(tokens[at + 2]), at + 2
      end
      local tbl = name and schema.find_table(model, name, schema_name)
      if tbl then
        local alias = tokens[at + 1]
        if word(alias) == "as" then
          alias = tokens[at + 2]
        end
        local named = name_of(alias) and not sql.KEYWORDS[word(alias)]
        table.insert(references, { table = tbl, alias = named and alias.text or tokens[at].text, at = i })
      end
    end
  end
  return references
end

-- "o.customer_id = c.id" for the foreign keys between the table joined last
-- before token `at` and the ones before it.
local function join_conditions(references, at, model)
  local before = vim.tbl_filter(function(reference)
    return reference.at < at
  end, references)
  local joined = table.remove(before)
  local conditions = {}
  local function add(from, to)
    for _, key in ipairs(from.table.foreign) do
      if key.table == to.table.name and (key.schema or to.table.schema) == to.table.schema then
        local parts = {}
        for i, column in ipairs(key.columns) do
          local left = from.alias .. "." .. schema.quote(model, column)
          parts[i] = left .. " = " .. to.alias .. "." .. schema.quote(model, key.references[i])
        end
        table.insert(conditions, table.concat(parts, " and "))
      end
    end
  end
  for _, other in ipairs(joined and before or {}) do
    add(joined, other)
    if joined.table ~= other.table then
      add(other, joined)
    end
  end
  return conditions
end

--- The items for a 0-based byte `offset` into `text`.
function Source.items(model, text, offset)
  local items, seen = {}, {}
  local function add(kind, label, insert, detail, order)
    if not seen[kind .. insert] then
      seen[kind .. insert] = true
      table.insert(items, {
        label = label,
        insertText = insert,
        kind = KIND[kind],
        labelDetails = detail and { description = detail } or nil,
        sortText = (order or 5) .. label:lower(),
        score_offset = SCORE[kind] or 0,
      })
    end
  end
  local function add_columns(tbl, order)
    for _, column in ipairs(tbl.columns) do
      add("column", column.name, schema.quote(model, column.name), column.type .. "  " .. tbl.name, order)
    end
  end
  local function add_tables(schema_name)
    for _, item in ipairs(model.schemas) do
      if not schema_name or item.name:lower() == schema_name:lower() then
        for _, tbl in ipairs(item.tables or {}) do
          local insert = schema_name and schema.quote(model, tbl.name) or schema.table_name(model, tbl)
          add("table", tbl.name, insert, item.name, tbl.schema == model.current and 1 or 2)
        end
      end
    end
  end

  for _, token in ipairs(sql.tokens(text, model.dialect)) do
    local open = token.text:sub(1, 2) == "--" or token.to == #text -- the cursor at its end is still inside
    local inside = token.from <= offset and offset < token.to + (open and 1 or 0)
    if inside and (token.kind == "comment" or token.kind == "string") then
      return {}
    end
  end
  local statement = sql.statement_at(text, offset, model.dialect)
  if statement and (offset < statement.from or (statement.stop > statement.to and offset >= statement.stop)) then
    statement = nil -- before the first word or behind the last ;
  end
  local tokens = statement and statement.tokens or {}
  local cursor = statement and offset - statement.from + 1 or 0
  local at = 0 -- index of the last token before what is being typed
  for i, token in ipairs(tokens) do
    local typing = token.to >= cursor and (token.kind == "word" or token.kind == "quoted")
    if token.from <= cursor and not typing then
      at = i
    end
  end
  local previous = tokens[at]
  local references = table_references(tokens, model)

  if previous and previous.text == "." then
    local qualifier = name_of(tokens[at - 1])
    if not qualifier then
      return {}
    end
    for _, reference in ipairs(references) do
      if reference.alias:gsub('^["`%[]', ""):gsub('["`%]]$', ""):lower() == qualifier:lower() then
        add_columns(reference.table)
      end
    end
    if #items == 0 then
      add_tables(qualifier)
    end
    if #items == 0 then
      local parent = tokens[at - 2] and tokens[at - 2].text == "." and name_of(tokens[at - 3]) or nil
      local tbl = schema.find_table(model, qualifier, parent)
      if tbl then
        add_columns(tbl)
      end
    end
    return items
  end

  local clause = ""
  for i = at, 1, -1 do
    if CLAUSES[word(tokens[i])] then
      clause = word(tokens[i])
      break
    end
  end
  if BEFORE_TABLE[word(previous)] or (previous and previous.text == "," and clause == "from") then
    add_tables()
    for _, item in ipairs(model.schemas) do
      add("schema", item.name, schema.quote(model, item.name), "schema", 3)
    end
    return items
  end
  if word(previous) == "on" then
    for _, condition in ipairs(join_conditions(references, at, model)) do
      add("condition", condition, condition, "foreign key", 0)
    end
  end
  for _, reference in ipairs(references) do
    add_columns(reference.table, 1)
    add("table", reference.alias, reference.alias, reference.table.name, 2)
  end
  local typed = text:sub(1, offset):match("[%w_]*$")
  local upper = typed:find("%u") and not typed:find("%l")
  for keyword in pairs(sql.KEYWORDS) do
    add("keyword", upper and keyword:upper() or keyword, upper and keyword:upper() or keyword, nil, 4)
  end
  return items
end

function Source.new()
  return setmetatable({}, Source)
end

function Source:get_trigger_characters()
  return types.of_buffer(0).sql and { "." } or { ".", "$", "/", ":" }
end

-- Items of another type of database, which replace what is typed before the cursor.
local function complete_other(type, ctx, text, offset, cursor, callback)
  type.complete(ctx, text, offset, function(items, typed)
    local line = cursor[1] - 1
    for _, item in ipairs(items) do
      item.filterText = item.label
      item.textEdit = {
        newText = item.insertText,
        range = {
          start = { line = line, character = cursor[2] - #typed },
          ["end"] = { line = line, character = cursor[2] },
        },
      }
    end
    callback({ items = items, is_incomplete_forward = true, is_incomplete_backward = true })
  end)
end

function Source:get_completions(context, callback)
  local buf = context.bufnr
  local type = types.of_buffer(buf)
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  local offset = vim.api.nvim_buf_get_offset(buf, context.cursor[1] - 1) + context.cursor[2]
  if not type.sql then
    complete_other(type, database.context(buf), text, offset, context.cursor, callback)
    return
  end
  local model = database.model(database.context(buf)) or { schemas = {} }
  callback({
    items = Source.items(model, text, offset),
    is_incomplete_forward = false,
    is_incomplete_backward = false,
  })
end

return Source
