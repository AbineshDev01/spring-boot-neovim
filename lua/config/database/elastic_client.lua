-- Requests to Elasticsearch and OpenSearch through curl, which gets everything
-- on its standard input: the command line would show the password to others.

local literal = require("config.database.literal")
local types = require("config.database.types")

local M = {}

local SCROLL = 1000 -- documents at once when all are exported

local Client = {}
Client.__index = Client

local function config(name, value)
  value = value:gsub('[\\"]', "\\%0"):gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t")
  return ('%s = "%s"'):format(name, value)
end

-- What a browser would do to a path that was typed in.
local function encode_path(path)
  return (path:gsub("[^%w%-._~:/?#@!$&'()*+,;=%%]", function(char)
    return ("%%%02X"):format(char:byte())
  end))
end

--- Sends one request. `callback(body, status)` or `callback(nil, message)`.
--- Returns the process.
function Client:http(method, path, body, callback)
  local lines = {
    config("url", self.base .. encode_path(path:gsub("^/?", "/", 1))),
    "silent",
    "show-error",
    "globoff",
    "compressed",
    "connect-timeout = 10",
    config("noproxy", "*"), -- as the application's client
    config("proto", "=http,https"),
    config("write-out", "\n%{http_code}"),
  }
  table.insert(lines, method == "HEAD" and "head" or config("request", method))
  if self.user then
    table.insert(lines, config("user", self.user .. ":" .. (self.password or "")))
  end
  if body then
    local kind = path:find("_bulk") or path:find("_msearch")
    table.insert(lines, config("header", "Content-Type: application/" .. (kind and "x-ndjson" or "json")))
    table.insert(lines, config("data-binary", body))
  end
  local started, process = pcall(
    vim.system,
    { "curl", "-q", "--config", "-" },
    { stdin = table.concat(lines, "\n") .. "\n" },
    vim.schedule_wrap(function(result)
      local text, status = result.stdout:match("^(.*)\n(%d+)$")
      if result.code ~= 0 then
        local message = vim.trim(result.stderr):gsub("^curl: %(%d+%) ", "")
        if result.code == 60 then
          message = message:gsub("\n.*", "") .. "\nSet CURL_CA_BUNDLE to the certificate of its CA before starting Neovim"
        end
        callback(nil, message ~= "" and message or "curl was stopped")
      else
        callback(text, tonumber(status))
      end
    end)
  )
  if not started then
    vim.schedule(function()
      callback(nil, "Could not start curl: " .. tostring(process))
    end)
    return nil
  end
  return process
end

-- The message in an error reply, and { line, col } if it names a place.
local function error_of(node, text, status)
  local err = literal.get(node, "error")
  if err and err.kind == "string" then
    return err.value
  elseif not err then
    return ("%d: %s"):format(status, text ~= "" and text or "no details")
  end
  local root = literal.get(err, "root_cause")
  local cause = root and root.items[1] or err
  local reason = literal.get(cause, "reason") or literal.get(err, "reason")
  local kind = literal.get(cause, "type") or literal.get(err, "type")
  local message = ("%s: %s"):format(kind and kind.value or status, reason and reason.value or "")
  local caused = literal.get(literal.get(err, "caused_by"), "reason")
  if caused and caused.value and not message:find(caused.value, 1, true) then
    message = message .. "\nCaused by: " .. caused.value
  end
  local line, col = message:match("%[(%d+):(%d+)%]")
  if not line and literal.get(cause, "line") then
    line, col = literal.get(cause, "line").json, literal.get(cause, "col").json
  end
  return message, line and { tonumber(line), tonumber(col) }
end

--- GET or POST in the background: `callback(error, node, text)`.
function Client:json(method, path, body, callback)
  return self:http(method, path, body, function(text, status)
    if not text then
      callback(status)
      return
    end
    local node = literal.parse_all(text, { strict = true })
    if status >= 400 then
      callback((error_of(node, text, status)))
    else
      callback(not node and "Not JSON: " .. text:sub(1, 200) or nil, node, text)
    end
  end)
end

-- -- Rows ------------------------------------------------------------------

local function cell(node, text, longest)
  if node.kind == "string" then
    return types.cell(node.value, nil, longest)
  elseif node.json == "null" then
    return vim.NIL
  end
  local kind = node.kind == "word" and "boolean" or node.kind
  return types.cell(text:sub(node.from, node.to), kind, longest)
end

local function add_fields(document, node, text, longest)
  for _, entry in ipairs(node and node.entries or {}) do
    table.insert(document, { entry[1], cell(entry[4], text, longest) })
  end
end

