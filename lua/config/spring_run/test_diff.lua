-- Expected vs actual of a failed assertion, as a vim diff in its own tab.

local M = {}

local function side(name, path)
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.fn.readfile(path))
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modifiable = false
  vim.wo[0][0].winbar = " " .. name
  vim.cmd("diffthis")
  return buf
end

--- `base`: path of the recorded values without .expected / .actual.
function M.open(base)
  if not (vim.uv.fs_stat(base .. ".expected") and vim.uv.fs_stat(base .. ".actual")) then
    vim.notify("The recorded values are gone", vim.log.levels.INFO)
    return
  end
  local origin = vim.api.nvim_get_current_tabpage()
  vim.cmd("tabnew")
  local tab = vim.api.nvim_get_current_tabpage()
  local buffers = { side("Expected", base .. ".expected") }
  vim.cmd("rightbelow vnew")
  buffers[2] = side("Actual", base .. ".actual")
  for _, buf in ipairs(buffers) do
    vim.keymap.set("n", "q", function()
      vim.cmd("tabclose " .. vim.api.nvim_tabpage_get_number(tab))
      if vim.api.nvim_tabpage_is_valid(origin) then
        vim.api.nvim_set_current_tabpage(origin)
      end
    end, { buffer = buf, silent = true, nowait = true, desc = "Close the diff" })
  end
end

return M
