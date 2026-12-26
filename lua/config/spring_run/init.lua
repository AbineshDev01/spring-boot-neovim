-- Spring Boot run configurations, IntelliJ-style.
--
--   :SpringBootConfigs  the run configurations dialog
--   :SpringBootNew      the same, adding a configuration
--   :SpringBootRun      build with javac, then run in the run window
--   :SpringBootDebug    build with javac, then launch under nvim-dap
--   :SpringBootConsole  bring the run window back
--   :SpringBootTestConsole  the test console (test tree + output)
--
-- Configs live in <root>/.java-analyzer/run-configs.json.

local lsp = require("config.spring_run.lsp")
local store = require("config.spring_run.store")
local build = require("config.spring_run.build")
local panel = require("config.spring_run.panel")
local prompts = require("config.spring_run.prompts")
local dialog = require("config.spring_run.dialog")

local M = {}

-- Calls `on_choice(config)` with the named config, the only one, or the one
-- the user picks. Without any, the dialog opens to create the first.
local function choose(root, name, prompt, on_choice)
  local configs = store.load(root)
  if name and name ~= "" then
    local config = store.find(configs, name)
    if config then
      on_choice(config)
    else
      vim.notify("No run configuration named " .. name, vim.log.levels.ERROR)
    end
  elseif #configs == 0 then
    dialog.new(root)
  elseif #configs == 1 then
    on_choice(configs[1])
  else
    vim.ui.select(configs, {
      prompt = prompt,
      format_item = function(config)
        local profiles = #config.activeProfiles > 0 and " [" .. table.concat(config.activeProfiles, ",") .. "]" or ""
        return string.format("%s — %s%s", config.name, config.mainClass, profiles)
      end,
    }, function(config)
      if config then
        on_choice(config)
      end
    end)
  end
end

-- Compiles the config's module. `on_done(info)` on success,
-- `on_done(nil, lines)` with what went wrong otherwise.
local function compile(root, config, opts, on_done)
  coroutine.wrap(function()
    local file
    for _, entry in ipairs(prompts.main_classes(root)) do
      if entry.mainClass == config.mainClass then
        file = entry.file
      end
    end
    if not file then
      on_done(nil, { config.mainClass .. " is not a Spring Boot main class of this project (anymore)" })
      return
    end
    build.compile(root, file, "runtime", opts, on_done)
  end)()
end

--- Compiles `config` without starting it; see `compile` above.
M.compile = compile

-- :SpringBootNew
function M.new()
  dialog.new(lsp.project_root())
end

-- :SpringBootConfigs
function M.configs()
  dialog.open(lsp.project_root())
end

-- Builds and starts a config in its tab of the run window, which stops what
-- still runs there first: both would want the same port.
local function launch(name, root, prompt, debug)
  root = root or lsp.project_root()
  choose(root, name, prompt, function(config)
    panel.begin(root, config, function(entry, is_current)
      compile(root, config, { quiet = true }, function(info, problems)
        if not is_current() then
          return
        elseif info then
          panel.start(entry, info, debug)
        else
          panel.fail(entry, problems)
        end
      end)
    end)
  end)
end

-- :SpringBootRun [name]
function M.run(name, root)
  launch(name, root, "Run:", false)
end

-- :SpringBootDebug [name]
function M.debug(name, root)
  launch(name, root, "Debug:", true)
end

return M
