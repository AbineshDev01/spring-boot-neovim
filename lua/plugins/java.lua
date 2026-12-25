local server = require("config.spring_analyzer")

return {
  {
    "neovim/nvim-lspconfig",
    opts = {
      servers = {
        -- Mason would otherwise auto-enable an already installed jdtls.
        jdtls = { enabled = false },
        java_analyzer = {
          -- a function: Neovim skips a server whose executable is missing, and
          -- root_dir below would never get to download it
          cmd = function(dispatchers, config)
            return vim.lsp.rpc.start({ server.path }, dispatchers, { cwd = config.cmd_cwd, env = config.cmd_env })
          end,
          mason = false,
          filetypes = { "java", "yaml", "jproperties" },
          root_dir = function(bufnr, start)
            local function on_dir(root)
              server.ensure(function()
                start(root)
              end)
            end
            local root = require("config.java_root").find(bufnr)
            if vim.bo[bufnr].filetype == "java" then
              on_dir(root or vim.fs.root(bufnr, ".git") or vim.fs.dirname(vim.api.nvim_buf_get_name(bufnr)))
              return
            end

            if root then
              local name = vim.fs.basename(vim.api.nvim_buf_get_name(bufnr))
              local stem = vim.fn.fnamemodify(name, ":r")
              if
                stem == "application"
                or stem == "bootstrap"
                or stem:match("^application%-.+")
                or stem:match("^bootstrap%-.+")
              then
                on_dir(root)
              end
            end
          end,
          init_options = {
            gradle = { enabled = false },
          },
          before_init = function(params)
            local runtimes = require("config.java_runtimes")
            if runtimes.default then
              params.initializationOptions.jdkHome = runtimes.discover()[runtimes.default]
            end
          end,
        },
      },
    },
  },
  {
    "mfussenegger/nvim-dap",
    opts = function()
      local dap = require("dap")
      dap.adapters.java = { type = "executable", command = server.path, args = { "dap" } }
      dap.configurations.java = {
        {
          type = "java",
          request = "launch",
          name = "Launch main class",
          mainClass = function()
            return vim.fn.input("Main class: ")
          end,
          projectRoot = "${workspaceFolder}",
        },
        {
          type = "java",
          request = "attach",
          name = "Attach to localhost:5005",
          hostName = "127.0.0.1",
          port = 5005,
          projectRoot = "${workspaceFolder}",
        },
      }
    end,
  },
  {
    "jay-babu/mason-nvim-dap.nvim",
    opts = {
      automatic_installation = { exclude = { "javadbg", "javatest" } },
      handlers = { javadbg = function() end, javatest = function() end },
    },
  },
}
