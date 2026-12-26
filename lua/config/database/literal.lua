-- JSON as people write it: the literals of the MongoDB shell (unquoted keys,
-- 'strings', /regex/, ObjectId("..."), comments, trailing commas), and Kibana's
-- """strings""". Keeps positions, the order of keys and the digits of numbers.
--
-- node: { kind = "object" | "array" | "string" | "number" | "word" | "param",
--         from, to = 1-based bytes, json = strict (extended) JSON of a scalar,
--         value = of a string, items, entries = { key, key_from, key_to, node } }
-- `param` is Spring Data's ?0 or :#{...}.

local M = {}

local function fail(message, offset)
  error({ message = message, offset = offset }, 0)
end
M.fail = fail

--- Skips blanks and comments. `hash`: # starts one too.
function M.skip(text, at, hash)
  while true do
    at = text:find("%S", at) or #text + 1
    if text:find("^//", at) or (hash and text:find("^#", at)) then
      at = text:find("\n", at, true) or #text + 1
    elseif text:find("^/%*", at) then
      local _, to = text:find("*/", at + 2, true)
      at = to and to + 1 or fail("This comment does not end", at)
    else
      return at
    end
  end
end

local JSON_ESCAPES = { ['"'] = true, ["\\"] = true, ["/"] = true, b = true, f = true, n = true, r = true, t = true }

-- The JSON string for what is between two quotes in JavaScript.
local function json_string(body, quote)
  if quote == "'" then
    body = body:gsub('(\\*)"', function(slashes)
      return #slashes % 2 == 0 and slashes .. '\\"' or nil
    end)
  end
  if body:find("\\", 1, true) then
    body = body:gsub("\\(.)(%x?%x?)", function(char, hex)
      if char == "x" and #hex == 2 then
        return "\\u00" .. hex
      elseif char == "v" or char == "0" then
        return (char == "v" and "\\u000b" or "\\u0000") .. hex
      end
      return ((JSON_ESCAPES[char] or char == "u") and "\\" or "") .. char .. hex
    end)
  end
  body = body:gsub("%c", function(char)
    return ("\\u%04x"):format(char:byte())
  end)
  return '"' .. body .. '"'
end

local function parse_string(text, at)
  if text:sub(at, at + 2) == '"""' then
    local _, to = text:find('"""', at + 3, true)
    if not to then
      fail("This string does not end", at)
    end
    local value = text:sub(at + 3, to - 3)
    return { kind = "string", from = at, to = to, value = value, json = vim.json.encode(value) }
  end
  local quote, to = text:sub(at, at), at + 1
  while true do
    to = text:find("[\\\n" .. quote .. "]", to)
    local char = to and text:sub(to, to)
    if not to or char == "\n" then
      fail("This string does not end", at)
    elseif char == quote then
      break
    end
    to = to + 2
  end
  local body = text:sub(at + 1, to - 1)
  local json = json_string(body, quote)
  local ok, value = true, body
  if body:find("\\", 1, true) then
    ok, value = pcall(vim.json.decode, json)
  end
  if not ok then
    fail("Not a string: a wrong escape", at)
  end
  return { kind = "string", from = at, to = to, value = value, json = json }
end

local function hex_base64(hex)
  return vim.base64.encode((hex:gsub("%x%x", function(byte)
    return string.char(tonumber(byte, 16))
  end)))
end

local function quoted(name)
  return function(value)
    return ('{"%s":"%s"}'):format(name, value)
  end
end

--- A date as ISO 8601 with a time and a zone, or nil.
function M.iso_date(value)
  local date, time, zone = value:match("^(%d%d%d%d%-%d%d%-%d%d)[T ]?([%d:.]*)(.*)$")
  if not date or not (zone == "" or zone == "Z" or zone:find("^[+-]%d%d:?%d%d$")) then
    return nil
  elseif time == "" then
    time = "00:00:00"
  elseif time:find("^%d%d:%d%d$") then
    time = time .. ":00"
  elseif not time:find("^%d%d:%d%d:%d%d$") and not time:find("^%d%d:%d%d:%d%d%.%d+$") then
    return nil
  end
  return date .. "T" .. time .. (zone == "" and "Z" or zone:gsub("^(...)(%d%d)$", "%1:%2"))
