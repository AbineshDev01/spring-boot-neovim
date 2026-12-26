-- curl command lines from and to requests.

local M = {}

-- Splits a shell command into words.
local function words(text)
  local found, word, i = {}, nil, 1
  while i <= #text do
    local c = text:sub(i, i)
    if c == "\\" then
      local after = text:sub(i + 1, i + 1)
      if after == "\r" then
        i = i + 1
        after = text:sub(i + 1, i + 1)
      end
      if after ~= "\n" then
        word = (word or "") .. after
      end
      i = i + 2
    elseif c == "$" and text:sub(i + 1, i + 1) == "'" then
      -- $'…' as browsers write it
      word, i = word or "", i + 2
      while i <= #text and text:sub(i, i) ~= "'" do
        if text:sub(i, i) == "\\" then
          local escape = text:sub(i + 1, i + 1)
          local hex = escape == "u" and text:match("^%x%x%x%x", i + 2) or escape == "x" and text:match("^%x%x?", i + 2)
          if hex then
            word, i = word .. vim.fn.nr2char(tonumber(hex, 16), true), i + 2 + #hex
          else
            word, i = word .. (({ n = "\n", r = "\r", t = "\t" })[escape] or escape), i + 2
          end
        else
          word, i = word .. text:sub(i, i), i + 1
        end
      end
      i = i + 1
    elseif c == "'" then
      local close = text:find("'", i + 1, true) or #text + 1
      word, i = (word or "") .. text:sub(i + 1, close - 1), close + 1
    elseif c == '"' then
      word, i = word or "", i + 1
      while i <= #text and text:sub(i, i) ~= '"' do
        if text:sub(i, i) == "\\" and text:sub(i + 1, i + 1):find('[$`"\\\n]') then
          i = i + 1
          word = word .. (text:sub(i, i) ~= "\n" and text:sub(i, i) or "")
        else
          word = word .. text:sub(i, i)
        end
        i = i + 1
      end
      i = i + 1
    elseif c:find("%s") then
      if word then
        table.insert(found, word)
      end
      word, i = nil, i + 1
    else
      word, i = (word or "") .. c, i + 1
    end
  end
  if word then
    table.insert(found, word)
  end
  return found
end

local LONG = {
  X = "request", H = "header", d = "data", u = "user", b = "cookie", F = "form", A = "user-agent", e = "referer",
  I = "head", G = "get", o = "output", m = "max-time", x = "proxy", c = "cookie-jar", w = "write-out", T = "upload-file",
  L = "location",
}
local WITH_VALUE = {}
for name in
  ("request header data data-raw data-binary data-ascii data-urlencode json user cookie form form-string user-agent referer url output max-time connect-timeout proxy cookie-jar write-out upload-file retry cacert cert key resolve"):gmatch("%S+")
do
  WITH_VALUE[name] = true
end

