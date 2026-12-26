-- From Java code to the database: running the SQL of an @Query, and opening the
-- table of an @Entity. java_nosql.lua does the same for the other databases.

local console = require("config.database.console")
local database = require("config.database")
local grid = require("config.database.grid")
local java = require("config.database.java_reader")
local jdbc = require("config.database.jdbc")
local nosql = require("config.database.java_nosql")
local schema = require("config.database.schema")
local sql = require("config.database.sql")

local M = {}

-- -- @Query ----------------------------------------------------------------

--- The SQL of the @Query at the cursor, on it or on its method; nil and why not.
local function native_query(name, arguments, text)
  local native = name == "NativeQuery"
    or (arguments.nativeQuery and arguments.nativeQuery[1].text == "true")
    or text:find("import%s+org%.springframework%.data%.jdbc%.repository%.query%.Query") ~= nil
  if not native then
    return nil, "This is JPQL, which only Hibernate can run; a native query (nativeQuery = true) can be run"
  end
  local query, culprit = java.constant(arguments.value)
  if not query then
    return nil, culprit and ("The query is not only made of literals: " .. culprit) or "This @Query has no query"
  end
  return query
end

--- :DatabaseRunQuery
function M.run_query()
  local name, arguments, text = java.annotation_at_cursor({ Query = true, NativeQuery = true, Aggregation = true })
  if not name then
    vim.notify("No @Query at the cursor", vim.log.levels.WARN)
    return
  elseif nosql.run_query(name, arguments, text) then
    return
  end
  local query, problem = native_query(name, arguments, text)
  if not query then
    vim.notify(problem, vim.log.levels.WARN)
    return
  end
  -- :#{#user.id} is a value too, and gets asked for under a name like it
  query = query:gsub("[:?]#(%b{})", function(expression)
    return ":" .. expression:gsub("%W+", "_"):gsub("^_+", ""):gsub("_+$", "")
  end)
  local ctx = database.context()
  database.with_connection(ctx, function(connection)
    console.run(ctx, connection, sql.statements(query, connection.model.dialect), {})
  end, jdbc)
end

-- -- @Entity ---------------------------------------------------------------

--- What Spring's naming strategy makes of a name: userAccount -> user_account.
local function snake_case(name)
  return name:gsub("%.", "_"):gsub("([%l%d])(%u)%f[%l%d]", "%1_%2"):lower()
end

--- { name, schema } of the entity at the cursor (or the last one before it, or
--- the first of the file), as written; nil when there is none.
local function entity_at_cursor()
  local tokens, cursor = java.read_buffer()
  local found, entity, tbl = nil, nil, nil
  for i, token in ipairs(tokens) do
    if token.kind == "word" and i > 1 then
      local annotated = tokens[i - 1].text == "@"
      if annotated and (token.text == "Entity" or token.text == "Table") then
        local arguments, last = java.annotation(tokens, i)
        arguments.from = tokens[i - 1].from
        arguments.to = tokens[last].to
        if token.text == "Entity" then
          entity = arguments
        else
          tbl = arguments
        end
      elseif (token.text == "class" or token.text == "record") and tokens[i - 1].text ~= "." and tokens[i + 1] then
        if entity then
          local start = math.min(entity.from, tbl and tbl.from or math.huge)
          if found and start > cursor then
            return found
          end
          found = {
            name = java.constant(tbl and tbl.name) or java.constant(entity.name) or tokens[i + 1].text,
            schema = java.constant(tbl and (tbl.schema or tbl.catalog)),
          }
        end
        entity, tbl = nil, nil
      end
    end
  end
  return found
end

--- :DatabaseTable
function M.open_table()
  local entity = entity_at_cursor()
  if not entity then
    if not nosql.open_documents() then
      vim.notify("No @Entity, @Document or @RedisHash here", vim.log.levels.WARN)
    end
    return
  end
  local ctx = database.context()
  database.with_connection(ctx, function(connection)
    database.when_loaded(connection, function()
      local model = connection.model
      local name = entity.name:gsub('^[`"]', ""):gsub('[`"]$', "")
      local tbl = schema.find_table(model, snake_case(name), entity.schema)
        or schema.find_table(model, name, entity.schema)
      if tbl then
        grid.open_table(connection, tbl)
      else
        local message = "%s has no table %s (r in the database window reads the structure again)"
        vim.notify(message:format(connection.name, snake_case(name)), vim.log.levels.WARN)
      end
    end)
  end, jdbc)
end

return M
