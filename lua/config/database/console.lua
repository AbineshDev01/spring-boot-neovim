-- Running statements from buffers: the console of a data source, a normal file
-- that is kept, and every other .sql buffer of the project.

local database = require("config.database")
local files = require("config.database.files")
local grid = require("config.database.grid")
local output = require("config.spring_run.test_output")
local sql = require("config.database.sql")
local types = require("config.database.types")

local M = {}

local ns = vim.api.nvim_create_namespace("database-console")
local HISTORY = 500 -- statements kept

-- -- History ---------------------------------------------------------------

local function history_path(ctx)
  return files.path(ctx.root, "database/history.json")
end

local function remember(connection, ctx, statement)
  local lower = statement.text:lower()
  if connection.type.is_secret(statement) or lower:find("password", 1, true) or lower:find("identified by", 1, true) then
    return -- could be a literal one, which must not end up on disk
  end
  local entries = files.read_list(history_path(ctx)) or {}
  entries = vim.tbl_filter(function(entry)
    return entry.sql ~= statement.text
  end, entries)
  table.insert(entries, 1, { time = os.time(), source = connection.name, sql = statement.text })
  files.write(history_path(ctx), vim.json.encode(vim.list_slice(entries, 1, HISTORY)) .. "\n")
end

-- -- Running ---------------------------------------------------------------

-- Asks for the parameters of `statement`, offering what they were last time.
-- Must run in a coroutine; nil when cancelled.
local function ask_values(ctx, connection, statement)
  ctx.values = ctx.values or {}
  local values, co = {}, coroutine.running()
  for _, parameter in ipairs(connection.type.parameters(statement)) do
    local prompt = parameter.label .. (parameter.list and " (comma-separated)" or "") .. " = "
    vim.ui.input({ prompt = prompt, default = ctx.values[parameter.label] }, function(text)
      vim.schedule(function()
        coroutine.resume(co, text)
      end)
    end)
    local text = coroutine.yield()
    if not text then
      return nil
    end
    ctx.values[parameter.label], values[parameter.key] = text, text
  end
  return values
end

