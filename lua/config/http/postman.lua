-- Requests from a Postman collection (format 2), and Postman environments.

local M = {}

local DYNAMIC = {
  ["$guid"] = "$uuid", ["$randomUUID"] = "$uuid", ["$timestamp"] = "$timestamp", ["$isoTimestamp"] = "$isoTimestamp", ["$randomInt"] = "$randomInt",
  ["$randomEmail"] = "$random.email", ["$randomFirstName"] = "$random.name.firstName", ["$randomLastName"] = "$random.name.lastName",
  ["$randomFullName"] = "$random.name.fullName", ["$randomUserName"] = "$random.name.username", ["$randomCity"] = "$random.address.city",
  ["$randomCountry"] = "$random.address.country", ["$randomStreetAddress"] = "$random.address.streetAddress", ["$randomBoolean"] = "$random.bool.bool",
  ["$randomPhoneNumber"] = "$random.phoneNumber.phoneNumber", ["$randomCompanyName"] = "$random.company.name", ["$randomIP"] = "$random.internet.ipV4Address",
  ["$randomPassword"] = "$random.internet.password", ["$randomPrice"] = "$random.commerce.price", ["$randomProductName"] = "$random.commerce.productName",
  ["$randomColor"] = "$random.color.name", ["$randomWord"] = "$random.lorem.word", ["$randomLoremSentence"] = "$random.lorem.sentence",
}

local function name_of(name)
  return (name:gsub("[^%w_-]", "-"))
end

-- Variables with the names that .http files allow.
local function text(value)
  value = value == nil and "" or type(value) == "number" and ("%.14g"):format(value) or tostring(value)
  return (value:gsub("{{%s*(.-)%s*}}", function(name)
    return "{{" .. (DYNAMIC[name] or name:find("^%$") and name or name_of(name)) .. "}}"
  end))
end

local function enabled(list)
  return vim.tbl_filter(function(one)
    return type(one) == "table" and one.disabled ~= true
  end, type(list) == "table" and list or {})
end

-- Encodes for a form, but not the variables in it.
local function encode(value)
  local out, at = {}, 1
  local function plain(part)
    table.insert(out, (part:gsub("[^%w%-._~]", function(c)
      return ("%%%02X"):format(c:byte())
    end)))
  end
  for from, whole, to in value:gmatch("()({{[^}]*}})()") do
    plain(value:sub(at, from - 1))
    table.insert(out, whole)
    at = to
  end
  plain(value:sub(at))
  return table.concat(out)
end

