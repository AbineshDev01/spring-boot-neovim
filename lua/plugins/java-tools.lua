-- Refactoring menu and Spring gutter icons. The implementation lives in
-- lua/config/java_refactor/ and lua/config/spring_gutter.lua.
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
    dir = vim.fn.stdpath("config"),
    virtual = true,
    init = function()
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
      require("config.spring_gutter").setup()
    end,
    keys = {
      { "<leader>jf", "<cmd>JavaRefactor<cr>", desc = "Refactor this", ft = "java" },
      {
        "<leader>jg",
        function()
          require("config.spring_gutter").go()
        end,
        desc = "Go to linked bean, advice or listener",
        ft = "java",
      },
    },
  },
}
