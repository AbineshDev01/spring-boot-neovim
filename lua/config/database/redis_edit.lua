-- Editing keys and their elements in the result grid. Every change is checked
-- and then written with the others in one MULTI, while WATCH looks out for other
-- clients. The functions are those of types.lua.

local commands = require("config.database.redis_commands")

local M = {}

local FIXED = {
  key = "RENAME in the console gives a key another name",
  type = "The type of a key follows from its value",
  field = "The name of a field cannot change: add a new one with o",
  member = "A member cannot change: add a new one with o",
  index = "The place of an element cannot change",
}

function M.refusal(tab, row, column)
  local result = tab.result
  if tab.table.kind == "stream" then
    return "The entries of a stream cannot change"
  elseif not (row and column and result and result.columns) then
    return nil
  end
  local name, old = result.columns[column].name, result.rows[row]
  if old and FIXED[name] then
    return FIXED[name]
  elseif not old and (name == "type" or name == "index") then
    return name == "type" and "New keys are strings here" or "New elements go to the end"
  elseif old and name == "value" and result.raw[old].kind and result.raw[old].kind ~= "string" then
    return "Open the key in the database window to edit what is in it"
  end
end

function M.typed(tab, _, column, text)
  local name = tab.result.columns[column].name
  if text == vim.NIL then
    if name == "ttl" then
      return text -- never expires
    end
    return nil, "Redis has no null; dd deletes"
  elseif name == "ttl" and not text:find("^[1-9]%d*$") then
    return nil, "The time to live is a number of seconds; N removes it"
  elseif name == "score" and not (tonumber(text) or text:find("^[+-]?inf$")) then
    return nil, "A score is a number"
  end
  return text
end

-- What a change does, by what the grid shows. Each gets the raw values of the row
-- (nil if new), the new ones by column name, and the key. Returns a list of
-- { command, check = { command, expected reply } }, or nil and a problem.

local function key_change(raw, new)
  if raw == nil then
    if not new.key or not new.value then
      return nil, "A new key needs a name and a value"
    end
    local command = { "SET", new.key, new.value }
    if new.ttl and new.ttl ~= vim.NIL then
      vim.list_extend(command, { "EX", new.ttl })
    end
    return { { command, check = { { "EXISTS", new.key }, "0" }, watch = new.key } }
  end
  local same = { { "TYPE", raw.key }, raw.kind }
  if raw.value then
    same = { { "GET", raw.key }, raw.value }
  end
  if not new then
    return { { { "DEL", raw.key }, check = same, watch = raw.key } }
  end
  local list = {}
  if new.value then
    table.insert(list, { { "SET", raw.key, new.value, "KEEPTTL" }, check = same, watch = raw.key })
  end
  if new.ttl then
    local command = new.ttl == vim.NIL and { "PERSIST", raw.key } or { "EXPIRE", raw.key, new.ttl }
    table.insert(list, { command, check = same, watch = raw.key })
  end
  return list
end

local ELEMENTS = {
  hash = function(raw, new, key)
    local field = raw and raw[1] or new.field
    if raw and not new then
      return { { { "HDEL", key, field }, check = { { "HGET", key, field }, raw[2] } } }
    elseif not field or not new.value then
      return nil, "A new field needs a name and a value"
    end
    local check = raw and { { "HGET", key, field }, raw[2] } or { { "HEXISTS", key, field }, "0" }
    return { { { "HSET", key, field, new.value }, check = check } }
  end,
  set = function(raw, new, key)
    local member = raw and raw[1] or new.member
    if not member then
      return nil, "A new member has no value yet"
    end
    return { { { raw and "SREM" or "SADD", key, member }, check = { { "SISMEMBER", key, member }, raw and "1" or "0" } } }
  end,
  zset = function(raw, new, key)
    local member = raw and raw[1] or new.member
    if raw and not new then
      return { { { "ZREM", key, member }, check = { { "ZSCORE", key, member }, raw[2] } } }
    elseif not member or not new.score then
      return nil, "A new member needs a score"
    end
    return { { { "ZADD", key, new.score, member }, check = { { "ZSCORE", key, member }, raw and raw[2] or vim.NIL } } }
  end,
  list = function(raw, new, key)
    if raw and not new then
      return nil, "Redis cannot delete an element of a list by its place; LREM deletes by value"
    elseif not new.value then
      return nil, "A new element has no value yet"
    elseif raw then
      return { { { "LSET", key, raw[1], new.value }, check = { { "LINDEX", key, raw[1] }, raw[2] } } }
    end
    return { { { "RPUSH", key, new.value } } }
  end,
}

