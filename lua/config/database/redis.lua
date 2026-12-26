-- Redis and Valkey, as types.lua describes a type.

local commands = require("config.database.redis_commands")
local edit = require("config.database.redis_edit")
local types = require("config.database.types")
local view = require("config.database.redis_view")

local M = {
  label = "Redis",
  filetype = "redis",
  extension = "redis",
  terminator = "",
  filter_prompt = "matching ",
  sorts_rows = true,
  statements = commands.statements,
  classify = commands.classify,
  is_secret = commands.is_secret,
  rows = require("config.database.tree_nodes").rows,
  refusal = edit.refusal,
  typed = edit.typed,
  changes = edit.changes,
  arguments = edit.arguments,
}

local KEYS_AT_ONCE = 1000 -- per page of the tree
local ROUNDS = 50 -- of SCAN, per page: a rare pattern would go through everything

-- -- Requests --------------------------------------------------------------

local handlers = { apply = edit.apply }

-- text, page size, rows to skip, longest cell, "1" if it only reads, view
function handlers.run(client, arguments, done, use)
  local text, limit, skip, longest, reads, shown = unpack(arguments)
  if shown then
    use("side")
    view.read(function(asked, callback)
      client:pipe("side", shown.database, asked, callback)
    end, shown, limit, skip, longest, done)
    return
  end
  local words, problem = commands.parse(text)
  if not words then
    done({ error = problem.message, position = problem.offset })
    return
  end
  local refusal = commands.refusal(words[1])
  if refusal or (client.read_only and reads ~= 1) then
    done({ error = refusal or "The connection is read-only" })
    return
  end
  use("console")
  client:pipe("console", nil, { words }, function(replies, kinds)
    if not replies then
      done({ error = kinds })
      return
    end
    if words[1]:lower() == "select" and replies[1] == "OK" then
      client.db = tonumber(words[2])
    end
    local result = view.result(words, replies[1], kinds[1], limit, skip, longest)
    if result.error and result.error:find("^MOVED ") then
      result.error = result.error .. "\nThis is a cluster: only the keys of the node in the url can be reached"
    end
    done(result)
  end)
end

function handlers.use(client, arguments, done)
  client.db = tonumber(arguments[1])
  client:drop("console", "Another database was chosen") -- opens again with it
  done({})
end

function handlers.readonly(client, arguments, done)
  client.read_only = arguments[1] == 1
  client:drop("console", "Read-only was switched") -- what waits in a MULTI does not run any more
  done({})
end

function M.connect(root, options, on_done)
  require("config.database.redis_client").connect(root, options, handlers, on_done)
end

-- -- Structure -------------------------------------------------------------

function M.load(connection, model, is_current, on_change, on_error)
  local client = connection.client
  model.current = tostring(client.db)
  client:pipe("side", nil, { { "INFO", "keyspace" }, { "DBSIZE" } }, function(replies, message)
    if not is_current() then
      return
    elseif not replies then
      on_error(message)
      return
    end
    local counts = { [client.db] = type(replies[2]) == "string" and replies[2] or "?" }
    for name, count in (type(replies[1]) == "string" and replies[1] or ""):gmatch("db(%d+):keys=(%d+)") do
      counts[tonumber(name)] = count
    end
    for number, count in vim.spairs(counts) do
      table.insert(model.nodes, {
        name = tostring(number),
        text = "db" .. number,
        icon = "schema",
        detail = count .. (count == "1" and " key" or " keys"),
        schema = { name = tostring(number) },
        total = count,
        table = { name = "db" .. number, database = number, pattern = "*" },
      })
    end
    on_change(model, true)
  end)
end

local UNITS = { { 86400, "d" }, { 3600, "h" }, { 60, "m" }, { 1, "s" } }

local function expiry(seconds)
  for _, unit in ipairs(UNITS) do
    if seconds >= unit[1] then
      return "  " .. math.floor(seconds / unit[1]) .. unit[2]
    end
  end
  return seconds == 0 and "  0s" or ""
end

