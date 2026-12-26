-- Requests for what is not a controller method: GraphQL and STOMP handlers and
-- WebSocket addresses in Java code, fields of GraphQL schemas, methods in
-- .proto files.

local lsp = require("config.spring_run.lsp")
local schema = require("config.http.schema")

local M = {}

local OPERATIONS = { QueryMapping = "query", MutationMapping = "mutation", SubscriptionMapping = "subscription" }

local function read(path)
  local buf = vim.fn.bufnr("^" .. vim.fn.escape(path, "[]*?{}\\") .. "$")
  if buf > 0 and vim.api.nvim_buf_is_loaded(buf) then
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end
  local input = io.open(path, "rb")
  local text = input and input:read("*a") or ""
  if input then
    input:close()
  end
  return text
end

local function files(root, pattern)
  local found = vim.fs.find(function(name)
    return name:find(pattern) ~= nil
  end, { path = root .. "/src", type = "file", limit = 5000 })
  return vim.tbl_filter(function(path)
    return not path:find("/src/test/", #root, true)
  end, found)
end

-- Java code with comments blanked out, and the same without what is in its
-- strings; both as long as `text`.
local function masked(text)
  local code, bare, i = {}, {}, 1
  local function blank(part)
    return (part:gsub("[^\n]", " "))
  end
  while i <= #text do
    local from = text:find("[/\"']", i) or #text + 1
    table.insert(code, text:sub(i, from - 1))
    table.insert(bare, text:sub(i, from - 1))
    if from > #text then
      break
    end
    local two, to = text:sub(from, from + 1), from
    if two == "//" then
      to = (text:find("\n", from, true) or #text + 1) - 1
    elseif two == "/*" then
      to = select(2, text:find("*/", from + 2, true)) or #text
    elseif text:sub(from, from + 2) == '"""' then
      to = select(2, text:find('"""', from + 3, true)) or #text
    elseif text:sub(from, from) ~= "/" then
      to = from + 1
      while to < #text and text:sub(to, to) ~= text:sub(from, from) do
        to = to + (text:sub(to, to) == "\\" and 2 or 1)
      end
    end
    local part = text:sub(from, to)
    local comment = two == "//" or two == "/*"
    table.insert(code, comment and blank(part) or part)
    table.insert(bare, (comment or #part > 1) and blank(part) or part)
    i = to + 1
  end
  return table.concat(code), table.concat(bare)
end

-- The annotations named in `wanted`: { name, arguments, on = "class" or the
-- name of the method, from, to, parameters }.
local function annotated(code, bare, wanted)
  local found = {}
  for from, name, after in bare:gmatch("()@([%w_.]+)()") do
    name = name:match("[%w_]+$")
    if wanted[name] then
      local _, close = bare:find("^%s*%b()", after)
      local one = { name = name, from = from, arguments = close and code:sub(after, close) or "" }
      local at = (close or after - 1) + 1
      -- over further annotations to what they stand on
      while true do
        local next_ = bare:match("^%s*@[%w_.]+()", at)
        if not next_ or bare:find("^%s*@interface", at) then
          break
        end
        at = select(2, bare:find("^%s*%b()", next_)) or next_ - 1
        at = at + 1
      end
      local head = bare:match("^[^{;(=]*", at)
      if head:find("%f[%w]class%f[%W]") or head:find("%f[%w]record%f[%W]") then
        one.on = "class"
        one.to = at + #head
      else
        one.on = head:match("([%w_$]+)%s*$")
        local _, parameters_end = bare:find("^%b()", at + #head)
        if parameters_end then
          one.parameters = code:sub(at + #head + 1, parameters_end - 1)
          local _, body_end = bare:find("^[^{;]*%b{}", parameters_end + 1)
          one.to = body_end or parameters_end
        end
      end
      if one.on and one.to then
        table.insert(found, one)
      end
    end
  end
  return found
end

-- The first string of an annotation, or that of one of `keys`.
local function string_of(arguments, keys)
  for _, key in ipairs(keys) do
    local value = arguments:match("%f[%w]" .. key .. "%s*=%s*{?%s*\"([^\"]*)\"")
    if value then
      return value
    end
  end
  return arguments:match("^%s*%(%s*{?%s*\"([^\"]*)\"")
end

local function example_path(path)
  return (path:gsub("{[^}]*}", "1"))
end

-- A body for the @Payload of a STOMP handler: text, or an object to fill in.
local function payload(parameters)
  for parameter in (parameters .. ","):gsub("%b<>", ""):gsub("@DestinationVariable%s*%b()", "@DestinationVariable"):gmatch("([^,]*),") do
    local kind = parameter:match("([%w_]+)%s+[%w_]+%s*$")
    if kind == "String" and not parameter:find("@DestinationVariable") and not parameter:find("@Header") then
      return "text"
    elseif kind and not parameter:find("@DestinationVariable") and not parameter:find("@Header") and not kind:find("Principal$") and not kind:find("Accessor$") and not kind:find("Headers$") then
      return "{}"
    end
  end
end

-- What the project's configuration says about STOMP.
local function stomp(root)
  local found = { path = "/ws", prefix = "" }
  local plain
  for _, path in ipairs(files(root, "%.java$")) do
    local text = read(path)
    if text:find("addEndpoint", 1, true) or text:find("setApplicationDestinationPrefixes", 1, true) then
      local code = masked(text)
      found.prefix = code:match("setApplicationDestinationPrefixes%s*%(%s*\"([^\"]*)\"") or found.prefix
      for address, rest in code:gmatch("%.%s*addEndpoint%s*%(%s*\"([^\"]*)\"([^;]*)") do
        local sockjs = rest:find("withSockJS", 1, true)
        if not plain then
          found.path = address .. (sockjs and "/websocket" or "")
          plain = not sockjs
        end
      end
    end
  end
  return found
end

local function graphql_schema(root)
  local text = vim.tbl_map(read, files(root, "%.g[raphq]*ls?$"))
  return schema.graphql(table.concat(text, "\n"))
end

-- -- What a file offers: { label, stem, title, from, to, make } -------------

-- make(environment) returns the lines after the title.
local function graphql_entry(root, stem, kind, name, from, to)
  return {
    label = ("%-12s %s"):format(kind:upper(), name), stem = stem, title = kind .. " " .. name, from = from, to = to,
    make = function(about)
      local lines, optional = schema.operation(graphql_schema(root), kind, name)
      local out = {}
      if not lines then
        lines = { kind .. " {", "  " .. name, "}" }
        table.insert(out, "# not found in the schema: arguments and fields are missing")
      elseif #optional > 0 then
        table.insert(out, "# optional: " .. table.concat(optional, ", "))
      end
      if kind == "subscription" then
        table.insert(out, "GRAPHQL " .. about.ws .. (about.graphql_ws or about.graphql))
      else
        table.insert(out, "GRAPHQL {{host}}" .. about.graphql)
      end
      table.insert(out, about.header(about.graphql_plain))
      return vim.list_extend(vim.list_extend(out, { "" }), lines)
    end,
  }
end

local function java_entries(root, buf, text)
  local code, bare = masked(text)
  local stem = vim.fs.basename(vim.api.nvim_buf_get_name(buf)):gsub("%.java$", "")
  local list = {}
  local class_type, class_path = nil, ""
  local wanted = { QueryMapping = true, MutationMapping = true, SubscriptionMapping = true, SchemaMapping = true, MessageMapping = true, SendTo = true, ServerEndpoint = true }
  local annotations = annotated(code, bare, wanted)
  for _, one in ipairs(annotations) do
    if one.on == "class" and one.name == "SchemaMapping" then
      class_type = string_of(one.arguments, { "typeName" })
    elseif one.on == "class" and one.name == "MessageMapping" then
      class_path = string_of(one.arguments, { "value" }) or ""
    end
  end
  -- @MessageMapping is also what RSocket controllers use: those have no STOMP
  local rsocket = code:find("rsocket", 1, true) or code:find("RSocket", 1, true)
  for _, one in ipairs(annotations) do
    local kind = OPERATIONS[one.name]
    local name = one.on
    if one.name == "SchemaMapping" and one.on ~= "class" then
      local owner = one.arguments:match("typeName%s*=%s*\"([^\"]*)\"") or class_type
      kind = ({ Query = "query", Mutation = "mutation", Subscription = "subscription" })[owner or ""]
      name = one.arguments:match("%f[%w]field%s*=%s*\"([^\"]*)\"") or one.arguments:match("^%s*%(%s*\"([^\"]*)\"") or name
    elseif kind then
      name = string_of(one.arguments, { "name", "value" }) or name
    end
    if kind and one.on ~= "class" then
      table.insert(list, graphql_entry(root, stem, kind, name, one.from, one.to))
    elseif one.name == "MessageMapping" and one.on ~= "class" and not rsocket then
      local path = string_of(one.arguments, { "value" }) or ""
      local answer = vim.iter(annotations):find(function(other)
        return other.name == "SendTo" and other.on == one.on and other.to == one.to
      end)
      local topic = answer and string_of(answer.arguments, { "value" })
      table.insert(list, {
        label = ("%-12s %s"):format("STOMP", class_path .. path), stem = stem, title = "STOMP " .. stem .. "." .. one.on, from = one.from, to = one.to,
        make = function(about)
          local config = stomp(root)
          local function slashed(value)
            return (value ~= "" and not value:find("^/")) and "/" .. value or value
          end
          local destination = config.prefix .. slashed(class_path) .. slashed(path)
          local lines = {
            "WEBSOCKET " .. about.ws .. about.base .. config.path, "Sec-WebSocket-Protocol: v12.stomp", about.header(config.path), "",
            "CONNECT", "accept-version:1.2", "host:localhost", "", "=== wait-for-server",
          }
          vim.list_extend(lines, {
            "SUBSCRIBE", "id:1", "destination:" .. example_path(topic or "/topic" .. slashed(class_path) .. slashed(path)), "", "===",
          })
          local body = payload(one.parameters or "")
          vim.list_extend(lines, { "SEND", "destination:" .. example_path(destination) })
          return vim.list_extend(lines, body and { "content-type:" .. (body == "{}" and "application/json" or "text/plain"), "", body } or {})
        end,
      })
    elseif one.name == "ServerEndpoint" and one.on == "class" then
      local path = string_of(one.arguments, { "value" })
      if path then
        table.insert(list, {
          label = ("%-12s %s"):format("WEBSOCKET", path), stem = stem, title = "WebSocket " .. path, from = one.from, to = one.to,
          make = function(about)
            return { "WEBSOCKET " .. about.ws .. about.base .. example_path(path), about.header(path), "", "hello" }
          end,
        })
      end
    end
  end
  for from, arguments, to in code:gmatch("()%.%s*addHandler%s*(%b())()") do
    for path in arguments:gmatch("\"([^\"]*)\"") do
      table.insert(list, {
        label = ("%-12s %s"):format("WEBSOCKET", path), stem = stem, title = "WebSocket " .. path, from = from, to = to,
        make = function(about)
          return { "WEBSOCKET " .. about.ws .. about.base .. example_path(path), about.header(path), "", "hello" }
        end,
      })
    end
  end
  return list, code, bare
end

local function proto_entries(root, buf)
  local known, all = {}, {}
  local own = buf and vim.api.nvim_buf_get_name(buf)
  local paths = files(root, "%.proto$")
  if own and not vim.tbl_contains(paths, own) then
    table.insert(paths, own)
  end
  for _, path in ipairs(paths) do
    for _, method in ipairs(schema.proto(read(path), known)) do
      if not own or path == own then
        table.insert(all, {
          label = ("%-12s %s/%s"):format("GRPC", method.service, method.name), stem = method.service:match("[^.]+$"),
          title = "gRPC " .. method.name, from = method.from, to = method.to, service = method.service, name = method.name,
          grpc = true,
          make = function(about)
            local value = require("config.http.yaml").json(schema.proto_example(known, method.input, method.scope ~= "" and "." .. method.scope or "", 0))
            local lines = { ("GRPC %s/%s/%s"):format(about.grpc, method.service, method.name), "" }
            return vim.list_extend(lines, require("config.http.json").format(value) or { value })
          end,
        })
      end
    end
  end
  return all
end

--- What the file in `buf` has besides controller methods.
function M.entries(root, buf)
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  local filetype = vim.bo[buf].filetype
  if filetype == "proto" then
    return proto_entries(root, buf)
  elseif filetype == "graphql" then
    local own, list = schema.graphql(text), {}
    for kind, name in pairs(own.roots) do
      for _, field in ipairs((own.types[name] or {}).fields or {}) do
        table.insert(list, graphql_entry(root, "graphql", kind, field.name, field.from, field.to))
      end
    end
    return list
  end
  local list, code, bare = java_entries(root, buf, text)
  -- class OrderService extends OrdersGrpc.OrdersImplBase: its methods
  local service = bare:match("extends%s+[%w_.]*%f[%w_][%w_]+Grpc%.([%w_]+)ImplBase") or bare:match("extends%s+([%w_]+)ImplBase")
  if service then
    for _, entry in ipairs(proto_entries(root)) do
      if entry.stem == service then
        local method = entry.name:sub(1, 1):lower() .. entry.name:sub(2)
        local from = bare:match("()%f[%w_]void%s+" .. method .. "%s*%(") or bare:match("()%f[%w_][%w_<>.]+%s+" .. method .. "%s*%(")
        if from then
          entry.from, entry.to = from, select(2, bare:find("%b{}", from)) or from
          table.insert(list, entry)
        end
      end
    end
  end
  return list, code
end

--- Those at the cursor.
function M.here(entries)
  local cursor = vim.api.nvim_win_get_cursor(0)
  -- by lines, so that the cursor may stand before the annotation
  local first = vim.api.nvim_buf_get_offset(0, cursor[1] - 1) + 1
  local last = vim.api.nvim_buf_get_offset(0, cursor[1])
  return vim.tbl_filter(function(entry)
    return entry.from <= last and first <= entry.to
  end, entries)
end

-- `callback(about)`: addresses and paths of the application.
local function about(root, host, chains, callback)
  local client = lsp.client(root)
  local values = {}
  local uri = vim.uri_from_fname(root .. "/src/main/resources/application.properties")
  local prefixes = { "spring.graphql", "server.servlet", "spring.grpc.server", "grpc.server" }
  local function next_one()
    local prefix = table.remove(prefixes, 1)
    if prefix and client then
      client:request("java-analyzer/springEnvironment", { uri = uri, prefix = prefix }, function(_, result)
        for _, property in ipairs(result and result.properties or {}) do
          if property.value ~= vim.NIL then
            values[property.key] = tostring(property.value)
          end
        end
        next_one()
      end)
      return
    end
    local base = (values["server.servlet.context-path"] or ""):gsub("/$", "")
    local path = values["spring.graphql.http.path"] or values["spring.graphql.path"] or "/graphql"
    local socket = values["spring.graphql.websocket.path"]
    callback({
      ws = (host:gsub("^http", "ws")), base = base, graphql_plain = path, graphql = base .. path, graphql_ws = socket and base .. socket,
      grpc = "localhost:" .. ((values["spring.grpc.server.port"] or values["grpc.server.port"] or ""):match("^[1-9]%d*$") or "9090"),
      header = function(address)
        return require("config.http.security").header(chains, "POST", address, false) or false
      end,
    })
  end
  next_one()
end

--- Shows the request of `entry`, added to its file unless it is there.
function M.open(root, entry)
  local endpoints = require("config.http.endpoints")
  local uri = vim.uri_from_fname(root .. "/src/main/resources/application.properties")
  local function open(host, chains)
    about(root, host, chains, function(found)
      endpoints.add(root, entry.stem, entry.title, "", not entry.grpc and host or nil, function(done)
        done(vim.tbl_filter(function(line)
          return line ~= false -- no header is needed
        end, vim.list_extend({ "### " .. entry.title }, entry.make(found))))
      end)
    end)
  end
  if entry.grpc or not lsp.client(root) then
    return open("http://localhost:8080", {})
  end
  require("config.http.security").read(root, function(chains)
    endpoints.host(root, uri, function(host)
      open(host, chains)
    end)
  end)
end

return M
