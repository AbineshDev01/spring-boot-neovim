-- Just enough Java to find annotations and what is in them.

local M = {}

local ESCAPES = { n = "\n", t = "\t", r = "\r", b = "\b", f = "\f", s = " ", ["\n"] = "" }

local function unescape(text)
  text = text:gsub("\\u+(%x%x%x%x)", function(hex)
    return vim.fn.nr2char(tonumber(hex, 16), true)
  end)
  return (text:gsub("\\(.)", function(char)
    return ESCAPES[char] or char
  end))
end

-- The value of a text block: common indentation and trailing spaces go.
local function text_block(raw)
  local lines = vim.split(raw:gsub("^[^\n]*\n", "", 1), "\n")
  local indent = math.huge
  for i, line in ipairs(lines) do
    if line:find("%S") or i == #lines then -- the closing quotes count
      indent = math.min(indent, #line:match("^%s*"))
    end
  end
  for i, line in ipairs(lines) do
    lines[i] = line:sub(indent + 1):gsub("%s+$", "")
  end
  return unescape(table.concat(lines, "\n"))
end

--- Tokens without comments: { kind = "word" | "string" | "op", text, value of a
-- string, from, to }.
function M.tokens(text)
  local tokens, at = {}, 1
  while true do
    at = text:find("%S", at)
    if not at then
      return tokens
    end
    local kind, to, value = "op", at, nil
    if text:find("^//", at) then
      kind, to = nil, (text:find("\n", at, true) or #text)
    elseif text:find("^/%*", at) then
      kind, to = nil, select(2, text:find("*/", at + 2, true)) or #text
    elseif text:find('^"""', at) then
      local close = at + 3
      while close <= #text and text:sub(close, close + 2) ~= '"""' do
        close = close + (text:sub(close, close) == "\\" and 2 or 1)
      end
      kind, to = "string", close + 2
      value = text_block(text:sub(at + 3, close - 1))
    elseif text:find("^[\"']", at) then
      local quote, close = text:sub(at, at), at + 1
      while close <= #text and text:sub(close, close) ~= quote do
        close = close + (text:sub(close, close) == "\\" and 2 or 1)
      end
      kind, to = quote == '"' and "string" or "op", close
      value = unescape(text:sub(at + 1, close - 1))
    elseif text:find("^[%w_$]", at) then
      kind, to = "word", select(2, text:find("^[%w_$]+", at))
    end
    if kind then
      table.insert(tokens, { kind = kind, text = text:sub(at, to), value = value, from = at, to = to })
    end
    at = to + 1
  end
end

local BRACKETS = { ["("] = 1, ["{"] = 1, ["["] = 1, [")"] = -1, ["}"] = -1, ["]"] = -1 }

-- The index of the bracket closing the one at `open`.
local function closing(tokens, open)
  local depth = 0
  for i = open, #tokens do
    depth = depth + (tokens[i].kind == "op" and BRACKETS[tokens[i].text] or 0)
    if depth == 0 then
      return i
    end
  end
  return #tokens
end

--- The arguments of the annotation whose name is at `i`, by name: lists of
-- tokens. Also the index of its last token.
function M.annotation(tokens, i)
  local arguments = {}
  if not tokens[i + 1] or tokens[i + 1].text ~= "(" then
    return arguments, i
  end
  local close = closing(tokens, i + 1)
  local at = i + 2
  while at < close do
    local name = "value"
    if tokens[at + 1].text == "=" then
      name, at = tokens[at].text, at + 2
    end
    local parts = {}
    while at < close and tokens[at].text ~= "," do
      local to = BRACKETS[tokens[at].text] == 1 and tokens[at].kind == "op" and closing(tokens, at) or at
      vim.list_extend(parts, tokens, at, to)
      at = to + 1
    end
    arguments[name] = parts
    at = at + 1
  end
  return arguments, close
end

--- A concatenation of string literals; nil when something else is in there.
function M.constant(parts)
  local text = ""
  for i, part in ipairs(parts or {}) do
    if part.kind == "string" then
      text = text .. part.value
    elseif not (part.text == "+" or part.text == "(" or part.text == ")") or i == 1 and part.text == "+" then
      return nil, part.text
    end
  end
  return parts and text
end

--- Tokens of the current buffer, and the cursor as a 1-based offset.
function M.read_buffer()
  local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  local cursor = vim.api.nvim_win_get_cursor(0)
  return M.tokens(text), vim.api.nvim_buf_get_offset(0, cursor[1] - 1) + cursor[2] + 1, text
end

--- Where the method behind an annotation ends: its ; or body.
function M.declaration_end(tokens, i)
  while tokens[i] do
    if tokens[i].text == "(" then
      i = closing(tokens, i)
    elseif tokens[i].text == "{" then
      return closing(tokens, i)
    elseif tokens[i].text == ";" then
      return i
    end
    i = i + 1
  end
  return #tokens
end

--- The annotation called one of `names` that is at the cursor, or whose method is:
--- its name, its arguments and the text of the buffer.
function M.annotation_at_cursor(names)
  local tokens, cursor, text = M.read_buffer()
  for i, token in ipairs(tokens) do
    if names[token.text] and token.kind == "word" and i > 1 then
      local start = i - 1
      while start > 1 and (tokens[start].text == "." or tokens[start].kind == "word") do -- fully qualified
        start = start - 1
      end
      if tokens[start].text == "@" then
        local arguments, last = M.annotation(tokens, i)
        local over = tokens[M.declaration_end(tokens, last + 1)].to
        if tokens[start].from <= cursor and cursor <= over then
          return token.text, arguments, text
        end
      end
    end
  end
end

return M
