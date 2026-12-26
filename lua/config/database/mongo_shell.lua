-- The part of the MongoDB shell's language that makes sense in a console:
-- db.collection.method(...).chained(...), `show collections`, `use name`.
--
-- command: { method, name = what it was called as, args = nodes (see literal.lua),
--            chain = { { name, args } }, db = nil or another one, collection,
--            params = parameter nodes }

local literal = require("config.database.literal")

local M = {}

local fail = literal.fail

-- -- Building requests -----------------------------------------------------

local function json(node, default)
  return node and literal.json(node) or default
end

local function want(node, kind, what)
  if not node or not (node.kind == kind or node.kind == "param") then
    fail(what, node and node.from or 1)
  end
  return node
end

local function name_of(command)
  return vim.json.encode(command.collection)
end

local function keep(command, fields)
  local parts = { ('"db":%s'):format(command.db and vim.json.encode(command.db) or "null") }
  for _, field in ipairs(fields) do
    if field[2] then
      table.insert(parts, ('"%s":%s'):format(field[1], field[2]))
    end
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

-- A database command; `pick`: which field of the reply has the rows.
local function run(command, text, pick)
  return keep(command, { { "op", '"command"' }, { "command", text }, { "pick", pick and vim.json.encode(pick) } })
end

-- The entries of an options argument behind others in an object.
local function more(node)
  if not node then
    return ""
  end
  local text = literal.json(want(node, "object", "Expected the options, { ... }"))
  return text == "{}" and "" or "," .. text:sub(2, -2)
end

local CURSOR = { sort = "object", limit = "number", skip = "number", projection = "object", hint = "any", maxTimeMS = "number" }
local IGNORED = { toArray = true, pretty = true, batchSize = true }

local function find(command, one)
  local fields = {
    { "op", '"find"' },
    { "collection", name_of(command) },
    { "filter", json(command.args[1], "{}") },
    { "projection", json(command.args[2]) },
  }
  if command.args[3] then
    fail("Options are not supported here, chain .sort() and the like", command.args[3].from)
  end
  for _, call in ipairs(command.chain) do
    local name = call.name == "project" and "projection" or call.name
    if CURSOR[name] then
      local kind = CURSOR[name]
      if not call.args[1] or (kind ~= "any" and call.args[1].kind ~= kind) then
        fail(("%s() needs %s"):format(name, kind == "number" and "a number" or "{ ... }"), call.from)
      end
      table.insert(fields, { name, json(call.args[1]) })
    elseif name == "count" then
      return run(command, ('{"count":%s,"query":%s}'):format(name_of(command), fields[3][2]), "n")
    elseif not IGNORED[name] then
      fail(("Not supported here: .%s()"):format(name), call.from)
    end
  end
  if one then
    table.insert(fields, { "limit", "1" })
  end
  return keep(command, fields)
end

local function pipeline(command)
  local first = command.args[1]
  if first and first.kind == "array" then
    return json(first)
  end
  return "[" .. table.concat(vim.tbl_map(function(node)
    return json(want(node, "object", "Expected a pipeline, [{ ... }]"))
  end, command.args), ",") .. "]"
end

local function stages(command)
  local first = command.args[1]
  return first and first.kind == "array" and first.items or command.args
end

local function writes_out(list)
  return vim.iter(list):any(function(stage)
    return literal.get(stage, "$out") ~= nil or literal.get(stage, "$merge") ~= nil
  end)
end

local function update(many, what)
  return function(command)
    local filter = want(command.args[1], "object", "Expected a filter, { ... }")
    local change = command.args[2]
    if not change or change.kind ~= "array" and change.kind ~= "object" then
      fail(what, change and change.from or filter.to)
    end
    local operators = change.kind == "array" or (change.entries[1] or { "" })[1]:sub(1, 1) == "$"
    if operators == (many == nil) then
      fail(what, change.from)
    end
    local text = '{"update":%s,"updates":[{"q":%s,"u":%s,"multi":%s%s}]}'
    return run(command, text:format(name_of(command), json(filter), json(change), tostring(many or false), more(command.args[3])))
  end
end

local function delete(limit)
  return function(command)
    local filter = want(command.args[1], "object", "Expected a filter, { ... }")
    local text = '{"delete":%s,"deletes":[{"q":%s,"limit":%d%s}]}'
    return run(command, text:format(name_of(command), json(filter), limit, more(command.args[2])))
  end
