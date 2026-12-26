-- The database window, SQL consoles and result grid (:Database etc.). The
-- implementation lives in lua/config/database/; it is only loaded when one of
-- the commands is used or a .sql file is opened.
local function command(name, action, desc)
  vim.api.nvim_create_user_command(name, action, { desc = desc })
end

return {
  {
    -- not a plugin: a second `init` for nvim-lspconfig would replace the one in spring-boot-run.lua
    name = "database",
    dir = vim.fn.stdpath("config"),
    virtual = true,
    init = function()
      command("Database", function()
        require("config.database.tree").toggle()
      end, "Toggle the database window")
      command("DatabaseConsole", function()
        require("config.database.console").open(require("config.database").context())
      end, "SQL console of the active data source")
      command("DatabaseResults", function()
        require("config.database.grid").open(true)
      end, "Show the last query results")
      command("DatabaseHistory", function()
        require("config.database.console").history(require("config.database").context())
      end, "Pick a statement that ran before")
      command("DatabaseRunQuery", function()
        require("config.database.java_query").run_query()
      end, "Run the native @Query at the cursor")
      command("DatabaseTable", function()
        require("config.database.java_query").open_table()
      end, "Show the data of the @Entity at the cursor")
      vim.api.nvim_create_autocmd("FileType", {
        pattern = "sql",
        callback = function(event)
          require("config.database.console").attach(event.buf)
        end,
      })
    end,
    keys = {
      { "<leader>D", "<cmd>Database<cr>", desc = "Database window" },
      -- the same once which-key shows the group
      { "<leader>DD", "<cmd>Database<cr>", desc = "Toggle the window" },
      { "<leader>Dc", "<cmd>DatabaseConsole<cr>", desc = "SQL console" },
      { "<leader>Dr", "<cmd>DatabaseResults<cr>", desc = "Query results" },
      { "<leader>Dh", "<cmd>DatabaseHistory<cr>", desc = "Query history" },
      { "<leader>Dq", "<cmd>DatabaseRunQuery<cr>", desc = "Run the @Query here", ft = "java" },
      { "<leader>Dt", "<cmd>DatabaseTable<cr>", desc = "Data of the @Entity here", ft = "java" },
    },
  },
  {
    "folke/which-key.nvim",
    optional = true,
    opts = { spec = { { "<leader>D", group = "database" } } },
  },
  {
    "saghen/blink.cmp",
    optional = true,
    opts = {
      sources = {
        per_filetype = { sql = { inherit_defaults = true, "database" } },
        providers = { database = { name = "Database", module = "config.database.completion", score_offset = 10 } },
      },
    },
  },
}
