-- From Java code to databases that are not SQL: the queries of repositories for
-- MongoDB and Elasticsearch, @Document classes and @RedisHash.

local console = require("config.database.console")
local database = require("config.database")
local grid = require("config.database.grid")
local java = require("config.database.java_reader")
local shell = require("config.database.mongo_shell")

local M = {}

local MONGO = "org.springframework.data.mongodb"
local ELASTIC = "org.springframework.data.elasticsearch"

local function type_of(name)
  return require("config.database." .. name)
end

local function warn(message)
  vim.notify(message, vim.log.levels.WARN)
end

-- -- Classes ---------------------------------------------------------------

-- { kind = "mongo" | "elastic" | "redis", name = of the collection, index or
-- keyspace }, from an annotated class called `class`, or with `cursor` the one
-- there; nil when there is none.
local function document_of(text, class, cursor)
  local tokens, found, annotated = java.tokens(text), nil, nil
  for i, token in ipairs(tokens) do
    local before = (tokens[i - 1] or {}).text
    if token.kind == "word" and before == "@" and (token.text == "Document" or token.text == "RedisHash") then
      local arguments = java.annotation(tokens, i)
      local kind = token.text == "RedisHash" and "redis"
        or (arguments.indexName or text:find(ELASTIC, 1, true)) and "elastic"
        or "mongo"
      annotated = { kind = kind, arguments = arguments, from = token.from }
    elseif (token.text == "class" or token.text == "record") and before ~= "." and tokens[i + 1] then
      if annotated and (not class or tokens[i + 1].text == class) then
        if found and annotated.from > cursor then
          break
        end
        annotated.class = tokens[i + 1].text
        found = annotated
      end
      annotated = nil
    end
  end
  if not found then
    return nil
  end
  local arguments = found.arguments
  local value = arguments.indexName or arguments.collection or arguments.value
  local name, culprit = java.constant(value)
  if value and (not name or name:find("[#$]{")) then
    return nil, ("The name of %s is not a literal: %s"):format(found.class, culprit or name)
  elseif not name then -- what Spring Data calls it
    local package = text:match("%f[%w]package%s+([%w_.]+)%s*;")
    name = found.kind == "redis" and (package and package .. "." or "") .. found.class
      or found.class:gsub("^%u", string.lower)
  end
  return { kind = found.kind, name = name }
end

--- Opens the documents or keys of the class at the cursor; false when there is none.
function M.open_documents()
  local _, cursor, text = java.read_buffer()
  local found, problem = document_of(text, nil, cursor)
  if not found then
    if problem then
      warn(problem)
    end
    return problem ~= nil
  end
  database.with_connection(database.context(), function(connection)
    local tbl = { name = found.name }
    if found.kind == "mongo" then
      tbl.database, tbl.kind = connection.client.current, "table"
    elseif found.kind == "redis" then
      tbl.name = found.name .. ":*"
      tbl.pattern = require("config.database.redis_commands").escape_pattern(found.name) .. ":*"
      tbl.database = connection.client.db
    end
    grid.open_table(connection, tbl)
  end, type_of(found.kind))
  return true
end

local function read_file(path)
  return require("config.spring_run.env_file").read_text(path)
end

