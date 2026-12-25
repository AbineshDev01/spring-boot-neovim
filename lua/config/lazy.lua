-- lazy.nvim and LazyVim are cloned here, at their versions in lazy-lock.json.
-- Were LazyVim left to lazy.nvim, the first start would drop the locked
-- versions of all plugins that only LazyVim's specs mention.
local plugins = vim.fn.stdpath("data") .. "/lazy"
local lockfile = io.open(vim.fn.stdpath("config") .. "/lazy-lock.json", "r")
local lock = lockfile and vim.json.decode(lockfile:read("*a")) or {}
if lockfile then
  lockfile:close()
end

local function bootstrap(name, repo)
  local path = plugins .. "/" .. name
  if vim.uv.fs_stat(path) then
    return
  end
  local commit = lock[name] and lock[name].commit or "HEAD"
  local out = vim.fn.system({ "git", "clone", "--filter=blob:none", "https://github.com/" .. repo .. ".git", path })
  if vim.v.shell_error == 0 then
    out = vim.fn.system({ "git", "-C", path, "checkout", "--quiet", "--detach", commit })
  end
  if vim.v.shell_error ~= 0 then
    vim.fn.delete(path, "rf")
    vim.api.nvim_echo({
      { "Failed to install " .. name .. ":\n", "ErrorMsg" },
      { out, "WarningMsg" },
      { "\nPress any key to exit..." },
    }, true, {})
    vim.fn.getchar()
    os.exit(1)
  end
end

bootstrap("lazy.nvim", "folke/lazy.nvim")
bootstrap("LazyVim", "LazyVim/LazyVim")
vim.opt.rtp:prepend(plugins .. "/lazy.nvim")

require("lazy").setup({
  spec = {
    -- add LazyVim and import its plugins
    { "LazyVim/LazyVim", import = "lazyvim.plugins" },
    -- import/override with your plugins
    { import = "plugins" },
  },
  defaults = {
    -- By default, only LazyVim plugins will be lazy-loaded. Your custom plugins will load during startup.
    -- If you know what you're doing, you can set this to `true` to have all your custom plugins lazy-loaded by default.
    lazy = false,
    -- It's recommended to leave version=false for now, since a lot the plugin that support versioning,
    -- have outdated releases, which may break your Neovim install.
    version = false, -- always use the latest git commit
    -- version = "*", -- try installing the latest stable version for plugins that support semver
  },
  install = { colorscheme = { "tokyonight", "habamax" } },
  checker = {
    enabled = true, -- check for plugin updates periodically
    notify = false, -- notify on update
  }, -- automatically check for plugin updates
  performance = {
    rtp = {
      -- disable some rtp plugins
      disabled_plugins = {
        "gzip",
        -- "matchit",
        -- "matchparen",
        -- "netrwPlugin",
        "tarPlugin",
        "tohtml",
        "tutor",
        "zipPlugin",
      },
    },
  },
})
