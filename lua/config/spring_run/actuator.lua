-- Asks and changes the running application through its Actuator: health, log
-- levels, the SQL it runs.

local live_config = require("config.spring_run.live_config")
local lsp = require("config.spring_run.lsp")
local panel = require("config.spring_run.panel")
local prompts = require("config.spring_run.prompts")

local M = {}

local LEVELS = { "TRACE", "DEBUG", "INFO", "WARN", "ERROR", "OFF", "Reset to the configured level" }

local logins = {} -- [root] = "user:password", only until Neovim ends

local function resolved(entry)
  local err, result = lsp.await("java-analyzer/springBootMainClasses", {}, entry.root)
  local uri = vim.uri_from_fname(entry.root)
  for _, class in ipairs(not err and result and result.mainClasses or {}) do
    uri = class.mainClass == entry.config.mainClass and class.file or uri
  end
  local values = {}
  err, result = lsp.await("java-analyzer/springEnvironment", { uri = uri }, entry.root)
  for _, property in ipairs(not err and result and result.properties or {}) do
    values[live_config.canonical(property.key)] = property.value ~= vim.NIL and property.value or nil
  end
  return function(key)
    return values[live_config.canonical(key)]
  end
end

-- Calls an endpoint, in a coroutine; returns the decoded answer or nil after
-- telling the user what went wrong.
local function call(entry, endpoint, path, body)
  local value = resolved(entry)
  local url = live_config.url(value, entry.port, endpoint) .. (path or "")
  local cmd = { "curl", "-sk", "--noproxy", "*", "-m", "10", "-w", "\n%{http_code}", url }
  if body then
    vim.list_extend(cmd, { "-H", "Content-Type: application/json", "-d", vim.json.encode(body) })
  end
  local co = coroutine.running()
  local login = logins[entry.root]
  if login then
    vim.list_extend(cmd, { "-K", "-" }) -- on the command line others could read it
    login = ('user = "%s"'):format((login:gsub("\\", "\\\\"):gsub('"', '\\"')))
  end
  vim.system(cmd, { text = true, stdin = login }, vim.schedule_wrap(function(result)
    coroutine.resume(co, result)
  end))
  local answer, status = (coroutine.yield().stdout or ""):match("^(.*)\n(%d+)$")
  if status == "200" or status == "204" or endpoint == "health" and status == "503" then
    local ok, decoded = pcall(vim.json.decode, answer, { luanil = { object = true } })
    return ok and decoded or {}
  elseif status == "000" or not status then
    vim.notify("Nothing answers at " .. url, vim.log.levels.WARN)
  elseif status == "401" and not logins[entry.root] then
    local user = prompts.input({ prompt = "User for Actuator: " })
    local password = user and user ~= "" and vim.fn.inputsecret("Password: ") or ""
    if password ~= "" then
      logins[entry.root] = user .. ":" .. password
      return call(entry, endpoint, path, body)
    end
  elseif body and login and (status == "401" or status == "403") then
    vim.notify(
      ("Reading works, but the application refused this change (HTTP %s). Spring Security's CSRF protection does that\nunless it is off for %s, or the user lacks the role."):format(status, url),
      vim.log.levels.WARN
    )
  elseif status == "401" or status == "403" or status == "302" then
    logins[entry.root] = nil
    vim.notify(("%s needs a login (HTTP %s)"):format(url, status), vim.log.levels.WARN)
  else
    vim.notify(
      ("%s is not available (HTTP %s). It needs spring-boot-starter-actuator and the program argument\n  --management.endpoints.web.exposure.include=health,env,loggers"):format(url, status),
      vim.log.levels.WARN
    )
  end
end

--- { "✔ db", ... } of a health answer, problems first.
function M.health_lines(health)
  local lines = {}
  local function add(components, prefix)
    for name, component in vim.spairs(components or {}) do
      local up = component.status == "UP"
      local details = component.details and vim.inspect(component.details):gsub("%s+", " ") or ""
      table.insert(lines, up and #lines + 1 or 1, ("%s %s%s: %s %s"):format(up and "✔" or "✘", prefix, name, component.status, up and "" or details))
      add(component.components, prefix .. name .. "/")
    end
  end
  add(health.components, "")
  table.insert(lines, 1, "The application is " .. (health.status or "?"))
  if not health.components then
    table.insert(lines, "Details need the program argument --management.endpoint.health.show-details=always")
  end
  return lines
end

local function show_health(entry)
  local health = call(entry, "health")
  if health then
    vim.notify(table.concat(M.health_lines(health), "\n"), health.status == "UP" and vim.log.levels.INFO or vim.log.levels.WARN)
  end
end

local function set_level(entry, logger, level)
  if call(entry, "loggers", "/" .. logger, { configuredLevel = level or vim.NIL }) then
    vim.notify(level and (logger .. " logs " .. level .. " until the application ends") or logger .. " logs as configured")
  end
end

local function pick_level(entry)
  local answer = call(entry, "loggers")
  if not answer then
    return
  end
  local names = vim.tbl_keys(answer.loggers or {})
  -- those of the project first, then by name
  local package = entry.config.mainClass:match("^(.*)%.") or ""
  local function own(name)
    return package ~= "" and vim.startswith(name, package)
  end
  table.sort(names, function(a, b)
    if own(a) ~= own(b) then
      return own(a)
    end
    return a < b
  end)
  local logger = prompts.select(names, {
    prompt = "Logger",
    format_item = function(name)
      local it = answer.loggers[name]
      return ("%s  %s%s"):format(name, it.effectiveLevel or "", it.configuredLevel and " (set)" or "")
    end,
  })
  local level = logger and prompts.select(LEVELS, { prompt = "Level of " .. logger })
  if level then
    set_level(entry, logger, level ~= LEVELS[#LEVELS] and level or nil)
  end
end

local function toggle_sql(entry)
  local logger = "org.hibernate.SQL"
  local now = call(entry, "loggers", "/" .. logger)
  if now then
    set_level(entry, logger, now.effectiveLevel ~= "DEBUG" and now.effectiveLevel ~= "TRACE" and "DEBUG" or nil)
  end
end

--- The menu for the running application.
function M.open()
  local running = vim.tbl_filter(function(entry)
    return entry.port ~= nil
  end, panel.running())
  if #running == 0 then
    vim.notify("No application runs in the run window (:SpringBootRun)", vim.log.levels.WARN)
    return
  end
  coroutine.wrap(function()
    local entry = running[1]
    if #running > 1 then
      entry = prompts.select(running, {
        prompt = "Application",
        format_item = function(item)
          return item.config.name .. " on " .. item.port
        end,
      })
    end
    local actions = {
      { "Health", show_health },
      { "Log level…", pick_level },
      { "Log SQL statements on/off (then <leader>jh counts them per request)", toggle_sql },
      { "Configuration", function() vim.cmd("SpringConfig live") end },
      { "Reload on save on/off", require("config.spring_run.reload").toggle },
    }
    local action = entry
      and prompts.select(actions, {
        prompt = entry.config.name,
        format_item = function(item)
          return item[1]
        end,
      })
    if action then
      action[2](entry)
    end
  end)()
end

return M
