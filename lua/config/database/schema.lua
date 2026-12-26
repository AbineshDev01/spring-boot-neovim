-- What is in a database, as the tree, completion and schema.sql use it.
--
-- model: { dialect, quote, folding, current, schemas = { schema... } }
-- schema: { name, loaded, tables = { table... } }
-- table: { name, schema, kind = "table" | "view", keys_loaded,
--          columns = { { name, type, not_null, default, primary, foreign } },
--          primary = { name, columns }, foreign = { { name, columns, schema,
--          table, references } }, indexes = { { name, columns, unique } } }

local env_file = require("config.spring_run.env_file")
local files = require("config.database.files")
local sql = require("config.database.sql")

local M = {}

local KEYS_AT_ONCE = 50 -- tables per request, so that other requests get their turn
-- shortcut: with more schemas than this (one per tenant?) only the current one and those
-- opened in the tree are loaded; load by need from completion if somebody misses the others
local MAX_SCHEMAS = 20

local function words(text)
  local set = {}
  for name in text:gmatch("%S+") do
    set[name] = true
  end
  return set
end

local SYSTEM = words("information_schema pg_catalog mysql performance_schema sys")
local SYSTEM_BY_DIALECT = {
  sqlserver = words("guest"),
  oracle = words([[system xdb ctxsys mdsys ordsys ordplugins orddata olapsys wmsys lbacsys dvsys dvf outln dbsnmp
    appqossys audsys gsmadmin_internal ojvmsys anonymous dip oracle_ocm remote_scheduler_agent sysbackup sysdg syskm
    sysrac xs$null sys$umf ggsys gsmcatuser gsmuser dgpdb_int si_informtn_schema dbsfwuser]]),
}

local function is_system(name, dialect)
  name = name:lower()
  return SYSTEM[name]
    or (SYSTEM_BY_DIALECT[dialect] or {})[name]
    or (dialect == "postgresql" and name:find("^pg_") ~= nil)
    or (dialect == "sqlserver" and name:find("^db_") ~= nil)
end

-- -- Names -----------------------------------------------------------------

local PLAIN = { upper = "^[A-Z_][A-Z0-9_]*$", lower = "^[a-z_][a-z0-9_]*$" }

--- `name` as it has to be written in SQL. `mark` overrides the quote character.
function M.quote(model, name, mark)
  local plain = PLAIN[model.folding] or "^[%a_][%w_]*$"
  if name:find(plain) and not sql.RESERVED[name:lower()] and not (model.quoted or {})[name] then
    return name
  end
  mark = mark or model.quote or '"'
  return mark .. name:gsub(mark, mark .. mark) .. mark
end

--- The table's name for a statement; with its schema unless that is the current one.
function M.table_name(model, tbl)
  local name = M.quote(model, tbl.name)
  if tbl.schema == model.current or model.dialect == "sqlite" then
    return name
  end
  return M.quote(model, tbl.schema) .. "." .. name
end

--- The schema called `name`, or the current one. Case does not matter.
function M.find_schema(model, name)
  name = (name or model.current or ""):lower()
  for _, schema in ipairs(model.schemas) do
    if schema.name:lower() == name then
      return schema
    end
  end
end

--- A table by name; without `schema_name` the current schema goes first.
function M.find_table(model, name, schema_name)
  local schemas = { M.find_schema(model, schema_name) }
  if not schema_name then
    vim.list_extend(schemas, model.schemas)
  end
  for _, schema in ipairs(schemas) do
    for _, tbl in ipairs(schema.tables or {}) do
      if tbl.name:lower() == name:lower() then
        return tbl
      end
    end
  end
end

-- -- Loading ---------------------------------------------------------------

local function type_text(name, size, digits)
  local lower = name:lower()
  if name:find("(", 1, true) or size <= 0 or size >= 1000000 then
    return name -- complete already, or unlimited
  elseif lower:find("char") or lower:find("binary") or lower == "raw" then
    return lower:find("large object") and name or ("%s(%d)"):format(name, size)
  elseif (lower == "numeric" or lower == "decimal" or lower == "number") and size <= 1000 then
    return digits > 0 and ("%s(%d,%d)"):format(name, size, digits) or ("%s(%d)"):format(name, size)
  end
  return name
end

local function value(item)
  return item ~= vim.NIL and item or nil
end

--- Loads the tables of a schema with their columns. `callback(error)`.
function M.load_tables(client, schema, callback)
  client:request("tables", { schema.name }, function(result)
    if result.error then
      callback(result.error)
      return
    end
    local by_name = {}
    schema.tables = {}
    for _, row in ipairs(result.tables) do
      if not row[1]:find("^sqlite_") then
        local tbl = { name = row[1], schema = schema.name, kind = row[2], columns = {}, foreign = {}, indexes = {} }
        tbl.keys_loaded = tbl.kind == "view" -- has none
        by_name[tbl.name] = tbl
        table.insert(schema.tables, tbl)
      end
    end
    table.sort(schema.tables, function(a, b)
      return a.name < b.name
    end)
    for _, row in ipairs(result.columns) do
      local tbl = by_name[row[1]]
      if tbl then
        table.insert(tbl.columns, {
          name = row[2],
          type = type_text(row[4], row[5], row[6]),
          not_null = row[7],
          default = value(row[8]),
        })
      end
    end
    schema.loaded = true
    callback()
  end)
