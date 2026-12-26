-- The floating windows of the result grid: the full value of a cell, a cell
-- being edited, the statements to confirm before it runs, and the list of keys.

local literal = require("config.database.literal")

local M = {}

local function open(lines, title, footer, min_width)
  local width = min_width or 20
  for _, line in ipairs(lines) do
    width = math.max(width, vim.api.nvim_strwidth(line) + 1)
  end
  width = math.min(math.max(width, #title + 4, vim.api.nvim_strwidth(footer) + 4), math.floor(vim.o.columns * 0.8))
  local height = 0
  for _, line in ipairs(lines) do
    height = height + math.max(1, math.ceil(vim.api.nvim_strwidth(line) / width))
  end
  height = math.max(1, math.min(height, math.floor(vim.o.lines * 0.7)))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    border = "rounded",
    style = "minimal",
    title = " " .. title .. " ",
    footer = " " .. footer .. " ",
  })
  vim.wo[win].wrap = true
  vim.wo[win].conceallevel = 0 -- else the quotes of JSON are hidden
  local function close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  for _, key in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", key, close, { buffer = buf, nowait = true })
  end
  return buf, close
end

local function title(column, value)
  return ("%s: %s"):format(column.name, type(value) == "table" and value.type or column.type)
end

local OPENING = { ["{"] = "}", ["["] = "]" }

--- `text` indented if it is JSON or a Mongo document, else nil. Works on the text, as decoding
--- would change numbers and the order of keys.
function M.pretty_json(text)
  local first = text:match("^%s*([{%[])")
  if not first or not literal.parse_all(text) then
    return nil
  end
  local out, depth, at = {}, 0, 1
  local function newline()
    table.insert(out, "\n" .. ("  "):rep(depth))
  end
  while at <= #text do
    local char = text:sub(at, at)
    if char == '"' then
      local to = at + 1
      while text:sub(to, to) ~= '"' do
        to = to + (text:sub(to, to) == "\\" and 2 or 1)
      end
      table.insert(out, text:sub(at, to))
      at = to
    elseif OPENING[char] then
      table.insert(out, char)
      local empty = text:match("^%s*()%" .. OPENING[char], at + 1)
      if empty then
        table.insert(out, OPENING[char])
        at = empty
      else
        depth = depth + 1
        newline()
      end
    elseif char == "}" or char == "]" then
      depth = depth - 1
      newline()
      table.insert(out, char)
    elseif char == "," then
      table.insert(out, char)
      newline()
    elseif char == ":" then
      table.insert(out, ": ")
    elseif not char:find("%s") then
      table.insert(out, char)
    end
    at = at + 1
  end
  return table.concat(out)
end

--- Shows a value in full, highlighted as `syntax` if given.
function M.show(column, value, syntax)
  local text = type(value) == "table" and value.text or value
  local footer = "q closes"
  if type(value) == "table" then
    local unit = value.binary and "bytes" or "characters"
    footer = ("%d %s%s, q closes"):format(value.size, unit, #text < value.size and ", only the start is shown" or "")
  end
  local json = M.pretty_json(text)
  local buf = open(vim.split(json or text, "\r?\n"), title(column, value), footer)
  vim.bo[buf].syntax = json and "json" or syntax or ""
  vim.bo[buf].modifiable = false
end

--- Lets the user edit a value; `on_done(text)` when accepted.
function M.edit(column, value, on_done)
  local text = type(value) == "string" and value or type(value) == "table" and value.text or ""
  local lines = vim.split(text, "\n")
  local several = #lines > 1
  local footer = (several and "<C-s>" or "<CR>") .. " accepts, <Esc> <Esc> cancels"
  local buf, close = open(lines, title(column, value), footer, 50)
  local function accept()
    local result = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    vim.cmd.stopinsert()
    close()
    on_done(result)
  end
  vim.b[buf].completion = false -- no completion popup taking the <CR>
  vim.keymap.set({ "n", "i" }, "<C-s>", accept, { buffer = buf })
  vim.keymap.set(several and "n" or { "n", "i" }, "<CR>", accept, { buffer = buf })
  vim.cmd("startinsert!")
end

--- Shows the statements that are about to run; `on_yes()` when confirmed.
function M.confirm(statements, heading, on_yes, syntax)
  local lines = vim.split(table.concat(statements, "\n"), "\n")
  local buf, close = open(lines, heading, "<CR> runs it, q cancels")
  vim.bo[buf].syntax = syntax == "mongodb" and "javascript" or syntax or ""
  vim.bo[buf].modifiable = false
  vim.keymap.set("n", "<CR>", function()
    close()
    on_yes()
  end, { buffer = buf, nowait = true })
end

--- Lists `keys`: { key, action, description } each.
function M.help(keys)
  local lines = {}
  for _, key in ipairs(keys) do
    table.insert(lines, (" %-8s %s"):format(key[1], key[3]))
  end
  local buf = open(lines, "Keys", "q closes", 40)
  vim.bo[buf].modifiable = false
end

return M
