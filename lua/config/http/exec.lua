-- Runs one request with curl. The response arrives in pieces, so that streams
-- can be watched; redirects are followed here, not by curl: only this way
-- each address gets the checks and headers meant for it.

local M = {}

local watchdog = require("config.http.async").watchdog

local MAX_REDIRECTS = 10
local VERSIONS = {
  ["1.0"] = "--http1.0",
  ["1.1"] = "--http1.1",
  ["2"] = "--http2",
  ["2.0"] = "--http2",
  ["2+"] = "--http2-prior-knowledge",
  ["3"] = "--http3",
}
local cookies -- the file curl keeps them in; Neovim deletes it when it ends

--- "host:port" of an address, with or without a scheme.
local function authority(url)
  return url:match("^%a[%w+.-]*://([^/?#]*)") or url:match("^([^/?#]*)")
end

M.authority = authority

function M.is_local(url)
  local host = authority(url):gsub("^.*@", ""):gsub(":%d+$", ""):lower()
  return host == "localhost"
    or host:find("%.localhost$") ~= nil
    or host:find("^127%.%d+%.%d+%.%d+$") ~= nil
    or host == "[::1]"
end

local function cookie_file()
  cookies = cookies or vim.fn.tempname()
  if not vim.uv.fs_stat(cookies) then
    vim.uv.fs_close(assert(vim.uv.fs_open(cookies, "w", 384))) -- only for the user
  end
  return cookies
end

function M.forget_cookies()
  if cookies then
    os.remove(cookies)
  end
end

--- The Cookie header for `url` from the kept cookies, or nil; curl adds them
--- itself, this is for WebSockets.
function M.cookies_for(url)
  local input = cookies and io.open(cookies, "r")
  if not input then
    return nil
  end
  local host = authority(url):gsub("^.*@", ""):gsub(":%d+$", ""):lower()
  local path = url:gsub("[?#].*$", ""):match("^%a+://[^/]*(/.*)$") or "/"
  local found = {}
  for line in input:lines() do
    -- domain, subdomains too, path, only with TLS, end, name, value
    local parts = vim.split(line:gsub("^#HttpOnly_", ""), "\t")
    if #parts == 7 and not line:find("^# ") then
      local domain = parts[1]:gsub("^%.", ""):lower()
      local ends = tonumber(parts[5]) or 0
      local under = parts[3] == "/" or path == parts[3] or vim.startswith(path, (parts[3]:gsub("/?$", "/")))
      if
        (host == domain or parts[2] == "TRUE" and vim.endswith(host, "." .. domain))
        and under
        and (parts[4] ~= "TRUE" or url:find("^wss://") or url:find("^https://"))
        and (ends == 0 or ends > os.time())
      then
        table.insert(found, parts[6] .. "=" .. parts[7])
      end
    end
  end
  input:close()
  return #found > 0 and table.concat(found, "; ") or nil
end

-- One option of a curl config file.
local function option(name, value)
  value = value:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t")
  return ('%s = "%s"'):format(name, value)
end

--- The address a Location header at `url` means.
function M.resolve(url, location)
  local scheme, host = url:match("^(%a+)://([^/?#]*)")
  if location:find("^%a[%w+.-]*://") then
    return location
  elseif location:find("^//") then
    return scheme .. ":" .. location
  elseif location:find("^/") then
    return scheme .. "://" .. host .. location
  end
  local path = url:gsub("[?#].*$", ""):match("^%a+://[^/]*(.*/)") or "/"
  return scheme .. "://" .. host .. path .. location
end

function M.header(headers, wanted)
  for _, line in ipairs(headers) do
    local name, value = line:match("^([^:]+):%s*(.-)%s*$")
    if name and name:lower() == wanted then
      return value
    end
  end
end

