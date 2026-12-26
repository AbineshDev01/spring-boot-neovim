-- Reads GraphQL schemas and .proto files, as far as example requests need it.

local M = {}

local SCALARS = { Int = 1, Float = 1.5, String = "string", Boolean = true, ID = "1" }

-- Names, numbers, strings and single signs of `text`, without comments:
-- { { text, at } }; strings keep their quotes.
local function tokens(text, graphql)
  local list, i = {}, 1
  while true do
    i = text:find("[^%s,]", i)
    if not i then
      return list
    end
    local to
    if graphql and text:sub(i, i) == "#" or text:sub(i, i + 1) == "//" then
      i = text:find("\n", i, true) or #text + 1
    elseif text:sub(i, i + 1) == "/*" then
      i = (select(2, text:find("*/", i + 2, true)) or #text) + 1
    elseif text:sub(i, i + 2) == '"""' then
      i = (select(2, text:find('"""', i + 3, true)) or #text) + 1
    else
      local c = text:sub(i, i)
      if c == '"' or c == "'" then
        to = i + 1
        while to <= #text and text:sub(to, to) ~= c do
          to = to + (text:sub(to, to) == "\\" and 2 or 1)
        end
      else
        to = select(2, text:find(graphql and "^[%w_]+" or "^%.?[%w_][%w_.]*", i)) or i
      end
      table.insert(list, { text = text:sub(i, to), at = i, to = to })
      i = to + 1
    end
  end
end

-- -- GraphQL ---------------------------------------------------------------

--- { types = { [name] = { kind, fields, values } }, roots = { query, … } }.
function M.graphql(text)
  local list, at = tokens(text, true), 1
  local schema = { types = {}, roots = { query = "Query", mutation = "Mutation", subscription = "Subscription" } }
  local function word(offset)
    return list[at + (offset or 0)] and list[at + (offset or 0)].text or ""
  end
  local function skip_block()
    local pairs_ = { ["("] = ")", ["{"] = "}", ["["] = "]" }
    local close, open, depth = pairs_[word()], word(), 0
    repeat
      depth = depth + (word() == open and 1 or word() == close and -1 or 0)
      at = at + 1
    until depth == 0 or not list[at]
  end
  local function skip_directives()
    while word() == "@" do
      at = at + 2
      if word() == "(" then
        skip_block()
      end
    end
  end
  local function type_ref()
    local ref
    if word() == "[" then
      at = at + 1
      ref = { list = type_ref() }
      at = at + 1
    else
      ref = { name = word() }
      at = at + 1
    end
    if word() == "!" then
      ref.required = true
      at = at + 1
    end
    return ref
  end
  local function fields(close)
    local found = {}
    at = at + 1
    while list[at] and word() ~= close do
      local field = { name = word(), from = list[at].at }
      at = at + 1
      if field.name:sub(1, 1) ~= '"' then -- a description
        if word() == "(" then
          field.arguments = fields(")")
        end
        if word() == ":" then
          at = at + 1
          field.type = type_ref()
        end
        if word() == "=" then
          field.default = true
          at = at + 1
          if word() == "[" or word() == "{" then
            skip_block()
          else
            at = at + (word() == "-" and 2 or 1)
          end
        end
        skip_directives()
        field.to = list[at - 1] and list[at - 1].to
        if field.type then
          table.insert(found, field)
        end
      end
    end
    at = at + 1
    return found
  end
  while list[at] do
    local kind = word()
    at = at + 1
    if kind == "schema" then
      skip_directives()
      if word() == "{" then
        for _, field in ipairs(fields("}")) do
          schema.roots[field.name] = field.type.name
        end
      end
    elseif kind == "type" or kind == "input" or kind == "interface" then
      local name = word()
      at = at + 1
      while list[at] and (word() == "implements" or word() == "&" or word(-1) == "implements" or word(-1) == "&") do
        at = at + 1
      end
      while list[at] and not word():find("^[@{]") and not vim.tbl_contains({ "type", "input", "interface", "enum", "union", "scalar", "extend", "schema", "directive" }, word()) do
        at = at + 1 -- the other interfaces of `implements A, B`
      end
      skip_directives()
      local known = schema.types[name] or { kind = kind, fields = {} }
      if word() == "{" then
        vim.list_extend(known.fields, fields("}"))
      end
      schema.types[name] = known
    elseif kind == "enum" then
      local name = word()
      at = at + 1
      skip_directives()
      local from = at
      if word() == "{" then
        skip_block()
      end
      local first = list[from + 1] and list[from + 1].text or ""
      if first:sub(1, 1) == '"' then
        first = list[from + 2].text
      end
      schema.types[name] = schema.types[name] or { kind = "enum", first = first }
    elseif kind == "union" then
      schema.types[word()] = { kind = "union" }
    end
  end
  return schema
end

local function base(ref)
  while ref.list do
    ref = ref.list
  end
  return ref.name
end

local function graphql_type(ref)
  return (ref.list and "[" .. graphql_type(ref.list) .. "]" or ref.name) .. (ref.required and "!" or "")
end

local function graphql_example(schema, ref, depth)
  local yaml = require("config.http.yaml")
  if ref.list then
    return depth > 4 and {} or { graphql_example(schema, ref.list, depth + 1) }
  end
  local known = schema.types[ref.name]
  if known and known.kind == "enum" then
    return known.first
  elseif known and known.kind == "input" then
    local value = yaml.map()
    for _, field in ipairs(known.fields) do
      -- deep down only what is needed, else types that contain themselves never end
      if depth < 3 or field.type.required and depth < 6 then
        yaml.put(value, field.name, graphql_example(schema, field.type, depth + 1))
      end
    end
    return value
  end
  local value = SCALARS[ref.name]
  if value == nil then
    local name = ref.name:lower()
    value = name:find("datetime") and "2025-01-31T12:00:00Z" or name:find("date") and "2025-01-31" or name:find("uuid") and "3fa85f64-5717-4562-b3fc-2c963f66afa6"
      or (name:find("long") or name:find("decimal") or name:find("int")) and 1 or "string"
  end
  return value
end

local function needs_arguments(field)
  return vim.iter(field.arguments or {}):any(function(argument)
    return argument.type.required and not argument.default
  end)
end

-- The lines of `{ … }` for a type; nil for values without fields.
local function selection(schema, name, depth, indent)
  local known = schema.types[name]
  if not known or known.kind == "enum" then
    return nil
  end
  local lines = {}
  for _, field in ipairs(known.fields or {}) do
    if not needs_arguments(field) then
      local inner = schema.types[base(field.type)]
      if not inner or inner.kind == "enum" then
        table.insert(lines, indent .. field.name)
      elseif depth < 2 then
        table.insert(lines, indent .. field.name .. " {")
        vim.list_extend(lines, selection(schema, base(field.type), depth + 1, indent .. "  "))
        table.insert(lines, indent .. "}")
      end
    end
  end
  return #lines > 0 and lines or { indent .. "__typename" }
end

--- The lines of an operation (`kind` is query, mutation or subscription) and
--- of its variables; nil when the schema does not have it.
function M.operation(schema, kind, name)
  local root = schema.types[schema.roots[kind]]
  local field = root and vim.iter(root.fields or {}):find(function(one)
    return one.name == name
  end)
  if not field then
    return nil
  end
  local yaml = require("config.http.yaml")
  local declared, passed, variables, optional = {}, {}, yaml.map(), {}
  for _, argument in ipairs(field.arguments or {}) do
    if argument.type.required and not argument.default then
      table.insert(declared, ("$%s: %s"):format(argument.name, graphql_type(argument.type)))
      table.insert(passed, ("%s: $%s"):format(argument.name, argument.name))
      yaml.put(variables, argument.name, graphql_example(schema, argument.type, 0))
    else
      table.insert(optional, ("%s: %s"):format(argument.name, graphql_type(argument.type)))
    end
  end
  local lines = {
    kind .. (#declared > 0 and " (" .. table.concat(declared, ", ") .. ")" or "") .. " {",
    "  " .. name .. (#passed > 0 and "(" .. table.concat(passed, ", ") .. ")" or ""),
  }
  local fields = selection(schema, base(field.type), 0, "    ")
  if fields then
    lines[2] = lines[2] .. " {"
    vim.list_extend(vim.list_extend(lines, fields), { "  }" })
  end
  table.insert(lines, "}")
  if #declared > 0 then
    table.insert(lines, "")
    vim.list_extend(lines, require("config.http.json").format(yaml.json(variables)))
  end
  return lines, optional
end

-- -- Protocol Buffers ------------------------------------------------------

local WELL_KNOWN = {
  Timestamp = "2025-01-31T12:00:00Z", Duration = "1s", FieldMask = "id", StringValue = "string", BytesValue = "dGV4dA==", BoolValue = true,
  Int32Value = 1, Int64Value = "1", UInt32Value = 1, UInt64Value = "1", FloatValue = 1.5, DoubleValue = 1.5,
}
local PROTO = { string = "string", bytes = "dGV4dA==", bool = true, double = 1.5, float = 1.5, int64 = "1", uint64 = "1", sint64 = "1", fixed64 = "1", sfixed64 = "1" }

--- Adds the messages of a .proto file to `known` ({ [full name] = … }) and
--- returns its methods: { service, name, input, from, to }.
function M.proto(text, known)
  local list, at, methods, package = tokens(text), 1, {}, ""
  local function word(offset)
    return list[at + (offset or 0)] and list[at + (offset or 0)].text or ""
  end
  local function statement() -- to the end of `…;` or `… { }`
    local depth = 0
    while list[at] do
      local one = word()
      depth = depth + (one == "{" and 1 or one == "}" and -1 or 0)
      at = at + 1
      if depth == 0 and (one == ";" or one == "}") then
        return
      end
    end
  end
  local function body(scope, message, in_oneof)
    at = at + 1
    while list[at] and word() ~= "}" do
      local one = word()
      if (one == "message" or one == "enum") and word(2) == "{" then
        local name, inner = scope .. "." .. word(1), { kind = one, fields = {}, scope = scope .. "." .. word(1) }
        known[name] = inner
        at = at + 2
        if one == "message" then
          body(name, inner)
        else
          at = at + 1
          while word() == "option" do
            statement()
          end
          inner.first = word()
          while list[at] and word() ~= "}" do
            statement()
          end
          at = at + 1
        end
      elseif one == "oneof" and word(2) == "{" then
        at = at + 2
        body(scope, message, { taken = false })
      elseif one == ";" or one == "option" or one == "reserved" or one == "extensions" or one == "extend" then
        statement()
      else
        local field = {}
        if one == "repeated" or one == "optional" or one == "required" then
          field.repeated = one == "repeated"
          at = at + 1
        end
        if word() == "map" and word(1) == "<" then
          field.map = word(2)
          field.type = word(3)
          at = at + 5
        else
          field.type = word()
          at = at + 1
        end
        field.name = word()
        if not in_oneof or not in_oneof.taken then
          table.insert(message.fields, field)
        end
        if in_oneof then
          in_oneof.taken = true -- only one of them can be set
        end
        statement()
      end
    end
    at = at + 1
  end
  while list[at] do
    local one = word()
    if one == "package" then
      package = word(1)
      statement()
    elseif one == "service" and word(2) == "{" then
      local service = (package ~= "" and package .. "." or "") .. word(1)
      at = at + 3
      while list[at] and word() ~= "}" do
        if word() == "rpc" then
          local method = { service = service, scope = package, name = word(1), from = list[at].at }
          at = at + 3
          at = at + (word() == "stream" and word(1) ~= ")" and 1 or 0)
          method.input = word()
          statement()
          method.to = list[at - 1].to
          table.insert(methods, method)
        else
          statement()
        end
      end
      at = at + 1
    elseif (one == "message" or one == "enum") and word(2) == "{" then
      -- through body(), as if it stood in a message
      local stop, depth = at, 0
      repeat
        depth = depth + (list[stop].text == "{" and 1 or list[stop].text == "}" and -1 or 0)
        stop = stop + 1
      until not list[stop] or depth == 0 and list[stop - 1].text == "}"
      table.insert(list, stop, { text = "}", at = 0, to = 0 })
      at = at - 1
      body(package ~= "" and "." .. package or "", { fields = {} })
    else
      statement()
    end
  end
  return methods
end

-- The message `name` as seen from `scope`: names may leave out what they share.
local function find(known, name, scope)
  if name:sub(1, 1) == "." then
    return known[name]
  end
  while true do
    local found = known[scope .. "." .. name]
    if found or scope == "" then
      return found
    end
    scope = scope:match("^(.*)%.[^.]*$") or ""
  end
end

function M.proto_example(known, name, scope, depth)
  local yaml = require("config.http.yaml")
  if PROTO[name] ~= nil then
    return PROTO[name]
  elseif name:find("^[us]?int32$") or name:find("^s?fixed32$") then
    return 1
  end
  local short = name:match("^%.?google%.protobuf%.(%w+)$")
  if short and WELL_KNOWN[short] ~= nil then
    return WELL_KNOWN[short]
  end
  local message, value = find(known, name, scope), yaml.map()
  if message and message.kind == "enum" then
    return message.first
  end
  for _, field in ipairs(message and depth < 4 and message.fields or {}) do
    local one = M.proto_example(known, field.type, message.scope, depth + 1)
    if field.map then
      local entry = yaml.map()
      yaml.put(entry, field.map == "string" and "key" or field.map == "bool" and "true" or "1", one)
      one = entry
    elseif field.repeated then
      one = { one }
    end
    -- the names JSON uses for them
    yaml.put(value, (field.name:gsub("_(%w)", string.upper)), one)
  end
  return value
end

return M