end

local function index_name(keys)
  local parts = {}
  for _, entry in ipairs(keys.entries) do
    vim.list_extend(parts, { entry[1], entry[4].value or json(entry[4]) })
  end
  return table.concat(parts, "_")
end

-- -- Methods ---------------------------------------------------------------
--
-- { request = function(command) -> JSON for the helper, reads = true or
--   function(command), danger = function(command) -> why to ask first }

local function everything(what)
  return function(command)
    local filter = command.args[1]
    if not filter or filter.kind == "object" and #filter.entries == 0 then
      return what .. " with an empty filter changes every document"
    end
  end
end

local function cannot_be_undone(what)
  return function()
    return what .. " cannot be undone"
  end
end

local function reads_only(command)
  return not writes_out(stages(command))
end

M.COLLECTION = {
  find = { request = find, reads = true },
  findOne = {
    request = function(command)
      return find(command, true)
    end,
    reads = true,
  },
  aggregate = {
    request = function(command)
      local options = command.args[1] and command.args[1].kind == "array" and command.args[2]
      for _, entry in ipairs(options and options.entries or {}) do
        if entry[1] ~= "allowDiskUse" then
          fail("Only allowDiskUse is supported here", entry[2])
        end
      end
      for _, call in ipairs(command.chain) do
        if not IGNORED[call.name] then
          fail(("Not supported here: .%s()"):format(call.name), call.from)
        end
      end
      return keep(command, {
        { "op", '"aggregate"' },
        { "collection", name_of(command) },
        { "pipeline", pipeline(command) },
        { "allowDiskUse", options and json(literal.get(options, "allowDiskUse")) },
      })
    end,
    reads = reads_only,
  },
  countDocuments = {
    request = function(command)
      return run(command, ('{"count":%s,"query":%s}'):format(name_of(command), json(command.args[1], "{}")), "n")
    end,
    reads = true,
  },
  distinct = {
    request = function(command)
      local field = want(command.args[1], "string", 'Expected a field, "name"')
      local text = ('{"distinct":%s,"key":%s,"query":%s}'):format(name_of(command), json(field), json(command.args[2], "{}"))
      return run(command, text, "values")
    end,
    reads = true,
  },
  getIndexes = {
    request = function(command)
      return run(command, ('{"listIndexes":%s,"cursor":{"batchSize":1000}}'):format(name_of(command)))
    end,
    reads = true,
  },
  insertOne = {
    request = function(command)
      local document = want(command.args[1], "object", "Expected a document, { ... }")
      return keep(command, { { "op", '"insert"' }, { "collection", name_of(command) }, { "documents", "[" .. json(document) .. "]" } })
    end,
  },
  insertMany = {
    request = function(command)
      local documents = want(command.args[1], "array", "Expected documents, [{ ... }]")
      for _, item in ipairs(documents.items or {}) do
        want(item, "object", "Expected a document, { ... }")
      end
      return keep(command, { { "op", '"insert"' }, { "collection", name_of(command) }, { "documents", json(documents) } })
    end,
  },
  updateOne = { request = update(false, "Expected the changes, { $set: { ... } }") },
  updateMany = {
    request = update(true, "Expected the changes, { $set: { ... } }"),
    danger = everything("updateMany"),
  },
  replaceOne = { request = update(nil, "Expected the whole document, without operators") },
  deleteOne = { request = delete(1) },
  deleteMany = { request = delete(0), danger = everything("deleteMany") },
  createIndex = {
    request = function(command)
      local keys = want(command.args[1], "object", "Expected the fields, { name: 1 }")
      local options = command.args[2]
      local name = literal.get(options, "name") and "" or ',"name":' .. vim.json.encode(index_name(keys))
      local text = '{"createIndexes":%s,"indexes":[{"key":%s%s%s}]}'
      return run(command, text:format(name_of(command), json(keys), name, more(options)))
    end,
  },
  dropIndex = {
    request = function(command)
      local index = command.args[1] or fail("Expected the name of an index", 1)
      return run(command, ('{"dropIndexes":%s,"index":%s}'):format(name_of(command), json(index)))
    end,
    danger = cannot_be_undone("dropIndex"),
  },
  drop = {
    request = function(command)
      return run(command, ('{"drop":%s}'):format(name_of(command)))
    end,
    danger = cannot_be_undone("drop"),
  },
}
M.COLLECTION.count = M.COLLECTION.countDocuments
M.COLLECTION.estimatedDocumentCount = M.COLLECTION.countDocuments

