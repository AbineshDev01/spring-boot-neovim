-- One floating form for all refactorings: rows of label and value.

local form = require("config.spring_run.form")

local M = {}

--- opts: { title, rows = fn() -> rows, submit = fn(), add = fn()? }. A row is
--- { label, value, placeholder, note, group, edit, remove, move = fn(step) };
--- the functions run in a coroutine and the rows are drawn again afterwards.
--- Returns the dialog, with `close()` and `render()`.
function M.open(opts)
  local dialog = { origin = vim.api.nvim_get_current_win() }
  local rows
  local width = math.min(110, vim.o.columns - 6)
  local height = math.min(math.max(#opts.rows() + 1, 8), vim.o.lines - 8)
  local footer = " <CR> edit  p preview  q close "
  if opts.add then
    footer = " <CR> edit  a add  x remove  J/K move  p preview  q close "
  end
  local pane
  pane = form.pane({
    focus = true,
    filetype = "java-refactor",
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    title = " " .. opts.title .. " ",
    footer = footer,
    on_closed = function()
      dialog.closed = true
    end,
  })
  dialog.win, dialog.buf = pane.win, pane.buf

  function dialog.render()
    if not vim.api.nvim_buf_is_valid(pane.buf) then
      return
    end
    rows = opts.rows()
    form.set_rows(pane.buf, rows)
  end

  function dialog.close()
    if vim.api.nvim_win_is_valid(pane.win) then
      vim.api.nvim_win_close(pane.win, true)
    end
    if vim.api.nvim_win_is_valid(dialog.origin) then
      vim.api.nvim_set_current_win(dialog.origin)
    end
  end

  local function on_row(name, ...)
    local args = { ... }
    return function()
      local line = vim.api.nvim_win_get_cursor(pane.win)[1]
      local action = rows[line] and rows[line][name]
      if action then
        coroutine.wrap(function()
          local to = action(unpack(args))
          dialog.render()
          if to and vim.api.nvim_win_is_valid(pane.win) then
            pcall(vim.api.nvim_win_set_cursor, pane.win, { line + to, 0 })
          end
        end)()
      end
    end
  end
  local function run(fn)
    return function()
      if fn then
        coroutine.wrap(function()
          fn()
          dialog.render()
        end)()
      end
    end
  end
  form.map(pane.buf, {
    ["<CR>"] = on_row("edit"),
    ["<Space>"] = on_row("edit"),
    ["<2-LeftMouse>"] = on_row("edit"),
    x = on_row("remove"),
    J = on_row("move", 1),
    K = on_row("move", -1),
    a = run(opts.add),
    p = run(opts.submit),
    q = dialog.close,
    ["<Esc>"] = dialog.close,
  })
  dialog.render()
  return dialog
end

return M
