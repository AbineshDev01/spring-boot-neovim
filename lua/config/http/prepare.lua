-- Turns a request of a file into what is sent: fills in variables, asks for
-- unknown ones, gets OAuth tokens, and wraps GraphQL.

local file = require("config.http.file")
local oauth = require("config.http.oauth")
local prompts = require("config.spring_run.prompts")
local session = require("config.http.session")

local M = {}

-- The lines of a body as bytes. Lines `< path` stand for that file.
local function body_of(lines, multipart, dir, get, missing)
  local parts = {}
  for _, line in ipairs(lines) do
    local path = line:match("^<@?%s+(%S.*)$")
    if path then
      path = vim.trim(file.expand(path, get, missing))
      path = vim.startswith(path, "/") and path or vim.fs.joinpath(dir, path)
      local input = io.open(path, "rb")
      if not input then
        return nil, "Cannot read " .. path
      end
      table.insert(parts, input:read("*a"))
      input:close()
    else
      table.insert(parts, (file.expand(line, get, missing)))
    end
  end
  if #parts == 0 then
    return ""
  end
  return table.concat(parts, multipart and "\r\n" or "\n") .. (multipart and "\r\n" or "")
end

-- The messages of a WebSocket request: { { wait = answers to wait for, text } }.
local function messages_of(lines, dir, get, missing)
  local messages, current, wait = {}, {}, 0
  local function finish()
    local text, problem = body_of(current, false, dir, get, missing)
    if not text then
      return problem
    end
    text = vim.trim(text)
    if text ~= "" then
      table.insert(messages, { wait = wait, text = text })
      wait = 0
    end
    current = {}
  end
  for _, line in ipairs(lines) do
    local separator = line:match("^===%s*(.-)%s*$")
    separator = separator and vim.trim((separator:gsub("//.*$", "")))
    if separator == "" or separator == "wait-for-server" then
      local problem = finish()
      if problem then
        return nil, problem
      end
      wait = wait + (separator == "" and 0 or 1)
    elseif not line:find("^//") then
      table.insert(current, line)
    end
  end
  local problem = finish()
  if problem then
    return nil, problem
  end
  return messages
end

--- The JSON for a GraphQL document, which JSON with its variables may follow.
function M.graphql(text)
  text = vim.trim(text)
  local ok, whole = pcall(vim.json.decode, text)
  if ok and type(whole) == "table" and whole.query then
    return text
  end
  local query, variables = text, nil
  local from = 1
  while true do
    local at = text:find("\n%s*{", from)
    if not at then
      break
    end
    local tail = text:sub(at + 1)
    if pcall(vim.json.decode, tail) then
      query, variables = vim.trim(text:sub(1, at)), vim.trim(tail)
      break
    end
    from = at + 1
  end
  return ('{"query":%s%s}'):format(vim.json.encode(query), variables and ',"variables":' .. variables or "")
end

local function set_header(request, name, value)
  request.headers = vim.tbl_filter(function(pair)
    return pair[1]:lower() ~= name:lower()
  end, request.headers)
  table.insert(request.headers, { name, value })
end

local ask

-- Gets a token with the settings Security.Auth.<id> of the environment.
local function authorize(ctx, name, id, by_hand)
  local env = session.env(ctx.env_dir)
  local raw = file.auth(ctx.env_dir, env, id)
  if not raw and not env then
    return nil, ('$auth.token("%s") needs an environment of http-client.env.json: pick one with <leader>jv'):format(id)
  elseif not raw then
    return nil, ("The environment %s has no Security.Auth.%s"):format(env, id)
  elseif raw["Acquire Automatically"] == false and not by_hand then
    return nil, ("%s does not log in by itself (Acquire Automatically): <leader>jT gets a token"):format(id)
  end
  local config, typed = nil, {}
  while true do
    local missing = {}
    local get = file.variables(ctx.lines, ctx.env_dir, env, vim.tbl_extend("force", session.asked, session.globals))
    local function fill(value)
      if type(value) == "table" then
        return vim.tbl_map(fill, value)
      end
      return type(value) == "string" and file.expand(value, get, missing) or value
    end
    config = fill(raw)
    if #missing == 0 then
      break
    elseif vim.iter(missing):any(function(one)
      return vim.startswith(one, "$auth.")
    end) then
      return nil, ("Security.Auth.%s must not use $auth itself"):format(id)
    end
    vim.list_extend(typed, missing)
    local ok, problem = ask(ctx, missing)
    if not ok then
      return nil, problem
    end
  end
  local problem = oauth.acquire(ctx.env_dir, env, id, raw, config)
  if not problem and not oauth.tokens(ctx.env_dir, env)[name] then
    problem = "The login server sent no " .. (name:find("idToken") and "ID token; the scope openid may be missing" or "token")
  end
  if problem then
    for _, one in ipairs(typed) do
      session.asked[one] = nil -- may have been mistyped
    end
    return nil, ("OAuth %s: %s"):format(id, problem)
  end
  return true
end

--- Logs in anew for Security.Auth.<id>. Returns true, or nil and why.
function M.login(ctx, id)
  oauth.drop(ctx.env_dir, session.env(ctx.env_dir), id)
  return authorize(ctx, "$auth.token:" .. id, id, true)
end

