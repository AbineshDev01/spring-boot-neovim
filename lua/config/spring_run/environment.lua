-- What java-analyzer has to know to tell which value of a Spring property
-- wins: the profiles, arguments and variables the application is started
-- with. They come from a run configuration, or from profiles picked to look
-- at the project with.

local lsp = require("config.spring_run.lsp")
local process = require("config.spring_run.process")
local store = require("config.spring_run.store")

local M = {}

local chosen = {} -- root -> name of the run configuration last run or picked
local profiles = {} -- root -> profiles picked instead of the configuration's
local sent = {} -- client id -> what the server was told last

--- The run configuration `root` is looked at with: the one last run or
--- picked, else the only one there is.
function M.config(root)
  local configs = store.read(root).configs
  if chosen[root] == false then
    return nil
  end
  return chosen[root] and store.find(configs, chosen[root]) or (#configs == 1 and configs[1] or nil)
end

-- `--key=value` and `-Dkey=value`
local function properties(args, prefix, source)
  local found = {}
  for _, arg in ipairs(process.split_args(args)) do
    if vim.startswith(arg, prefix) and #arg > #prefix then
      local key, value = arg:sub(#prefix + 1):match("^([^=]+)=?(.*)$")
      if key then
        table.insert(found, { source = source, key = key, value = value })
      end
    end
  end
  return found
end

local function variables(env, source)
  local names = vim.tbl_keys(env)
  table.sort(names)
  return vim.tbl_map(function(name)
    return { source = source, key = name, value = tostring(env[name]), env = true }
  end, names)
end

--- What the application is started with, highest precedence first.
function M.overrides(root)
  local result = {}
  local config = M.config(root)
  if profiles[root] then
    local value = table.concat(profiles[root], ",")
    table.insert(result, { source = "picked", key = "spring.profiles.active", value = value })
  end
  if config then
    vim.list_extend(result, properties(config.args, "--", config.name .. ": program arguments"))
    vim.list_extend(result, properties(config.vmArgs, "-D", config.name .. ": VM options"))
    vim.list_extend(result, variables(process.env(root, config, true), config.name .. ": environment"))
  end
  return vim.list_extend(result, variables(vim.fn.environ(), "shell environment"))
end

--- Tells the server of `root`, if it runs and does not know yet.
function M.sync(root)
  local client = lsp.client(root)
  if not client then
    return
  end
  local overrides = M.overrides(root)
  if not vim.deep_equal(sent[client.id], overrides) then
    sent[client.id] = overrides
    client:notify("java-analyzer/setSpringOverrides", { overrides = overrides })
  end
end

--- Looks at `root` the way the run configuration `name` starts it; `false`
--- for the files alone.
function M.use_config(root, name)
  chosen[root], profiles[root] = name, nil
  M.sync(root)
end

--- Looks at `root` with these profiles instead of the configured ones.
function M.use_profiles(root, names)
  profiles[root] = names
  M.sync(root)
end

--- For titles: what decides the profiles.
function M.describe(root)
  local config = M.config(root)
  return profiles[root] and "picked profiles" or config and config.name or "files only"
end

function M.setup()
  local group = vim.api.nvim_create_augroup("spring_environment", { clear = true })
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(event)
      local client = vim.lsp.get_client_by_id(event.data.client_id)
      if client and client.name == "java_analyzer" and client.root_dir then
        M.sync(client.root_dir)
      end
    end,
  })
  vim.api.nvim_create_autocmd("LspDetach", {
    group = group,
    callback = function(event)
      local client = vim.lsp.get_client_by_id(event.data.client_id)
      if client and vim.tbl_count(client.attached_buffers) <= 1 then
        sent[client.id] = nil
      end
    end,
  })
  -- an env file edited by hand
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    pattern = { "*.env", ".env*" },
    callback = function(event)
      M.sync(lsp.project_root(event.buf))
    end,
  })
end

return M
