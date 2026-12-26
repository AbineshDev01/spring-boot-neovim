-- Requests for the operations of an OpenAPI 3 or Swagger 2 description.

local yaml = require("config.http.yaml")

local M = {}

local METHODS = { "get", "post", "put", "patch", "delete", "head", "options" }
local STRINGS = {
  date = "2025-01-31", ["date-time"] = "2025-01-31T12:00:00Z", time = "12:00:00Z", uuid = "3fa85f64-5717-4562-b3fc-2c963f66afa6",
  email = "user@example.com", uri = "https://example.com", url = "https://example.com", byte = "dGV4dA==", password = "{{password}}",
  ipv4 = "192.0.2.1", ipv6 = "2001:db8::1", hostname = "example.com",
}

local function given(value)
  return value ~= nil and value ~= vim.NIL
end

local function encode(text)
  return (tostring(text):gsub("[^%w%-._~{}]", function(c)
    return ("%%%02X"):format(c:byte())
  end))
end

-- Follows { $ref: "#/components/schemas/Pet" }.
local function resolve(doc, value)
  for _ = 1, 20 do
    local ref = type(value) == "table" and value ~= vim.NIL and value["$ref"]
    if type(ref) ~= "string" then
      return value
    end
    local found = ref:find("^#/") and doc or nil
    for key in ref:gsub("^#", ""):gmatch("/([^/]+)") do
      key = vim.uri_decode(key):gsub("~1", "/"):gsub("~0", "~")
      found = type(found) == "table" and found[key] or nil
    end
    if not found then
      return {}
    end
    value = found
  end
  return {}
end

--- A value that fits `schema`.
function M.example(doc, schema, depth)
  schema = resolve(doc, schema)
  if type(schema) ~= "table" or schema == vim.NIL or depth > 6 then
    return vim.NIL
  end
  for _, key in ipairs({ "example", "default", "const" }) do
    if given(schema[key]) then
      return schema[key]
    end
  end
  local first = type(schema.examples) == "table" and schema.examples[1]
  if not given(first) or first == false then
    first = type(schema.enum) == "table" and schema.enum[1] or nil
  end
  if given(first) then
    return first
  end
  if type(schema.allOf) == "table" then
    local all = yaml.map()
    for _, part in ipairs(vim.list_extend({ schema.properties and { properties = schema.properties } or nil }, schema.allOf)) do
      local value = M.example(doc, part, depth + 1)
      if type(value) == "table" and value ~= vim.NIL and (getmetatable(value) or {}).keys then
        for key, item in yaml.each(value) do
          yaml.put(all, key, item)
        end
      elseif #schema.allOf == 1 then
        return value
      end
    end
    return all
  end
  local one = schema.oneOf or schema.anyOf
  if type(one) == "table" then
    for _, option in ipairs(one) do
      if resolve(doc, option).type ~= "null" then
        return M.example(doc, option, depth + 1)
      end
    end
  end
  local kind = schema.type
  if type(kind) == "table" then
    kind = vim.iter(kind):find(function(name)
      return name ~= "null"
    end)
  end
  if kind == "object" or schema.properties then
    local value = yaml.map()
    for name, property in yaml.each(type(schema.properties) == "table" and schema.properties or {}) do
      if resolve(doc, property).readOnly ~= true then
        yaml.put(value, name, M.example(doc, property, depth + 1))
      end
    end
    return value
  elseif kind == "array" then
    return depth >= 5 and {} or { M.example(doc, schema.items, depth + 1) }
  elseif kind == "integer" or kind == "number" then
    return given(schema.minimum) and tonumber(schema.minimum) or 1
  elseif kind == "boolean" then
    return true
  elseif kind == "string" then
    return STRINGS[schema.format or ""] or "string"
  end
  return vim.NIL
end

local function text_of(value)
  if type(value) == "table" and value ~= vim.NIL then
    return (getmetatable(value) or {}).keys and yaml.json(value) or table.concat(vim.tbl_map(tostring, value), ",")
  end
  return value == vim.NIL and "" or type(value) == "number" and ("%.14g"):format(value) or tostring(value)
end

-- The example of a parameter or of the content of a body.
local function example_of(doc, thing)
  if given(thing.example) then
    return thing.example
  end
  for _, one in yaml.each(type(thing.examples) == "table" and thing.examples or {}) do
    one = resolve(doc, one)
    if type(one) == "table" and given(one.value) then
      return one.value
    end
  end
  return M.example(doc, thing.schema or thing, 0)
