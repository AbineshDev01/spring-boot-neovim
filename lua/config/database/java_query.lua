-- From Java code to the database: running the SQL of an @Query, and opening the
-- table of an @Entity.

local console = require("config.database.console")
local database = require("config.database")
local grid = require("config.database.grid")
local schema = require("config.database.schema")
local sql = require("config.database.sql")

local M = {}

-- -- Reading Java ----------------------------------------------------------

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

-- Tokens without comments: { kind = "word" | "string" | "op", text, value of a
-- string, from, to }.
local function java_tokens(text)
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

-- The arguments of the annotation whose name is at `i`, by name: lists of
-- tokens. Also the index of its last token.
local function annotation(tokens, i)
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

-- A concatenation of string literals; nil when something else is in there.
local function constant(parts)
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

-- Tokens of the current buffer, and the cursor as a 1-based offset.
local function read_buffer()
  local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  local cursor = vim.api.nvim_win_get_cursor(0)
  return java_tokens(text), vim.api.nvim_buf_get_offset(0, cursor[1] - 1) + cursor[2] + 1, text
end

-- -- @Query ----------------------------------------------------------------

-- Where the method behind an annotation ends: its ; or body.
local function declaration_end(tokens, i)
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

--- The SQL of the @Query at the cursor, on it or on its method; nil and why not.
local function query_at_cursor()
  local tokens, cursor, text = read_buffer()
  for i, token in ipairs(tokens) do
    local name = token.text
    if (name == "Query" or name == "NativeQuery") and tokens[i - 1] and i > 1 then
      local start = i - 1
      while tokens[start].text == "." or tokens[start].kind == "word" do -- fully qualified
        start = start - 1
      end
      if tokens[start].text == "@" then
        local arguments, last = annotation(tokens, i)
        local over = tokens[declaration_end(tokens, last + 1)].to
        if tokens[start].from <= cursor and cursor <= over then
          local native = name == "NativeQuery"
            or (arguments.nativeQuery and arguments.nativeQuery[1].text == "true")
            or text:find("import%s+org%.springframework%.data%.jdbc%.repository%.query%.Query") ~= nil
          if not native then
            return nil, "This is JPQL, which only Hibernate can run; a native query (nativeQuery = true) can be run"
          end
          local query, culprit = constant(arguments.value)
          if not query then
            return nil,
              culprit and ("The query is not only made of literals: " .. culprit) or "This @Query has no query"
          end
          return query
        end
      end
    end
  end
  return nil, "No @Query at the cursor"
end

--- :DatabaseRunQuery
function M.run_query()
  local query, problem = query_at_cursor()
  if not query then
    vim.notify(problem, vim.log.levels.WARN)
    return
  end
  -- :#{#user.id} is a value too, and gets asked for under a name like it
  query = query:gsub("[:?]#(%b{})", function(expression)
    return ":" .. expression:gsub("%W+", "_"):gsub("^_+", ""):gsub("_+$", "")
  end)
  local ctx = database.context()
  database.with_connection(ctx, function(connection)
    console.run(ctx, connection, sql.statements(query, connection.model.dialect), {})
  end)
end

-- -- @Entity ---------------------------------------------------------------

--- What Spring's naming strategy makes of a name: userAccount -> user_account.
local function snake_case(name)
  return name:gsub("%.", "_"):gsub("([%l%d])(%u)%f[%l%d]", "%1_%2"):lower()
end

--- { name, schema } of the entity at the cursor (or the last one before it, or
--- the first of the file), as written; nil when there is none.
local function entity_at_cursor()
  local tokens, cursor = read_buffer()
  local found, entity, tbl = nil, nil, nil
  for i, token in ipairs(tokens) do
    if token.kind == "word" and i > 1 then
      local annotated = tokens[i - 1].text == "@"
      if annotated and (token.text == "Entity" or token.text == "Table") then
        local arguments, last = annotation(tokens, i)
        arguments.from = tokens[i - 1].from
        arguments.to = tokens[last].to
        if token.text == "Entity" then
          entity = arguments
        else
          tbl = arguments
        end
      elseif (token.text == "class" or token.text == "record") and tokens[i - 1].text ~= "." and tokens[i + 1] then
        if entity then
          local start = math.min(entity.from, tbl and tbl.from or math.huge)
          if found and start > cursor then
            return found
          end
          found = {
            name = constant(tbl and tbl.name) or constant(entity.name) or tokens[i + 1].text,
            schema = constant(tbl and (tbl.schema or tbl.catalog)),
          }
        end
        entity, tbl = nil, nil
      end
    end
  end
  return found
end

--- :DatabaseTable
function M.open_table()
  local entity = entity_at_cursor()
  if not entity then
    vim.notify("No @Entity here", vim.log.levels.WARN)
    return
  end
  local ctx = database.context()
  database.with_connection(ctx, function(connection)
    database.when_loaded(connection, function()
      local model = connection.model
      local name = entity.name:gsub('^[`"]', ""):gsub('[`"]$', "")
      local tbl = schema.find_table(model, snake_case(name), entity.schema)
        or schema.find_table(model, name, entity.schema)
      if tbl then
        grid.open_table(connection, tbl)
      else
        local message = "%s has no table %s (r in the database window reads the structure again)"
        vim.notify(message:format(connection.name, snake_case(name)), vim.log.levels.WARN)
      end
    end)
  end)
end

return M
