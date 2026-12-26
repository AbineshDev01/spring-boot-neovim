-- Marks mistakes in .sql buffers while typing. The connected database says
-- what is wrong with queries and DML, without running them; the language
-- server checks the rest, and everything while nothing is connected, against
-- the schema last seen or the project's migrations.

local database = require("config.database")
local lsp = require("config.spring_run.lsp")
local sql = require("config.database.sql")

local M = {}

local ns = vim.api.nvim_create_namespace("database-check")
local DELAY = 300 -- ms after the last key
local MAX_SIZE = 500000 -- bytes: a dump, not something to edit
local MAX_STATEMENTS = 200 -- asked to the database

local CHECKED = { select = true, insert = true, update = true, delete = true, with = true, values = true }
-- What stays certain when parameters have no type yet: syntax, table, column.
local CERTAIN = { ["42601"] = true, ["42P01"] = true, ["42703"] = true }

local pending = {} -- buf -> number of the last change

-- -- The database ----------------------------------------------------------

-- Whether `connection` can look at the statements now.
local function is_usable(connection)
  return connection and not connection.client.gone and not connection.begun and not connection.unchecked
end

-- What the database says about `statement`: `callback(problem)` with
-- { message, from, length } (0-based byte in the statement), or false.
local function ask(connection, statement, callback)
  local values = {}
  for _, parameter in ipairs(sql.parameters(statement)) do
    values[parameter.key] = "null"
  end
  local text, arguments = sql.bind(statement, values)
  connection.client:request("check", { text, connection.dirty and 1 or 0 }, function(result)
    if result.unsupported or result.error then
      connection.unchecked = true -- a database whose driver cannot do it
      callback(nil)
      return
    end
    local message = result.problem
    if not message or (#arguments > 0 and result.state ~= vim.NIL and not CERTAIN[result.state] and connection.model.dialect == "postgresql") then
      callback(false)
      return
    end
    local from, length = sql.locate(text, message, result.position, connection.model.dialect)
    if from and length == 1 then -- the whole word it points at
      length = math.max(1, #(text:sub(from + 1):match("^[%w_.]+") or ""))
    end
    callback({ message = message:gsub("\n%s*Position: %d+", ""), from = from or 0, length = length or 1 })
  end)
end

-- Asks for all statements it can answer for. `callback(answers)`: statement
-- -> problem or false.
local function ask_all(connection, statements, callback)
  local answers, queue = {}, {}
  -- by text, for as long as the structure stays the same
  if connection.checked_for ~= connection.model then
    connection.checked, connection.checked_for = {}, connection.model
  end
  local known = connection.checked
  for _, statement in ipairs(statements) do
    local class = sql.classify(statement)
    if class.changes_schema or class.first == "set" or class.first == "use" then
      break -- what follows may need it, and it did not run
    elseif CHECKED[class.first] and #queue < MAX_STATEMENTS then
      table.insert(queue, statement)
    end
  end
  local function step(i)
    local statement = queue[i]
    if not statement or not is_usable(connection) then
      callback(answers)
    elseif known[statement.text] ~= nil then
      answers[statement] = known[statement.text]
      step(i + 1)
    else
      ask(connection, statement, function(problem)
        known[statement.text], answers[statement] = problem, problem
        step(i + 1)
      end)
    end
  end
  step(1)
end

-- -- The language server ---------------------------------------------------

-- Starts it for a project of which no Java file is open.
local function start_server(buf, root)
  if lsp.client(root) or not require("config.java_root").find(buf) then
    return
  end
  require("config.spring_analyzer").ensure(function()
    local config = vim.lsp.config.java_analyzer
    if config and not lsp.client(root) then
      vim.lsp.start(vim.tbl_extend("force", config, { root_dir = root }), { attach = false })
    end
  end)
end

-- `callback(diagnostics)`: in Neovim's form.
local function ask_server(ctx, buf, text, dialect, callback)
  local client = lsp.client(ctx.root)
  local experimental = client and client.server_capabilities.experimental
  if not (type(experimental) == "table" and experimental["java-analyzer/sqlDiagnostics"]) then
    callback({})
    return
  end
  local params = { uri = vim.uri_from_bufnr(buf), text = text, dialect = dialect }
  client:request("java-analyzer/sqlDiagnostics", params, function(err, result)
    local found = {}
    local lines = vim.split(text, "\n")
    for _, item in ipairs(not err and result and result.diagnostics or {}) do
      local first, last = item.range.start, item.range["end"]
      table.insert(found, {
        lnum = first.line,
        col = vim.str_byteindex(lines[first.line + 1] or "", "utf-16", first.character, false),
        end_lnum = last.line,
        end_col = vim.str_byteindex(lines[last.line + 1] or "", "utf-16", last.character, false),
        severity = item.severity,
        code = item.code,
        message = item.message,
        source = "java-analyzer",
      })
    end
    callback(found)
  end)
end

-- -- Buffers ---------------------------------------------------------------

local function check(buf, turn)
  local ctx = database.context(buf)
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  if #text > MAX_SIZE then
    vim.diagnostic.reset(ns, buf)
    return
  end
  local connection = database.connection(ctx)
  local model = database.model(ctx)
  local dialect = connection and connection.model.dialect or model and model.dialect
  local function is_current()
    return pending[buf] == turn and vim.api.nvim_buf_is_valid(buf)
  end
  ask_server(ctx, buf, text, dialect, function(found)
    local function show(answers)
      if not is_current() then
        return
      end
      for statement, problem in pairs(answers) do
        local first = { sql.position(text, statement.from) }
        local last = { sql.position(text, statement.from + #statement.text) }
        -- the database knows better, also when it has nothing to say
        found = vim.tbl_filter(function(item)
          local before = item.lnum < first[1] or (item.lnum == first[1] and item.col < first[2])
          local after = item.lnum > last[1] or (item.lnum == last[1] and item.col > last[2])
          return before or after
        end, found)
        if problem then
          local lnum, col = sql.position(text, statement.from + problem.from)
          table.insert(found, {
            lnum = lnum,
            col = col,
            end_col = col + problem.length,
            message = problem.message,
            severity = vim.diagnostic.severity.ERROR,
            source = connection.name,
          })
        end
      end
      vim.diagnostic.set(ns, buf, found)
    end
    if is_current() and is_usable(connection) and connection.loaded then
      ask_all(connection, sql.statements(text, dialect), show)
    else
      show({})
    end
  end)
end

local function schedule(buf)
  local turn = (pending[buf] or 0) + 1
  pending[buf] = turn
  vim.defer_fn(function()
    if pending[buf] == turn and vim.api.nvim_buf_is_valid(buf) then
      check(buf, turn)
    end
  end, DELAY)
end

--- Checks all buffers again: something about the connections changed.
function M.refresh()
  for buf in pairs(pending) do
    schedule(buf)
  end
end

--- Checks `buf` from now on.
function M.attach(buf)
  if pending[buf] then
    return
  end
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    buffer = buf,
    callback = function()
      schedule(buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    callback = function()
      pending[buf] = nil
    end,
  })
  start_server(buf, database.context(buf).root)
  schedule(buf)
end

return M
