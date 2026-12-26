-- Talks to Redis and Valkey in their own protocol (RESP) over a socket. One
-- client has up to three connections, opened when needed: "console" for what the
-- user types, which keeps SELECT and MULTI, "side" for the windows, and "edit"
-- for transactions.
--
-- A reply is a string (numbers too, with all their digits), vim.NIL, { error },
-- or a list, with map = true of { key, value } pairs.

local client = require("config.database.client")

local M = {}

local TIMEOUT = 10000

-- -- Protocol --------------------------------------------------------------

local function encode(commands)
  local parts = {}
  for _, command in ipairs(commands) do
    table.insert(parts, ("*%d\r\n"):format(#command))
    for _, word in ipairs(command) do
      word = tostring(word)
      table.insert(parts, ("$%d\r\n"):format(#word))
      table.insert(parts, word)
      table.insert(parts, "\r\n")
    end
  end
  return table.concat(parts)
end

--- A function that takes data as it arrives and calls `on_reply(reply, kind)`.
function M.reader(on_reply)
  local buffer, at = "", 1
  local function need(count)
    local size = #buffer - at + 1
    if size < count then
      local parts = { buffer:sub(at) }
      while size < count do
        local chunk = coroutine.yield()
        table.insert(parts, chunk)
        size = size + #chunk
      end
      buffer, at = table.concat(parts), 1
    end
  end
  local function take_line()
    while true do
      local stop = buffer:find("\r\n", at, true)
      if stop then
        local line = buffer:sub(at, stop - 1)
        at = stop + 2
        return line
      end
      need(#buffer - at + 2)
    end
  end
  local function take(count)
    need(count + 2)
    local data = buffer:sub(at, at + count - 1)
    at = at + count + 2
    return data
  end
  local function read()
    local line = take_line()
    local sign, rest = line:sub(1, 1), line:sub(2)
    if sign == "+" then
      return rest, "status"
    elseif sign == "-" then
      return { error = rest }, "error"
    elseif sign == ":" or sign == "(" then
      return rest, "integer"
    elseif sign == "," then
      return rest, "double"
    elseif sign == "#" then
      return rest == "t" and "true" or "false", "boolean"
    elseif sign == "_" or rest == "-1" then
      return vim.NIL, "nil"
    elseif sign == "$" then
      return take(tonumber(rest)), "string"
    elseif sign == "=" then
      return take(tonumber(rest)):sub(5), "string"
    elseif sign == "!" then
      return { error = take(tonumber(rest)) }, "error"
    end
    local list = { map = sign == "%" or nil }
    for i = 1, tonumber(rest) do
      if sign == "%" or sign == "|" then
        list[i] = { (read()), (read()) }
      else
        list[i] = read()
      end
    end
    if sign == "|" then -- attributes of the reply behind them
      return read()
    end
    return list, "array"
  end
  local feed = coroutine.wrap(function()
    while true do
      on_reply(read())
    end
  end)
  feed()
  return feed
end

-- -- Sockets ---------------------------------------------------------------

-- `handlers`: { open(), data(chunk), closed(message) }. Returns { write, close }.
local function open_tcp(target, handlers)
  local pipe = { closed = false }
  function pipe.close()
    pipe.closed = true
    if pipe.socket and not pipe.socket:is_closing() then
      pipe.socket:close()
    end
  end
  function pipe.write(data)
    pipe.socket:write(data)
  end
  local function fail(message)
    if not pipe.closed then
      pipe.close()
      handlers.closed(message)
    end
  end
  local function try(addresses, i, last_error)
    local address = addresses[i]
    if not address then
      fail(("%s:%d: %s"):format(target.host, target.port, last_error))
      return
    end
    local socket = vim.uv.new_tcp()
    pipe.socket = socket
    local settled = false
    local function next_one(err)
      if not settled then
        settled = true
        if not socket:is_closing() then
          socket:close()
        end
        if not pipe.closed then
          try(addresses, i + 1, err)
        end
      end
    end
    vim.defer_fn(function()
      next_one("timed out")
    end, TIMEOUT)
    socket:connect(address.addr, target.port, function(err)
      if err then
        next_one(err)
      elseif not settled then
        settled = true
        socket:nodelay(true)
        socket:keepalive(true, 60)
        socket:read_start(function(read_error, data)
          if data then
            handlers.data(data)
          else
            fail(read_error or "The server closed the connection")
          end
        end)
        handlers.open()
      end
    end)
  end
  vim.uv.getaddrinfo(target.host, nil, { socktype = "stream" }, function(err, addresses)
    if err then
      fail(("%s: %s"):format(target.host, err))
    else
      try(addresses, 1)
    end
  end)
  return pipe
end

local function open_tls(target, handlers)
  local pipe, errors = { closed = false }, ""
  local started, process = pcall(vim.system, {
    target.java,
    "-Xmx64m",
    "-cp",
    target.classes,
    "NvimTlsPipe",
    target.host,
    tostring(target.port),
  }, {
    stdin = true,
    stdout = function(_, data)
      if data then
        handlers.data(data)
      end
    end,
    stderr = function(_, data)
      errors = errors .. (data or "")
    end,
  }, function()
    if not pipe.closed then
      pipe.closed = true
      local message = vim.trim(errors:gsub("Picked up [^\n]*\n", ""))
      handlers.closed(message ~= "" and message or "The server closed the connection")
    end
  end)
  if not started then
    handlers.closed("Could not start java: " .. tostring(process))
    return pipe
  end
  function pipe.write(data)
    process:write(data)
  end
  function pipe.close()
    pipe.closed = true
    process:write(nil)
  end
  handlers.open() -- what is written waits for the handshake
  return pipe
end

-- -- Connections -----------------------------------------------------------

local Connection = {}
Connection.__index = Connection

--- Sends `commands`; `callback(replies, kinds)` or `callback(nil, message)`.
function Connection:send(commands, callback)
  if self.dead then
    callback(nil, self.dead)
    return
  end
  table.insert(self.queue, { left = #commands, replies = {}, kinds = {}, callback = callback })
  self.pipe.write(encode(commands))
end

function Connection:kill(message)
  if self.dead then
    return
  end
  self.dead = message
  self.pipe.close()
  local queue = self.queue
  self.queue = {}
  for _, entry in ipairs(queue) do
    entry.callback(nil, message)
  end
  self.failed(message) -- if it was still opening
end

-- `on_open(connection)` or `on_open(nil, message)`, once logged in.
local function open_connection(target, db, on_open)
  local connection = setmetatable({ queue = {} }, Connection)
  local feed = M.reader(function(reply, kind)
    local entry = connection.queue[1]
    if entry then
      table.insert(entry.replies, reply)
      table.insert(entry.kinds, kind)
      if #entry.replies == entry.left then
        table.remove(connection.queue, 1)
        entry.callback(entry.replies, entry.kinds)
      end
    end
  end)
  local opened = false
  local function answer(...)
    if not opened then
      opened = true
      on_open(...)
    end
  end
  function connection.failed(message)
    answer(nil, message)
  end
  local open = target.java and open_tls or open_tcp
  connection.pipe = open(target, {
    open = vim.schedule_wrap(function()
      local commands = {}
      if target.password then
        table.insert(commands, { "AUTH", target.password })
        if target.user then
          table.insert(commands[1], 2, target.user)
        end
      end
      table.insert(commands, { "SELECT", db })
      connection:send(commands, function(replies, message)
        for _, reply in ipairs(replies or {}) do
          message = type(reply) == "table" and reply.error or nil
          if message then
            break
          end
        end
        if not replies or message then
          connection:kill(message)
        else
          answer(connection)
        end
      end)
    end),
    data = vim.schedule_wrap(function(data)
      if not connection.dead then
        feed(data)
      end
    end),
    closed = vim.schedule_wrap(function(message)
      connection:kill(message)
    end),
  })
  return connection
end

-- -- Client ----------------------------------------------------------------

local Client = {}
Client.__index = Client

--- Sends `commands` over the connection called `name`, opening it if necessary.
--- `callback(replies, kinds)` or `callback(nil, message)`. `db`: another one than
--- the console's.
function Client:pipe(name, db, commands, callback)
  local connection = self.connections[name]
  if self.gone then
    callback(nil, self.gone)
  elseif connection and connection.waiting then
    table.insert(connection.waiting, { db, commands, callback })
  elseif connection and not connection.dead then
    if db then
      commands = vim.list_extend({ { "SELECT", db } }, commands)
    end
    connection:send(commands, function(replies, kinds)
      if replies and db then
        table.remove(replies, 1)
        table.remove(kinds, 1)
      end
      callback(replies, kinds)
    end)
  else
    local waiting = { { db, commands, callback } }
    local opening
    opening = open_connection(self.target, self.db, function(opened, message)
      if self.connections[name] ~= opening then -- dropped meanwhile
        message = opened and "Cancelled" or message
        if opened then
          opened:kill(message)
        end
        opened = nil
      else
        self.connections[name] = opened
      end
      opening.waiting = nil
      for _, entry in ipairs(waiting) do
        if opened then
          self:pipe(name, unpack(entry, 1, 3))
        else
          entry[3](nil, message)
        end
      end
    end)
    opening.waiting = waiting
    self.connections[name] = opening
  end
end

--- Closes a connection; the next request opens it again.
function Client:drop(name, message)
  local connection = self.connections[name]
  self.connections[name] = nil
  if connection then
    connection:kill(message)
  end
end

--- See types.lua. `callback(result)` comes later, never from inside.
function Client:request(command, arguments, callback)
  self.last_id = self.last_id + 1
  local id, started = self.last_id, vim.uv.hrtime()
  self.pending[id] = callback
  local function done(result)
    if self.pending[id] then
      self.pending[id], self.using[id] = nil, nil
      result.ms = math.floor((vim.uv.hrtime() - started) / 1e6)
      callback(result)
    end
  end
  vim.schedule(function()
    local handler = self.handlers[command]
    if self.gone then
      done({ error = self.gone })
    elseif handler then
      handler(self, arguments, done, function(name)
        self.using[id] = name
      end)
    else
      done({ error = "Every command is written at once here, there is nothing to " .. command })
    end
  end)
  return id
end

--- Redis has no way to call off a command: this hangs up.
function Client:cancel(id)
  local callback = self.pending[id]
  if callback then
    self.pending[id] = nil
    self:drop(self.using[id] or "side", "Cancelled")
    callback({ error = "Cancelled", cancelled = true, ms = 0 })
  end
end

function Client:close()
  if self.gone then
    return
  end
  self.gone = "Disconnected"
  for _, name in ipairs(vim.tbl_keys(self.connections)) do
    self:drop(name, self.gone)
  end
  local pending = self.pending
  self.pending = {}
  vim.schedule(function()
    for _, callback in pairs(pending) do
      callback({ error = self.gone })
    end
  end)
end

-- host, port and database of redis://host:port/db
local function parse_url(url)
  local place, path = url:match("^rediss?://([^/?]*)(.*)$")
  local host, port = place:match("^%[(.-)%]:?(%d*)$")
  if not host then
    host, port = place:match("^([^:]*):?(%d*)$")
  end
  if not host then
    return nil, "Not a url like redis://localhost:6379/0: " .. url
  end
  return {
    host = host ~= "" and host or "localhost",
    port = tonumber(port) or 6379,
    db = tonumber(path:match("^/(%d+)") or path:match("[?&]d[atbse]*=(%d+)")) or 0,
  }
end

--- As client.connect(). `handlers`: what does the requests, by command:
--- function(client, arguments, done(result), use(connection name)).
function M.connect(root, options, handlers, on_done)
  local target, problem = parse_url(options.url)
  if not target then
    on_done(nil, problem)
    return
  end
  target.user, target.password = options.user, options.password
  local function start()
    local self = setmetatable({
      target = target,
      db = target.db,
      read_only = options.read_only,
      handlers = handlers,
      connections = {},
      pending = {},
      using = {},
      last_id = 0,
    }, Client)
    self:pipe("side", nil, { { "PING" }, { "INFO", "server" } }, function(replies, message)
      local denied = replies and type(replies[1]) == "table" and replies[1].error
      if not replies or denied then
        self:close()
        on_done(nil, denied or message)
        return
      end
      local info = type(replies[2]) == "string" and replies[2] or ""
      self.cluster = info:find("redis_mode:cluster", 1, true) ~= nil
      on_done(self, {
        product = info:find("valkey_version", 1, true) and "Valkey" or "Redis",
        version = info:match("valkey_version:(%S+)") or info:match("redis_version:(%S+)") or "",
        current = tostring(self.db),
      })
    end)
  end
  if not options.url:find("^rediss:") then
    start()
    return
  end
  local helper = { main = "NvimTlsPipe", source = require("config.database.redis_tls") }
  client.compile(root, helper, options.info, function(java, classes)
    if not java then
      on_done(nil, classes)
      return
    end
    target.java, target.classes = java, classes
    start()
  end)
end

return M
