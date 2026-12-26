-- What Redis has to say as rows for the result grid: replies in the console, the
-- elements of a key, and lists of keys.
--
-- view: { database, pattern } for keys, or { database, key, kind = its type,
--         match = pattern for its elements }. The result also has raw[row] = the
--         bytes behind a row, by column, for redis_edit.lua.

local commands = require("config.database.redis_commands")
local types = require("config.database.types")

local M = {}

local AT_ONCE = 1000 -- what SCAN is asked for
local PREVIEW = 100 -- elements of a key in a list of keys
local NUMBER = 8 -- java.sql.Types.DOUBLE

local function cell(value, longest)
  if value == vim.NIL then
    return value
  elseif commands.is_text(value) then
    return types.cell(value, nil, longest)
  end
  local cut = longest > 0 and #value > longest
  return { text = commands.quoted(cut and value:sub(1, longest) or value), size = #value, binary = true }
end

local function json(reply)
  if reply == vim.NIL then
    return "null"
  elseif type(reply) == "string" then
    return vim.json.encode(commands.is_text(reply) and reply or commands.quoted(reply))
  elseif reply.error then
    return vim.json.encode({ error = reply.error })
  end
  local parts = {}
  for i, item in ipairs(reply) do
    parts[i] = reply.map and json(item[1]):gsub('^[^"].*', vim.json.encode) .. ":" .. json(item[2]) or json(item)
  end
  local text = table.concat(parts, ",")
  return reply.map and "{" .. text .. "}" or "[" .. text .. "]"
end

--- { a, 1, b, 2 } as pairs, unless the reply came as some.
local function pairs_of(list)
  if list.map or type(list[1]) == "table" then
    return list
  end
  local result = { map = true }
  for i = 1, #list, 2 do
    table.insert(result, { list[i], list[i + 1] or vim.NIL })
  end
  return result
end

local function column(name, numeric)
  return { name = name, type = numeric and "number" or "string", jdbc = numeric and NUMBER or nil }
end

-- -- Replies in the console ------------------------------------------------

local PAIRS = { hgetall = "field", config = "field", zrange = "member", zrevrange = "member", zrangebyscore = "member" }

--- `reply` to the command `words` as a result; `kind`: see redis_client.lua.
function M.result(words, reply, kind, limit, skip, longest)
  if type(reply) == "table" and reply.error then
    return { error = reply.error }
  end
  local first = words[1]:lower()
  local rows, columns = {}, nil
  if type(reply) == "table" then
    local paired = reply.map or first == "hgetall" or first == "config" or words[#words]:lower() == "withscores"
    local items = paired and pairs_of(reply) or reply
    if paired then
      columns = { column(PAIRS[first] or "field"), column(words[#words]:lower() == "withscores" and "score" or "value") }
    elseif first == "xrange" or first == "xrevrange" then
      columns = { column("id"), column("fields") }
    else
      columns = { column("#", true), column("value") }
    end
    local to = limit > 0 and math.min(#items, skip + limit) or #items
    for i = skip + 1, to do
      local item = items[i]
      local left, right = tostring(i), item
      if paired or columns[1].name == "id" then
        left, right = item[1], item[2]
        right = columns[1].name == "id" and pairs_of(right) or right
      end
      right = type(right) == "table" and types.cell(json(right), nil, longest) or cell(right, longest)
      table.insert(rows, { type(left) == "table" and json(left) or cell(left, longest), right })
    end
    return { columns = columns, rows = rows, more = to < #items }
  end
  local plain = kind == "string" and (first == "info" or first == "client" or first == "cluster" or first == "lolwut")
  if plain then
    for _, line in ipairs(vim.split(vim.trim(reply), "\r?\n")) do
      table.insert(rows, { line })
    end
  else
    rows = { { cell(reply, longest) } }
  end
  return { columns = { { name = kind, type = kind, jdbc = kind == "integer" and NUMBER or nil } }, rows = rows, more = false, plain = plain }
end

-- -- Keys and their elements -----------------------------------------------

-- These run in a coroutine; `ask(commands)` returns the replies.

-- Elements of one of the SCAN commands until there are `count` (0: all). Every
-- element is `width` replies. SCAN may repeat itself.
-- shortcut: later pages scan from the start again; keep the cursors if that gets too slow
local function scan(ask, command, count, width)
  local cursor, seen, found = "0", {}, {}
  repeat
    local words = vim.list_extend({}, command)
    words[command.at] = cursor
    local reply = ask({ vim.list_extend(words, { "COUNT", AT_ONCE }) })[1]
    cursor = reply[1]
    for i = 1, #reply[2], width do
      if not seen[reply[2][i]] then
        seen[reply[2][i]] = true
        table.insert(found, width == 1 and reply[2][i] or { reply[2][i], reply[2][i + 1] })
      end
    end
  until cursor == "0" or (count > 0 and #found >= count)
  return found
end

-- The commands for a look at the values of `keys`, and what to make of each reply.
local PREVIEWS = {
  string = function(key, longest)
    return longest > 0 and { "GETRANGE", key, 0, longest } or { "GET", key }
  end,
  hash = function(key)
    return { "HSCAN", key, 0, "COUNT", PREVIEW }, function(reply)
      return pairs_of(reply[2]), reply[1] == "0"
    end
  end,
  set = function(key)
    return { "SSCAN", key, 0, "COUNT", PREVIEW }, function(reply)
      return reply[2], reply[1] == "0"
    end
  end,
  list = function(key)
    return { "LRANGE", key, 0, PREVIEW }, function(reply)
      return vim.list_slice(reply, 1, PREVIEW), #reply <= PREVIEW
    end
  end,
  zset = function(key)
    return { "ZRANGE", key, 0, PREVIEW, "WITHSCORES" }, function(reply)
      local list = pairs_of(reply)
      return vim.list_extend({ map = true }, list, 1, PREVIEW), #list <= PREVIEW
    end
  end,
  stream = function(key)
    return { "XREVRANGE", key, "+", "-", "COUNT", PREVIEW }, function(reply)
      local entries = { map = true }
      for i, entry in ipairs(reply) do
        entries[i] = { entry[1], pairs_of(entry[2]) }
      end
      return entries, #entries < PREVIEW
    end
  end,
  ["ReJSON-RL"] = function(key)
    return { "JSON.GET", key }
  end,
}

local function key_rows(ask, view, limit, skip, longest)
  local found = view.key and { view.key }
    or scan(ask, { "SCAN", "0", "MATCH", view.pattern, at = 2 }, limit > 0 and skip + limit + 1 or 0, 1)
  local keys = limit > 0 and vim.list_slice(found, skip + 1, skip + limit) or found
  local result = {
    columns = { column("key"), column("type"), column("ttl", true), column("value") },
    rows = {},
    raw = {},
    more = #found > skip + #keys,
  }
  if #keys == 0 then
    return result
  end
  local asked = {}
  for _, key in ipairs(keys) do
    vim.list_extend(asked, { { "TYPE", key }, { "TTL", key } })
  end
  local states = ask(asked)
  local readers = {}
  asked = {}
  for i, key in ipairs(keys) do
    local preview = PREVIEWS[states[2 * i - 1]] or function()
      return { "TYPE", key }
    end
    asked[i], readers[i] = preview(key, longest)
  end
  local values = ask(asked)
  for i, key in ipairs(keys) do
    local kind, ttl, value = states[2 * i - 1], states[2 * i], values[i]
    if kind ~= "none" and not (type(value) == "table" and value.error) then -- else gone or replaced meanwhile
      local raw = { key = key, kind = kind }
      local shown
      if readers[i] then
        local list, complete = readers[i](value)
        shown = json(list)
        shown = { text = complete and shown or shown:sub(1, -2) .. ", …", size = #shown }
      else
        raw.value = kind == "string" and (longest == 0 or #value <= longest) and value or nil
        shown = cell(value, longest)
      end
      local row = { cell(key, 0), kind, ttl == "-1" and vim.NIL or ttl, shown }
      result.raw[row] = raw
      table.insert(result.rows, row)
    end
  end
  return result
end

-- Per type: columns and the elements from `skip` on, one more than `limit`; an
-- element is a list of values.
local ELEMENTS = {
  hash = function(ask, view, limit, skip)
    local command = { "HSCAN", view.key, "0", "MATCH", view.match or "*", at = 3 }
    local found = scan(ask, command, limit > 0 and skip + limit + 1 or 0, 2)
    return { column("field"), column("value") }, vim.list_slice(found, skip + 1)
  end,
  set = function(ask, view, limit, skip)
    local command = { "SSCAN", view.key, "0", "MATCH", view.match or "*", at = 3 }
    local found = scan(ask, command, limit > 0 and skip + limit + 1 or 0, 1)
    return { column("member") }, vim.tbl_map(function(member)
      return { member }
    end, vim.list_slice(found, skip + 1))
  end,
  zset = function(ask, view, limit, skip)
    local found
    if view.match then
      local command = { "ZSCAN", view.key, "0", "MATCH", view.match, at = 3 }
      found = vim.list_slice(scan(ask, command, limit > 0 and skip + limit + 1 or 0, 2), skip + 1)
    else
      found = pairs_of(ask({ { "ZRANGE", view.key, skip, limit > 0 and skip + limit or -1, "WITHSCORES" } })[1])
    end
    return { column("member"), column("score", true) }, found
  end,
  list = function(ask, view, limit, skip)
    local found = ask({ { "LRANGE", view.key, skip, limit > 0 and skip + limit or -1 } })[1]
    local elements = {}
    for i, value in ipairs(found) do
      elements[i] = { tostring(skip + i - 1), value }
    end
    return { column("index", true), column("value") }, elements
  end,
  stream = function(ask, view, limit, skip)
    local command = { "XRANGE", view.key, "-", "+" }
    if limit > 0 then
      vim.list_extend(command, { "COUNT", skip + limit + 1 })
    end
    local elements = {}
    for i, entry in ipairs(vim.list_slice(ask({ command })[1], skip + 1)) do
      local fields = { { "id", entry[1] } }
      for _, field in ipairs(pairs_of(entry[2])) do
        table.insert(fields, { commands.is_text(field[1]) and field[1] or commands.quoted(field[1]), field[2] })
      end
      elements[i] = fields
    end
    return nil, elements
  end,
}

local function element_rows(ask, view, limit, skip, longest)
  local columns, elements = ELEMENTS[view.kind](ask, view, limit, skip)
  local more = limit > 0 and #elements > limit
  elements = more and vim.list_slice(elements, 1, limit) or elements
  if not columns then -- a stream: a column per field
    for _, fields in ipairs(elements) do
      for _, field in ipairs(fields) do
        field[2] = cell(field[2], longest)
      end
    end
    local rows
    columns, rows = types.table_of(elements)
    return { columns = columns, rows = rows, raw = {}, more = more }
  end
  local result = { columns = columns, rows = {}, raw = {}, more = more }
  for r, element in ipairs(elements) do
    local row = {}
    for c, value in ipairs(element) do
      row[c] = cell(value, longest)
    end
    result.rows[r], result.raw[row] = row, element
  end
  return result
end

--- Reads `view`. `pipe(commands, callback(replies or nil, message))` asks the
--- server; `callback(result)`.
function M.read(pipe, view, limit, skip, longest, callback)
  local co
  local function ask(asked)
    pipe(asked, function(replies, message)
      coroutine.resume(co, replies, message)
    end)
    local replies, message = coroutine.yield()
    if not replies then
      error({ message = message }, 0)
    end
    local first = replies[1]
    if #replies == 1 and type(first) == "table" and first.error then
      error({ message = first.error }, 0)
    end
    return replies
  end
  co = coroutine.create(function()
    local reader = view.key and ELEMENTS[view.kind] and element_rows or key_rows
    local ok, result = pcall(reader, ask, view, limit, skip, longest)
    if not ok then
      result = { error = type(result) == "table" and result.message or tostring(result) }
    end
    callback(result)
  end)
  coroutine.resume(co)
end

return M
