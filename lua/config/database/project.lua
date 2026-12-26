-- The data sources in the project's application*.yml / .properties.
--
-- group: { module, prefix = "spring.datasource", profile = nil or the one it
--          is seen with, active = profiles, uri = a file of the application,
--          fields = { url, user, password, driver }: { raw, place } }

local lsp = require("config.spring_run.lsp")

local M = {}

-- Below a data source, these are connection pools, not data sources.
local POOLS = { hikari = true, tomcat = true, dbcp2 = true, oracleucp = true, xa = true, embedded = true }
local FIELDS = {
  url = "url",
  jdbcurl = "url",
  username = "user",
  user = "user",
  password = "password",
  driverclassname = "driver",
}

local function is_data_source(prefix)
  return prefix:gsub("[-_]", ""):lower():find("datasource", 1, true) ~= nil
end

-- "spring.datasource.hikari.jdbc-url" -> "spring.datasource", "url", pooled
local function split(key)
  local parts = vim.split(key, ".", { plain = true })
  local field = FIELDS[table.remove(parts):gsub("[-_]", ""):lower()]
  local pooled = POOLS[parts[#parts]]
  if pooled then
    table.remove(parts)
  end
  if field and #parts > 0 then
    return table.concat(parts, "."), field, pooled
  end
end

local function place(candidate)
  local location = candidate.location ~= vim.NIL and candidate.location
  return candidate.source .. (location and ":" .. location.range.start.line + 1 or "")
end

local function is_database(prefix, raw)
  return raw:find("^jdbc:") or raw:find("^r2dbc:") or (is_data_source(prefix) and raw:find("%${"))
end

-- The same database for JDBC: r2dbc:pool:postgresql://... is of no use here.
local function jdbc(raw)
  return (raw:gsub("^r2dbc:pool:", "jdbc:"):gsub("^r2dbc:", "jdbc:"))
end

-- Data sources that are not JDBC. `url` is the property with everything in it,
-- else one is put together from the other ones, with their placeholders.
local SERVICES = {
  { prefixes = { "spring.data.redis", "spring.redis" }, url = "url", scheme = "redis", port = "6379" },
  { prefixes = { "spring.data.mongodb", "spring.mongodb" }, url = "uri", scheme = "mongodb", port = "27017" },
  { prefixes = { "spring.elasticsearch", "spring.elasticsearch.rest" }, url = "uris", scheme = "http", port = "9200" },
}

local function service_groups(result, uri, profile, module)
  local groups = {}
  for _, service in ipairs(SERVICES) do
    for _, prefix in ipairs(service.prefixes) do
      local own = {}
      for _, property in ipairs(result.properties) do
        local name = vim.startswith(property.key, prefix .. ".") and property.key:sub(#prefix + 2) or ""
        local first = property.candidates[1]
        if name ~= "" and first and first.status == "active" and property.value ~= vim.NIL then
          own[name:gsub("[-_]", ""):lower()] = { raw = first.value, place = place(first) }
        end
      end
      local url = own[service.url] or own[service.url .. "[0]"]
      if url then
        -- several Elasticsearch nodes: any will do; MongoDB lists its hosts inside one url
        url = { raw = service.scheme == "http" and vim.split(url.raw, ",%s*")[1] or url.raw, place = url.place }
        url.raw = (url.raw:find("://") or url.raw:find("^%${")) and url.raw or service.scheme .. "://" .. url.raw
      elseif own.host or own.port or own.database then
        local ssl = own["ssl.enabled"] or own.ssl
        local raw = service.scheme .. (service.scheme == "redis" and ssl and ssl.raw == "true" and "s" or "") .. "://"
        raw = raw .. (own.host and own.host.raw or "localhost") .. ":" .. (own.port and own.port.raw or service.port)
        raw = raw .. (own.database and "/" .. own.database.raw or "")
        local auth = own.authenticationdatabase
        raw = raw .. (auth and (own.database and "" or "/") .. "?authSource=" .. auth.raw or "")
        url = { raw = raw, place = (own.host or own.port or own.database).place }
      end
      if url then
        local fields = { url = url, user = own.username, password = own.password }
        table.insert(groups, { module = module, prefix = prefix, profile = profile, active = result.activeProfiles, uri = uri, fields = fields, listed = true })
      end
    end
  end
  return groups
end

--- The groups of a java-analyzer/springEnvironment response, the raw values of
--- all properties, and the profiles that would change a group: prefix -> list.
function M.parse(result, uri, profile)
  local module = result.module ~= vim.NIL and result.module or nil
  local by_prefix, properties, others = {}, {}, {}
  for _, property in ipairs(result.properties) do
    local first = property.candidates[1]
    local active = first and first.status == "active" and property.value ~= vim.NIL
    if active then
      properties[property.key:gsub("[-_]", ""):lower()] = first.value
    end
    local prefix, field, pooled = split(property.key)
    if prefix then
      if active then
        local group = by_prefix[prefix]
          or { module = module, prefix = prefix, profile = profile, active = result.activeProfiles, uri = uri, fields = {} }
        by_prefix[prefix] = group
        -- the plain property wins over the pool's
        if not (pooled and group.fields[field]) then
          group.fields[field] = { raw = field == "url" and jdbc(first.value) or first.value, place = place(first) }
        end
      end
    end
    for _, service in ipairs(SERVICES) do
      for _, candidate in ipairs(property.candidates) do
        local own = vim.iter(service.prefixes):find(function(one)
          return vim.startswith(property.key, one .. ".")
        end)
        local name = own and candidate.status == "inactive" and candidate.profile
        if name and name:find("^[%w._-]+$") then
          others[own] = others[own] or {}
          others[own][name] = true
        end
      end
    end
    if prefix then
      for _, candidate in ipairs(property.candidates) do
        local name = candidate.status == "inactive" and candidate.profile
        if name and name:find("^[%w._-]+$") and (field ~= "url" or is_database(prefix, candidate.value)) then
          others[prefix] = others[prefix] or {}
          others[prefix][name] = true
        end
      end
    end
  end
  local groups = service_groups(result, uri, profile, module)
  for prefix, group in pairs(by_prefix) do
    if group.fields.url and is_database(prefix, group.fields.url.raw) then
      table.insert(groups, group)
    end
  end
  table.sort(groups, function(a, b)
    return a.prefix < b.prefix
  end)
  return groups, properties, others
end

--- What a group is called when nobody named it.
function M.name(group)
  local module = group.module or "spring"
  local parts = vim.split(group.prefix, ".", { plain = true })
  local own
  for i, part in ipairs(parts) do
    if is_data_source(part) then
      own = table.concat(parts, ".", i + 1)
      own = own ~= "" and own or (i > 1 and parts[i - 1] ~= "spring" and parts[i - 1]) or ""
    end
  end
  own = own or parts[#parts]
  return module .. (own ~= "" and "." .. own or "") .. (group.profile and "-" .. group.profile or "")
end

--- Whether it is listed without anybody asking: not the url of Flyway & co.
function M.is_listed(group)
  return group.listed or is_data_source(group.prefix)
end

--- The files that stand for the applications, one each. In a coroutine.
function M.applications(root)
  local err, result = lsp.await("java-analyzer/springBootMainClasses", {}, root)
  local uris, seen = {}, {}
  for _, entry in ipairs(not err and result and result.mainClasses or {}) do
    if not seen[entry.module] then
      seen[entry.module] = true
      table.insert(uris, vim.startswith(entry.file, "file:") and entry.file or vim.uri_from_fname(entry.file))
    end
  end
  return uris
end

--- Reads the application `uri` belongs to, as `profile` or the active profiles
--- see it. In a coroutine. Returns what parse() does, or nil and whether the
--- server is too old.
function M.read(root, uri, profile)
  local params = { uri = uri, profiles = profile and { profile } or nil }
  local err, result = lsp.await("java-analyzer/springEnvironment", params, root)
  if err or not result then
    return nil, type(err) == "table" and err.code == -32601
  elseif profile and not vim.list_contains(result.activeProfiles, profile) then
    return {} -- a server that cannot look at another profile
  end
  return M.parse(result, uri, profile)
end

return M
