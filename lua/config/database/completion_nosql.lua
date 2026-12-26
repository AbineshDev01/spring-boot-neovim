-- Completion in the consoles of MongoDB, Redis and Elasticsearch, for
-- completion.lua: complete(ctx, text, offset, callback(items, typed)), where
-- `typed` is the word in front of the cursor that an item replaces.

local commands = require("config.database.redis_commands")
local shell = require("config.database.mongo_shell")

local M = {}

local KIND = { method = 2, constructor = 4, field = 5, collection = 7, value = 12, keyword = 14, operator = 24 }
local KEYS = 200 -- offered at once

local function list_of(words)
  return vim.split(vim.trim(words), "%s+")
end

-- The connection to ask: the active one, else any of the type.
local function connection_of(ctx, type)
  local active = ctx.active and ctx.connections[ctx.active]
  if active and active.type == type then
    return active
  end
  return vim.iter(vim.tbl_values(ctx.connections)):find(function(connection)
    return connection.type == type
  end)
end

local function collector()
  local items, seen = {}, {}
  return items, function(kind, label, detail, insert)
    if not seen[label] then
      seen[label] = true
      table.insert(items, {
        label = label,
        insertText = insert or label,
        kind = KIND[kind],
        labelDetails = detail and { description = detail } or nil,
      })
    end
  end
end

local function add_all(add, kind, words, detail)
  for _, word in ipairs(words) do
    add(kind, word, detail)
  end
end