-- The fields of a hit: what it is, then what is in it.
local function hit_fields(hit, text, longest, several)
  local document = {}
  for _, name in ipairs(several and { "_index", "_id", "_score" } or { "_id", "_score" }) do
    local value = literal.get(hit, name)
    if value and value.json ~= "null" then
      table.insert(document, { name, cell(value, text, longest) })
    end
  end
  add_fields(document, literal.get(hit, "_source"), text, longest)
  add_fields(document, literal.get(hit, "fields"), text, longest)
  local highlight = literal.get(hit, "highlight")
  if highlight then
    table.insert(document, { "highlight", cell(highlight, text, longest) })
  end
  return document
end

-- The documents among `hits`, { node, text } each.
local function hit_documents(hits, longest)
  local index, several
  for _, hit in ipairs(hits) do
    local own = literal.get(hit[1], "_index")
    several = several or (index ~= nil and own ~= nil and own.value ~= index)
    index = own and own.value
  end
  return vim.tbl_map(function(hit)
    return hit_fields(hit[1], hit[2], longest, several)
  end, hits)
end

-- The hits of a search, unless it has aggregations; and how many there are.
local function hits_of(node, text)
  local found = literal.get(node, "hits")
  local list = literal.get(found, "hits")
  if not list or list.kind ~= "array" or literal.get(node, "aggregations") then
    return nil
  end
  local hits = {}
  for _, hit in ipairs(list.items) do
    table.insert(hits, { hit, text })
  end
  local total = literal.get(found, "total")
  total = total and (literal.get(total, "value") or total)
  return hits, total and tonumber(total.json) or 0
end

-- A reply as documents, each a list of { name, cell }.
local function documents_of(node, text, longest)
  local hits = hits_of(node, text)
  if hits then
    return hit_documents(hits, longest)
  elseif node.kind == "object" and literal.get(node, "_source") then
    return hit_documents({ { node, text } }, longest)
  end
  local documents = {}
  if node.kind == "array" then
    for _, item in ipairs(node.items) do
      local document = {}
      if item.kind == "object" then
        add_fields(document, item, text, longest)
      else
        document[1] = { "value", cell(item, text, longest) }
      end
      table.insert(documents, document)
    end
    return documents
  end
  local shown = literal.get(node, "aggregations") or node
  for _, entry in ipairs(shown.entries or {}) do
    table.insert(documents, { { "name", entry[1] }, { "value", cell(entry[4], text, longest) } })
  end
  return documents
end

-- -- Requests --------------------------------------------------------------

