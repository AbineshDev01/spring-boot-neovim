-- Just enough SQL: tokens, statements, parameters, and what a statement does.
--
-- A token is { kind, text, from, to }: 1-based byte positions, `kind` one of
-- word, quoted (an identifier), string, number, param, comment, op.
-- `dialect` is the word after "jdbc:" in the url; nil when unknown.

local M = {}

local function set(words)
  local result = {}
  for word in words:gmatch("%S+") do
    result[word] = true
  end
  return result
end

-- Names that need quotes, and what completion offers as keywords.
M.RESERVED = set([[
all and any as asc between both by case cast check column constraint create cross current_date current_time
current_timestamp default delete desc distinct drop else end except exists false fetch for foreign from full
grant group having in inner insert intersect into is join key leading left like limit natural not null offset on
or order outer primary references right row rows select set some table then to trailing true union unique update
user using value values when where window with
]])
M.KEYWORDS = vim.tbl_extend(
  "force",
  set([[
add alter begin coalesce commit count explain if index max min replace returning rollback sum avg truncate view
over partition schema cascade ilike lower upper
]]),
  M.RESERVED
)
for _, word in ipairs({ "user", "key", "value", "row", "rows" }) do
  M.KEYWORDS[word] = nil
end

local NESTED_COMMENTS = set("postgresql h2 sqlserver")
local BACKSLASHES = set("mysql mariadb")
local BRACKETS = set("sqlserver sqlite")

function M.dialect(url)
  return url and url:match("^jdbc:(%w+)")
end

local function comment_end(text, from, dialect)
  local depth, at = 1, from + 2
  while depth > 0 do
    local open = NESTED_COMMENTS[dialect] and text:find("/*", at, true)
    local close = text:find("*/", at, true)
    if not close then
      return #text
    elseif open and open < close then
      depth, at = depth + 1, open + 2
    else
      depth, at = depth - 1, close + 2
    end
  end
  return at - 1
end

-- The end of what the quote at `from` opens; a doubled quote stays inside.
local function quote_end(text, from, close, backslash)
  local at = from + 1
  while at <= #text do
    local char = text:sub(at, at)
    if char == "\\" and backslash then
      at = at + 1
    elseif char == close then
      if text:sub(at + 1, at + 1) ~= close then
        return at
      end
      at = at + 1
    end
    at = at + 1
  end
  return #text
end

local WORD = "[%w_$\128-\255]"