end

-- Adds what a login needs. `requirement` names schemes.
local function login(doc, requirement, headers, query)
  local schemes = doc.securityDefinitions or (type(doc.components) == "table" and doc.components.securitySchemes) or {}
  for name in yaml.each(requirement) do
    local scheme = resolve(doc, schemes[name])
    scheme = type(scheme) == "table" and scheme or {}
    local kind, how = scheme.type, tostring(scheme.scheme or ""):lower()
    if kind == "basic" or kind == "http" and how == "basic" then
      table.insert(headers, "Authorization: Basic {{username}} {{password}}")
    elseif kind == "http" and how == "digest" then
      table.insert(headers, "Authorization: Digest {{username}} {{password}}")
    elseif kind == "apiKey" then
      local variable = "{{" .. name:gsub("[^%w_.-]", "-") .. "}}"
      if scheme["in"] == "query" then
        table.insert(query, encode(scheme.name) .. "=" .. variable)
      elseif scheme["in"] == "cookie" then
        table.insert(headers, "Cookie: " .. scheme.name .. "=" .. variable)
      else
        table.insert(headers, tostring(scheme.name) .. ": " .. variable)
      end
    elseif kind then
      table.insert(headers, "Authorization: Bearer {{token}}")
    end
  end
end

local function form_lines(fields, multipart)
  local lines = {}
  if not multipart then
    return {
      "",
      table.concat(vim.tbl_map(function(field)
        return encode(field[1]) .. "=" .. encode(text_of(field[2]))
      end, fields), "&"),
    }
  end
  table.insert(lines, "")
  for _, field in ipairs(fields) do
    table.insert(lines, "--boundary")
    if field[3] then
      vim.list_extend(lines, { ('Content-Disposition: form-data; name="%s"; filename="file.txt"'):format(field[1]), "Content-Type: application/octet-stream", "", "< ./file.txt" })
    else
      vim.list_extend(lines, { ('Content-Disposition: form-data; name="%s"'):format(field[1]), "" })
      vim.list_extend(lines, vim.split(text_of(field[2]), "\n"))
    end
  end
  table.insert(lines, "--boundary--")
  return lines
end

local function is_file(doc, schema)
  schema = resolve(doc, schema)
  schema = type(schema) == "table" and (resolve(doc, schema.items) or schema) or {}
  return schema.type == "file" or schema.format == "binary" or given(schema.contentMediaType)
end

-- The lines of a body and its type.
local function body_of(doc, operation, forms, body_parameter)
  if body_parameter then
    return "application/json", vim.list_extend({ "" }, vim.split(yaml.json(example_of(doc, { schema = body_parameter.schema })), "\n"))
  elseif #forms > 0 then
    local multipart = vim.iter(forms):any(function(field)
      return field[3]
    end) or vim.tbl_contains(operation.consumes or doc.consumes or {}, "multipart/form-data")
    return multipart and "multipart/form-data; boundary=boundary" or "application/x-www-form-urlencoded", form_lines(forms, multipart)
  end
  local body = resolve(doc, operation.requestBody)
  local content = type(body) == "table" and type(body.content) == "table" and body.content or {}
  local kind = content["application/json"] and "application/json" or nil
  for name in yaml.each(content) do
    kind = kind or name
  end
  if not kind then
    return nil, {}
  end
  local media = type(content[kind]) == "table" and content[kind] ~= vim.NIL and content[kind] or {}
  local value = example_of(doc, media)
  if kind:find("^multipart/") or kind == "application/x-www-form-urlencoded" then
    local fields, schema = {}, resolve(doc, media.schema)
    for name, item in yaml.each(type(value) == "table" and value ~= vim.NIL and value or {}) do
      table.insert(fields, { name, item, kind:find("^multipart/") and is_file(doc, ((schema or {}).properties or {})[name]) })
    end
    local multipart = kind:find("^multipart/") ~= nil
    return multipart and kind .. "; boundary=boundary" or kind, form_lines(fields, multipart)
  elseif type(value) == "string" and not kind:find("json") then
    return kind, vim.list_extend({ "" }, vim.split(vim.trim(value), "\n"))
  elseif kind == "application/octet-stream" then
    return kind, { "", "< ./file.bin" }
  end
  local json = type(value) == "string" and value:find("^%s*[%[{]") and value or yaml.json(value)
  return kind, vim.list_extend({ "" }, require("config.http.json").format(json) or vim.split(json, "\n"))
