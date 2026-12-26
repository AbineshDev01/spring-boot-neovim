-- Run configurations stored in the project: <root>/.java-analyzer/run-configs.json
--
-- Schema (one entry per config):
--   {
--     "name": "Shop",
--     "mainClass": "com.example.ShopApplication",
--     "module": "shop",
--     "activeProfiles": ["dev"],
--     "vmArgs": "-Xmx512m",
--     "args": "--server.port=8081",
--     "env": { "KEY": "value" },
--     "envFile": ".env",
--     "workingDirectory": null,
--     "useForTests": true
--   }
--
-- `mainClass` / `module` come from the server's java-analyzer/springBootMainClasses;
-- the file location of the main class is looked up again on every run, so moving
-- files around does not break the config.

local env_file = require("config.spring_run.env_file")

local M = {}

local FIELD_TYPES = {
  module = "string",
  activeProfiles = "table",
  vmArgs = "string",
  args = "string",
  env = "table",
  envFile = "string",
  workingDirectory = "string",
  useForTests = "boolean",
}

local function store_dir(root)
  return root .. "/.java-analyzer"
end

function M.path(root)
  return store_dir(root) .. "/run-configs.json"
end

local function is_understood(entry)
  if type(entry) ~= "table" or type(entry.name) ~= "string" or type(entry.mainClass) ~= "string" then
    return false
  end
  for field, expected in pairs(FIELD_TYPES) do
    local value = entry[field]
    if value ~= nil and value ~= vim.NIL and type(value) ~= expected then
      return false
    end
  end
  for _, profile in pairs(type(entry.activeProfiles) == "table" and entry.activeProfiles or {}) do
    if type(profile) ~= "string" then
      return false
    end
  end
  for key, value in pairs(type(entry.env) == "table" and entry.env or {}) do
    if type(key) ~= "string" or type(value) == "table" then
      return false
    end
  end
  return true
end

-- Fills in defaults so the rest of the code never sees a missing field, and
-- keeps the fields it does not know.
local function normalize(entry)
  local config = {}
  for field, value in pairs(entry) do
    -- a JSON null decodes to vim.NIL, which is truthy
    if value ~= vim.NIL or not FIELD_TYPES[field] then
      config[field] = value
    end
  end
  for _, field in ipairs({ "workingDirectory", "envFile" }) do
    if config[field] == "" then
      config[field] = nil
    end
  end
  return vim.tbl_extend("keep", config, M.default(entry.name, entry.mainClass))
end

--- Reads the stored configs without reporting anything:
--- { configs, unknown = entries we do not understand, text = file content,
---   error, position = byte offset of a syntax error }
function M.read(root)
  local file = M.path(root)
  local text, err = env_file.read_text(file)
  local result = { configs = {}, unknown = {}, text = text }
  if err then
    result.error = "Cannot read " .. err
  end
  if not (text and text:find("%S")) then
    return result
  end
  local ok, decoded = pcall(vim.json.decode, text)
  if not ok then
    result.error = "Cannot parse " .. file .. ": " .. decoded
    result.position = tonumber(decoded:match("at character (%d+)"))
    return result
  elseif type(decoded) ~= "table" or not vim.islist(decoded) then
    result.error = "Cannot parse " .. file .. ": expected a list of configurations"
    return result
  end
  for _, entry in ipairs(decoded) do
    if is_understood(entry) then
      table.insert(result.configs, normalize(entry))
    else
      table.insert(result.unknown, entry)
    end
  end
  return result
end

--- The stored configs; a missing file is an empty list. A broken file is
--- reported, and is an empty list plus the error.
function M.load(root)
  local result = M.read(root)
  if result.error then
    vim.notify(result.error, vim.log.levels.ERROR)
  end
  return result.configs, result.error
end

--- Writes the configs if they differ from the stored ones. Returns whether
--- they are stored now; a file that cannot be parsed is never overwritten.
function M.save(root, configs)
  local current = M.read(root)
  local err = current.error
  if not err and vim.deep_equal(configs, current.configs) then
    return true
  end
  if not err then
    local ok, mkdir_err = pcall(vim.fn.mkdir, store_dir(root), "p")
    err = not ok and mkdir_err or nil
  end
  -- the folder holds secrets and build output
  local gitignore = store_dir(root) .. "/.gitignore"
  if not err and not vim.uv.fs_stat(gitignore) then
    err = env_file.write_private(gitignore, "*\n")
  end
  if not err then
    local all = vim.list_extend(vim.list_slice(configs), current.unknown)
    local json = vim.json.encode(all, { indent = "  ", sort_keys = true })
    err = env_file.write_private(M.path(root), json .. "\n")
  end
  if err then
    vim.notify("Run configurations not saved: " .. err, vim.log.levels.ERROR)
  end
  return not err
end

function M.for_main_class(configs, main_class)
  for _, config in ipairs(configs) do
    if config.mainClass == main_class then
      return config
    end
  end
  return nil
end

function M.find(configs, name)
  for _, config in ipairs(configs) do
    if config.name == name then
      return config
    end
  end
  return nil
end

--- Where the env file of `config` is; `.env` unless it names one.
function M.env_path(root, config)
  local path = vim.fs.normalize(config.envFile or ".env")
  return vim.startswith(path, "/") and path or vim.fs.normalize(root .. "/" .. path)
end

--- The variables a run of `config` gets: its env file, overridden by its own.
function M.env(root, config, quiet)
  local env = config.envFile and env_file.load(M.env_path(root, config), quiet) or {}
  for key, value in pairs(config.env) do
    if value ~= vim.NIL then
      env[key] = tostring(value)
    end
  end
  return env
end

--- The config whose env and profiles the tests of `module` inherit, if any:
--- the one marked for it, else the module's first.
function M.for_tests(configs, module)
  local first
  for _, config in ipairs(configs) do
    if config.module == module then
      if config.useForTests then
        return config
      end
      first = first or config
    end
  end
  return first
end

-- A fresh config with sensible defaults for a main class.
function M.default(name, main_class, module)
  return {
    name = name,
    mainClass = main_class,
    module = module or "",
    activeProfiles = {},
    vmArgs = "",
    args = "",
    env = {},
    workingDirectory = nil,
  }
end

return M
