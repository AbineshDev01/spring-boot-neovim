-- Reads YAML and JSON, as far as OpenAPI files use it. Maps remember the order
-- of their keys: `each` goes through them like in the file.

local M = {}

local function map()
  return setmetatable({}, { keys = {} })
end

local function put(target, key, value)
  local keys = getmetatable(target).keys
  if rawget(target, key) == nil then
    table.insert(keys, key)
  end
  target[key] = value
end

--- Goes through a map in the order of the file; null values are vim.NIL.
function M.each(target)
  local keys, i = (getmetatable(target) or {}).keys or vim.fn.sort(vim.tbl_keys(target)), 0
  return function()
    i = i + 1
    if keys[i] ~= nil then
      return keys[i], target[keys[i]]
    end
  end
end

local ESCAPES = { n = "\n", t = "\t", r = "\r", ["0"] = "\0", b = "\b", f = "\f", ["/"] = "/", ["\\"] = "\\", ['"'] = '"', [" "] = " " }

-- The quoted string at `i`: its value and what comes after; nil when it goes
-- on in the next line.
local function quoted(text, i)
  local quote, out, from = text:sub(i, i), {}, i + 1
  while from <= #text do
    local c = text:sub(from, from)
    if c == quote then
      if quote == "'" and text:sub(from + 1, from + 1) == "'" then
        table.insert(out, "'")
        from = from + 2
      else
        return table.concat(out), from + 1
      end
    elseif c == "\\" and quote == '"' then
      local kind = text:sub(from + 1, from + 1)
      local length = ({ x = 2, u = 4, U = 8 })[kind]
      if length then
        local json = kind == "u" and text:match("^\\u[dD][89abAB]%x%x\\u%x%x%x%x", from) -- two halves of one character
        if json then
          table.insert(out, vim.json.decode('"' .. json .. '"'))
          from = from + #json
        else
          table.insert(out, vim.fn.nr2char(tonumber(text:sub(from + 2, from + 1 + length), 16) or 63, true))
          from = from + 2 + length
        end
      else
        table.insert(out, ESCAPES[kind] or kind)
        from = from + 2
      end
    else
      local stop = text:find("[\\'\"]", from) or #text + 1
      stop = stop == from and from + 1 or stop
      table.insert(out, text:sub(from, stop - 1))
      from = stop
    end
  end
end

local function scalar(text)
  if text == "" or text == "~" or text == "null" or text == "Null" or text == "NULL" then
    return vim.NIL
  elseif text == "true" or text == "True" or text == "TRUE" then
    return true
  elseif text == "false" or text == "False" or text == "FALSE" then
    return false
  elseif text:find("^[-+]?%d+$") and #text < 16 and not text:find("^[-+]?0%d") or text:find("^[-+]?%d*%.%d+$") or text:find("^[-+]?%d+%.?%d*[eE][-+]?%d+$") then
    return tonumber(text)
  end
  return text
end

local function without_comment(text)
  if text:find("^#") then
    return ""
  end
  return vim.trim((text:gsub("%s#.*$", "")))
end

-- "key: rest" -> key, rest
local function split_key(text)
  local first = text:sub(1, 1)
  if first == '"' or first == "'" then
    local key, after = quoted(text, 1)
    local rest = key and text:match("^%s*:%s+(.*)$", after) or key and text:match("^%s*:$", after) and ""
    return rest and key, rest
  elseif first == "[" or first == "{" or first == "#" then
    return nil
  end
  local at = text:find(":%s") or text:find(":$")
  if at then
    return vim.trim(text:sub(1, at - 1)), vim.trim(text:sub(at + 1))
  end
end

-- The value of [ … ] and { … } at `i`, and what comes after. Errors with
-- "more" when the text ends before the brackets close.
local function flow(text, i)
  local function skip(at)
    while true do
      at = text:find("%S", at) or error("more", 0)
      if text:sub(at, at) ~= "#" then
        return at
      end
      at = text:find("\n", at, true) or error("more", 0)
    end
  end
  i = skip(i)
  local c = text:sub(i, i)
  if c == '"' or c == "'" then
    local value, after = quoted(text, i)
    if not value then
      error("more", 0)
    end
    return value, after
  elseif c == "[" then
    local list = {}
    i = skip(i + 1)
    while text:sub(i, i) ~= "]" do
      local value
      value, i = flow(text, i)
      table.insert(list, value)
      i = skip(i)
      i = text:sub(i, i) == "," and skip(i + 1) or i
    end
    return list, i + 1
  elseif c == "{" then
    local target = map()
    i = skip(i + 1)
    while text:sub(i, i) ~= "}" do
      local key, value
      key, i = flow(text, i)
      i, value = skip(i), vim.NIL
      if text:sub(i, i) == ":" then
        value, i = flow(text, i + 1)
        i = skip(i)
      end
      put(target, tostring(key), value)
      i = text:sub(i, i) == "," and skip(i + 1) or i
    end
    return target, i + 1
  end
  -- a colon ends a plain key only before a space
  local to = i
  while to <= #text do
    local one = text:sub(to, to)
    if one:find("[,%[%]{}\n]") or one == ":" and text:find("^:[%s,%]}]", to) then
      break
    end
    to = to + 1
  end
  if to == i then
    error("unexpected " .. c, 0)
  end
  return scalar(vim.trim(text:sub(i, to - 1))), to
end