--- The lines of the request `command` sends; nil and why when it is not curl.
function M.parse(command)
  local list = words(vim.trim(command):gsub("^%$%s+", ""))
  if not (list[1] or ""):find("curl$") and not (list[1] or ""):find("curl%.exe$") then
    return nil, "This is not a curl command"
  end
  local method, url, headers, data, form, as_query, ignored = nil, nil, {}, {}, {}, false, {}
  local function has(name)
    return vim.iter(headers):any(function(header)
      return vim.startswith(header:lower(), name .. ":")
    end)
  end
  local json, digest, user = false, false, nil
  local function apply(name, value)
    if name == "request" then
      method = value
    elseif name == "header" then
      table.insert(headers, (value:gsub("^([^:;]+);$", "%1:")))
    elseif name == "url" then
      url = value
    elseif name == "data" or name == "data-raw" or name == "data-binary" or name == "data-ascii" or name == "data-urlencode" or name == "json" then
      json = json or name == "json"
      if name == "data-urlencode" then
        local key, text = value:match("^([^=]*)=(.*)$")
        value = (key and key ~= "" and key .. "=" or "") .. vim.uri_encode(text or value, "rfc3986"):gsub("[&=+/]", function(c)
          return ("%%%02X"):format(c:byte())
        end)
      elseif name ~= "data-raw" and value:find("^@") then
        value = "< " .. value:sub(2)
      end
      table.insert(data, value)
    elseif name == "form" or name == "form-string" then
      table.insert(form, value)
    elseif name == "user" then
      user = value:gsub(":", " ", 1)
    elseif name == "cookie" then
      table.insert(headers, "Cookie: " .. value)
    elseif name == "user-agent" then
      table.insert(headers, "User-Agent: " .. value)
    elseif name == "referer" then
      table.insert(headers, "Referer: " .. value)
    elseif name == "head" then
      method = "HEAD"
    elseif name == "digest" then
      digest = true
    elseif name == "get" then
      as_query = true
    elseif name == "upload-file" then
      method = method or "PUT"
      table.insert(data, "< " .. value)
    elseif WITH_VALUE[name] and name ~= "output" and name ~= "write-out" then
      table.insert(ignored, "--" .. name)
    end
  end
  local i = 2
  while i <= #list do
    local item = list[i]
    local name = item:match("^%-%-(.+)$")
    if name then
      local value = WITH_VALUE[name] and list[i + 1]
      i = value and i + 1 or i
      apply(name, value or "")
    elseif item:find("^%-.") then
      -- -sXPOST: switches, then one with a value
      for at = 2, #item do
        name = LONG[item:sub(at, at)]
        if WITH_VALUE[name or ""] then
          local value = item:sub(at + 1)
          if value == "" then
            i = i + 1
            value = list[i] or ""
          end
          apply(name, value)
          break
        elseif name then
          apply(name, "")
        end
      end
    else
      url = url or item
    end
    i = i + 1
  end
  if user then
    table.insert(headers, "Authorization: " .. (digest and "Digest " or "Basic ") .. user)
  end
  if not url then
    return nil, "This curl command has no address"
  end
  local body = table.concat(data, "&")
  if as_query and body ~= "" then
    url, body = url .. (url:find("?", 1, true) and "&" or "?") .. body, ""
  end
  if not url:find("^%a+://") then
    url = "http://" .. url
  end
  local lines = { "### " .. (url:gsub("^%a+://[^/]*", ""):gsub("%?.*$", "")) }
  method = method or ((body ~= "" or #form > 0) and "POST" or "GET")
  table.insert(lines, method .. " " .. url)
  if json and not has("content-type") then
    table.insert(headers, "Content-Type: application/json")
  elseif body ~= "" and not has("content-type") then
    table.insert(headers, "Content-Type: application/x-www-form-urlencoded")
  elseif #form > 0 then
    headers = vim.tbl_filter(function(header)
      return not vim.startswith(header:lower(), "content-type:")
    end, headers)
    table.insert(headers, "Content-Type: multipart/form-data; boundary=boundary")
  end
  vim.list_extend(lines, headers)
  if #form > 0 then
    table.insert(lines, "")
    for _, part in ipairs(form) do
      local key, value = part:match("^([^=]+)=(.*)$")
      local path = value and value:match("^@([^;]+)")
      table.insert(lines, "--boundary")
      if path then
        table.insert(lines, ('Content-Disposition: form-data; name="%s"; filename="%s"'):format(key, vim.fs.basename(path)))
        vim.list_extend(lines, { "", "< " .. path })
      else
        vim.list_extend(lines, { ('Content-Disposition: form-data; name="%s"'):format(key or part), "" })
        vim.list_extend(lines, vim.split(value or "", "\n"))
      end
    end
    table.insert(lines, "--boundary--")
  elseif body ~= "" then
    table.insert(lines, "")
    vim.list_extend(lines, vim.split(body:gsub("\r\n", "\n"), "\n"))
  end
  return lines, ignored
end

local function quote(text)
  return "'" .. text:gsub("'", "'\\''") .. "'"
end

--- A command line that sends the (expanded) request.
function M.command(request, body)
  local parts = { "curl" .. (request.method ~= "GET" and " -X " .. request.method or "") .. " " .. quote(request.url) }
  local has_type = false
  for _, pair in ipairs(request.headers) do
    has_type = has_type or pair[1]:lower() == "content-type"
    table.insert(parts, "-H " .. quote(pair[1] .. (pair[2] == "" and ";" or ": " .. pair[2])))
  end
  if request.digest then
    table.insert(parts, "--digest -u " .. quote(request.digest.user .. ":" .. request.digest.password))
  end
  if body and body ~= "" then
    if not has_type then
      table.insert(parts, "-H " .. quote("Content-Type: " .. (body:find("^%s*[%[{]") and "application/json" or "text/plain")))
    end
    table.insert(parts, "--data-raw " .. quote(body))
  end
  if not request.options["no-redirect"] then
    parts[1] = parts[1]:gsub("^curl", "curl -L", 1)
  end
  return table.concat(parts, " \\\n  ")
end

return M
