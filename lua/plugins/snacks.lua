return {
  "folke/snacks.nvim",
  opts = {
    picker = {
      sources = {
        -- dotfiles visible by default; H still toggles them
        explorer = { hidden = true },
        files = { hidden = true },
      },
    },
  },
}