end

local function set_keys(tbl, keys)
  table.sort(keys.primary, function(a, b)
    return a[2] < b[2]
  end)
  tbl.primary = keys.primary[1] and { name = value(keys.primary[1][3]), columns = {} }
  local columns = {}
  for _, column in ipairs(tbl.columns) do
    columns[column.name] = column
  end
  for _, row in ipairs(keys.primary) do
    table.insert(tbl.primary.columns, row[1])
    if columns[row[1]] then
      columns[row[1]].primary, columns[row[1]].not_null = true, true
    end
  end
  tbl.foreign = {}
  for _, row in ipairs(keys.foreign) do
    if row[1] == 1 then -- the first column of a key
      table.insert(tbl.foreign, {
        name = value(row[6]),
        schema = value(row[3]) or tbl.schema,
        table = row[4],
        columns = {},
        references = {},
      })
    end
    local key = tbl.foreign[#tbl.foreign]
    table.insert(key.columns, row[2])
    table.insert(key.references, value(row[5]) or row[2])
    if columns[row[2]] then
      columns[row[2]].foreign = key
    end
  end
  local indexes = {}
  tbl.indexes = {}
  for _, row in ipairs(keys.indexes) do
    if not indexes[row[1]] then
      indexes[row[1]] = { name = row[1], columns = {}, unique = row[3] }
      table.insert(tbl.indexes, indexes[row[1]])
    end
    table.insert(indexes[row[1]].columns, row[2])
  end
  tbl.keys_loaded = true
end

--- Loads keys and indexes of `tables`, all of one schema. `callback(error)`.
function M.load_keys(client, tables, callback)
  local arguments = { tables[1].schema }
  for _, tbl in ipairs(tables) do
    table.insert(arguments, tbl.name)
  end
  client:request("keys", arguments, function(result)
    for _, tbl in ipairs(result.error and {} or tables) do
      set_keys(tbl, result.keys[tbl.name])
    end
    callback(result.error)
  end)
end

--- Loads the structure, the current schema first. `on_change(model, done)`
--- comes whenever there is more to show; `done` is true once and at the end.
--- `is_current()` ends the loading when it turns false.
function M.load(client, model, is_current, on_change, on_error)
  local queue
  local function step()
    if not is_current() then
      return
    end
    local schema = queue[1]
    if not schema then
      on_change(model, true)
    elseif not schema.loaded then
      M.load_tables(client, schema, function(err)
        if err then
          on_error(err)
          table.remove(queue, 1)
        end
        on_change(model, false)
        step()
      end)
    else
      local tables = {}
      for _, tbl in ipairs(schema.tables) do
        if not tbl.keys_loaded and #tables < KEYS_AT_ONCE then
          table.insert(tables, tbl)
        end
      end
      if #tables == 0 then
        table.remove(queue, 1)
        step()
        return
      end
      M.load_keys(client, tables, function(err)
        if err then
          on_error(err)
          table.remove(queue, 1)
        end
        on_change(model, false)
        step()
      end)
    end
  end
  client:request("schemas", {}, function(result)
    if result.error then
      on_error(result.error)
      return
    elseif not is_current() then
      return
    end
    model.current = value(result.current)
    model.schemas = {}
    for _, name in ipairs(result.schemas) do
      if not is_system(name, model.dialect) then
        table.insert(model.schemas, { name = name })
      end
    end
    local current = M.find_schema(model)
    if #model.schemas <= MAX_SCHEMAS then
      queue = vim.tbl_filter(function(schema)
        return schema ~= current
      end, model.schemas)
    else
      queue = {}
    end
    if current then -- MySQL has none when the url names no database
      table.insert(queue, 1, current)
    end
    step()
  end)
end

-- -- DDL -------------------------------------------------------------------

local function names(model, list, mark)
  return table.concat(
    vim.tbl_map(function(name)
      return M.quote(model, name, mark)
    end, list),
    ", "
  )
end

--- CREATE TABLE as schema.sql has it; with `complete` also what the language
--- server has no use for: defaults and indexes.
function M.ddl(model, tbl, complete)
  local mark = not complete and '"' or nil
  local function qualified(schema, name)
    local prefix = model.dialect ~= "sqlite" and schema and M.quote(model, schema, mark) .. "." or ""
    return prefix .. M.quote(model, name, mark)
  end
  local lines = {}
  for _, column in ipairs(tbl.columns) do
    local default = complete and column.default and " default " .. vim.trim(column.default) or ""
    local not_null = column.not_null and " not null" or ""
    table.insert(lines, M.quote(model, column.name, mark) .. " " .. column.type .. default .. not_null)
  end
  if tbl.primary then
    table.insert(lines, ("primary key (%s)"):format(names(model, tbl.primary.columns, mark)))
  end
  for _, key in ipairs(tbl.foreign) do
    table.insert(
      lines,
      ("foreign key (%s) references %s(%s)"):format(
        names(model, key.columns, mark),
        qualified(key.schema, key.table),
        names(model, key.references, mark)
      )
    )
  end
  local text = ("create table %s (\n  %s\n);"):format(qualified(tbl.schema, tbl.name), table.concat(lines, ",\n  "))
  if complete then
    for _, index in ipairs(tbl.indexes) do
      text = text
        .. ("\ncreate %sindex %s on %s (%s);"):format(
          index.unique and "unique " or "",
          M.quote(model, index.name),
          qualified(tbl.schema, tbl.name),
          names(model, index.columns)
        )
    end
  end
  return text
end

local function schema_file(root)
  return root .. "/.java-analyzer/database/schema.sql"
end

--- Writes schema.sql, which the language server and offline completion read.
function M.write(root, source_name, model)
  local parts = { "-- live schema: " .. source_name:gsub("%s+", " ") }
  for _, schema in ipairs(model.schemas) do
    for _, tbl in ipairs(schema.tables or {}) do
      if #tbl.columns > 0 then
        table.insert(parts, M.ddl(model, tbl))
      end
    end
  end
  local text = table.concat(parts, "\n") .. "\n"
  -- unchanged: no reason to wake up the language server
  if env_file.read_text(schema_file(root)) ~= text then
    files.write(files.path(root, "database/schema.sql"), text)
  end
end

local function unquoted(token, model)
  if token.kind ~= "quoted" then
    return token.text
  end
  local name = token.text:sub(2, -2):gsub('""', '"')
  model.quoted[name] = true
  return name
end

-- "( a, b )" from token `at` on: the names, and where it ends.
local function name_list(tokens, at, model)
  local list = {}
  repeat
    at = at + 1
    if tokens[at].kind ~= "op" then
      table.insert(list, unquoted(tokens[at], model))
    end
  until tokens[at].text == ")"
  return list, at
end

local function parse_table(tokens, model)
  local at = 3
  local tbl = { kind = "table", keys_loaded = true, columns = {}, foreign = {}, indexes = {} }
  tbl.name = unquoted(tokens[at], model)
  if tokens[at + 1].text == "." then
    tbl.schema, tbl.name = tbl.name, unquoted(tokens[at + 2], model)
    at = at + 2
  end
  at = at + 2 -- behind the (
  while tokens[at] and tokens[at].text ~= ")" do
    local text = tokens[at].text
    if text == "primary" then
      tbl.primary = {}
      tbl.primary.columns, at = name_list(tokens, at + 2, model)
    elseif text == "foreign" then
      local key = { schema = tbl.schema }
      key.columns, at = name_list(tokens, at + 2, model)
      at = at + 2 -- behind `references`
      key.table = unquoted(tokens[at], model)
      if tokens[at + 1].text == "." then
        key.schema, key.table = key.table, unquoted(tokens[at + 2], model)
        at = at + 2
      end
      key.references, at = name_list(tokens, at + 1, model)
      table.insert(tbl.foreign, key)
    else
      local column = { name = unquoted(tokens[at], model), type = "" }
      local depth, last = 0, at
      while not (depth == 0 and (tokens[at + 1].text == "," or tokens[at + 1].text == ")")) do
        at = at + 1
        depth = depth + (tokens[at].text == "(" and 1 or tokens[at].text == ")" and -1 or 0)
      end
      column.not_null = tokens[at].text == "null" and tokens[at - 1].text == "not"
      for i = last + 1, at - (column.not_null and 2 or 0) do
        local glue = tokens[i].from > tokens[i - 1].to + 1 and i > last + 1 and " " or ""
        column.type = column.type .. glue .. tokens[i].text
      end
      table.insert(tbl.columns, column)
    end
    at = at + 1
    at = tokens[at] and tokens[at].text == "," and at + 1 or at
  end
  return tbl
end

local offline = {} -- by path: { mtime, model }

--- The model last written to schema.sql, for when nothing is connected.
function M.offline(root)
  local path = schema_file(root)
  local stat = vim.uv.fs_stat(path)
  if not stat then
    return nil
  end
  local mtime = stat.mtime.sec .. "." .. stat.mtime.nsec
  if not (offline[path] and offline[path].mtime == mtime) then
    local text = env_file.read_text(path) or ""
    local model = { schemas = {}, quoted = {}, source = text:match("^%-%- live schema: ([^\n]*)") }
    local by_name = {}
    for _, statement in ipairs(sql.statements(text)) do
      local ok, tbl = pcall(parse_table, statement.tokens, model)
      if ok then -- else somebody edited the file
        tbl.schema = tbl.schema or "main"
        if not by_name[tbl.schema] then
          by_name[tbl.schema] = { name = tbl.schema, loaded = true, tables = {} }
          table.insert(model.schemas, by_name[tbl.schema])
        end
        table.insert(by_name[tbl.schema].tables, tbl)
      end
    end
    model.current = model.schemas[1] and model.schemas[1].name
    offline[path] = { mtime = mtime, model = model }
  end
  return offline[path].model
end

return M