--- `url` with the characters encoded that servers refuse; what is encoded
--- already stays.
function M.encode(url)
  local function encoded(c)
    return ("%%%02X"):format(c:byte())
  end
  local head, query = url:match("^([^?]*)(.*)$")
  head = head:gsub("[^%w%-._~:/?#%[%]@!$&'()*+,;=%%]", encoded)
  return head .. query:gsub("[^%w%-._~:/?#@!$&'()*+,;=%%]", encoded)
end

local function config_of(request, body)
  local config = { option("url", M.encode(request.url)) }
  -- a certificate is only for the server it was set up for
  local tls = request.tls or {}
  for name, value in pairs({ cert = tls.clientCertificate, key = tls.clientCertificateKey, pass = request.passphrase }) do
    table.insert(config, option(name, value))
  end
  if tostring(tls.clientCertificate):find("%.p12$") or tostring(tls.clientCertificate):find("%.pfx$") then
    table.insert(config, option("cert-type", "P12"))
  end
  local has_type = false
  for _, pair in ipairs(request.headers) do
    has_type = has_type or pair[1]:lower() == "content-type"
    -- "Name;" is how curl sends a header without a value
    table.insert(config, option("header", pair[2] == "" and pair[1] .. ";" or pair[1] .. ": " .. pair[2]))
  end
  local temporary
  if body and body ~= "" then
    if not has_type then
      local json = body:find("^%s*[%[{]")
      table.insert(config, option("header", "Content-Type: " .. (json and "application/json" or "text/plain")))
    end
    temporary = vim.fn.tempname()
    local fd = assert(vim.uv.fs_open(temporary, "w", 384))
    vim.uv.fs_write(fd, body)
    vim.uv.fs_close(fd)
    table.insert(config, option("data-binary", "@" .. temporary))
  end
  table.insert(config, request.method == "HEAD" and "head" or option("request", request.method))
  if request.digest then
    vim.list_extend(config, { "digest", option("user", request.digest.user .. ":" .. request.digest.password) })
  end
  local proxy = vim.g.http_client_proxy
  if proxy and proxy ~= "" and not M.is_local(request.url) then
    table.insert(config, option("proxy", proxy)) -- else curl reads https_proxy and the like
  end
  if not request.options["no-cookie-jar"] then
    vim.list_extend(config, { option("cookie", cookie_file()), option("cookie-jar", cookie_file()) })
  end
  return table.concat(config, "\n"), temporary
end

-- Reads header blocks off the start of `state.pending`; true once the body
-- has begun. "100 Continue" sends a block of its own.
local function read_head(state)
  while not state.head_done do
    local head, rest = state.pending:match("^(HTTP/.-)\r?\n\r?\n(.*)$")
    if not head then
      return false
    end
    local lines = vim.split(head, "\r?\n")
    local status, reason = lines[1]:match("^%S+%s+(%d+)%s*(.*)$")
    state.pending = rest
    -- a Digest login asks first, and gets a 401 that says how
    local challenge = state.digest and status == "401" and not state.challenged
    state.challenged = state.challenged or challenge
    if status and status:sub(1, 1) ~= "1" then
      state.head_done = not challenge
      state.response.status, state.response.reason = status, reason
      state.response.headers = vim.list_slice(lines, 2)
    end
  end
  return true
end