--- Runs statements in the shared context. `options`: { titles, history = false,
--- on_error(index, message, offset, length) }.
function M.run(ctx, connection, statements, options)
  if #statements == 0 then
    vim.notify("No statement here")
    return
  elseif not database.allowed(connection, statements) then
    return
  end
  coroutine.wrap(function()
    local items = {}
    for i, statement in ipairs(statements) do
      local values = ask_values(ctx, connection, statement)
      if not values then
        return
      end
      local text, arguments = connection.type.bind(statement, values)
      items[i] = { index = i, statement = statement, sql = text, arguments = arguments }
      items[i].title = options.titles and options.titles[i]
    end
    local schema_changed = false
    grid.run(connection, items, function(item, result)
      if options.history ~= false then
        remember(connection, ctx, item.statement)
      end
      if not result.error then
        schema_changed = database.ran(connection, item.statement).changes_schema or schema_changed
        database.changed()
      elseif options.on_error and not result.cancelled then
        local dialect = connection.model.dialect
        local offset, length = connection.type.locate(item.sql, result.error, result.position, dialect)
        options.on_error(item.index, result.error, offset, length)
      end
      if schema_changed and (result.error or item.index == #items) then
        database.refresh_schema(ctx, connection)
      end
    end)
  end)()
end

-- 0-based row and column of a 1-based offset into `text`.
local function position(text, offset)
  local before = text:sub(1, offset - 1)
  local _, row = before:gsub("\n", "")
  return row, #before:match("[^\n]*$")
end

-- Runs statements of a buffer. `find(text, dialect)` picks them, their offsets
-- being relative to `text`, which starts at 0-based `row`, `column`.
local function run_in_buffer(buf, text, row, column, find, options)
  local ctx = database.context(buf)
  database.with_connection(ctx, function(connection)
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    vim.diagnostic.reset(ns, buf)
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    local statements = find(text, connection.model.dialect, connection.type)
    -- marks: the buffer can change while the statement runs
    local marks = {}
    for i, statement in ipairs(statements) do
      local down, right = position(text, statement.from)
      local col = down == 0 and column + right or right
      local ok, mark = pcall(vim.api.nvim_buf_set_extmark, buf, ns, row + down, col, {})
      marks[i] = ok and mark or nil
    end
    options = options or {}
    options.on_error = not options.prepare
      and function(index, message, offset, length)
        local mark = marks[index]
          and vim.api.nvim_buf_is_valid(buf)
          and vim.api.nvim_buf_get_extmark_by_id(buf, ns, marks[index], {})
        if not (mark and mark[1]) then
          return
        end
        local down, right = position(statements[index].text, (offset or 0) + 1)
        local lnum, col = mark[1] + down, down == 0 and mark[2] + right or right
        vim.diagnostic.set(ns, buf, {
          { lnum = lnum, col = col, end_col = col + (length or 1), message = message, source = "database" },
        })
      end
    M.run(ctx, connection, options.prepare and options.prepare(statements, connection) or statements, options)
  end, types.of_buffer(buf))
end

local function buffer_text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function at_cursor(options)
  local buf = vim.api.nvim_get_current_buf()
  local cursor = vim.api.nvim_win_get_cursor(0)
  local offset = vim.api.nvim_buf_get_offset(buf, cursor[1] - 1) + cursor[2] + 1
  run_in_buffer(buf, buffer_text(buf), 0, 0, function(text, dialect, type)
    return { type.statement_at(text, offset, dialect) }
  end, options)
end

--- Runs the statement under the cursor.
function M.run_at_cursor()
  at_cursor()
end

--- Runs every statement of the selection.
function M.run_selection()
  local buf = vim.api.nvim_get_current_buf()
  local from, to, linewise = vim.fn.getpos("v"), vim.fn.getpos("."), vim.fn.mode() ~= "v"
  if from[2] > to[2] or (from[2] == to[2] and from[3] > to[3]) then
    from, to = to, from
  end
  vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  local lines = vim.api.nvim_buf_get_lines(buf, from[2] - 1, to[2], false)
  local column = linewise and 0 or from[3] - 1
  if not linewise then
    local last = lines[#lines]
    lines[#lines] = last:sub(1, to[3] + #vim.fn.matchstr(last:sub(to[3]), ".") - 1)
    lines[1] = lines[1]:sub(column + 1)
  end
  run_in_buffer(buf, table.concat(lines, "\n"), from[2] - 1, column, function(text, dialect, type)
    return type.statements(text, dialect)
  end)
end

--- Shows how the database would run the statement under the cursor.
function M.explain()
  at_cursor({
    history = false,
    titles = { "plan", "plan" },
    prepare = function(statements, connection)
      local statement, dialect = statements[1], connection.model.dialect
      if not statement or dialect == "sqlserver" then
        vim.notify("No explain for SQL Server here, use SET SHOWPLAN_TEXT ON")
        return statement and {} or statements
      end
      local word = ({ sqlite = "explain query plan ", oracle = "explain plan for " })[dialect] or "explain "
      local text = sql.classify(statement).first == "explain" and statement.text or word .. statement.text
      if dialect == "oracle" then
        text = text .. "; select plan_table_output from table(dbms_xplan.display())"
      end
      return sql.statements(text, dialect)
    end,
  })
end

-- -- Buffers ---------------------------------------------------------------

--- Sets the keys of a .sql buffer.
function M.attach(buf)
  if vim.bo[buf].buftype ~= "" then
    return
  end
  local explains = types.of_buffer(buf).sql
  for _, map in ipairs({
    { "n", "<CR>", M.run_at_cursor, "Run the statement" },
    { "x", "<CR>", M.run_selection, "Run the selected statements" },
    { "n", "<C-c>", grid.cancel, "Cancel the running statement" },
    explains and { "n", "<leader>De", M.explain, "Explain the statement" } or nil,
  }) do
    vim.keymap.set(map[1], map[2], map[3], { buffer = buf, desc = map[4] })
  end
end

-- `source`: the one called `name`, unless that is only just being renamed.
local function console_path(ctx, name, source)
  source = source or database.find_source(ctx, name)
  local extension = types.of(source and source.url).extension
  name = name:gsub("[^%w._-]", "_")
  -- schema.sql is taken
  return files.path(ctx.root, "database/" .. (name == "schema" and "schema_" or name) .. "." .. extension)
end

--- :DatabaseConsole — the console of the active data source.
function M.open(ctx)
  database.pick_source(ctx, function(name)
    local path = console_path(ctx, name)
    output.open_source(path, math.huge)
    local buf = vim.api.nvim_get_current_buf()
    if not vim.b[buf].database_root then
      vim.b[buf].database_root = ctx.root
      vim.api.nvim_create_autocmd({ "InsertLeave", "TextChanged", "BufLeave", "VimLeavePre" }, {
        buffer = buf,
        callback = function()
          vim.api.nvim_buf_call(buf, function()
            vim.cmd("silent! noautocmd update")
          end)
        end,
      })
    end
    database.connect(ctx, name, function() end)
  end)
end

--- A data source has a new name: its console goes with it.
function M.renamed(ctx, old, new)
  local from, to = console_path(ctx, old), console_path(ctx, new, database.find_source(ctx, old))
  if from ~= to and vim.uv.fs_stat(from) and not vim.uv.fs_stat(to) then
    vim.uv.fs_rename(from, to)
    local buf = vim.fn.bufnr(from)
    if buf > 0 then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end
end

--- Picks a statement that ran before and puts it into the current .sql buffer,
--- or else into the console.
function M.history(ctx)
  local entries, err = files.read_list(history_path(ctx))
  if not entries or #entries == 0 then
    vim.notify(err or "No statements were run here yet")
    return
  end
  vim.ui.select(entries, {
    prompt = "Statements run:",
    format_item = function(entry)
      return ("%s  %s  %s"):format(os.date("%d %b %H:%M", entry.time), entry.source, entry.sql:gsub("%s+", " "))
    end,
  }, function(entry)
    if not entry then
      return
    end
    local source = database.find_source(ctx, entry.source)
    local type = types.of(source and source.url)
    local function insert()
      local lines = vim.split(entry.sql .. type.terminator, "\n")
      local last = vim.api.nvim_buf_line_count(0)
      local empty = last == 1 and vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] == ""
      vim.api.nvim_buf_set_lines(0, empty and 0 or last, -1, false, lines)
      vim.api.nvim_win_set_cursor(0, { empty and 1 or last + 1, 0 })
    end
    if vim.bo.filetype == type.filetype and vim.bo.buftype == "" then
      insert()
    else
      if not type.sql then
        database.activate(ctx, entry.source)
      end
      M.open(ctx)
      vim.schedule(function()
        if vim.bo.filetype == type.filetype then
          insert()
        end
      end)
    end
  end)
end

return M