end

-- "https://api.example.com/v1" from the description, or as good as it goes.
local function address(doc, source)
  local origin = source and source:match("^https?://[^/?#]+")
  local server = type(doc.servers) == "table" and doc.servers[1]
  local url
  if server then
    url = tostring(server.url or ""):gsub("{([^}]+)}", function(name)
      local variable = type(server.variables) == "table" and server.variables[name]
      return variable and tostring(variable.default) or nil
    end)
  elseif doc.host or doc.basePath then
    local schemes = type(doc.schemes) == "table" and doc.schemes or {}
    local scheme = vim.tbl_contains(schemes, "https") and "https" or schemes[1] or "http"
    url = (doc.host and scheme .. "://" .. doc.host or "") .. (doc.basePath or "")
  end
  url = (url or ""):gsub("/+$", "")
  if not url:find("^https?://") then
    url = (origin or "http://localhost:8080") .. (url ~= "" and not url:find("^/") and "/" or "") .. url
  end
  return url
end

function M.is(doc)
  return type(doc) == "table" and (doc.openapi ~= nil or doc.swagger ~= nil) and type(doc.paths) == "table"
end

--- { name, lines, count } for a description read with yaml.parse; `source` is
--- the address it came from, if any.
function M.convert(doc, source)
  local info = type(doc.info) == "table" and doc.info or {}
  local lines, count = { "@host = " .. address(doc, source) }, 0
  for path, item in yaml.each(doc.paths) do
    item = resolve(doc, item)
    for _, method in ipairs(METHODS) do
      local operation = type(item) == "table" and item[method]
      if type(operation) == "table" then
        count = count + 1
        local query, optional, headers, forms, body_parameter = {}, {}, {}, {}, nil
        local filled, cookies, seen = path, {}, {}
        -- those of the operation replace those of the path
        for _, parameter in ipairs(vim.list_extend(vim.list_slice(operation.parameters or {}), item.parameters or {})) do
          parameter = resolve(doc, parameter)
          local place, name = parameter["in"], tostring(parameter.name)
          if place and not seen[place .. name] then
            seen[place .. name] = true
            local value = place ~= "body" and text_of(example_of(doc, parameter)) or ""
            if place == "path" then
              filled = filled:gsub("{" .. vim.pesc(name) .. "}", (encode(value):gsub("%%", "%%%%")))
            elseif place == "query" then
              table.insert(parameter.required == true and query or optional, encode(name) .. "=" .. encode(value))
            elseif place == "header" then
              table.insert(headers, name .. ": " .. value)
            elseif place == "cookie" then
              table.insert(cookies, name .. "=" .. value)
            elseif place == "formData" then
              table.insert(forms, { name, value, parameter.type == "file" })
            elseif place == "body" then
              body_parameter = parameter
            end
          end
        end
        local security = operation.security or doc.security
        if type(security) == "table" and type(security[1]) == "table" then
          login(doc, security[1], headers, query)
        end
        if #cookies > 0 then
          table.insert(headers, "Cookie: " .. table.concat(cookies, "; "))
        end
        -- described nowhere, or in another file: asked for when it is sent
        filled = filled:gsub("{([%w_.-]+)}", "{{%1}}")
        local kind, body = body_of(doc, operation, forms, body_parameter)
        local title = given(operation.summary) and operation.summary ~= "" and operation.summary or given(operation.operationId) and operation.operationId or method:upper() .. " " .. path
        vim.list_extend(lines, { "", "### " .. vim.trim((tostring(title):gsub("%s+", " "))) })
        if operation.deprecated == true then
          table.insert(lines, "# deprecated")
        end
        if #optional > 0 then
          table.insert(lines, "# optional: " .. table.concat(optional, "&"))
        end
        table.insert(lines, method:upper() .. " {{host}}" .. filled .. (#query > 0 and "?" .. table.concat(query, "&") or ""))
        vim.list_extend(lines, headers)
        if kind then
          table.insert(lines, "Content-Type: " .. kind)
          vim.list_extend(lines, body)
        end
      end
    end
  end
  return { name = tostring(info.title or "api"), lines = lines, count = count }
end

return M