function M.tokens(text, dialect)
  local tokens, at = {}, 1
  while true do
    at = text:find("%S", at)
    if not at then
      return tokens
    end
    local char, two = text:sub(at, at), text:sub(at, at + 1)
    local kind, to = "op", at
    local mysql = BACKSLASHES[dialect]
    if (two == "--" and (not mysql or text:find("^%s", at + 2) or at + 2 > #text)) or (char == "#" and mysql) then
      kind, to = "comment", (text:find("\n", at, true) or #text + 1) - 1
    elseif two == "/*" then
      -- MySQL runs what is in /*! */
      kind, to = text:sub(at, at + 2) == "/*!" and "op" or "comment", comment_end(text, at, dialect)
    elseif char == "'" then
      local previous = tokens[#tokens]
      local escapes = previous and previous.to == at - 1 and previous.text:lower() == "e"
      kind, to = "string", quote_end(text, at, "'", mysql or (escapes and dialect ~= "h2"))
    elseif char == '"' or char == "`" then
      kind, to = "quoted", quote_end(text, at, char)
    elseif char == "[" and BRACKETS[dialect] then
      kind, to = "quoted", quote_end(text, at, "]")
    elseif char == "$" and not mysql and text:find("^%$[%w_]*%$", at) then
      local tag = text:match("^%$[%w_]*%$", at)
      kind, to = "string", select(2, text:find(tag, at + #tag, true)) or #text
    elseif text:find("^%d", at) then
      kind, to = "number", select(2, text:find("^[%w.]+", at))
    elseif text:find("^" .. WORD, at) then
      kind, to = "word", select(2, text:find("^" .. WORD .. "+", at))
    elseif two == "::" or two == "??" or two == "?|" or two == "?&" or two == ":=" then
      to = at + 1
    elseif char == "?" then
      kind, to = "param", select(2, text:find("^%?%d*", at))
    elseif char == ":" and text:find("^[%a_]", at + 1) and not text:find("^" .. WORD, math.max(at - 1, 1)) then
      kind, to = "param", select(2, text:find("^" .. WORD .. "+", at + 1))
    end
    table.insert(tokens, { kind = kind, text = text:sub(at, to), from = at, to = to })
    at = to + 1
  end
end

local function word(token)
  return token and token.kind == "word" and token.text:lower() or nil
end

local ROUTINES = set("trigger procedure function package")
local NOT_BLOCK_END = set("if loop while repeat")

-- How deep in BEGIN ... END blocks a CREATE TRIGGER / PROCEDURE is after
-- `token`: the ; in there do not end it.
local function block_depth(depth, token, following)
  local text = word(token)
  if text == "begin" or text == "case" then
    return depth + 1
  elseif text == "end" and not NOT_BLOCK_END[word(following) or ""] then
    return math.max(0, depth - 1)
  end
  return depth
end

--- The statements of `text`: { text, from, to, stop, tokens }. `to` is the last
--- byte of the statement itself, `stop` that of its semicolon. Token positions
--- are relative to the statement.
function M.statements(text, dialect)
  local statements, tokens = {}, {}
  local routine, blocks = false, 0
  local all = M.tokens(text, dialect)
  local function finish(stop)
    while tokens[#tokens] and tokens[#tokens].kind == "comment" do
      table.remove(tokens)
    end
    if #tokens > 0 then
      local from, to = tokens[1].from, tokens[#tokens].to
      for _, token in ipairs(tokens) do
        token.from, token.to = token.from - from + 1, token.to - from + 1
      end
      table.insert(statements, {
        text = text:sub(from, to),
        from = from,
        to = to,
        stop = stop or to,
        tokens = tokens,
        dialect = dialect,
      })
    end
    tokens, routine, blocks = {}, false, 0
  end
  for i, token in ipairs(all) do
    if token.text == ";" and token.kind == "op" and blocks == 0 then
      if routine and dialect == "oracle" then
        table.insert(tokens, token) -- PL/SQL wants its last one
      end
      finish(token.to)
    elseif #tokens > 0 or token.kind ~= "comment" then
      table.insert(tokens, token)
      routine = routine or (word(tokens[1]) == "create" and #tokens < 8 and ROUTINES[word(token) or ""] or false)
      if routine then
        blocks = block_depth(blocks, token, all[i + 1])
      end
    end
  end
  finish()
  return statements
end

--- The statement at a 1-based byte offset. Behind the last ; of a line that is
--- the one it ends.
function M.statement_at(text, offset, dialect)
  local statements = M.statements(text, dialect)
  for i, statement in ipairs(statements) do
    if offset <= statement.stop then
      local previous = statements[i - 1]
      if previous and not text:sub(previous.stop, offset - 1):find("\n", 1, true) and offset < statement.from then
        local line_end = text:find("\n", offset, true) or #text
        return line_end < statement.from and previous or statement
      end
      return statement
    end
  end
  return statements[#statements]
end

-- -- What a statement does -------------------------------------------------

local QUERIES = set("select with values show describe desc explain table pragma")
local WRITES = set("insert update delete merge into drop truncate alter create call exec execute")
local SCHEMA_CHANGES = set("create alter drop rename comment")

-- An UPDATE or DELETE without a WHERE of its own.
local function touches_all_rows(tokens, at)
  local depth = 0
  for i = at + 1, #tokens do
    local token = tokens[i]
    if token.text == "(" then
      depth = depth + 1
    elseif token.text == ")" then
      depth = depth - 1
      if depth < 0 then
        break
      end
    elseif depth == 0 and word(token) == "where" then
      return false
    end
  end
  return true
end

--- { first word, reads = cannot change anything, danger = why to ask before
--- running it, changes_schema }
function M.classify(statement)
  local tokens = vim.tbl_filter(function(token)
    return token.kind ~= "comment"
  end, statement.tokens)
  local at = 1
  while tokens[at] and tokens[at].text == "(" do
    at = at + 1
  end
  local first = word(tokens[at]) or ""
  local reads, danger = QUERIES[first] or false, nil
  local analyze = false
  for i, token in ipairs(tokens) do
    local text = word(token)
    local before, after = word(tokens[i - 1]), tokens[i + 1]
    -- `t.update` is a column; FOR UPDATE locks, ON DELETE / DO UPDATE are clauses
    local verb = text
      and WRITES[text]
      and not (tokens[i - 1] and tokens[i - 1].text == ".")
      and not (text == "update" and (before == "for" or before == "key" or before == "do" or before == "then"))
      and not (before == "on")
    if token.text:sub(1, 3) == "/*!" or (verb and i ~= at) then
      reads = false
    end
    analyze = analyze or text == "analyze" or text == "analyse"
    if verb and first ~= "create" then
      if (text == "update" or text == "delete") and before ~= "then" and touches_all_rows(tokens, i) then
        if first ~= "merge" and first ~= "grant" and first ~= "revoke" then
          danger = text:upper() .. " without WHERE changes every row"
        end
      elseif (text == "drop" and (first == "drop" or first == "alter")) or (text == "truncate" and i == at) then
        danger = text:upper() .. " cannot be undone"
      end
    end
    if first == "pragma" and i == at + 1 then
      -- the rest of them can change something
      reads = after == nil
        or (token.text:find("_x?info$") or token.text:find("_list$") or token.text:find("_check$"))
          and after.text ~= "="
    end
  end
  if first == "explain" and not analyze then
    reads, danger = true, nil -- only plans it
  end
  return {
    first = first,
    reads = reads and true or false,
    danger = danger,
    changes_schema = SCHEMA_CHANGES[first] or false,
  }
end

-- -- Parameters ------------------------------------------------------------

-- `:new` in a trigger is no parameter, nor is anything else in DDL.
local function has_parameters(statement)
  return not SCHEMA_CHANGES[word(statement.tokens[1]) or ""]
end

--- The distinct parameters: { key, label, list = it stands for the values of an IN }.
function M.parameters(statement)
  local parameters, seen = {}, {}
  if not has_parameters(statement) then
    return parameters
  end
  local count = 0
  for i, token in ipairs(statement.tokens) do
    if token.kind == "param" then
      local key, label = token.text, token.text
      if key == "?" then
        count = count + 1
        key = "? " .. count
        local from = statement.tokens[math.max(1, i - 2)].from
        label = ("? (%s)"):format(statement.text:sub(from, token.to):gsub("%s+", " "))
      end
      token.key = key
      local before, after = statement.tokens[i - 1], statement.tokens[i + 1]
      token.bare = word(before) == "in"
      token.list = token.bare
        or (before and before.text == "(" and word(statement.tokens[i - 2]) == "in" and after and after.text == ")")
      if not seen[key] then
        seen[key] = true
        table.insert(parameters, { key = key, label = label, list = token.list })
      end
    end
  end
  return parameters
end

-- What was typed for a parameter, as the helper wants it: nil for null, "s" and
-- a string that was quoted, "v" and a value whose type is up to the database.
local function argument(text)
  if text:lower() == "null" then
    return nil
  end
  local quoted = text:match("^'(.*)'$")
  return quoted and "s" .. quoted:gsub("''", "'") or "v" .. text
end

local function list_items(text)
  local items = {}
  for _, token in ipairs(vim.split(text, ",", { plain = true })) do
    table.insert(items, vim.trim(token))
  end
  return items
end

--- The statement with JDBC's `?` for its parameters, and their arguments. Every
--- `?` is padded to the length of what it replaces, so that error positions
--- still fit (except behind an IN list of several values).
function M.bind(statement, values)
  local parts, arguments, count, at = {}, {}, 0, 1
  for _, token in ipairs(statement.tokens) do
    if token.kind == "param" and token.key then
      local items = token.list and list_items(values[token.key]) or { values[token.key] }
      local marks = {}
      for _, item in ipairs(items) do
        count = count + 1
        arguments[count] = argument(item) or vim.NIL
        table.insert(marks, "?")
      end
      local mark = table.concat(marks, ",")
      mark = token.bare and "(" .. mark .. ")" or mark
      table.insert(parts, statement.text:sub(at, token.from - 1))
      table.insert(parts, mark .. (" "):rep(#token.text - #mark))
      at = token.to + 1
    end
  end
  table.insert(parts, statement.text:sub(at))
  return table.concat(parts), arguments
end

--- 0-based row and column of a 1-based offset into `text`.
function M.position(text, offset)
  local before = text:sub(1, offset - 1)
  local _, row = before:gsub("\n", "")
  return row, #before:match("[^\n]*$")
end

-- -- Errors ----------------------------------------------------------------

--- Where in `sql` (0-based byte, length) a database error is, going by the
--- position it came with or by what the message quotes; nil if it does not say.
function M.locate(sql, message, position, dialect)
  if position and position ~= vim.NIL and position > 0 then
    local ok, byte = pcall(vim.str_byteindex, sql, "utf-32", position - 1, false)
    return ok and byte or nil, 1
  end
  local before = message:match('SQL statement "(.*)%[%*%]') -- H2
  before = before
    and before:gsub('""', '"'):gsub("\\(%x%x%x%x)", function(hex)
      return vim.fn.nr2char(tonumber(hex, 16), true)
    end)
  if before and vim.startswith(sql, before) then
    return math.min(#before, #sql - 1), 1
  elseif message:find("incomplete input", 1, true) then
    return #sql - 1, 1
  end
  local names = {}
  for _, pattern in ipairs({ '"([^"]+)"', "'([^']+)'", "no such %w+: ([^%s)]+)" }) do
    for name in message:gmatch(pattern) do
      table.insert(names, name)
    end
  end
  for _, name in ipairs(names) do
    local last = name:match("([^.]+)$")
    for _, token in ipairs(M.tokens(sql, dialect)) do
      if token.text:gsub('^["`]', ""):gsub('["`]$', ""):lower() == (last or name):lower() then
        return token.from - 1, #token.text
      end
    end
    local from = sql:find(name, 1, true) -- MySQL quotes the rest of the statement
    if from then
      return from - 1, 1
    end
  end
end

return M
