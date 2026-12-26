-- JSONPath on JSON text. Results are pieces of that text, so the order of keys
-- and long numbers stay as they are.

local M = {}

-- { kind, from, to, keys = {}, items = {} } for the value at `i`; objects have
-- keys and items, arrays items.
local function parse(text, i)
  i = text:find("%S", i) or error("the JSON ends too early", 0)
  local c = text:sub(i, i)
  if c == '"' then
    local j = i + 1
    while true do
      local at = text:find('["\\]', j) or error("a string does not end", 0)
      if text:sub(at, at) == '"' then
        return { kind = "string", from = i, to = at }
      end
      j = at + 2
    end
  elseif c == "{" or c == "[" then
    local node = { kind = c == "{" and "object" or "array", from = i, items = {}, keys = c == "{" and {} or nil }
    local close = c == "{" and "}" or "]"
    i = text:find("%S", i + 1) or error("the JSON ends too early", 0)
    if text:sub(i, i) == close then
      node.to = i
      return node
    end
    while true do
      if node.keys then
        local key = parse(text, i)
        if key.kind ~= "string" then
          error("a key is not a string", 0)
        end
        table.insert(node.keys, vim.json.decode(text:sub(key.from, key.to)))
        i = text:match("^%s*:()", key.to + 1) or error("a colon is missing", 0)
      end
      local item = parse(text, i)
      table.insert(node.items, item)
      local mark
      mark, i = text:match("^%s*([,%]}])()", item.to + 1)
      if mark == close then
        node.to = i - 1
        return node
      elseif mark ~= "," then
        error("a comma is missing", 0)
      end
    end
  end
  local to = select(2, text:find("^[%w.+-]+", i))
  local word = to and text:sub(i, to)
  if not word or not (tonumber(word) or word == "true" or word == "false" or word == "null") then
    error("this is not JSON", 0)
  end
  return { kind = "other", from = i, to = to }
end