-- The source of the class `name` as the file `text` sees it.
local function source_of(name, text)
  local here = vim.api.nvim_buf_get_name(0)
  local package = text:match("%f[%w]package%s+([%w_.]+)%s*;") or ""
  local imported = text:match("%f[%w]import%s+([%w_.]+%." .. name .. ")%s*;")
  local paths = { vim.fs.dirname(here) .. "/" .. name .. ".java" }
  if imported then
    local own = package:gsub("%.", "/")
    local source_root = vim.fs.dirname(here):sub(1, -#own - 1)
    paths[1] = source_root .. imported:gsub("%.", "/") .. ".java"
  end
  if not vim.uv.fs_stat(paths[1]) then -- another module
    local ending = "/" .. (imported or package .. "." .. name):gsub("%.", "/") .. ".java"
    local root = database.context().root
    for directory, kind in vim.fs.dir(root, {
      depth = 4,
      skip = function(path)
        return not path:find("^%.") and not vim.list_contains({ "target", "build", "node_modules", "src" }, vim.fs.basename(path))
      end,
    }) do
      if kind == "directory" then
        table.insert(paths, root .. "/" .. directory .. "/src/main/java" .. ending)
      end
    end
  end
  for _, path in ipairs(paths) do
    if vim.uv.fs_stat(path) then
      return read_file(path)
    end
  end
end

-- What the repository in `text` is for: as document_of(), or nil and why not.
local function repository_document(text)
  local class = text:match("extends%s+[%w_.,%s<>]-Repository%s*<%s*([%w_]+)")
  if not class then
    return nil, "No repository with an entity class here"
  end
  local inside, problem = document_of(text, class)
  if inside or problem then
    return inside, problem
  end
  local source = source_of(class, text)
  if not source then
    return nil, "The source of " .. class .. " is not in this project"
  end
  inside, problem = document_of(source, class)
  return inside, problem or class .. " is no @Document"
end

-- -- Queries ---------------------------------------------------------------

-- An argument that is a string or a list of them.
local function constants(parts)
  if not parts or parts[1].text ~= "{" then
    local one, culprit = java.constant(parts)
    return one and { one } or nil, culprit
  end
  local list, current = {}, {}
  for i = 2, #parts do
    if parts[i].text == "," or i == #parts then
      if #current > 0 then
        local one, culprit = java.constant(current)
        if not one then
          return nil, culprit
        end
        table.insert(list, one)
      end
      current = {}
    else
      table.insert(current, parts[i])
    end
  end
  return list
end

local function is_true(argument)
  return argument ~= nil and argument[1].text == "true"
end

-- The statement for the shell; nil and why not.
local function mongo_statement(name, arguments, collection)
  local target = shell.collection_name(nil, collection)
  local value, culprit = constants(arguments.pipeline or arguments.value)
  if culprit or not (value or name == "Query") then
    return nil, "The query is not only made of literals: " .. (culprit or name)
  end
  if name == "Aggregation" then
    return ("%s.aggregate([\n  %s\n])"):format(target, table.concat(value, ",\n  "))
  end
  local filter = value and value[1] and value[1]:find("%S") and value[1] or "{}"
  local method = is_true(arguments.count) and "countDocuments"
    or is_true(arguments.exists) and "countDocuments"
    or is_true(arguments.delete) and "deleteMany"
  if method then
    return ("%s.%s(%s)"):format(target, method, filter)
  end
  local fields, sort = java.constant(arguments.fields), java.constant(arguments.sort)
  return ("%s.find(%s%s)%s"):format(
    target,
    filter,
    fields and fields:find("%S") and ", " .. fields or "",
    sort and sort:find("%S") and ".sort(" .. sort .. ")" or ""
  )
end

--- Runs the annotation `name` if it is for one of these databases; false if not.
function M.run_query(name, arguments, text)
  local kind = (name == "Aggregation" or text:find(MONGO, 1, true)) and "mongo"
    or text:find(ELASTIC, 1, true) and "elastic"
    or nil
  if not kind or name == "NativeQuery" then
    return false
  end
  local document, problem = repository_document(text)
  local statement
  if document and kind == "mongo" then
    statement, problem = mongo_statement(name, arguments, document.name)
  elseif document then
    local query, culprit = java.constant(arguments.value or arguments.query)
    problem = "The query is not only made of literals: " .. (culprit or name)
    statement = query and ('GET /%s/_search\n{ "query": %s }'):format(document.name, query)
  end
  if not statement then
    warn(problem)
    return true
  end
  local type = type_of(kind)
  -- in strings too, a parameter is one here
  local statements = { { text = statement, from = 1, to = #statement, stop = #statement, spring = true } }
  local ctx = database.context()
  database.with_connection(ctx, function(connection)
    console.run(ctx, connection, statements, {})
  end, type)
  return true
end

M.document_of = document_of

return M