--- Sends `request` with `body`. `on_part(response)` comes while the body is
--- still arriving, `on_done(response)` once: { status, reason, headers, body,
--- ms, redirects, error, code }. Returns a function that cancels.
function M.run(request, body, on_part, on_done)
  local running, cancelled
  local started = vim.uv.hrtime()
  local redirects = {}

  local function attempt(current, current_body)
    local state = { pending = "", parts = {}, digest = current.digest ~= nil, response = { headers = {}, body = "", redirects = redirects } }
    local config, temporary = config_of(current, current_body)
    local cmd = { "curl", "--disable", "-sS", "-i", "-N", "-g", "--proto", "=http,https", "--suppress-connect-headers" }
    vim.list_extend(cmd, { "--connect-timeout", current.options["connection-timeout"] or "15" })
    table.insert(cmd, VERSIONS[current.version or ""])
    if M.is_local(current.url) then
      -- development certificates are self-signed, and proxies do not know us
      vim.list_extend(cmd, { "-k", "--noproxy", "*" })
    elseif current.tls and current.tls.verifyHostCertificate == false then
      table.insert(cmd, "-k")
    end
    vim.list_extend(cmd, { "-K", "-" })
    local scheduled = false
    local ok, process = pcall(vim.system, cmd, {
      stdin = config,
      stdout = function(_, data)
        if not data then
          return
        end
        if state.watchdog then
          state.watchdog.touch()
        end
        if state.head_done then
          table.insert(state.parts, data)
        else
          state.pending = state.pending .. data
          if read_head(state) then
            table.insert(state.parts, state.pending)
          end
        end
        if state.head_done and not scheduled and not state.response.status:find("^3") then
          scheduled = true
          vim.defer_fn(function()
            scheduled = false
            if not state.over and not cancelled then
              state.response.body = table.concat(state.parts)
              state.response.ms = (vim.uv.hrtime() - started) / 1e6
              on_part(state.response)
            end
          end, 120)
        end
      end,
    }, vim.schedule_wrap(function(result)
      state.over = true
      state.watchdog.stop()
      if not state.head_done and state.response.status then
        table.insert(state.parts, state.pending) -- the 401 was the answer
      end
      if temporary then
        os.remove(temporary)
      end
      local response = state.response
      response.body = table.concat(state.parts)
      response.ms = (vim.uv.hrtime() - started) / 1e6
      if cancelled then
        response.error, response.cancelled = "Cancelled", true
        return on_done(response)
      elseif state.quiet then
        response.error = ("Nothing arrived for %s s (# @timeout)"):format(current.options.timeout)
        return on_done(response)
      elseif result.code ~= 0 then
        response.error, response.code = vim.trim(result.stderr or ""), result.code
        return on_done(response)
      end
      local location = M.header(response.headers, "location")
      local follow = location and response.status:find("^30[12378]$") and not current.options["no-redirect"]
      if not follow then
        return on_done(response)
      end
      local target = M.resolve(current.url, location)
      if #redirects >= MAX_REDIRECTS or not target:find("^https?://") then
        response.error = #redirects >= MAX_REDIRECTS and "Too many redirects" or "Not followed: " .. target
        return on_done(response)
      end
      table.insert(redirects, response.status .. " → " .. target)
      local next_request = vim.deepcopy(current)
      next_request.url = target
      local keeps_method = response.status == "307" or response.status == "308"
      if not keeps_method and current.method ~= "HEAD" then
        next_request.method, current_body = "GET", nil
      end
      if keeps_method and current_body and M.is_local(current.url) and not M.is_local(target) then
        response.error = "Not followed: the body would go to " .. target
        return on_done(response)
      end
      if authority(target) ~= authority(current.url) then
        next_request.tls, next_request.passphrase, next_request.digest = nil, nil, nil
      end
      next_request.headers = vim.tbl_filter(function(pair)
        local name = pair[1]:lower()
        if authority(target) ~= authority(current.url) and (name == "authorization" or name == "cookie") then
          return false -- not meant for that server
        end
        return current_body ~= nil or not name:find("^content%-")
      end, next_request.headers)
      attempt(next_request, current_body)
    end))
    if not ok then
      return on_done({ headers = {}, body = "", redirects = redirects, error = "curl is not installed" })
    end
    running = process
    -- as in IntelliJ this limits the silence, not the whole of a stream
    state.watchdog = watchdog(current.options.timeout, function()
      state.quiet = true
      process:kill("sigterm")
    end)
  end

  attempt(request, body)
  return function()
    cancelled = true
    if running then
      running:kill("sigterm")
    end
  end
end

return M