local READ_COMMANDS = {}
for name in ([[ping hello isMaster buildInfo find count distinct aggregate explain listCollections listIndexes
  listDatabases dbStats collStats dataSize serverStatus connectionStatus hostInfo getParameter getCmdLineOpts getLog
  currentOp replSetGetStatus usersInfo rolesInfo listCommands getMore validateDBMetadata top]]):gmatch("%S+") do
  READ_COMMANDS[name:lower()] = true
end

-- The name of what runCommand() runs; nil when it only reads.
local function changing_command(command)
  local argument = command.args[1]
  local first = argument and argument.entries and argument.entries[1]
  local name = first and first[1] or argument and argument.value or "?"
  local list = literal.get(argument, "pipeline")
  if READ_COMMANDS[name:lower()] and not (list and writes_out(list.items or {})) then
    return nil
  end
  return name
end

local function run_command(admin)
  return {
    request = function(command)
      local argument = command.args[1] or fail("Expected a command, { ping: 1 }", 1)
      local text = argument.kind == "string" and ("{%s:1}"):format(json(argument))
        or json(want(argument, "object", "Expected a command, { ping: 1 }"))
      command.db = admin and "admin" or command.db
      return run(command, text)
    end,
    reads = function(command)
      return changing_command(command) == nil
    end,
    danger = function(command)
      local name = changing_command(command)
      return name and ("The command %s may change the database"):format(name)
    end,
  }
end

M.DATABASE = {
  runCommand = run_command(false),
  adminCommand = run_command(true),
  createCollection = {
    request = function(command)
      local name = want(command.args[1], "string", 'Expected a name, "users"')
      return run(command, ('{"create":%s%s}'):format(json(name), more(command.args[2])))
    end,
    changes_schema = true,
  },
  dropDatabase = {
    request = function(command)
      return run(command, '{"dropDatabase":1}')
    end,
    danger = cannot_be_undone("dropDatabase"),
    changes_schema = true,
  },
  ["show collections"] = {
    request = function(command)
      return run(command, '{"listCollections":1,"nameOnly":true,"authorizedCollections":true,"cursor":{"batchSize":10000}}')
    end,
    reads = true,
  },
  ["show dbs"] = {
    request = function(command)
      command.db = "admin"
      return run(command, '{"listDatabases":1}', "databases")
    end,
    reads = true,
  },
  use = { reads = true, changes_schema = true },
}
for _, name in ipairs({ "createIndex", "dropIndex", "drop" }) do
  M.COLLECTION[name].changes_schema = true
end

-- -- Parsing ---------------------------------------------------------------

local SHOW = { collections = "show collections", tables = "show collections", dbs = "show dbs", databases = "show dbs" }

local function supported(methods)
  local names = vim.tbl_keys(methods)
  table.sort(names)
  return table.concat(names, ", ")
end