end

local function whole(value)
  return value:find("^[+-]?%d+$") and value:gsub("^%+", "") or nil
end

local function date_call(value, node)
  if not value then
    return ('{"$date":"%s"}'):format(os.date("!%Y-%m-%dT%H:%M:%SZ"))
  elseif node.kind == "number" then
    return whole(value) and ('{"$date":{"$numberLong":"%s"}}'):format(value)
  end
  local iso = M.iso_date(value)
  return iso and ('{"$date":"%s"}'):format(iso)
end

local function int_call(value)
  return whole(value) and ('{"$numberInt":"%s"}'):format(whole(value))
end
local function long_call(value)
  return whole(value) and ('{"$numberLong":"%s"}'):format(whole(value))
end
local function decimal_call(value)
  return tonumber(value) and quoted("$numberDecimal")(value)
end

-- What the shell's constructors make of the texts of their arguments: extended
-- JSON, nil if they are wrong. Each gets the texts, then the nodes.
local CALLS = {
  ObjectId = function(value)
    return value and #value == 24 and value:find("^%x+$") and quoted("$oid")(value)
  end,
  ISODate = date_call,
  Date = date_call,
  NumberInt = int_call,
  Int32 = int_call,
  NumberLong = long_call,
  Long = long_call,
  NumberDecimal = decimal_call,
  Decimal128 = decimal_call,
  Double = function(value)
    return (tonumber(value) or value == "NaN" or value:find("^-?Infinity$")) and quoted("$numberDouble")(value)
  end,
  UUID = function(value)
    local hex = (value or ""):gsub("-", "")
    return #hex == 32
      and hex:find("^%x+$")
      and ('{"$binary":{"base64":"%s","subType":"04"}}'):format(hex_base64(hex))
  end,
}
local CALLS_2 = {
  Timestamp = function(t, i)
    return whole(t) and whole(i) and ('{"$timestamp":{"t":%s,"i":%s}}'):format(t, i)
  end,
  BinData = function(kind, base64)
    return whole(kind) and pcall(vim.base64.decode, base64)
      and ('{"$binary":{"base64":"%s","subType":"%02x"}}'):format(base64, tonumber(kind))
  end,
}

local WORDS = {
  ["true"] = "true",
  ["false"] = "false",
  ["null"] = "null",
}
local SHELL_WORDS = {
  undefined = '{"$undefined":true}',
  MinKey = '{"$minKey":1}',
  MaxKey = '{"$maxKey":1}',
  Infinity = '{"$numberDouble":"Infinity"}',
  NaN = '{"$numberDouble":"NaN"}',
}

local function regex_json(pattern, flags)
  return ('{"$regularExpression":{"pattern":%s,"options":"%s"}}'):format(vim.json.encode(pattern), flags)
end

local parse_value

-- Behind the opening bracket at `at`: calls `item(at)`, which returns where it
-- ended, for each until `close`. Returns where that is.
local function parse_list(text, at, close, options, item)
  local open = at
  at = M.skip(text, at + 1, options.hash)
  while text:sub(at, at) ~= close do
    if at > #text then
      fail(("This %s is not closed"):format(text:sub(open, open)), open)
    end
    at = M.skip(text, item(at) + 1, options.hash)
    local char = text:sub(at, at)
    if char == "," then
      at = M.skip(text, at + 1, options.hash)
    elseif char ~= close then
      if at > #text then
        fail(("This %s is not closed"):format(text:sub(open, open)), open)
      end
      fail(("Expected , or %s"):format(close), at)
    end
  end
  return at
end

--- The arguments of a call whose ( is at `at`: nodes, and where the ) is.
function M.arguments(text, at, options)
  local nodes = {}
  local to = parse_list(text, at, ")", options, function(from)
    local node = parse_value(text, from, options)
    table.insert(nodes, node)
    return node.to
  end)
  return nodes, to
end