-- The statement up to the cursor.
local function before_cursor(type, text, offset)
  local before = text:sub(1, offset)
  local statements = type.statements(before)
  local last = statements[#statements]
  return last and before:sub(last.from) or ""
end

-- Whether a quote is open at the end of `text`, and what is outside of strings.
local function open_quote(text)
  local quote
  local at, outside = 1, {}
  while at <= #text do
    local char = text:sub(at, at)
    if quote then
      if char == "\\" then
        at = at + 1
      elseif char == quote then
        quote = nil
      end
    elseif char == '"' or char == "'" then
      quote = char
    else
      table.insert(outside, char)
    end
    at = at + 1
  end
  return quote, table.concat(outside)
end

-- -- MongoDB ---------------------------------------------------------------

local QUERY = list_of([[$eq $ne $gt $gte $lt $lte $in $nin $and $or $nor $not $exists $type $regex $options $expr $elemMatch
  $size $all $mod $text $search $near $geoWithin $jsonSchema]])
local UPDATE = list_of([[$set $unset $inc $mul $min $max $rename $setOnInsert $currentDate $push $addToSet $pull $pullAll
  $pop $each $position $slice $sort]])
local PIPELINE = list_of([[$match $group $project $sort $limit $skip $unwind $lookup $addFields $set $unset $count $facet
  $bucket $bucketAuto $replaceRoot $replaceWith $sample $sortByCount $unionWith $graphLookup $setWindowFields $out $merge
  $sum $avg $min $max $first $last $push $addToSet $cond $ifNull $switch $concat $toString $toInt $toDate $dateToString
  $dateTrunc $year $month $dayOfMonth $size $arrayElemAt $filter $map $reduce $mergeObjects $add $subtract $multiply
  $divide $round $toLower $toUpper $split $substrCP $literal]])
local CURSOR = list_of("sort limit skip projection count hint maxTimeMS toArray")
local VALUES = list_of("ObjectId ISODate NumberInt NumberLong NumberDecimal UUID RegExp true false null")

function M.mongo(ctx, text, offset, callback)
  local type = require("config.database.mongo")
  local items, add = collector()
  local connection = connection_of(ctx, type)
  local segment = before_cursor(type, text, offset)
  local quote, outside = open_quote(segment)
  local typed = segment:match("[%w_$]*$")
  local collections = connection and type.collections(connection) or {}
  local function finish()
    callback(items, typed)
  end

  local path = not quote and segment:match("^db%.([%w_.]*)$")
  if path then
    local parent = path:match("^(.*)%.[%w_]*$")
    if parent then
      add_all(add, "method", vim.tbl_keys(shell.COLLECTION))
    end
    for _, node in ipairs(collections) do
      if not parent or vim.startswith(node.name, parent .. ".") then
        local plain = node.name:find("^[%a_][%w_.]*$")
        local rest = parent and node.name:sub(#parent + 2) or node.name
        add("collection", rest, "collection", not plain and ("getCollection(%s)"):format(vim.json.encode(node.name)) or nil)
      end
    end
    if not parent then
      for name in pairs(shell.DATABASE) do
        if not name:find(" ") and name ~= "use" then
          add("method", name)
        end
      end
      add_all(add, "method", { "getCollection", "getSiblingDB" })
    end
    return finish()
  elseif segment:find("^%a*$") then
    add_all(add, "keyword", { "db", "show collections", "show dbs", "use" })
    return finish()
  elseif segment:find("^use%s+%S*$") then
    for _, node in ipairs(connection and connection.model.nodes or {}) do
      add("collection", node.name, "database")
    end
    return finish()
  elseif not quote and segment:find("%)%s*%.%w*$") then
    add_all(add, "method", CURSOR)
    return finish()
  end

  local name, method = segment:match("^db%.([%w_.]+)%.(%a+)%s*%(")
  if not name then
    name, method = segment:match("getCollection%(%s*[\"']([^\"']+)[\"']%s*%)%.(%a+)%s*%(")
  end
  if not name then
    return finish()
  end
  -- behind { or , a key is expected, behind : a value
  local place = outside:gsub("[%w_$.]*$", ""):match("([{,:%[(])%s*$")
  local is_key = place == "{" or (place == "," and outside:gsub("%b{}", ""):gsub("%b[]", ""):match(".*([{%[(])") == "{")
  if not quote or typed:sub(1, 1) == "$" then
    if is_key then
      add_all(add, "operator", method == "aggregate" and PIPELINE or method:find("^update") and UPDATE or {})
      add_all(add, "operator", QUERY)
    elseif not quote then
      add_all(add, "constructor", VALUES)
    end
  end
  local tbl
  for _, node in ipairs(collections) do
    tbl = node.name == name and node.table or tbl
  end
  local as_value = not is_key and quote and method == "aggregate"
  if not tbl or not (is_key or as_value or (quote and method == "distinct")) then
    return finish()
  end
  local function add_fields(_, fields)
    if quote then
      typed = segment:match("[%w_$.]*$") -- "address.ci
    end
    for _, field in ipairs(fields) do
      local label = as_value and "$" .. field[1] or field[1]
      local needs_quotes = not quote and not field[1]:find("^[%a_][%w_]*$")
      add("field", label, field[2], needs_quotes and vim.json.encode(label) or label)
    end
    finish()
  end
  if tbl.fields then
    add_fields(nil, tbl.fields)
  else
    type.fields(connection, tbl, add_fields)
  end
end

-- -- Redis -----------------------------------------------------------------

local SUBCOMMANDS = {
  CONFIG = list_of("GET SET"),
  CLIENT = list_of("LIST INFO ID GETNAME SETNAME KILL"),
  MEMORY = list_of("USAGE STATS DOCTOR"),
  OBJECT = list_of("ENCODING IDLETIME FREQ REFCOUNT"),
  XINFO = list_of("STREAM GROUPS CONSUMERS"),
  SLOWLOG = list_of("GET LEN RESET"),
  SCRIPT = list_of("LOAD EXISTS FLUSH"),
  ACL = list_of("LIST WHOAMI GETUSER CAT"),
  CLUSTER = list_of("INFO NODES SLOTS SHARDS"),
  INFO = list_of("server clients memory persistence stats replication cpu keyspace all"),
}

function M.redis(ctx, text, offset, callback)
  local items, add = collector()
  local line = text:sub(1, offset):match("[^\n]*$"):gsub("^%s+", "")
  local typed = line:match("%S*$")
  if line:sub(1, 1) == "#" then
    callback({}, typed)
    return
  elseif not line:find("%s") then
    local lower = typed:find("%l") ~= nil
    for _, names in ipairs({ commands.READS, commands.WRITES }) do
      for name in pairs(names) do
        add("keyword", lower and name or name:upper())
      end
    end
    callback(items, typed)
    return
  end
  local command = line:match("^%S+"):upper()
  if SUBCOMMANDS[command] and line:find("^%S+%s+%S*$") then
    add_all(add, "keyword", SUBCOMMANDS[command])
  end
  local connection = connection_of(ctx, require("config.database.redis"))
  if not connection or typed:find("[\"'\\]") then
    callback(items, typed)
    return
  end
  local seen, cursor, rounds = 0, "0", 0
  local function scan()
    rounds = rounds + 1
    local pattern = commands.escape_pattern(typed) .. "*"
    local client = connection.client
    client:pipe("side", client.db, { { "SCAN", cursor, "MATCH", pattern, "COUNT", 1000 } }, function(replies)
      local reply = replies and replies[1]
      if reply and not reply.error then
        cursor = reply[1]
        for _, key in ipairs(reply[2]) do
          if commands.is_text(key) and seen < KEYS then
            seen = seen + 1
            add("collection", key, "key", commands.shown({ key }))
          end
        end
        if cursor ~= "0" and seen < KEYS and rounds < 10 then
          scan()
          return
        end
      end
      callback(items, typed)
    end)
  end
  scan()
end

-- -- Elasticsearch ---------------------------------------------------------

local ENDPOINTS = list_of([[_search _count _mapping _settings _doc _create _update _bulk _msearch _mget _analyze _refresh
  _alias _stats _field_caps _delete_by_query _update_by_query _validate/query _explain]])
local ROOT = list_of([[_cat/indices _cat/aliases _cat/shards _cat/nodes _cat/health _cat/templates _cluster/health
  _cluster/settings _aliases _nodes _tasks _reindex _index_template _data_stream]])
local DSL = list_of([[query bool must should must_not filter minimum_should_match match match_all match_phrase multi_match
  term terms range exists prefix wildcard regexp fuzzy ids nested query_string simple_query_string function_score
  gt gte lt lte boost operator fields path from size sort order _source track_total_hits highlight aggs terms avg sum min
  max value_count cardinality stats date_histogram histogram calendar_interval fixed_interval top_hits field script
  search_after knn collapse doc doc_as_upsert settings mappings properties type number_of_shards number_of_replicas]])

function M.elastic(ctx, text, offset, callback)
  local type = require("config.database.elastic")
  local items, add = collector()
  local connection = connection_of(ctx, type)
  local segment = before_cursor(type, text, offset)
  local line = text:sub(1, offset):match("[^\n]*$")
  local typed = segment:match("[%w_.*-]*$")
  if line:find("^%s*%a*$") and not segment:find("\n%s*{") then
    add_all(add, "keyword", { "GET", "POST", "PUT", "DELETE", "HEAD" })
  elseif not segment:find("\n") then
    local path = segment:match("^%a+%s+/?(%S*)$")
    if not path then
      return callback({}, typed)
    end
    typed = path:match("[^/]*$")
    if path:find("/") then
      if path:sub(1, 1) ~= "_" then
        add_all(add, "method", ENDPOINTS)
      end
    else
      for _, node in ipairs(connection and connection.model.nodes or {}) do
        add("collection", node.name, node.detail)
      end
      add_all(add, "method", ROOT)
      add_all(add, "method", ENDPOINTS)
    end
  else
    local quote = open_quote(segment:sub(segment:find("\n") or 1))
    local function item(kind, label, detail)
      add(kind, label, detail, quote and label or '"' .. label .. '"')
    end
    local index = segment:match("^%a+%s+/?([^/%s]+)/")
    local tbl
    for _, node in ipairs(connection and connection.model.nodes or {}) do
      tbl = node.name == index and node.table or tbl
    end
    local function finish()
      for _, field in ipairs(tbl and tbl.fields or {}) do
        item("field", field[1], field[2])
      end
      for _, word in ipairs(DSL) do
        item("keyword", word)
      end
      callback(items, typed)
    end
    if tbl then
      type.prepare(connection, tbl, finish)
    else
      finish()
    end
    return
  end
  callback(items, typed)
end

return M
