-- Tools for Java and Spring: refactoring menu, gutter icons, endpoints and
-- .http requests. The implementation lives in lua/config/java_refactor/,
-- lua/config/http/ and lua/config/spring_gutter.lua.
local function call(module, action, argument)
  return function()
    require("config." .. module)[action](argument)
  end
end

return {
  {
    "neovim/nvim-lspconfig",
    opts = {
      servers = {
        java_analyzer = {
          -- the server then says when the gutter icons may have changed
          capabilities = {
            experimental = {
              ["java-analyzer/springBeanMarkersChanged"] = true,
              ["java-analyzer/springAopMarkersChanged"] = true,
              ["java-analyzer/springEventMarkersChanged"] = true,
            },
          },
        },
      },
    },
  },
  {
    -- not a plugin: a second `init` for nvim-lspconfig would replace the one in spring-boot-run.lua
    name = "java-tools",
    dir = vim.fn.stdpath("config") .. "/lua", -- database.lua has the directory above: lazy.nvim wants one plugin each
    virtual = true,
    init = function()
      vim.api.nvim_create_user_command("HttpImport", function(opts)
        require("config.http.import").run(opts.args)
      end, { nargs = "?", complete = "file", desc = "Requests from a Postman collection or OpenAPI file" })
      vim.api.nvim_create_user_command("JavaRefactor", function(opts)
        if opts.args == "undo" then
          require("config.java_refactor.preview").undo()
        else
          require("config.java_refactor").open(opts.args ~= "" and opts.args or nil)
        end
      end, {
        nargs = "?",
        complete = function(arg)
          local names = vim.list_extend(require("config.java_refactor").names(), { "undo" })
          return vim.tbl_filter(function(name)
            return vim.startswith(name, arg)
          end, names)
        end,
        desc = "Refactor what is at the cursor",
      })
      vim.api.nvim_create_user_command("SpringEndpoint", function(opts)
        require("config.endpoint_jump").command(opts.args)
      end, { nargs = "*", desc = "Go to the method that answers an address" })
      vim.api.nvim_create_user_command("SpringEndpointPaths", call("endpoint_paths", "toggle"), { desc = "Show or hide the whole address at mappings" })
      vim.api.nvim_create_user_command("SpringEndpointCallers", call("endpoint_callers", "show"), { desc = "Who calls the endpoint at the cursor" })
      require("config.endpoint_paths").setup()
      require("config.spring_gutter").setup()
      require("config.spring_run.reload").setup()
      vim.filetype.add({ extension = { http = "http", rest = "http" } })
      vim.api.nvim_create_autocmd("FileType", {
        pattern = "http",
        callback = function(event)
          require("config.http.client").attach(event.buf)
        end,
      })
    end,
    keys = {
      { "<leader>ja", call("http.endpoints", "list"), desc = "API endpoints" },
      { "<leader>jE", "<cmd>SpringEndpoint<cr>", desc = "Go to the handler of a URL" },
      { "<leader>jW", "<cmd>SpringEndpointCallers<cr>", desc = "Who calls this endpoint", ft = "java" },
      { "<leader>jh", call("http.endpoints", "open_request"), desc = "HTTP request for this endpoint", ft = { "java", "graphql", "proto" } },
      { "<leader>jf", "<cmd>JavaRefactor<cr>", desc = "Refactor this", ft = "java" },
      { "<leader>jg", call("endpoint_jump", "go"), desc = "Go to linked bean, advice, listener or endpoint", ft = "java" },
      { "<leader>jt", call("java_test_file", "go"), desc = "Go to the test or back, or create it", ft = "java" },
      { "<leader>jo", call("spring_run.actuator", "open"), desc = "Running application: health, log levels" },
      { "<leader>jc", call("compose", "open"), desc = "Docker Compose services" },
      { "<leader>js", call("pom", "add"), desc = "Add a Spring starter", ft = { "java", "xml" } },
      { "<leader>jx", call("pom", "show_conflicts"), desc = "Version conflicts of libraries", ft = { "java", "xml" } },
      { "<leader>jm", call("migration", "draft"), desc = "Draft a migration from the entities" },
      { "<leader>tc", call("spring_run.coverage", "run"), desc = "Run File with Coverage", ft = "java" },
      { "<leader>tA", call("spring_run.coverage", "run", true), desc = "Run All with Coverage", ft = "java" },
      { "<leader>tC", call("spring_run.coverage", "report"), desc = "Coverage by File" },
      { "<leader>tX", call("spring_run.coverage", "clear"), desc = "Hide Coverage" },
    },
  },
  {
    "saghen/blink.cmp",
    optional = true,
    opts = {
      sources = {
        per_filetype = { http = { "http" } },
        providers = { http = { name = "HTTP", module = "config.http.completion" } },
      },
    },
  },
  {
    "folke/which-key.nvim",
    optional = true,
    opts = { spec = { { "<leader>j", group = "java" } } },
  },
}