--- The request in `text`: { method, path, body, body_from = 1-based offset of a
--- body that is sent as it is }; nil and { message, offset }.
function M.parse(text)
  local method, blank, path, rest = text:match("^(%a+)([ \t]+)(%S+)[ \t]*()")
  local METHODS = { GET = true, POST = true, PUT = true, DELETE = true, HEAD = true, PATCH = true }
  if not method or not METHODS[method:upper()] then
    return nil, { message = "A request starts with GET, POST, PUT, DELETE or HEAD and a path: GET /index/_search", offset = 1 }
  elseif text:find("^[^\n]", rest) and not text:find("^//", rest) and not text:find("^#", rest) then
    return nil, { message = "Expected the body on a new line", offset = rest }
  end
  return literal.try(function()
    local options, bodies = { strict = true, hash = true }, {}
    local at = literal.skip(text, #method + #blank + #path + 1, true)
    local from, last = at, at
    while at <= #text do
      local node = literal.value(text, at, options)
      table.insert(bodies, node)
      last = node.to
      at = literal.skip(text, node.to + 1, true)
    end
    local request = { method = method:upper(), path = path, nodes = bodies }
    local as_is = #bodies == 1 and pcall(vim.json.decode, text:sub(from, last))
    if as_is then
      request.body, request.body_from = text:sub(from, last), from
    elseif #bodies > 0 then
      request.body = table.concat(vim.tbl_map(literal.json, bodies), "\n") .. (#bodies > 1 and "\n" or "")
    end
    return request
  end)
end

-- 1-based offset of { line, col } in the body of a request.
local function offset_of(request, place)
  if not (place and request.body_from) then
    return nil
  end
  local at = 1
  for _ = 2, place[1] do
    at = (request.body:find("\n", at, true) or #request.body) + 1
  end
  return request.body_from + math.min(at + place[2] - 2, #request.body - 1)
end

-- All documents of a view, in batches.
local function scroll(self, request, longest, done, own)
  local hits = {}
  local function step(err, node, text)
    local found = node and hits_of(node, text)
    if err or not found then
      done({ error = err or "No documents in the reply" })
      return
    end
    vim.list_extend(hits, found)
    local id = literal.get(node, "_scroll_id")
    local body = id and ('{"scroll":"1m","scroll_id":%s}'):format(id.json)
    if #found > 0 and body then
      own(self:json("POST", "/_search/scroll", body, step))
      return
    end
    if body then
      self:http("DELETE", "/_search/scroll", ('{"scroll_id":%s}'):format(id.json), function() end)
    end
    local columns, rows = types.table_of(hit_documents(hits, longest))
    done({ columns = columns, rows = rows, more = false })
  end
  local body = request.body:gsub("^{", ('{"size":%d,'):format(SCROLL), 1)
  own(self:json("POST", request.path .. "?scroll=1m", body, step))
end

-- text, page size, documents to skip, longest cell, "1" if it only reads, whether
-- it is a view, whose pages are ours
local function run(self, arguments, done, own)
  local text, limit, skip, longest, reads, is_view = unpack(arguments)
  local request, problem = M.parse(text)
  if not request then
    done({ error = problem.message, position = problem.offset })
    return
  elseif self.read_only and reads ~= 1 then
    done({ error = "The connection is read-only" })
    return
  elseif is_view and limit == 0 then
    scroll(self, request, longest, done, own)
    return
  end
  local path, body = request.path, request.body
  if is_view then
    path = path .. ("?from=%d&size=%d&track_total_hits=true"):format(skip, limit)
  end
  own(self:http(request.method, path, body, function(reply, status)
    if not reply then
      done({ error = status })
      return
    end
    local node = reply:find("^%s*[{%[]") and literal.parse_all(reply, { strict = true })
    if status >= 400 and request.method ~= "HEAD" then
      local message, place = error_of(node or nil, reply, status)
      done({ error = message, position = offset_of(request, place) })
      return
    end
    local documents
    if node then
      documents = documents_of(node, reply, longest)
    else
      documents = {}
      for _, line in ipairs(vim.split(vim.trim(reply), "\r?\n")) do
        table.insert(documents, { { "response", line } })
      end
    end
    local columns, rows = types.table_of(documents)
    local slice = not is_view and limit > 0 and #rows > skip + limit
    local _, total = nil, 0
    if is_view and node then
      _, total = hits_of(node, reply)
    end
    done({
      columns = columns,
      rows = (slice or (not is_view and skip > 0)) and vim.list_slice(rows, skip + 1, skip + limit) or rows,
      plain = not node,
      more = is_view and skip + #rows < (total or 0) or slice,
    })
  end))
end

--- See types.lua.
function Client:request(command, arguments, callback)
  self.last_id = self.last_id + 1
  local id, started = self.last_id, vim.uv.hrtime()
  self.pending[id] = callback
  local function done(result)
    if self.pending[id] then
      self.pending[id], self.processes[id] = nil, nil
      result.ms = math.floor((vim.uv.hrtime() - started) / 1e6)
      callback(result)
    end
  end
  vim.schedule(function()
    if self.gone then
      done({ error = self.gone })
    elseif command == "run" then
      run(self, arguments, done, function(process)
        self.processes[id] = process
      end)
    elseif command == "readonly" then
      self.read_only = arguments[1] == 1
      done({})
    else
      done({ error = "Every request is carried out at once here, there is nothing to " .. command })
    end
  end)
  return id
end

--- Hanging up ends a search on the server too.
function Client:cancel(id)
  local callback, process = self.pending[id], self.processes[id]
  if callback then
    self.pending[id], self.processes[id] = nil, nil
    if process then
      process:kill("sigterm")
    end
    callback({ error = "Cancelled", cancelled = true, ms = 0 })
  end
end

function Client:close()
  if self.gone then
    return
  end
  self.gone = "Disconnected"
  for _, process in pairs(self.processes) do
    process:kill("sigterm")
  end
  local pending = self.pending
  self.pending = {}
  vim.schedule(function()
    for _, callback in pairs(pending) do
      callback({ error = self.gone })
    end
  end)
end

function M.connect(_, options, on_done)
  local self = setmetatable({
    base = options.url:gsub("[?#].*$", ""):gsub("/+$", ""),
    user = options.user,
    password = options.password,
    read_only = options.read_only,
    pending = {},
    processes = {},
    last_id = 0,
  }, Client)
  self:json("GET", "/", nil, function(err, node)
    local version = literal.get(node, "version")
    if err or not version then
      on_done(nil, err or "This is neither Elasticsearch nor OpenSearch")
      return
    end
    local distribution, number = literal.get(version, "distribution"), literal.get(version, "number")
    on_done(self, {
      product = distribution and distribution.value == "opensearch" and "OpenSearch" or "Elasticsearch",
      version = number and number.value or "",
    })
  end)
end

return M
