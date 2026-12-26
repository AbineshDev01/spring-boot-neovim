-- Elasticsearch and OpenSearch, as types.lua describes a type. The console takes
-- requests as Kibana's does.

local client = require("config.database.elastic_client")
local literal = require("config.database.literal")
local types = require("config.database.types")

local M = {
  label = "Elasticsearch",
  filetype = "elasticsearch",
  extension = "es",
  terminator = "",
  filter_prompt = "query ",
  connect = client.connect,
  rows = require("config.database.tree_nodes").rows,
}

-- -- Structure -------------------------------------------------------------

local HEALTH = { yellow = "yellow", red = "red" }

function M.load(connection, model, is_current, on_change, on_error)
  local db = connection.client
  local function add(name, icon, detail, warning)
    table.insert(model.nodes, {
      name = name,
      icon = icon,
      detail = detail,
      warning = warning,
      table = { name = name, kind = "index" },
    })
  end
  local function rows(path, callback)
    db:json("GET", path, nil, function(err, _, text)
      if is_current() then
        callback(err, text and vim.json.decode(text, { luanil = { object = true } }) or {})
      end
    end)
  end
  local indices = "/_cat/indices?format=json&s=index&expand_wildcards=open,closed&h=index,health,status,docs.count,store.size"
  rows(indices, function(err, list)
    if err then
      on_error(err)
      return
    end
    for _, index in ipairs(list) do
      if index.index:sub(1, 1) ~= "." then -- the system's own
        local detail = ("%s docs, %s"):format(index["docs.count"] or "?", index["store.size"] or "?")
        local closed = index.status == "close"
        add(index.index, "table", (closed and "closed" or detail) .. (index.health == "green" and "  green" or ""), HEALTH[index.health])
      end
    end
    -- neither has to be allowed for this user
    rows("/_cat/aliases?format=json&s=alias&h=alias,index", function(_, aliases)
      local targets, names = {}, {}
      for _, alias in ipairs(aliases) do
        if alias.alias:sub(1, 1) ~= "." then
          if not targets[alias.alias] then
            targets[alias.alias] = {}
            table.insert(names, alias.alias)
          end
          table.insert(targets[alias.alias], alias.index)
        end
      end
      for _, name in ipairs(names) do
        add(name, "view", "→ " .. table.concat(targets[name], ", "))
      end
      rows("/_data_stream", function(_, reply)
        for _, stream in ipairs(reply.data_streams or {}) do
          if stream.name:sub(1, 1) ~= "." then
            add(stream.name, "view", "data stream")
          end
        end
        on_change(model, true)
      end)
    end)
  end)
end

-- The fields below `node`, a mapping: { path, type } each, sub-fields included.
local function mapped(node, prefix, list, seen)
  for _, group in ipairs({ "properties", "fields" }) do
    for _, entry in ipairs((literal.get(node, group) or {}).entries or {}) do
      local path, kind = prefix .. entry[1], literal.get(entry[4], "type")
      if not seen[path] then
        seen[path] = true
        table.insert(list, { path, kind and kind.value or "object" })
      end
      mapped(entry[4], path .. ".", list, seen)
    end
  end
  return list
end

--- The fields of an index or alias. `callback(error)`; they are in `tbl.fields`.
function M.prepare(connection, tbl, callback)
  if tbl.fields then
    callback()
    return
  end
  connection.client:json("GET", "/" .. tbl.name .. "/_mapping", nil, function(err, node)
    local fields, seen = {}, {}
    for _, index in ipairs(node and node.entries or {}) do
      mapped(literal.get(index[4], "mappings"), "", fields, seen)
    end
    tbl.fields = not err and fields or nil
    callback(err)
  end)
end

function M.children(connection, node, _, callback)
  node.table.fields = nil -- read again
  M.prepare(connection, node.table, function(err)
    callback(err, vim.tbl_map(function(field)
      return { name = field[1], icon = "column", detail = field[2], leaf = true }
    end, node.table.fields or {}))
  end)
end

-- -- Statements ------------------------------------------------------------

local START = "^%s*(%a+)[ \t]+%S"
local METHODS = { get = true, post = true, put = true, delete = true, head = true, patch = true }