function M.changes(tab)
  local result, view = tab.result, tab.arguments[1]
  local change = view.key and ELEMENTS[view.kind] or key_change
  local list = { { shown = "MULTI", database = view.database } }
  local function add(row, raw, cells)
    local new = cells and {}
    for c, value in pairs(cells or {}) do
      new[result.columns[c].name] = value
    end
    local parts, problem = change(raw, new, view.key)
    for _, part in ipairs(parts or {}) do
      table.insert(list, { shown = commands.shown(part[1]), command = part[1], check = part.check, watch = part.watch or view.key })
    end
    return parts ~= nil, problem and ("Row %d: %s"):format(row, problem)
  end
  for row, values in ipairs(result.rows) do
    local cells, deleted = tab.changes.cells[row], tab.changes.deleted[row]
    if cells or deleted then
      local ok, problem = add(row, result.raw[values], not deleted and cells or nil)
      if not ok then
        return nil, problem
      end
    end
  end
  for i, cells in ipairs(tab.changes.added) do
    local ok, problem = add(#result.rows + i, nil, cells)
    if not ok then
      return nil, problem
    end
  end
  table.insert(list, { shown = "EXEC" })
  return list
end

function M.arguments(changes)
  return { changes }
end

--- The handler of "apply", see redis_client.lua.
function M.apply(client, arguments, done, use)
  use("edit")
  local database = arguments[1][1].database
  local changes = vim.tbl_filter(function(change)
    return change.command ~= nil
  end, arguments[1])
  if client.read_only then
    done({ error = "The connection is read-only" })
    return
  end
  local function finish(result)
    client:drop("edit", "Done") -- and with it what it watches
    done(result)
  end
  local watch, checks = { "WATCH" }, {}
  for _, change in ipairs(changes) do
    table.insert(watch, change.watch)
    table.insert(checks, change.check and change.check[1] or { "PING" })
  end
  client:pipe("edit", database, vim.list_extend({ watch }, checks), function(found, message)
    if not found then
      finish({ error = message })
      return
    end
    for i, change in ipairs(changes) do
      local reply = found[i + 1]
      if change.check and reply ~= change.check[2] then
        local why = type(reply) == "table" and reply.error or "it was changed or deleted by somebody else"
        finish({ error = ("Change %d (%s): %s"):format(i, change.shown:sub(1, 100), why) })
        return
      end
    end
    local block = { { "MULTI" } }
    for _, change in ipairs(changes) do
      table.insert(block, change.command)
    end
    table.insert(block, { "EXEC" })
    client:pipe("edit", nil, block, function(replies, problem)
      local reply = replies and replies[#replies]
      if not reply then
        finish({ error = problem })
      elseif reply == vim.NIL then
        finish({ error = "a key was changed by somebody else just now" })
      elseif reply.error then
        local first = vim.iter(replies):find(function(one)
          return type(one) == "table" and one.error
        end)
        finish({ error = first.error })
      else
        for i, one in ipairs(reply) do
          if type(one) == "table" and one.error then -- Redis does not roll back
            finish({ error = ("only change %d (%s) failed, the others are written: %s"):format(i, changes[i].shown, one.error) })
            return
          end
        end
        finish({ count = #changes })
      end
    end)
  end)
end

return M
