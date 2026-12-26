-- ${NAME} and ${NAME:default} in the settings of a data source.
--
-- A name is looked up in: what was typed for this session, the env file of the
-- data source, the run configuration in use, the other run configurations (if
-- they agree), <root>/.env, Neovim's environment, and the project's properties.

local env_file = require("config.spring_run.env_file")
local environment = require("config.spring_run.environment")
local process = require("config.spring_run.process")
local store = require("config.spring_run.store")

local M = {}

local session = {} -- root -> name -> value, never written anywhere

function M.set_for_session(root, name, value)
  session[root] = session[root] or {}
  session[root][name] = value
end

--- The names in `text`, in order.
function M.names(text)
  local names = {}
  for body in (text or ""):gmatch("%$(%b{})") do
    local name, default = body:sub(2, -2):match("^([^:]*):?(.*)$")
    table.insert(names, name)
    vim.list_extend(names, M.names(default))
  end
  return names
end

local function read_env(path)
  return env_file.parse(env_file.read_text(path) or "")
end

--- Where variables of `source` that are typed in are saved.
function M.file(root, source)
  return store.env_path(root, { envFile = source.env_file })
end

--- `get(name)` -> value, where it comes from; nil when it is not set.
--- `properties`: the project's, canonical key -> raw value.
function M.lookup(root, source, properties)
  local layers = {}
  local function layer(values, origin)
    table.insert(layers, { values, origin })
  end
  layer(session[root] or {}, "this session")
  if source.env_file then
    layer(read_env(M.file(root, source)), source.env_file)
  end
  local config = environment.config(root)
  if config then
    layer(process.env(root, config, true), "run configuration " .. config.name)
  end
  local shared, conflicts = {}, {}
  for _, other in ipairs(store.read(root).configs) do
    for name, value in pairs(process.env(root, other, true)) do
      conflicts[name] = conflicts[name] or (shared[name] and shared[name] ~= value)
      shared[name] = value
    end
  end
  for name in pairs(conflicts) do
    shared[name] = nil
  end
  layer(shared, "run configurations")
  layer(read_env(root .. "/.env"), ".env")
  layer(vim.fn.environ(), "shell")
  return function(name)
    local variable = name:gsub("%.", "_"):gsub("-", ""):upper() -- as Spring finds app.db-host
    for _, item in ipairs(layers) do
      local value = item[1][name] or item[1][variable]
      if value then
        return value, item[2]
      end
    end
    local value = (properties or {})[name:gsub("[-_]", ""):lower()]
    return value, value and "application properties"
  end
end

--- Fills in what `get` knows and the defaults. Returns the text and the first
--- name that is not set, if any; its ${...} stays.
function M.resolve(text, get)
  local missing
  local function expand(part, depth)
    return (
      part:gsub("%$(%b{})", function(body)
        local name, colon, default = body:sub(2, -2):match("^([^:]*)(:?)(.*)$")
        local value = depth < 10 and get(name)
        if value then
          return expand(value, depth + 1)
        elseif colon == ":" then
          return expand(default, depth + 1)
        end
        missing = missing or name
      end)
    )
  end
  local result = expand(text, 0)
  return result, missing
end

return M
