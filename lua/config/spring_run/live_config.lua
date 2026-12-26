-- The configuration a running application really has, from its Actuator
-- (/actuator/env).

local environment = require("config.spring_run.environment")
local panel = require("config.spring_run.panel")

local M = {}

local HOW = [[Add this to the program arguments of the run configuration (:SpringBootConfigs), with spring-boot-starter-actuator on the class path:
  --management.endpoints.web.exposure.include=env --management.endpoint.env.show-values=always]]

--- "app.maxSize" and "app.max-size" are the same property to Spring.
function M.canonical(key)
  return (key:gsub("[-_]", ""):lower())
end

--- The URL of an Actuator endpoint (default: env), from the resolved properties
--- and the port the application reported.
function M.url(value, port, endpoint)
  endpoint = endpoint or "env"
  local management = value("management.server.port")
  local separate = management and management ~= value("server.port")
  local ssl = value(separate and "management.server.ssl.enabled" or "server.ssl.enabled") == "true"
    or (not separate and value("server.ssl.key-store") ~= nil)
  local prefix = separate and value("management.server.base-path")
    or not separate and (value("server.servlet.context-path") or value("spring.webflux.base-path"))
    or ""
  local base = value("management.endpoints.web.base-path") or "/actuator"
  local path = (prefix .. "/" .. base .. "/" .. (value("management.endpoints.web.path-mapping." .. endpoint) or endpoint)):gsub("/+", "/")
  port = separate and management or port or value("server.port") or 8080
  return ("%s://localhost:%s%s"):format(ssl and "https" or "http", port, path)
end

--- Property sources of an /actuator/env response, first one wins:
--- canonical key -> { key, value, origin, source }.
function M.parse(body)
  local ok, decoded = pcall(vim.json.decode, body, { luanil = { object = true } })
  if not ok or type(decoded) ~= "table" or type(decoded.propertySources) ~= "table" then
    return nil
  end
  local properties = {}
  for _, source in ipairs(decoded.propertySources) do
    for key, entry in pairs(source.properties or {}) do
      local id = M.canonical(key)
      if source.name == "systemEnvironment" then
        id = "env:" .. key -- not a property name: SPRING_DATASOURCE_URL
      end
      properties[id] = properties[id]
        or {
          key = key,
          value = tostring(entry.value),
          origin = entry.origin and entry.origin:gsub("^class path resource ", "") or source.name,
          source = source.name,
        }
    end
  end
  return { profiles = decoded.activeProfiles or {}, properties = properties }
end

--- Asks the application of `root`. `value(key)` reads a resolved property.
--- `callback(live)`; what went wrong is reported here.
function M.fetch(root, value, callback)
  local config = environment.config(root)
  local url = M.url(value, config and panel.port(root, config.name))
  local cmd = { "curl", "-sk", "--noproxy", "*", "-m", "5", "-w", "\n%{http_code}", url }
  vim.system(cmd, { text = true }, vim.schedule_wrap(function(result)
    local body, status = (result.stdout or ""):match("^(.*)\n(%d+)$")
    local live = status == "200" and M.parse(body)
    if live then
      callback(live)
    elseif result.code ~= 0 or status == "000" then
      vim.notify("Nothing answers at " .. url .. ": start the application first", vim.log.levels.WARN)
    elseif status == "401" or status == "403" or status == "302" then
      vim.notify(("%s needs a login (HTTP %s)"):format(url, status), vim.log.levels.WARN)
    else
      vim.notify(("No environment at %s (HTTP %s). %s"):format(url, status, HOW), vim.log.levels.WARN)
    end
  end))
end

return M
