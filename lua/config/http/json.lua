-- Indents JSON text without changing it otherwise: vim.json would lose the
-- order of the keys and the digits of long numbers.

local M = {}

--- The lines of `text`; nil when it is not JSON.
function M.format(text)
  if not text:find("^%s*[%[{]") or not pcall(vim.json.decode, text) then
    return nil
  end
  local out, depth, i = {}, 0, 1
  local function newline()
    table.insert(out, "\n" .. ("  "):rep(depth))
  end
  while i <= #text do
    local c = text:sub(i, i)
    if c == '"' then
      local j = i + 1
      while text:sub(j, j) ~= '"' do
        j = j + (text:sub(j, j) == "\\" and 2 or 1)
      end
      table.insert(out, text:sub(i, j))
      i = j
    elseif c == "{" or c == "[" then
      local close, after = text:match("^%s*([%]}])()", i + 1)
      if close then
        table.insert(out, c .. close)
        i = after - 1
      else
        depth = depth + 1
        table.insert(out, c)
        newline()
      end
    elseif c == "}" or c == "]" then
      depth = depth - 1
      newline()
      table.insert(out, c)
    elseif c == "," then
      table.insert(out, c)
      newline()
    elseif c == ":" then
      table.insert(out, ": ")
    elseif not c:find("%s") then
      local word = text:match("^[^%s,:%]}]+", i)
      table.insert(out, word)
      i = i + #word - 1
    end
    i = i + 1
  end
  return vim.split(table.concat(out), "\n")
end

return M