local function document(text)
  local lines = vim.split(text:gsub("^\239\187\191", ""), "\r?\n")
  local at, anchors = 1, {}
  local block

  -- Goes to the next line that is not empty; its indentation and text.
  local function peek()
    while lines[at] and (lines[at]:find("^%s*$") or lines[at]:find("^%s*#") or lines[at]:find("^%-%-%-") or lines[at]:find("^%%")) do
      at = at + 1
    end
    if not lines[at] or lines[at]:find("^%.%.%.") then
      return nil
    end
    local indent, rest = lines[at]:match("^( *)(.-)%s*$")
    if rest:find("^\t") then
      error(("line %d is indented with a tab"):format(at), 0)
    end
    return #indent, rest
  end

  local function block_scalar(style, indent)
    local own = tonumber(style:match("%d"))
    local found, depth = {}, own and indent + own
    while lines[at] do
      local space, rest = lines[at]:match("^( *)(.*)$")
      if rest == "" then
        table.insert(found, "")
      elseif #space <= indent then
        break
      else
        depth = depth or #space
        table.insert(found, lines[at]:sub(depth + 1))
      end
      at = at + 1
    end
    local ends = 0
    while found[#found] == "" do
      table.remove(found)
      ends = ends + 1
    end
    local joined
    if style:find("^>") then
      joined = table.concat(found, "\n"):gsub("([^\n])\n([^\n%s])", "%1 %2"):gsub("\n\n", "\n")
    else
      joined = table.concat(found, "\n")
    end
    return joined .. (style:find("%-") and "" or style:find("%+") and ("\n"):rep(ends + 1) or #found > 0 and "\n" or "")
  end

  -- What stands after a key or a dash; `at` is the next line already.
  local function value(rest, indent, in_map)
    local anchor
    while rest:find("^[&!]") do
      anchor = rest:match("^&(%S+)") or anchor
      rest = vim.trim((rest:gsub("^%S+", "", 1)))
    end
    local result
    if rest == "" or rest:find("^#") then
      local next_indent, next_text = peek()
      if next_indent and (next_indent > indent or in_map and next_indent == indent and next_text:find("^%-%f[%s%z]")) then
        result = block(next_indent)
      else
        result = vim.NIL
      end
    elseif rest:find("^%*") then
      result = anchors[rest:match("^%*(%S+)")] or error("the alias " .. rest .. " is not known", 0)
    elseif rest:find("^[|>][%d+-]*%s*#?.*$") then
      result = block_scalar(rest:match("^[|>][%d+-]*"), indent)
    elseif rest:find("^[%[{\"']") then
      while true do
        local ok, found, after = pcall(flow, rest, 1)
        if ok then
          local left = rest:sub(after)
          if not left:find("^%s*$") and not left:find("^%s*#") then
            error(("line %d is not understood: %s"):format(at - 1, vim.trim(left)), 0)
          end
          result = found
          break
        elseif found ~= "more" or not lines[at] then
          error(("line %d: %s"):format(at - 1, found == "more" and "a bracket or quote does not end" or found), 0)
        end
        rest = rest .. (rest:find("^[\"']") and " " or "\n") .. vim.trim(lines[at])
        at = at + 1
      end
    else
      rest = without_comment(rest)
      while true do
        local next_indent, next_text = peek()
        if not next_indent or next_indent <= indent then
          break
        end
        rest = rest .. " " .. without_comment(next_text)
        at = at + 1
      end
      result = scalar(rest)
    end
    if anchor then
      anchors[anchor] = result
    end
    return result
  end

  function block(indent)
    local _, first = peek()
    if first:find("^%-%f[%s%z]") or first == "-" then
      local list = {}
      while true do
        local here, text_ = peek()
        if here ~= indent or not (text_:find("^%-%s") or text_ == "-") then
          return list
        end
        local space, rest = text_:match("^%-(%s*)(.*)$")
        if rest ~= "" and (split_key(rest) or rest:find("^%-%s")) then
          -- the item starts a map or list of its own in this line
          local inner = indent + 1 + #space
          lines[at] = (" "):rep(inner) .. rest
          table.insert(list, block(inner))
        else
          at = at + 1
          table.insert(list, value(rest, indent))
        end
      end
    elseif not split_key(first) and not first:find("^%?%s") then
      at = at + 1
      return value(first, indent - 1)
    end
    local target = map()
    while true do
      local here, text_ = peek()
      if not here or here < indent then
        return target
      end
      local key, rest = split_key(text_)
      local long = text_:match("^%?%s+(.+)$")
      if long and here == indent then
        -- "? key" and ": value" in lines of their own
        at = at + 1
        local below, answer = peek()
        key = long:find("^[\"']") and quoted(long, 1) or without_comment(long)
        rest = below == indent and answer:match("^:%s*(.*)$")
        if rest and split_key(rest) then
          lines[at] = (" "):rep(indent + 2) .. rest
          at, rest = at - 1, ""
        end
      end
      if here > indent or not key or not rest then
        error(("line %d is not understood: %s"):format(at, text_), 0)
      end
      at = at + 1
      local found = value(rest, indent, true)
      if key == "<<" and type(found) == "table" then
        for name, inherited in M.each(found) do
          if rawget(target, name) == nil then
            put(target, name, inherited)
          end
        end
      else
        put(target, key, found)
      end
    end
  end

  local indent = peek()
  if not indent then
    return nil
  end
  local result = block(indent)
  if peek() then
    error(("line %d is not understood"):format(at), 0)
  end
  return result
end

--- The value of a document; nil and why when it cannot be read.
function M.parse(text)
  local ok, result = pcall(document, text)
  if not ok then
    return nil, tostring(result)
  end
  return result
end

--- `value` as JSON text, with the keys in their order.
function M.json(value)
  if type(value) ~= "table" or value == vim.NIL then
    return vim.json.encode(value)
  elseif (getmetatable(value) or {}).keys then
    local parts = {}
    for key, item in M.each(value) do
      table.insert(parts, vim.json.encode(key) .. ":" .. M.json(item))
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return "[" .. table.concat(vim.tbl_map(M.json, value), ",") .. "]"
end

M.map, M.put = map, put

return M
