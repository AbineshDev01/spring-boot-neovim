-- Spring Boot run configurations for java-analyzer (:SpringBootNew etc.).
-- The implementation lives in lua/config/spring_run/; it is only loaded when
-- one of the commands is used.
local function command_complete(arg)
  local lsp = require("config.spring_run.lsp")
  local store = require("config.spring_run.store")
  local configs = store.load(lsp.project_root())
  local matches = {}
  for _, config in ipairs(configs) do
    if config.name:find(arg, 1, true) then
      table.insert(matches, config.name)
    end
  end
  return matches
end

return {
  {
    "neovim/nvim-lspconfig",
    optional = true,
    init = function()
      vim.api.nvim_create_user_command("SpringBootNew", function()
        require("config.spring_run").new()
      end, { desc = "Create a Spring Boot run configuration" })
      vim.api.nvim_create_user_command("SpringBootConfigs", function()
        require("config.spring_run").configs()
      end, { desc = "Manage Spring Boot run configurations" })
      vim.api.nvim_create_user_command("SpringBootRun", function(opts)
        require("config.spring_run").run(opts.args)
      end, {
        nargs = "?",
        complete = command_complete,
        desc = "Run a Spring Boot application",
      })
      vim.api.nvim_create_user_command("SpringBootDebug", function(opts)
        require("config.spring_run").debug(opts.args)
      end, {
        nargs = "?",
        complete = command_complete,
        desc = "Debug a Spring Boot application (nvim-dap)",
      })
      vim.api.nvim_create_user_command("SpringBootConsole", function()
        require("config.spring_run.panel").open()
      end, { desc = "Show the Spring Boot run window" })
      vim.api.nvim_create_user_command("SpringBootTestConsole", function()
        require("config.spring_run.test_console").open()
      end, { desc = "Show the test console (test tree and output)" })
      vim.api.nvim_create_user_command("SpringConfig", function(opts)
        require("config.spring_run.config_view").open(opts.args == "live")
      end, {
        nargs = "?",
        complete = function()
          return { "live" }
        end,
        desc = "Resolved Spring configuration (live: of the running application)",
      })
      vim.api.nvim_create_user_command("SpringProfiles", function()
        require("config.spring_run.config_view").profiles()
      end, { desc = "Profiles to show the Spring configuration with" })
      local function map(key, command, desc)
        vim.keymap.set("n", "<leader>j" .. key, "<cmd>" .. command .. "<cr>", { desc = desc })
      end
      map("e", "SpringConfig", "Spring configuration")
      map("l", "SpringConfig live", "Spring configuration (running app)")
      map("p", "SpringProfiles", "Spring profiles")
      require("config.spring_run.environment").setup()
      require("config.spring_run.gutter").setup()
      require("config.spring_run.test_gutter").setup()
    end,
  },
  {
    -- JUnit tests via neotest, on the same javac/classpath infrastructure
    "nvim-neotest/neotest",
    optional = true,
    opts = function(_, opts)
      opts.adapters = opts.adapters or {}
      table.insert(opts.adapters, "config.spring_run.neotest_adapter")
      -- the test console already shows a failed test's output: no float over
      -- the code (<leader>to still opens it), no quickfix window next to it
      opts.output = vim.tbl_extend("force", opts.output or {}, { open_on_run = false })
      local open_quickfix = opts.quickfix and opts.quickfix.open
      opts.quickfix = vim.tbl_extend("force", opts.quickfix or {}, {
        open = function(...)
          if require("config.spring_run.test_console").is_open() then
            return
          end
          if type(open_quickfix) == "function" then
            return open_quickfix(...)
          end
          vim.cmd("copen")
        end,
      })
    end,
  },
}
