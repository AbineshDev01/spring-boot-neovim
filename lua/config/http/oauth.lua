-- OAuth 2 tokens for `{{$auth.token("id")}}`, with the settings IntelliJ reads
-- from Security.Auth in http-client.env.json. Tokens stay in memory.

local await = require("config.http.async").await
local exec = require("config.http.exec")

local M = {}

local entries = {} -- [dir \0 env \0 id] = { raw, access, id_token, refresh, expires }
local pending -- ends the login that waits for the browser

local LOGIN_MINUTES = 5

local function key_of(dir, env, id)
  return table.concat({ dir, env or "", id }, "\0")
end

local function encode(text)
  return (tostring(text):gsub("[^%w%-._~]", function(c)
    return ("%%%02X"):format(c:byte())
  end))
end

local function decode(text)
  return (text:gsub("+", " "):gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

local function form(pairs_)
  return table.concat(
    vim.tbl_map(function(pair)
      return encode(pair[1]) .. "=" .. encode(pair[2])
    end, pairs_),
    "&"
  )
end

local function parse_query(query)
  local found = {}
  for name, value in query:gmatch("([^&=]+)=([^&]*)") do
    found[decode(name)] = decode(value)
  end
  return found
end

local function base64url(bytes)
  return (vim.base64.encode(bytes):gsub("+", "-"):gsub("/", "_"):gsub("=", ""))
end

local function random()
  return base64url(vim.uv.random(32))
end

local function sha256(text)
  return (vim.fn.sha256(text):gsub("%x%x", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

-- Custom parameters or headers meant for `where`: { { name, value } }.
local function custom(settings, where)
  local found = {}
  for name, value in vim.spairs(type(settings) == "table" and settings or {}) do
    local use = "Everywhere"
    if type(value) == "table" and value.Value ~= nil then
      value, use = value.Value, value.Use or use
    end
    if use == "Everywhere" or use == where then
      for _, one in ipairs(type(value) == "table" and value or { value }) do
        table.insert(found, { name, tostring(one) })
      end
    end
  end
  return found
end

-- Opens a page of the login server; `url` may come from a server.
local function browse(url)
  if not url:find("^https?://") then
    return "This is not a web address: " .. url
  end
  local ok, _, problem = pcall(vim.ui.open, url)
  if not ok or problem then
    vim.fn.setreg("+", url)
    vim.notify("No browser could be opened; the address is in the clipboard", vim.log.levels.WARN)
  end
end

-- Posts a form. Returns the decoded answer, or nil, what is wrong and the
-- error code of the server.
local function post(config, url, parameters, where)
  if type(url) ~= "string" or not url:find("^https?://") then
    return nil, 'the settings have no valid "' .. (where == "In Auth Request" and "Device Auth URL" or "Token URL") .. '"'
  end
  local headers = { { "Content-Type", "application/x-www-form-urlencoded" }, { "Accept", "application/json" } }
  local id, secret = config["Client ID"], config["Client Secret"]
  local how = config["Client Credentials"] or "basic"
  if how == "basic" and secret and secret ~= "" then
    table.insert(headers, { "Authorization", "Basic " .. vim.base64.encode(encode(id or "") .. ":" .. encode(secret)) })
  elseif how ~= "none" and id then
    table.insert(parameters, { "client_id", id })
    if how == "in body" and secret then
      table.insert(parameters, { "client_secret", secret })
    end
  end
  vim.list_extend(parameters, custom(config["Custom Request Parameters"], where))
  vim.list_extend(headers, custom(config["Custom Request Headers"], where))
  local request = {
    method = "POST",
    url = url,
    headers = headers,
    options = { ["no-cookie-jar"] = true, ["no-redirect"] = true, timeout = "30" },
  }
  local response = await(function(done)
    exec.run(request, form(parameters), function() end, done)
  end)
  if response.error then
    return nil, response.code == 7 and "nothing answers at " .. url or response.error
  end
  local ok, answer = pcall(vim.json.decode, response.body, { luanil = { object = true, array = true } })
  answer = ok and type(answer) == "table" and answer or {}
  if tonumber(response.status) >= 300 or answer.error then
    local text = table.concat({ tostring(answer.error or "HTTP " .. response.status), answer.error_description }, ": ")
    return nil, text, answer.error
  end
  return answer
end

-- -- Authorization Code ----------------------------------------------------

local PAGE = "<!doctype html><meta charset=utf-8><title>Neovim</title><p style='font:18px sans-serif;margin:3em'>%s</p>"

-- Waits on the redirect address for the browser. Calls `done(query)` or
-- `done(nil, problem)`. Returns nil when it cannot listen there.
local function listen(redirect, state, done)
  local host, port, path = redirect:match("^http://([%w.%[%]:-]-):(%d+)([^?#]*)")
  if not host or not exec.is_local(redirect) then
    return nil
  end
  local server, timer = vim.uv.new_tcp(), vim.uv.new_timer()
  if not server:bind(host == "[::1]" and "::1" or "127.0.0.1", tonumber(port)) then
    server:close()
    timer:close()
    return nil
  end
  local over = false
  local function finish(query, problem)
    if not over then
      over = true
      pending = nil
      server:close()
      timer:close()
      vim.schedule(function()
        done(query, problem)
      end)
    end
  end
  local listening = server:listen(8, function()
    local socket = vim.uv.new_tcp()
    server:accept(socket)
    local got = ""
    local function answer(status, text, after)
      local page = PAGE:format(text)
      local head = "HTTP/1.1 %s\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
      socket:write(head:format(status, #page, page), function()
        socket:close()
        if after then
          after()
        end
      end)
    end
    socket:read_start(function(err, data)
      if err or not data or #got > 65536 then
        if not socket:is_closing() then
          socket:close()
        end
        return
      end
      got = got .. data
      if not got:find("\r\n\r\n", 1, true) then
        return
      end
      socket:read_stop()
      local where, query = got:match("^GET ([^%s?]*)%??(%S*) HTTP")
      local values = parse_query(query or "")
      if where ~= (path == "" and "/" or path) or not (values.code or values.error) then
        answer("404 Not Found", "Nothing here.")
      elseif values.state ~= state then
        answer("400 Bad Request", "This answer belongs to another login.")
      else
        answer("200 OK", values.code and "Logged in. You can go back to Neovim." or "The login failed. Neovim says why.", function()
          finish(values)
        end)
      end
    end)
  end)
  if not listening then
    over = true
    server:close()
    timer:close()
    return nil
  end
  timer:start(LOGIN_MINUTES * 60000, 0, function()
    finish(nil, ("no login within %d minutes"):format(LOGIN_MINUTES))
  end)
  pending = function()
    finish(nil, "cancelled, because another login started")
  end
  return true
end

local function authorization_code(config)
  local url, redirect = config["Auth URL"], config["Redirect URL"] or "http://localhost:12345/"
  if type(url) ~= "string" then
    return nil, 'the settings have no "Auth URL"'
  end
  local state, verifier, method = random(), nil, nil
  local parameters = {
    { "response_type", "code" },
    { "client_id", config["Client ID"] or "" },
    { "redirect_uri", redirect },
    { "state", state },
  }
  if config.Scope then
    table.insert(parameters, { "scope", config.Scope })
  end
  local pkce = config.PKCE
  if pkce then
    pkce = type(pkce) == "table" and pkce or {}
    verifier = pkce["Code Verifier"] or random()
    method = (pkce["Code Challenge Method"] or ""):lower() == "plain" and "plain" or "S256"
    table.insert(parameters, { "code_challenge", method == "plain" and verifier or base64url(sha256(verifier)) })
    table.insert(parameters, { "code_challenge_method", method })
  end
  vim.list_extend(parameters, custom(config["Custom Request Parameters"], "In Auth Request"))
  url = url .. (url:find("?", 1, true) and "&" or "?") .. form(parameters)
  if pending then
    pending()
  end
  local query, problem = await(function(done)
    local listening = listen(redirect, state, done)
    local trouble = browse(url)
    if trouble then
      if pending then
        pending()
      end
      vim.notify(trouble, vim.log.levels.ERROR)
      return not listening and done(nil, trouble)
    elseif listening then
      vim.notify("Log in in the browser; the request is sent after that")
      return
    end
    -- e.g. the address of a deployed application
    vim.ui.input({ prompt = "Log in in the browser, then paste the address it ends at: " }, function(address)
      local values = parse_query((address or ""):match("%?([^#]*)") or "")
      if not address or address == "" then
        done(nil, "cancelled")
      elseif values.state ~= state then
        done(nil, "this address does not belong to this login")
      else
        done(values)
      end
    end)
  end)
  if not query then
    return nil, problem
  elseif not query.code then
    return nil, table.concat({ query.error or "no code in the answer", query.error_description }, ": ")
  end
  local exchange = { { "grant_type", "authorization_code" }, { "code", query.code }, { "redirect_uri", redirect } }
  if verifier then
    table.insert(exchange, { "code_verifier", verifier })
  end
  return post(config, config["Token URL"], exchange, "In Token Request")
end

-- -- The other grants ------------------------------------------------------

local function with_scope(config, parameters)
  if config.Scope then
    table.insert(parameters, { "scope", config.Scope })
  end
  return parameters
end

local function device_authorization(config)
  local first = with_scope(config, {})
  if (config["Client Credentials"] or "basic") == "basic" and config["Client Secret"] then
    table.insert(first, { "client_id", config["Client ID"] or "" })
  end
  local device, problem = post(config, config["Device Auth URL"], first, "In Auth Request")
  if not device then
    return nil, problem
  end
  local complete = config["Open Complete URI"] and device.verification_uri_complete
  problem = browse(complete or device.verification_uri or "")
  if problem then
    return nil, problem
  end
  vim.notify(("Enter the code %s in the browser; the request is sent after that"):format(device.user_code))
  local interval, over = tonumber(device.interval) or 5, false
  pending = function()
    over = true
  end
  local mine = pending
  local ends = vim.uv.now() + (tonumber(device.expires_in) or 600) * 1000
  while vim.uv.now() < ends do
    await(function(done)
      vim.defer_fn(done, interval * 1000)
    end)
    if over then
      return nil, "cancelled, because another login started"
    end
    local answer, trouble, code = post(config, config["Token URL"], {
      { "grant_type", "urn:ietf:params:oauth:grant-type:device_code" },
      { "device_code", device.device_code or "" },
    }, "In Token Request")
    if answer or (code ~= "authorization_pending" and code ~= "slow_down") then
      pending = pending ~= mine and pending or nil
      return answer, trouble
    end
    interval = interval + (code == "slow_down" and 5 or 0)
  end
  return nil, "the code expired"
end

local GRANTS = {
  ["Authorization Code"] = authorization_code,
  ["Device Authorization"] = device_authorization,
  ["Client Credentials"] = function(config)
    return post(config, config["Token URL"], with_scope(config, { { "grant_type", "client_credentials" } }), "In Token Request")
  end,
  ["Password"] = function(config)
    return post(
      config,
      config["Token URL"],
      with_scope(config, {
        { "grant_type", "password" },
        { "username", config.Username or "" },
        { "password", config.Password or "" },
      }),
      "In Token Request"
    )
  end,
}

--- Gets a token, or a new one with the refresh token. `raw` are the settings as
--- in the file, `config` the same with variables filled in. Returns what is
--- wrong, or nil. Runs in a coroutine.
function M.acquire(dir, env, id, raw, config)
  local key = key_of(dir, env, id)
  local old = entries[key]
  entries[key] = nil
  if config.Type == "Mock" then
    entries[key] = { raw = raw, access = config.Token, id_token = config["ID Token"] }
    return nil
  end
  local grant = GRANTS[config["Grant Type"] or ""]
  if not grant then
    return ('"Grant Type" must be one of %s'):format(table.concat(vim.fn.sort(vim.tbl_keys(GRANTS)), ", "))
  end
  local answer, problem
  if old and old.refresh and vim.deep_equal(old.raw, raw) then
    answer = post(config, config["Token URL"], { { "grant_type", "refresh_token" }, { "refresh_token", old.refresh } }, "In Token Request")
    if answer then
      answer.refresh_token = answer.refresh_token or old.refresh
      answer.id_token = answer.id_token or old.id_token
    end
  end
  if not answer then
    answer, problem = grant(config)
  end
  if not answer then
    return problem or "failed"
  end
  local seconds = tonumber(answer.expires_in)
  entries[key] = {
    raw = raw,
    access = config["Use ID Token"] and answer.id_token or not config["Use ID Token"] and answer.access_token or nil,
    id_token = answer.id_token,
    refresh = answer.refresh_token,
    -- a bit early, so that it does not end on the way
    expires = seconds and vim.uv.now() + math.max(seconds - math.min(10, seconds / 2), 2) * 1000 or nil,
  }
  return nil
end

--- The valid tokens of an environment by the name of their variable.
function M.tokens(dir, env)
  local found, prefix = {}, key_of(dir, env, "")
  for key, entry in pairs(entries) do
    if vim.startswith(key, prefix) and not (entry.expires and vim.uv.now() > entry.expires) then
      local id = key:sub(#prefix + 1)
      -- changed settings need a new token
      if vim.deep_equal(require("config.http.file").auth(dir, env, id), entry.raw) then
        found["$auth.token:" .. id] = entry.access
        found["$auth.idToken:" .. id] = entry.id_token
      end
    end
  end
  return found
end

--- Drops one token, so that the next request logs in anew.
function M.drop(dir, env, id)
  entries[key_of(dir, env, id)] = nil
end

function M.any()
  return next(entries) ~= nil
end

function M.forget()
  entries = {}
end

return M
