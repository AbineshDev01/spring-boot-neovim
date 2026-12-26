-- MongoDB, as types.lua describes a type. mongo_shell.lua has its language,
-- mongo_helper.lua what runs with the project's driver.

local client = require("config.database.client")
local edit = require("config.database.mongo_edit")
local literal = require("config.database.literal")
local shell = require("config.database.mongo_shell")
local types = require("config.database.types")

local M = {
  label = "MongoDB",
  filetype = "mongodb",
  extension = "mongodb",
  terminator = ";",
  filter_prompt = "filter ",
  statements = shell.statements,
  classify = shell.classify,
  rows = require("config.database.tree_nodes").rows,
  refusal = edit.refusal,
  typed = edit.typed,
  changes = edit.changes,
  arguments = edit.arguments,
  to_json = edit.to_json,
}

local HELPER = {
  main = "NvimMongoHelper",
  source = require("config.database.mongo_helper"),
}

-- -- Connecting ------------------------------------------------------------

local GROUP = "org/mongodb/"
local JARS = { "mongodb-driver-sync", "mongodb-driver-core", "bson" }

-- The driver's jars: the project's, else those of one version in ~/.m2.
local function driver(class_paths)
  local legacy = client.on_classpath(class_paths, "mongo-java-driver")
  if legacy then
    return { legacy }
  end
  local jars = {}
  for i, name in ipairs(JARS) do
    jars[i] = client.on_classpath(class_paths, name)
  end
  if vim.tbl_count(jars) == #JARS then
    table.insert(jars, client.on_classpath(class_paths, "bson-record-codec"))
    return jars
  end
  -- an application with the reactive driver only has some of them
  local core = client.on_classpath(class_paths, JARS[2])
  local wanted = core and core:match("mongodb%-driver%-core%-(.*)%.jar$")
  local versions = client.versions_in_m2(GROUP .. JARS[1])
  if wanted then
    table.insert(versions, 1, wanted)
  end
  for _, version in ipairs(versions) do
    local found = {}
    for i, name in ipairs(JARS) do
      found[i] = client.in_m2(GROUP .. name, version)
    end
    if vim.tbl_count(found) == #JARS then
      table.insert(found, client.in_m2(GROUP .. "bson-record-codec", version))
      return found
    end
  end
  return nil,
    ("No MongoDB driver: org.mongodb:mongodb-driver-sync is neither on the project's class path nor in ~/.m2. "
      .. "Add it (spring-boot-starter-data-mongodb brings it), or run\n"
      .. "mvn dependency:get -Dartifact=org.mongodb:mongodb-driver-sync:%s"):format(wanted or "5.5.1")
end

local function encode(text)
  return (text:gsub("[^%w._~-]", function(char)
    return ("%%%02X"):format(char:byte())
  end))
end

-- Requests in the shell's language become the JSON the helper takes.
local function request(self, command, arguments, callback, n)
  if command == "run" then
    arguments = vim.list_slice(arguments)
    local parsed, problem = shell.parse(arguments[1])
    if parsed and parsed.target then
      return self:send("use", { parsed.target }, function(result)
        self.current = not result.error and parsed.target or self.current
        result.columns, result.rows = types.table_of({ { { "database", self.current } } })
        callback(result)
      end)
    end
    local text
    if parsed then
      text, problem = shell.request(parsed)
    end
    if problem then
      vim.schedule(function()
        callback({ error = problem.message, position = problem.offset, ms = 0 })
      end)
      return -1
    end
    arguments[1] = text
  elseif command == "use" then
    local done = callback
    callback = function(result)
      self.current = not result.error and arguments[1] or self.current
      done(result)
    end
  end
  return self:send(command, arguments, callback, n)
end

function M.connect(root, options, on_done)
  local jars, problem = driver((options.info or {}).classPaths or {})
  if not jars then
    on_done(nil, problem)
    return
  end
  -- back into the url: the driver then finds out the rest, as for Spring
  local url = options.url
  if options.user then
    local password = options.password and ":" .. encode(options.password) or ""
    url = url:gsub("^(%a[%w+]*://)", function(scheme)
      return scheme .. encode(options.user) .. password .. "@"
    end)
    options.encoded_password = options.password and encode(options.password)
  end
  local helper = vim.tbl_extend("force", HELPER, { needs = jars })
  client.open(root, helper, jars, options, { url, options.read_only and 1 or 0 }, function(db, result)
    if db then
      db.send, db.request, db.current = db.request, request, result.current
    end
    on_done(db, result)
  end)
end

-- -- Structure -------------------------------------------------------------

-- Runs a database command. `callback(error, reply)`.
local function command(connection, database, text, callback)
  connection.client:request("command", { database, text }, function(result)
    callback(result.error, result.reply and vim.json.decode(result.reply), result.reply)
  end)
end