local function url_of(url)
  if type(url) ~= "table" then
    return text(url)
  end
  local raw = url.raw
  if not raw then
    local host = type(url.host) == "table" and table.concat(url.host, ".") or url.host or ""
    local path = type(url.path) == "table" and table.concat(url.path, "/") or url.path or ""
    raw = (url.protocol and url.protocol .. "://" or "") .. host .. (url.port and ":" .. url.port or "") .. (path ~= "" and "/" .. path or "")
    local query = vim.tbl_map(function(one)
      return tostring(one.key) .. "=" .. tostring(one.value or "")
    end, enabled(url.query))
    raw = raw .. (#query > 0 and "?" .. table.concat(query, "&") or "")
  end
  -- :id in the path stands for a value of its own
  local head, tail = raw:match("^([^?#]*)(.*)$")
  for _, variable in ipairs(enabled(url.variable)) do
    if variable.key and variable.value and variable.value ~= "" then
      head = head:gsub("/:" .. vim.pesc(variable.key) .. "%f[/%z]", "/" .. (tostring(variable.value):gsub("%%", "%%%%")))
    end
  end
  head = head:gsub("/:([%w_-]+)", "/{{%1}}")
  return text(head .. tail)
end

-- The header lines for an `auth` object, and what goes into the query.
local function login(auth)
  if type(auth) ~= "table" or auth.type == "noauth" then
    return {}
  end
  local values = {}
  local settings = auth[auth.type]
  if vim.islist(settings or {}) then
    for _, one in ipairs(settings or {}) do
      values[one.key] = one.value
    end
  else
    values = settings
  end
  if auth.type == "basic" or auth.type == "digest" then
    local kind = auth.type == "basic" and "Basic" or "Digest"
    return { ("Authorization: %s %s %s"):format(kind, text(values.username or "{{username}}"), text(values.password or "{{password}}")) }
  elseif auth.type == "bearer" then
    return { "Authorization: Bearer " .. text(values.token or "{{token}}") }
  elseif auth.type == "apikey" then
    if values["in"] == "query" then
      return {}, encode(text(values.key)) .. "=" .. text(values.value)
    end
    return { text(values.key) .. ": " .. text(values.value) }
  elseif auth.type == "oauth2" then
    return { "Authorization: Bearer {{token}}" }
  end
  return { ("# Postman signed this request (%s), which is not supported here"):format(auth.type) }
end

local function multipart(parts)
  local lines = { "" }
  for _, part in ipairs(parts) do
    table.insert(lines, "--boundary")
    if part.type == "file" then
      local path = type(part.src) == "table" and part.src[1] or type(part.src) == "string" and part.src or "./file.txt"
      vim.list_extend(lines, { ('Content-Disposition: form-data; name="%s"; filename="%s"'):format(text(part.key), vim.fs.basename(path)) })
      table.insert(lines, "Content-Type: " .. (part.contentType or "application/octet-stream"))
      vim.list_extend(lines, { "", "< " .. path })
    else
      table.insert(lines, ('Content-Disposition: form-data; name="%s"'):format(text(part.key)))
      if part.contentType then
        table.insert(lines, "Content-Type: " .. part.contentType)
      end
      table.insert(lines, "")
      vim.list_extend(lines, vim.split(text(part.value), "\r?\n"))
    end
  end
  table.insert(lines, "--boundary--")
  return lines
end

local LANGUAGES = { json = "application/json", xml = "application/xml", html = "text/html", text = "text/plain", javascript = "application/javascript" }

-- The method (GraphQL has its own), type and lines of a body.
local function body_of(body)
  if type(body) ~= "table" or body.disabled then
    return nil, nil, {}
  elseif body.mode == "raw" and body.raw and body.raw ~= "" then
    local options = type(body.options) == "table" and body.options.raw or {}
    local kind = LANGUAGES[options.language] or body.raw:find("^%s*[%[{]") and "application/json" or nil
    return nil, kind, vim.list_extend({ "" }, vim.split(text(body.raw), "\r?\n"))
  elseif body.mode == "urlencoded" then
    local pairs_ = vim.tbl_map(function(one)
      return encode(text(one.key)) .. "=" .. encode(text(one.value))
    end, enabled(body.urlencoded))
    return nil, "application/x-www-form-urlencoded", { "", table.concat(pairs_, "&") }
  elseif body.mode == "formdata" then
    return nil, "multipart/form-data; boundary=boundary", multipart(enabled(body.formdata))
  elseif body.mode == "file" and type(body.file) == "table" and body.file.src then
    return nil, nil, { "", "< " .. body.file.src }
  elseif body.mode == "graphql" and type(body.graphql) == "table" then
    local lines = vim.list_extend({ "" }, vim.split(vim.trim(text(body.graphql.query)), "\r?\n"))
    local variables = vim.trim(text(body.graphql.variables))
    if variables ~= "" and not variables:find("^{%s*}$") then
      vim.list_extend(vim.list_extend(lines, { "" }), vim.split(variables, "\r?\n"))
    end
    return "GRAPHQL", nil, lines
  end
  return nil, nil, {}
end

function M.is_collection(doc)
  return type(doc) == "table" and type(doc.item) == "table" and type(doc.info) == "table"
end

function M.is_environment(doc)
  return type(doc) == "table" and type(doc.values) == "table" and type(doc.name) == "string"
end

--- { name, lines, count, scripts = left out } for a collection.
function M.convert(doc)
  local lines, count, scripts = {}, 0, 0
  for _, variable in ipairs(enabled(doc.variable)) do
    local value = text(variable.value)
    if variable.key and not value:find("\n") then
      table.insert(lines, "@" .. name_of(variable.key) .. " = " .. value)
    end
  end
  local function scripted(item)
    for _, event in ipairs(type(item.event) == "table" and item.event or {}) do
      local code = type(event.script) == "table" and event.script.exec
      code = type(code) == "table" and table.concat(code, "\n") or code
      if type(code) == "string" and vim.trim(code) ~= "" then
        return true
      end
    end
    return false
  end
  local function walk(items, auth, folder)
    for _, item in ipairs(items) do
      if type(item.item) == "table" then
        scripts = scripts + (scripted(item) and 1 or 0)
        walk(item.item, item.auth or auth, folder .. tostring(item.name) .. " / ")
      elseif item.request then
        local request = type(item.request) == "table" and item.request or { url = item.request }
        count = count + 1
        vim.list_extend(lines, { "", "### " .. vim.trim(((folder .. tostring(item.name or "")):gsub("%s+", " "))) })
        if scripted(item) then
          scripts = scripts + 1
          table.insert(lines, "# its Postman script is not converted")
        end
        local headers, query = login(request.auth or auth)
        local method, kind, body = body_of(request.body)
        local url = url_of(request.url)
        if query then
          url = url .. (url:find("?", 1, true) and "&" or "?") .. query
        end
        local has_type, own = false, {}
        for _, header in ipairs(enabled(request.header)) do
          local name = text(header.key)
          if name:lower() == "content-type" then
            -- the boundary has to be the one below
            has_type = not (kind or ""):find("^multipart")
          end
          if name:lower() ~= "content-type" or has_type then
            table.insert(own, name .. ": " .. text(header.value))
          end
        end
        for i = #headers, 1, -1 do
          if headers[i]:find("^#") then
            table.insert(lines, table.remove(headers, i))
          end
        end
        table.insert(lines, (method or request.method or "GET") .. " " .. url:gsub("%s", "%%20"))
        vim.list_extend(vim.list_extend(lines, headers), own)
        if kind and not has_type then
          table.insert(lines, "Content-Type: " .. kind)
        end
        vim.list_extend(lines, body)
      end
    end
  end
  scripts = scripts + (scripted(doc) and 1 or 0)
  walk(doc.item, doc.auth, "")
  return { name = tostring(doc.info.name or "postman"), lines = lines, count = count, scripts = scripts }
end

--- { name, public = { { name, value } }, private = the same } of an environment.
function M.environment(doc)
  local found = { name = doc.name, public = {}, private = {} }
  for _, one in ipairs(doc.values) do
    if type(one) == "table" and one.key and one.enabled ~= false then
      local secret = one.type == "secret" or require("config.http.session").is_secret(one.key)
      table.insert(secret and found.private or found.public, { name_of(one.key), text(one.value) })
    end
  end
  return found
end

return M