-- The nodes for `keys`, sorted { key, text, kind, ttl }: those that share what is
-- before a : go into a folder.
local function group(keys, prefix, database, more)
  local nodes, folders = {}, {}
  for _, key in ipairs(keys) do
    local head = not key.binary and key.text:sub(#prefix + 1):match("^(.-:).")
    if head and not folders[head] then
      folders[head] = {}
      table.insert(nodes, folders[head])
    end
    table.insert(head and folders[head] or nodes, key)
  end
  for i, node in ipairs(nodes) do
    if not node.key and #node > 1 then
      local name = prefix .. node[1].text:sub(#prefix + 1):match("^(.-:).")
      nodes[i] = {
        name = name,
        text = name:sub(#prefix + 1),
        icon = "schema",
        detail = #node .. (more and "+" or ""),
        children = group(node, name, database, more),
        table = { name = name .. "*", database = database, pattern = commands.escape_pattern(name) .. "*" },
      }
    else
      local key = node.key and node or node[1]
      nodes[i] = {
        name = key.text,
        text = key.binary and key.text or key.text:sub(#prefix + 1),
        icon = "key",
        detail = key.kind .. expiry(key.ttl),
        leaf = true,
        table = { name = key.text, database = database, key = key.key, kind = key.kind },
      }
    end
  end
  return nodes
end

--- Another filter: SCAN starts again with it.
function M.set_filter(connection)
  -- copies, as a SCAN with the old filter may still be under way
  connection.model.nodes = vim.tbl_map(function(node)
    return vim.tbl_extend("force", node, { children = false, scanned = false, more = false, loading = false })
  end, connection.model.nodes)
  for _, node in ipairs(connection.model.nodes) do
    node.children, node.scanned, node.more = nil, nil, nil
  end
end

--- The next page of keys of a database.
function M.children(connection, node, filter, callback)
  local client, database = connection.client, node.table.database
  local scanned = node.scanned or { cursor = "0", keys = {}, seen = {} }
  node.scanned = scanned
  local pattern = filter and (filter:find("[*?%[]") and filter or "*" .. commands.escape_pattern(filter) .. "*") or "*"
  local new, rounds = {}, 0

  local function show()
    table.sort(scanned.keys, function(a, b)
      return a.text < b.text
    end)
    local more = scanned.cursor ~= "0" and ("%d of %s keys"):format(#scanned.keys, node.total)
    if more and filter then
      more = #scanned.keys .. " found so far"
    end
    callback(nil, group(scanned.keys, "", database, more), more or nil)
  end

  local function describe()
    local asked = {}
    for _, key in ipairs(new) do
      vim.list_extend(asked, { { "TYPE", key }, { "TTL", key } })
    end
    client:pipe("side", database, asked, function(replies, message)
      if not replies then
        callback(message)
        return
      end
      for i, key in ipairs(new) do
        local kind, ttl = replies[2 * i - 1], replies[2 * i]
        if type(kind) == "string" and kind ~= "none" then
          local text = commands.is_text(key)
          table.insert(scanned.keys, {
            key = key,
            text = text and key or commands.quoted(key),
            binary = not text,
            kind = kind,
            ttl = tonumber(ttl) or -1,
          })
        end
      end
      show()
    end)
  end

  local function scan()
    rounds = rounds + 1
    local asked = { { "SCAN", scanned.cursor, "MATCH", pattern, "COUNT", KEYS_AT_ONCE } }
    client:pipe("side", database, asked, function(replies, message)
      local reply = replies and replies[1]
      if not reply or reply.error then
        callback(message or reply.error)
        return
      end
      scanned.cursor = reply[1]
      for _, key in ipairs(reply[2]) do
        if not scanned.seen[key] then
          scanned.seen[key] = true
          table.insert(new, key)
        end
      end
      if scanned.cursor ~= "0" and #new < KEYS_AT_ONCE and rounds < ROUNDS then
        scan()
      elseif #new > 0 then
        describe()
      else
        show()
      end
    end)
  end
  scan()
end

-- -- Statements and views --------------------------------------------------

function M.statement_at(text, offset)
  return types.statement_at(commands.statements(text), offset)
end

function M.parameters()
  return {}
end

function M.bind(statement)
  return statement.text, {}
end

function M.locate(_, _, position)
  if position and position ~= vim.NIL then
    return position - 1, 1
  end
end

local READ = {
  hash = { "HSCAN", 0 },
  set = { "SSCAN", 0 },
  zset = { "ZRANGE", 0, -1, "WITHSCORES" },
  list = { "LRANGE", 0, -1 },
  stream = { "XRANGE", "-", "+" },
}

function M.view(tab)
  local target = tab.table
  local command
  if not target.key then
    local pattern = tab.where or target.pattern
    tab.arguments = { { database = target.database, pattern = pattern } }
    command = { "SCAN", 0, "MATCH", pattern }
  else
    local filters = target.kind == "hash" or target.kind == "set" or target.kind == "zset"
    if tab.where and not filters then
      return nil, ("The elements of a %s cannot be filtered"):format(target.kind)
    end
    tab.arguments = { { database = target.database, key = target.key, kind = target.kind, match = tab.where } }
    command = vim.list_extend({}, READ[target.kind] or { "GET" })
    table.insert(command, 2, target.key)
    if tab.where then
      command = { target.kind == "zset" and "ZSCAN" or command[1], target.key, 0, "MATCH", tab.where }
    end
  end
  return { text = commands.shown(command) }
end

function M.prepare(_, _, callback)
  callback()
end

function M.complete(...)
  require("config.database.completion_nosql").redis(...)
end

return M