local function collection_nodes(connection, database, callback)
  local text = '{"listCollections":1,"nameOnly":true,"authorizedCollections":true,"cursor":{"batchSize":10000}}'
  command(connection, database, text, function(err, reply)
    local nodes = {}
    for _, item in ipairs(reply and reply.cursor.firstBatch or {}) do
      if not item.name:find("^system%.") then
        local kind = item.type == "view" and "view" or "table"
        table.insert(nodes, {
          name = item.name,
          icon = kind,
          detail = item.type ~= "collection" and item.type or nil,
          table = { name = item.name, database = database, kind = kind },
        })
      end
    end
    table.sort(nodes, function(a, b)
      return a.name < b.name
    end)
    callback(err, nodes)
  end)
end

function M.load(connection, model, is_current, on_change, on_error)
  model.current = connection.client.current
  command(connection, "admin", '{"listDatabases":1}', function(err, reply)
    if not is_current() then
      return
    end
    local current
    for _, database in ipairs(reply and reply.databases or {}) do
      local node = { name = database.name, icon = "schema", schema = { name = database.name } }
      current = database.name == model.current and node or current
      table.insert(model.nodes, node)
    end
    if not current then -- not created yet, or listing databases is not allowed
      current = { name = model.current, icon = "schema", schema = { name = model.current } }
      table.insert(model.nodes, current)
    end
    table.sort(model.nodes, function(a, b)
      return a.name < b.name
    end)
    collection_nodes(connection, model.current, function(problem, nodes)
      if is_current() then
        current.children = nodes
        if problem then
          on_error(problem)
        end
        on_change(model, true)
      end
    end)
  end)
end

--- The fields of a sample of documents: { path, types, always there } each.
local function fields(connection, tbl, callback)
  connection.client:request("fields", { tbl.database, tbl.name }, function(result)
    tbl.fields = result.fields or tbl.fields
    callback(result.error, result.fields or {})
  end)
end

function M.children(connection, node, _, callback)
  if node.schema then
    collection_nodes(connection, node.name, callback)
    return
  end
  fields(connection, node.table, function(err, list)
    local nodes = {}
    for _, field in ipairs(list) do
      table.insert(nodes, {
        name = field[1],
        icon = field[1] == "_id" and "primary" or "column",
        detail = field[2] .. (field[3] and "" or "?"),
        leaf = true,
      })
    end
    if err or node.table.kind == "view" then
      callback(err, nodes)
      return
    end
    local text = ('{"listIndexes":%s,"cursor":{"batchSize":1000}}'):format(vim.json.encode(node.name))
    command(connection, node.table.database, text, function(_, reply, json)
      -- once more with the order of the keys, which matters
      local ordered = reply and literal.get(literal.get(literal.parse_all(json), "cursor"), "firstBatch")
      for i, index in ipairs(reply and reply.cursor.firstBatch or {}) do
        local keys = {}
        for _, entry in ipairs(literal.get(ordered.items[i], "key").entries) do
          local direction = entry[4].value or entry[4].json
          table.insert(keys, entry[1] .. (direction == "1" and "" or " " .. direction))
        end
        local text_of = index.name .. " (" .. table.concat(keys, ", ") .. ")"
        text_of = text_of .. (index.unique and " unique" or "") .. (index.expireAfterSeconds and " expires" or "")
        table.insert(nodes, { name = index.name, text = text_of, icon = "index", leaf = true })
      end
      callback(nil, nodes)
    end)
  end)
end

--- The collections of the current database, for completion.
function M.collections(connection)
  for _, node in ipairs(connection.model.nodes) do
    if node.name == connection.model.current then
      return node.children or {}
    end
  end
  return {}
end

M.fields = fields

-- -- Statements ------------------------------------------------------------

function M.statement_at(text, offset)
  return types.statement_at(shell.statements(text), offset)
end

function M.is_secret(statement)
  return statement.text:find("pwd", 1, true) ~= nil
end

local function parameters(statement)
  local command_of = shell.parse(statement.text)
  return command_of and command_of.params or {}
end

function M.parameters(statement)
  return literal.parameters(parameters(statement), statement.spring)
end

function M.bind(statement, values)
  return literal.bind(statement.text, parameters(statement), values), {}
end

function M.locate(text, message, position)
  if position and position ~= vim.NIL then
    return position - 1, 1
  end
  local operator = message:match("(%$%a+)")
  local from, to = text:find(operator or "\0", 1, true)
  return from and from - 1, from and to - from + 1
end

function M.view(tab)
  local text = shell.collection_name(tab.table.database, tab.table.name, tab.connection.model.current) .. ".find("
  if tab.where then
    local filter, problem = literal.parse_all(tab.where)
    if not filter or filter.kind ~= "object" then
      return nil, 'Not a filter like { age: { $gt: 3 }, name: "x" }: ' .. (problem and problem.message or tab.where)
    end
    text = text .. tab.where:gsub("//[^\n]*$", "%0\n")
  end
  -- pages need some order
  local sort = tab.sort and ("{ %s: %d }"):format(vim.json.encode(tab.sort.name), tab.sort.descending and -1 or 1)
  return { text = text .. ").sort(" .. (sort or "{ _id: 1 }") .. ")" }
end

function M.prepare(_, _, callback)
  callback()
end

function M.complete(...)
  require("config.database.completion_nosql").mongo(...)
end

return M