local function parse_word(text, at, options)
  local word = text:match("^[%a_$][%w_$]*", at)
  if WORDS[word] then
    return { kind = "word", from = at, to = at + #word - 1, json = WORDS[word] }
  elseif options.strict then
    fail(("Not JSON: %s"):format(word), at)
  end
  local from = at
  if word == "new" then
    at = M.skip(text, at + 3)
    word = text:match("^[%a_$][%w_$]*", at) or fail("Expected a constructor", at)
  end
  local open = M.skip(text, at + #word)
  if text:sub(open, open) ~= "(" then
    if SHELL_WORDS[word] then
      return { kind = "word", from = from, to = at + #word - 1, json = SHELL_WORDS[word] }
    end
    fail(("Not a value: %s (strings need quotes)"):format(word), at)
  end
  local nodes, to = M.arguments(text, open, options)
  local json
  if word == "RegExp" and nodes[1] and nodes[1].kind == "string" then
    json = regex_json(nodes[1].value, nodes[2] and nodes[2].value or "")
  elseif SHELL_WORDS[word] then
    json = SHELL_WORDS[word]
  elseif CALLS[word] or CALLS_2[word] then
    local texts = {}
    for i, node in ipairs(nodes) do
      texts[i] = node.value or node.kind == "number" and node.json or ""
    end
    if #nodes == (CALLS[word] and 1 or 2) or (#nodes == 0 and CALLS[word] == date_call) then
      json = (CALLS[word] or CALLS_2[word])(texts[1], CALLS[word] and nodes[1] or texts[2])
    end
  else
    fail(("Not supported here: %s()"):format(word), at)
  end
  return { kind = "word", from = from, to = to, json = json or fail("Wrong argument of " .. word, open + 1) }
end

local function parse_number(text, at, options)
  local to = select(2, text:find("^[+-]?[%d.]+", at))
  to = select(2, text:find("^[eE][+-]?%d+", to + 1)) or to
  local raw = text:sub(at, to)
  local json = raw:gsub("^%+", ""):gsub("^(-?)%.", "%10."):gsub("%.$", ".0"):gsub("%.([eE])", ".0%1")
  if not tonumber(json) or json:find("^-?0%d") or text:find("^[%w_]", to + 1) or (options.strict and raw ~= json) then
    fail("Not a number", at)
  end
  return { kind = "number", from = at, to = to, json = json }
end

local function parse_object(text, at, options)
  local entries = {}
  local to = parse_list(text, at, "}", options, function(from)
    local key, key_to
    if text:find("^[\"']", from) then
      local node = parse_string(text, from)
      key, key_to = node.value, node.to
    else
      key = not options.strict and text:match("^[%w_$-]+", from) or fail("Expected a key", from)
      key_to = from + #key - 1
    end
    local colon = M.skip(text, key_to + 1, options.hash)
    if text:sub(colon, colon) ~= ":" then
      fail("Expected : behind " .. key, colon)
    end
    local node = parse_value(text, M.skip(text, colon + 1, options.hash), options)
    table.insert(entries, { key, from, key_to, node })
    return node.to
  end)
  return { kind = "object", from = at, to = to, entries = entries }
end

--- The value at `at`. `options`: { strict = plain JSON, hash = # comments,
--- params = list to add Spring parameters to }. Raises { message, offset }.
function parse_value(text, at, options)
  local char = text:sub(at, at)
  if char == "{" then
    return parse_object(text, at, options)
  elseif char == "[" then
    local items = {}
    local to = parse_list(text, at, "]", options, function(from)
      local node = parse_value(text, from, options)
      table.insert(items, node)
      return node.to
    end)
    return { kind = "array", from = at, to = to, items = items }
  elseif char == '"' or (char == "'" and not options.strict) then
    local node = parse_string(text, at)
    if options.params and node.value:find("[?:][%d#]") then
      table.insert(options.params, node)
    end
    return node
  elseif text:find("^[+-]?%.?%d", at) then
    return parse_number(text, at, options)
  elseif text:find("^-Infinity", at) and not options.strict then
    return { kind = "word", from = at, to = at + 8, json = '{"$numberDouble":"-Infinity"}' }
  elseif options.params and text:find("^%?%d", at) or text:find("^[?:]#{", at) then
    local to = select(2, text:find("^%?%d+", at)) or select(2, text:find("^[?:]#%b{}", at)) or fail("Not closed", at)
    local node = { kind = "param", from = at, to = to, key = text:sub(at, to) }
    table.insert(options.params or {}, node)
    return node
  elseif char == "/" and not options.strict then
    local to, class = at + 1, false
    while class or text:sub(to, to) ~= "/" do
      local inside = text:sub(to, to)
      if inside == "" or inside == "\n" then
        fail("This regular expression does not end", at)
      end
      class = inside == "[" or (class and inside ~= "]")
      to = to + (inside == "\\" and 2 or 1)
    end
    local flags = text:match("^%a*", to + 1)
    local pattern = text:sub(at + 1, to - 1):gsub("\\/", "/")
    return { kind = "word", from = at, to = to + #flags, json = regex_json(pattern, flags) }
  elseif text:find("^[%a_$]", at) then
    return parse_word(text, at, options)
  end
  return fail(at > #text and "Something is missing here" or "Expected a value", math.min(at, math.max(#text, 1)))
end

--- The value at `at`, behind blanks and comments; raises.
function M.value(text, at, options)
  options = options or {}
  return parse_value(text, M.skip(text, at, options.hash), options)
end

--- Calls `parser(...)`: what it returns, or nil and { message, offset }.
function M.try(parser, ...)
  local result = { pcall(parser, ...) }
  if result[1] then
    return unpack(result, 2)
  elseif type(result[2]) ~= "table" then
    error(result[2], 0) -- a bug, not a syntax error
  end
  return nil, result[2]
end

--- The value `text` consists of; nil and { message, offset } if it is none.
function M.parse_all(text, options)
  return M.try(function()
    local node = M.value(text, 1, options)
    local rest = M.skip(text, node.to + 1, options and options.hash)
    if rest <= #text then
      fail("Expected nothing more here", rest)
    end
    return node
  end)
end

--- `node` as strict JSON, with MongoDB's types as extended JSON.
function M.json(node)
  local parts = {}
  if node.kind == "object" then
    for i, entry in ipairs(node.entries) do
      parts[i] = vim.json.encode(entry[1]) .. ":" .. M.json(entry[4])
    end
    return "{" .. table.concat(parts, ",") .. "}"
  elseif node.kind == "array" then
    for i, item in ipairs(node.items) do
      parts[i] = M.json(item)
    end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  return node.json or fail("This parameter has no value", node.from)
end

--- The value of a key of an object, if it has it.
function M.get(node, key)
  for _, entry in ipairs(node and node.entries or {}) do
    if entry[1] == key then
      return entry[4]
    end
  end
end

-- -- Spring Data's parameters ----------------------------------------------

local function each_parameter(text, replace)
  text = text:gsub("%?%d+", replace)
  return (text:gsub("[?:]#%b{}", replace))
end

--- The parameters among `nodes` as sql.parameters() has them. In a string they
--- only count if it is nothing else, or with `inside`: for Spring they do.
function M.parameters(nodes, inside)
  local parameters, seen = {}, {}
  for _, node in ipairs(nodes) do
    local text = node.value or node.key
    each_parameter(text, function(key)
      if (inside or key == text) and not seen[key] then
        seen[key] = true
        table.insert(parameters, { key = key, label = key })
      end
    end)
  end
  return parameters
end

--- `text` with its parameters filled in: what was typed is a value if it looks
--- like one, else a string.
function M.bind(text, nodes, values)
  local parts, at = {}, 1
  table.sort(nodes, function(a, b)
    return a.from < b.from
  end)
  for _, node in ipairs(nodes) do
    local own = node.value or node.key
    local typed = values[own]
    if typed then
      typed = M.parse_all(typed) and typed or vim.json.encode(typed)
    elseif node.value then
      typed = vim.json.encode((each_parameter(own, function(key)
        local value = values[key]
        return value and (value:match('^"(.*)"$') or value)
      end)))
    end
    if typed then
      vim.list_extend(parts, { text:sub(at, node.from - 1), typed })
      at = node.to + 1
    end
  end
  return table.concat(parts) .. text:sub(at)
end

return M