--- The requests of `text`: each goes up to the next line that starts one.
function M.statements(text)
  local statements, at, last = {}, 1, nil
  local function finish(stop)
    if last then
      local body = vim.trim(text:sub(last, stop))
      table.insert(statements, { text = body, from = last, to = last + #body - 1, stop = stop })
    end
  end
  while at <= #text do
    local stop = (text:find("\n", at, true) or #text + 1) - 1
    local line = text:sub(at, stop)
    if METHODS[(line:match(START) or ""):lower()] then
      finish(at - 1)
      last = at + #line:match("^%s*")
    elseif not last and line:find("%S") and not line:find("^%s*#") and not line:find("^%s*//") then
      last = at -- no request, which running it will tell
    end
    at = stop + 2
  end
  finish(#text)
  return statements
end

function M.statement_at(text, offset)
  return types.statement_at(M.statements(text), offset)
end

-- What POST may do without changing anything.
local READS = {}
for name in ([[_search _count _msearch _mget _field_caps _analyze _termvectors _mtermvectors _rank_eval _explain
  _render _sql _query _validate scroll template query]]):gmatch("%S+") do
  READS[name] = true
end

local function only_reads(method, path)
  if method == "GET" or method == "HEAD" then
    return true
  end
  local parts = vim.split(path:gsub("[?#].*$", ""):gsub("^/", ""), "/", { plain = true })
  local first
  for i, part in ipairs(parts) do
    first = first or (part:sub(1, 1) == "_" and part ~= "_all" and i) or nil
  end
  -- /index/_search, /_search/scroll, but not /index/_doc/_search
  return method == "POST" and first ~= nil and first <= 2 and READS[parts[first]] == true
    and (parts[first + 1] == nil or READS[parts[first + 1]] == true or parts[first] == "_explain" or parts[first] == "_render")
end

--- As sql.classify().
function M.classify(statement)
  local request = client.parse(statement.text)
  if not request then
    return { first = "", reads = true } -- it is not sent
  end
  local method, path = request.method, request.path:gsub("[?#].*$", "")
  local danger
  if method == "DELETE" and not path:find("^/?[^/]+/_doc/[^/]+$") then
    danger = "DELETE " .. path .. " cannot be undone"
  elseif path:find("/_delete_by_query$") or path:find("/_update_by_query$") then
    local query = literal.get(request.nodes[1], "query")
    if not query or #(query.entries or {}) == 0 or literal.get(query, "match_all") then
      danger = path:match("_%a+_by_query$") .. " without a query changes every document"
    end
  elseif path:find("^/?_cluster/") and method ~= "GET" or path:find("/_close$") or path:find("^/?_security/") and method ~= "GET" then
    danger = method .. " " .. path .. " changes more than data"
  end
  return {
    first = method:lower(),
    reads = only_reads(method, path),
    danger = danger,
    changes_schema = method == "PUT" or method == "DELETE" or path:find("_aliases$") ~= nil,
  }
end

function M.is_secret(statement)
  return statement.text:find("_security/", 1, true) ~= nil
end

-- Spring Data's ?0, which only an @Query has.
local function parameters(statement)
  local params = {}
  if statement.spring then
    literal.try(function()
      local from = statement.text:find("\n", 1, true)
      return literal.value(statement.text, from, { strict = true, params = params })
    end)
  end
  return params
end

function M.parameters(statement)
  return literal.parameters(parameters(statement), true)
end

function M.bind(statement, values)
  return literal.bind(statement.text, parameters(statement), values), {}
end

function M.locate(text, message, position)
  if position and position ~= vim.NIL then
    return position - 1, 1
  end
  local name = message:match("%[([%w_.]+)%]$") or message:match("unknown %w+ %[([%w_.]+)%]")
  local from, to = text:find(name and '"' .. name .. '"' or "\0", 1, true)
  return from and from - 1, from and to - from + 1
end

-- The field to sort by: a text field cannot, but often has a keyword inside.
local function sortable(tbl, name)
  for _, field in ipairs(tbl.fields or {}) do
    if field[2] == "keyword" and field[1]:match("^(.*)%.[^.]*$") == name then
      return field[1]
    end
  end
  return name
end

function M.view(tab)
  local query = '{ "match_all": {} }'
  if tab.where and vim.trim(tab.where):sub(1, 1) == "{" then
    local node, problem = literal.parse_all(tab.where, { strict = true })
    if not node then
      return nil, 'Not a query like { "term": { "name": "x" } }: ' .. problem.message
    end
    query = tab.where
  elseif tab.where then
    query = ('{ "query_string": { "query": %s } }'):format(vim.json.encode(tab.where))
  end
  local sort = '"_doc"' -- pages need some order
  if tab.sort then
    local field = vim.json.encode(sortable(tab.table, tab.sort.name))
    sort = ('{ %s: { "order": "%s" } }'):format(field, tab.sort.descending and "desc" or "asc")
  end
  tab.arguments = { true }
  return { text = ('GET /%s/_search\n{\n  "query": %s,\n  "sort": [%s]\n}'):format(tab.table.name, query, sort) }
end

function M.to_json(value)
  return value.type ~= "missing" and value.text or nil
end

function M.refusal()
  return "Documents can only be read here; the console can change them"
end

function M.complete(...)
  require("config.database.completion_nosql").elastic(...)
end

return M
