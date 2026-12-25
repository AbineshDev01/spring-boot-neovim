-- bootstrap lazy.nvim, LazyVim and your plugins
if vim.fn.has("nvim-0.13") == 0 then
  vim.api.nvim_echo({ { "This configuration needs Neovim 0.13 or newer.\n", "ErrorMsg" } }, true, {})
  return
end
require("config.lazy")