local function child(node, key)
  if node.kind == "object" then
    for i = #node.keys, 1, -1 do
      if node.keys[i] == key then
        return node.items[i]
      end
    end
  elseif node.kind == "array" and type(key) == "number" then
    return node.items[key < 0 and #node.items + key + 1 or key + 1]
  end
end

local function descendants(node, found)
  table.insert(found, node)
  for _, item in ipairs(node.items or {}) do
    descendants(item, found)
  end
  return found
end

local compile

-- The value of one side of a comparison for the element `node`.
local function operand(text)
  text = vim.trim(text)
  local path = text:match("^@(.*)$")
  if path then
    local steps = compile(path)
    return function(node, source)
      local found = M.walk({ node }, steps, source)
      if found[1] and found[1].count then
        return found[1].count
      end
      if #found == 0 then
        return nil
      elseif found[1].kind == "object" or found[1].kind == "array" then
        return found[1]
      end
      return vim.json.decode(source:sub(found[1].from, found[1].to))
    end
  end
  local quoted = text:match("^'(.*)'$") or text:match('^"(.*)"$')
  local value = quoted
  if not quoted then
    local ok, decoded = pcall(vim.json.decode, text)
    if not ok then
      error("not understood in a filter: " .. text, 0)
    end
    value = decoded
  end
  return function()
    return value
  end
end

-- Splits at `mark` outside of quotes and parentheses.
local function split(text, mark)
  local parts, depth, quote, from, i = {}, 0, nil, 1, 1
  while i <= #text do
    local c = text:sub(i, i)
    if quote then
      quote = c ~= quote and quote or nil
    elseif c == "'" or c == '"' then
      quote = c
    elseif c == "(" or c == "[" then
      depth = depth + 1
    elseif c == ")" or c == "]" then
      depth = depth - 1
    elseif depth == 0 and text:sub(i, i + #mark - 1) == mark then
      table.insert(parts, text:sub(from, i - 1))
      i = i + #mark - 1
      from = i + 1
    end
    i = i + 1
  end
  table.insert(parts, text:sub(from))
  return parts
end

local COMPARE = {
  ["=="] = function(a, b) return a == b end,
  ["!="] = function(a, b) return a ~= b end,
  ["<="] = function(a, b) return a <= b end,
  [">="] = function(a, b) return a >= b end,
  ["<"] = function(a, b) return a < b end,
  [">"] = function(a, b) return a > b end,
}

-- A test like `@.price < 10 && @.name`: a function(node, source).
local function condition(text)
  text = vim.trim(text)
  for _, mark in ipairs({ "||", "&&" }) do
    local parts = split(text, mark)
    if #parts > 1 then
      local tests = vim.tbl_map(condition, parts)
      return function(node, source)
        for _, test in ipairs(tests) do
          if test(node, source) == (mark == "||") then
            return mark == "||"
          end
        end
        return mark == "&&"
      end
    end
  end
  if text:sub(1, 1) == "!" then
    local test = condition(text:sub(2))
    return function(node, source)
      return not test(node, source)
    end
  elseif text:find("^%(") and text:match("^%b()$") then
    return condition(text:sub(2, -2))
  end
  for _, mark in ipairs({ "==", "!=", "<=", ">=", "<", ">" }) do
    local parts = split(text, mark)
    if #parts == 2 then
      local left, right = operand(parts[1]), operand(parts[2])
      return function(node, source)
        local a, b = left(node, source), right(node, source)
        if mark ~= "==" and mark ~= "!=" and (type(a) ~= type(b) or (type(a) ~= "number" and type(a) ~= "string")) then
          return false
        end
        return COMPARE[mark](a, b)
      end
    end
  end
  local value = operand(text)
  return function(node, source)
    return value(node, source) ~= nil
  end
end

-- What stands in brackets: a function(node, source) that returns nodes, and
-- whether it can only be one.
local function selector(text)
  text = vim.trim(text)
  if text == "*" then
    return function(node)
      return node.items or {}
    end
  elseif text:find("^%?") then
    local test = condition(text:sub(2))
    return function(node, source)
      return vim.tbl_filter(function(item)
        return test(item, source)
      end, node.items or {})
    end
  elseif text:find("^%-?%d*:%-?%d*$") then
    local first, last = text:match("^(%-?%d*):(%-?%d*)$")
    return function(node)
      if node.kind ~= "array" then
        return {}
      end
      local function place(value, default)
        value = tonumber(value) or default
        return math.min(value < 0 and math.max(value + #node.items, 0) or value, #node.items)
      end
      return vim.list_slice(node.items, place(first, 0) + 1, place(last, #node.items))
    end
  end
  local keys = vim.tbl_map(function(part)
    part = vim.trim(part)
    local key = part:match("^'(.*)'$") or part:match('^"(.*)"$') or tonumber(part)
    return key or error("not understood: [" .. text .. "]", 0)
  end, split(text, ","))
  return function(node)
    local found = {}
    for _, key in ipairs(keys) do
      found[#found + 1] = child(node, key)
    end
    return found
  end, #keys == 1
end

-- The steps of a path without its `$`: { { deep, select } }, definite when it
-- can only find one value.
function compile(path)
  local steps, i = { definite = true }, 1
  while i <= #path do
    local deep = path:sub(i, i + 1) == ".."
    local select_, one, after
    i = i + (deep and 2 or path:sub(i, i) == "." and 1 or 0)
    if path:sub(i, i) == "[" then
      -- to the bracket that closes it, not one in quotes
      local depth, quote = 0, nil
      for j = i, #path do
        local c = path:sub(j, j)
        if quote then
          quote = c ~= quote and quote or nil
        elseif c == "'" or c == '"' then
          quote = c
        elseif c == "[" then
          depth = depth + 1
        elseif c == "]" then
          depth = depth - 1
          if depth == 0 then
            after = j + 1
            break
          end
        end
      end
      if not after then
        error("a ] is missing", 0)
      end
      select_, one = selector(path:sub(i + 1, after - 2))
    elseif path:find("^length%(%)", i) then
      select_, one, after = "length", true, i + 8
    else
      local key
      key, after = path:match("^([^.%[%s]+)()", i)
      if not key then
        error("not understood: " .. path:sub(i), 0)
      end
      if key == "*" then
        select_ = selector("*")
      else
        select_, one = function(node)
          return { node.kind == "object" and child(node, key) or nil }
        end, true
      end
    end
    steps.definite = steps.definite and one and not deep
    table.insert(steps, { deep = deep, select = select_ })
    i = after
  end
  return steps
end

function M.walk(nodes, steps, source)
  for _, step in ipairs(steps) do
    local found = {}
    for _, node in ipairs(nodes) do
      if step.select == "length" then
        table.insert(found, { kind = "count", count = #(node.items or {}) })
      else
        for _, one in ipairs(step.deep and descendants(node, {}) or { node }) do
          vim.list_extend(found, step.select(one, source))
        end
      end
    end
    nodes = found
  end
  return nodes
end

--- What `path` finds in the JSON `text`: a list of JSON texts, and whether the
--- path can only find one value. nil and why when one is not understood.
function M.query(text, path)
  local ok, found, definite = pcall(function()
    local steps = compile((vim.trim(path):gsub("^%$", "")))
    local nodes = M.walk({ parse(text, 1) }, steps, text)
    return vim.tbl_map(function(node)
      return node.count and tostring(node.count) or text:sub(node.from, node.to)
    end, nodes), steps.definite
  end)
  if not ok then
    return nil, tostring(found)
  end
  return found, definite
end

--- The elements of a JSON array as JSON texts; nil for anything else.
function M.elements(text)
  local ok, node = pcall(parse, text, 1)
  if not ok or node.kind ~= "array" then
    return nil
  end
  return vim.tbl_map(function(item)
    return text:sub(item.from, item.to)
  end, node.items)
end

--- JSON as it is put into a request: strings without their quotes.
function M.plain(json)
  return json:sub(1, 1) == '"' and vim.json.decode(json) or json
end

return M
