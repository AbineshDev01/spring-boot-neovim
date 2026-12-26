-- ▶ next to every request of a .http buffer, and how it went last.

local file = require("config.http.file")

local M = {}

local icons = vim.api.nvim_create_namespace("http-run")
local results = vim.api.nvim_create_namespace("http-result")

vim.api.nvim_set_hl(0, "HttpRun", { link = "DiagnosticOk", default = true })

function M.draw(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, icons, 0, -1)
  for _, request in ipairs(file.requests(vim.api.nvim_buf_get_lines(buf, 0, -1, false))) do
    vim.api.nvim_buf_set_extmark(buf, icons, request.line - 1, 0, { sign_text = "▶", sign_hl_group = "HttpRun", priority = 5 })
  end
end

--- Remembers the place of the request at `line`; `set(text, group)` shows how
--- it is going, also after the text around it moved.
function M.result(buf, line)
  vim.api.nvim_buf_clear_namespace(buf, results, line - 1, line)
  local id = vim.api.nvim_buf_set_extmark(buf, results, line - 1, 0, {})
  return function(text, group)
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local at = vim.api.nvim_buf_get_extmark_by_id(buf, results, id, {})
    if at[1] then
      vim.api.nvim_buf_set_extmark(buf, results, at[1], 0, { id = id, virt_text = { { text, group } }, virt_text_pos = "eol" })
    end
  end
end

return M
