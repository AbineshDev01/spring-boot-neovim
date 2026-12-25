-- lua/plugins/xml.lua
-- With the lemminx-maven jars in place (optional) pom.xml gets Maven
-- completion; otherwise Mason's plain lemminx is used.
local lemminx_home = vim.fn.stdpath("data") .. "/lemminx-maven"
local jars = { lemminx_home .. "/lemminx-uber.jar", lemminx_home .. "/lemminx-maven-uber.jar" }
local maven_support = nil
if vim.uv.fs_stat(jars[1]) and vim.uv.fs_stat(jars[2]) then
  maven_support = { "java", "-cp", table.concat(jars, ":"), "org.eclipse.lemminx.XMLServerLauncher" }
end

return {
  {
    "neovim/nvim-lspconfig",
    ---@class PluginLspOpts
    opts = {
      servers = {
        lemminx = {
          cmd = maven_support,
          settings = {
            xml = {
              format = {
                enabled = true,
                splitAttributes = false,
                maxLineWidth = 120,
              },
              completion = { autoCloseTags = true },
              validation = { enabled = true, schema = true },
            },
          },
        },
      },
    },
  },
}