-- The command at `at`, which is where a word starts; also where it ends.
local function parse_command(text, at)
  local word = text:match("^%a+", at)
  if word == "show" or word == "use" then
    local from, to, name = text:find("^%s+([^%s;]+)", at + #word)
    if word == "show" and not SHOW[name or ""] then
      fail("Expected show collections or show dbs", at)
    end
    local method = SHOW[word == "show" and name] or "use"
    return { method = M.DATABASE[method], name = method, args = {}, chain = {}, target = word == "use" and name or nil }, to or fail("Expected a name", from or at)
  elseif word ~= "db" then
    fail(text:sub(at, at) == "{" and "Which collection? db.name.find({ ... })" or "A statement starts with db., show or use", at)
  end
  local command, path = { chain = {}, params = {} }, {}
  local options, to = { params = command.params }, at + 1
  while true do
    local next_at = literal.skip(text, to + 1)
    local char = text:sub(next_at, next_at)
    if char == "." then
      local from = literal.skip(text, next_at + 1)
      local name = text:match("^[%w_$-]+", from) or fail("Expected a name", math.min(from, #text))
      table.insert(path, { name = name, from = from })
      to = from + #name - 1
    elseif char == "[" and not command.method then
      local node = literal.value(text, next_at + 1)
      to = literal.skip(text, node.to + 1)
      if node.kind ~= "string" or text:sub(to, to) ~= "]" then
        fail('Expected ["name"]', next_at)
      end
      table.insert(path, { name = node.value, from = next_at })
    elseif char == "(" then
      local called = table.remove(path) or fail("Expected a name", next_at)
      local args
      args, to = literal.arguments(text, next_at, options)
      if command.method then
        if #path > 0 then
          fail("Expected (", path[1].from + #path[1].name)
        end
        table.insert(command.chain, { name = called.name, args = args, from = called.from })
      elseif #path == 0 and (called.name == "getSiblingDB" or called.name == "getCollection") then
        local name = want(args[1], "string", 'Expected a name, "users"').value
        if called.name == "getSiblingDB" then
          command.db = name
        else
          path = { { name = name, from = called.from } }
        end
      else
        local methods = #path > 0 and M.COLLECTION or M.DATABASE
        command.method = methods[called.name]
          or fail(("Not supported here: %s(). There are %s"):format(called.name, supported(methods)), called.from)
        command.name, command.args = called.name, args
        command.collection = #path > 0
            and table.concat(
              vim.tbl_map(function(part)
                return part.name
              end, path),
              "."
            )
          or nil
        path = {}
      end
    else
      break
    end
  end
  if not command.method or #path > 0 then
    fail("What should happen here? For example .find({ })", to)
  end
  return command, to
end

--- The command `text` consists of; nil and { message, offset }.
function M.parse(text)
  return literal.try(function()
    local command, to = parse_command(text, 1)
    local rest = literal.skip(text, to + 1)
    if rest <= #text then
      fail("Expected ; or a new line with the next statement", rest)
    end
    return command
  end)
end

--- The JSON the helper gets for a command; nil and { message, offset }.
function M.request(command)
  return literal.try(command.method.request, command)
end

--- The statements of `text`: { text, from, to, stop }. One ends with a ; or where
--- it is complete.
function M.statements(text)
  local statements, at = {}, 1
  while true do
    at = literal.try(literal.skip, text, at) or #text + 1
    while text:sub(at, at) == ";" do
      at = literal.try(literal.skip, text, at + 1) or #text + 1
    end
    if at > #text then
      return statements
    end
    local command, to = literal.try(parse_command, text, at)
    local complete = command and literal.try(literal.skip, text, to + 1) or nil
    local stop = to
    if complete and text:sub(complete, complete) == ";" then
      stop = complete
    elseif not command or (complete and complete <= #text and not text:sub(to + 1, complete):find("\n", 1, true)) then
      -- wrong: up to what looks like the next one
      local following = #text + 1
      for _, start in ipairs({ "db[.%[]", "show%s", "use%s" }) do
        following = math.min(following, text:find("\n%s*" .. start, at) or following)
      end
      stop = following - 1
      to = at + #vim.trim(text:sub(at, stop)) - 1
      to = text:sub(to, to) == ";" and to - 1 or to
    end
    to = math.max(to, at)
    stop = math.max(stop, to)
    table.insert(statements, { text = text:sub(at, to), from = at, to = to, stop = stop })
    at = stop + 1
  end
end

--- `db.users`, however the collection is called.
function M.collection_name(database, name, current)
  local text = "db"
  if database and database ~= current then
    text = ("db.getSiblingDB(%s)"):format(vim.json.encode(database))
  end
  local plain = name:find("^[%a_][%w_]*$") and not M.DATABASE[name] and name ~= "getSiblingDB" and name ~= "getCollection"
  return text .. (plain and "." .. name or (".getCollection(%s)"):format(vim.json.encode(name)))
end

--- As sql.classify().
function M.classify(statement)
  local command = M.parse(statement.text)
  if not command then
    return { first = "", reads = true } -- it does not run
  end
  local method = command.method
  local reads, danger = method.reads or false, nil
  if type(reads) == "function" then
    reads = reads(command)
  end
  if method.danger then
    danger = method.danger(command)
  end
  return { first = command.name, reads = reads, danger = danger, changes_schema = method.changes_schema or false }
end

return M
