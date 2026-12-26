-- What the dialogs are made of: floating panes, and rows of label and value.

local M = {}

local ns = vim.api.nvim_create_namespace("spring-boot-configs")
local LABEL_WIDTH = 20

--- `marks`: { line, first byte, last byte, highlight group }
function M.set_lines(buf, lines, marks)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(buf, ns, mark[1] - 1, mark[2], { end_col = mark[3], hl_group = mark[4] })
  end
end

--- Shows rows: { label, value, placeholder, note, group = highlight of the
--- label, edit }. A row that cannot be edited is dimmed.
function M.set_rows(buf, rows)
  local lines, marks = {}, {}
  for i, row in ipairs(rows) do
    local label = " " .. row.label .. (" "):rep(LABEL_WIDTH - vim.fn.strdisplaywidth(row.label)) .. " "
    local value = (row.value ~= "" and row.value or row.placeholder or ""):gsub("\n", " ")
    lines[i] = label .. value
    table.insert(marks, { i, 0, #label, row.group or "Function" })
    if row.value == "" or not row.edit then
      table.insert(marks, { i, #label, #lines[i], row.warn and "DiagnosticWarn" or "Comment" })
    end
    if row.note then
      local from = #lines[i]
      lines[i] = lines[i] .. "   " .. row.note
      table.insert(marks, { i, from, #lines[i], "Comment" })
    end
  end
  M.set_lines(buf, lines, marks)
end

--- Opens a floating pane; `on_closed(win)` comes when its window goes away.
function M.pane(opts)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = opts.filetype
  local win = vim.api.nvim_open_win(buf, opts.focus, {
    relative = "editor",
    row = opts.row,
    col = opts.col,
    width = opts.width,
    height = opts.height,
    style = "minimal",
    border = "rounded",
    title = opts.title,
    footer = opts.footer,
  })
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      vim.schedule(function()
        opts.on_closed(win)
      end)
    end,
  })
  return { buf = buf, win = win }
end

function M.map(buf, maps)
  for keys, fn in pairs(maps) do
    vim.keymap.set("n", keys, fn, { buffer = buf, silent = true, nowait = true })
  end
end

return M