-- Finds a value for each name. nil when cancelled, plus what is wrong.
function ask(ctx, missing)
  for _, name in ipairs(missing) do
    local id = name:match("^%$auth%.%a+:(.*)$")
    if id then
      local ok, problem = authorize(ctx, name, id)
      if not ok then
        return nil, problem
      end
    elseif name:find("^%$random%.") or name:find("[%[]") or name:find("..", 1, true) then
      return nil, name:find("^%$random%.") and ("{{%s}} is not known; <C-Space> after {{$random. lists what is"):format(name)
        or ("Nothing matches {{%s}}"):format(name)
    else
      local value
      if session.is_secret(name) then
        value = vim.fn.inputsecret(name .. ": ")
        value = value ~= "" and value or nil
      else
        value = prompts.input({ prompt = name .. ": " })
      end
      if not value then
        return nil
      end
      session.asked[name] = value
    end
  end
  return true
end

-- Makes `request` ready for its protocol. Returns its body, or nil and why.
local function finish(request, body)
  local scheme = request.url:match("^(%a[%w+.-]*)://")
  if request.method == "GRAPHQL" then
    local payload = M.graphql(body)
    request.graphql = true
    request.reads = not ("\n" .. body):find("\n%s*mutation%f[%W]")
    if scheme == "ws" or scheme == "wss" then
      request.method = "WEBSOCKET"
      set_header(request, "Sec-WebSocket-Protocol", "graphql-transport-ws")
      return {
        { wait = 0, text = '{"type":"connection_init"}' },
        { wait = 1, text = ('{"id":"1","type":"subscribe","payload":%s}'):format(payload) },
      }
    end
    request.method, body = "POST", payload
    set_header(request, "Content-Type", "application/json")
  end
  if request.method == "GRPC" then
    if scheme and scheme ~= "grpc" and scheme ~= "grpcs" then
      return nil, "gRPC addresses look like localhost:9090/package.Service/Method, or grpcs://…"
    end
  elseif request.method == "WEBSOCKET" then
    if scheme and scheme ~= "ws" and scheme ~= "wss" then
      return nil, "WebSocket addresses start with ws:// or wss://"
    end
    request.url = (scheme and "" or "ws://") .. request.url
    if request.tls or request.options.timeout then
      vim.notify("WebSockets ignore certificate settings and # @timeout", vim.log.levels.WARN)
    end
  else
    if scheme and scheme ~= "http" and scheme ~= "https" then
      return nil, "Not supported: " .. request.url
    end
    request.url = (scheme and "" or "http://") .. request.url
  end
  return body
end

--- The request with everything filled in, and its body: bytes, or a list of
--- messages for a WebSocket. nil when cancelled, plus a message when something
--- is wrong. Variables that are lists give their element `index`, from 0;
--- `iterations` of the request says how many there are. Runs in a coroutine.
function M.expand(ctx, request, variables, index)
  while true do
    local loop = { index = index or 0, sizes = {}, values = {} }
    local missing = {}
    local env, env_values = session.env(ctx.env_dir), {}
    local known = vim.tbl_extend("force", session.asked, session.globals, variables or {}, oauth.tokens(ctx.env_dir, env))
    local get = file.variables(ctx.lines, ctx.env_dir, env, known, env_values, loop)
    local expanded = vim.deepcopy(request)
    for name, value in vim.spairs(session.headers) do
      if not vim.iter(expanded.headers):any(function(pair)
        return pair[1]:lower() == name:lower()
      end) then
        table.insert(expanded.headers, { name, value })
      end
    end
    expanded.env_values = env_values
    expanded.url = file.expand(request.url, get, missing)
    for _, pair in ipairs(expanded.headers) do
      pair[2] = file.expand(pair[2], get, missing)
      -- as in IntelliJ: "Basic user password" is encoded here
      local user, password = pair[2]:match("^[Bb]asic%s+(%S+)%s+(.+)$")
      if pair[1]:lower() == "authorization" and user and #missing == 0 then
        pair[2] = "Basic " .. vim.base64.encode(user .. ":" .. password)
      end
      user, password = pair[2]:match("^[Dd]igest%s+([^%s=]+)%s+(.+)$")
      if pair[1]:lower() == "authorization" and user and not password:find('="', 1, true) then
        expanded.digest = { user = user, password = password }
      end
      if pair[1]:lower() == "content-type" and pair[2]:lower():find("^multipart/") then
        expanded.multipart = true
      end
    end
    local body, problem
    if request.method == "WEBSOCKET" then
      body, problem = messages_of(request.body, ctx.dir, get, missing)
    else
      body, problem = body_of(request.body, expanded.multipart, ctx.dir, get, missing)
    end
    expanded.tls = file.tls(ctx.env_dir, env)
    if expanded.tls and expanded.tls.hasCertificatePassphrase then
      expanded.passphrase = file.expand("{{certificate-passphrase}}", get, missing)
    end
    if expanded.save then
      expanded.save.path = file.expand(expanded.save.path, get, missing)
    end
    if expanded.digest then
      expanded.headers = vim.tbl_filter(function(pair)
        return pair[1]:lower() ~= "authorization"
      end, expanded.headers)
    end
    local sizes = vim.fn.sort(loop.sizes, "n")
    if sizes[1] == 0 then
      return nil, "A list in this request is empty, so there is nothing to send"
    elseif sizes[1] and sizes[1] ~= sizes[#sizes] and loop.index == 0 then
      vim.notify(("The lists in this request differ in length: the first %d elements are sent"):format(sizes[1]), vim.log.levels.WARN)
    end
    expanded.iterations, expanded.iteration, expanded.template_values = sizes[1] or 1, loop.index, loop.values
    if not body then
      return nil, problem
    elseif #missing == 0 then
      body, problem = finish(expanded, body)
      if not body then
        return nil, problem
      end
      return expanded, body
    end
    local ok, trouble = ask(ctx, missing)
    if not ok then
      return nil, trouble
    end
  end
end

return M
