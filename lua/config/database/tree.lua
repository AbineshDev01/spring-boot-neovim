-- The database window on the left: data sources > schemas > tables and views >
-- columns, keys and indexes.

local cells = require("config.database.grid_cell")
local database = require("config.database")
local output = require("config.spring_run.test_output")
local schema = require("config.database.schema")
local sources = require("config.database.sources")

local M = {}

local ns = vim.api.nvim_create_namespace("database-tree")
local ICONS = {
  source = { "\u{f1c0}", "TestConsoleButton" },
  schema = { "\u{f07b}", "TestConsoleMuted" },
  table = { "\u{f0ce}", "TestConsoleButton" },
  view = { "\u{f06e}", "TestConsoleButton" },
  column = { "\u{f111}", "TestConsoleMuted" },
  primary = { "\u{f084}", "DiagnosticWarn" },
  foreign = { "\u{f0c1}", "TestConsolePassed" },
  index = { "\u{f0e7}", "TestConsoleMuted" },
}

-- ctx, buf, win, rows, open = expanded nodes by key, filter
local ui = { open = {} }

local function is_open()
  return ui.win ~= nil and vim.api.nvim_win_is_valid(ui.win)
end

-- -- Rows ------------------------------------------------------------------
--
-- { kind, icon, text, detail, warning, depth, key = of an expandable node, bold,
--   name = what y copies, source, schema, table }

local function table_rows(add, base, tbl)
  for _, column in ipairs(tbl.columns) do
    add(vim.tbl_extend("force", base, {
      kind = "column",
      icon = column.primary and "primary" or column.foreign and "foreign" or "column",
      text = column.name,
      name = column.name,
      detail = column.type .. (column.not_null and "" or "?"),
    }))
  end
  local function key(icon, text, name)
    add(vim.tbl_extend("force", base, { kind = "key", icon = icon, text = text, name = name }))
  end
  local function list(names)
    return "(" .. table.concat(names, ", ") .. ")"
  end
  if tbl.primary then
    key("primary", "primary key " .. list(tbl.primary.columns), tbl.primary.name)
  end
  for _, foreign in ipairs(tbl.foreign) do
    key("foreign", ("%s → %s%s"):format(list(foreign.columns), foreign.table, list(foreign.references)), foreign.name)
  end
  for _, index in ipairs(tbl.indexes) do
    key("index", index.name .. " " .. list(index.columns) .. (index.unique and " unique" or ""), index.name)
  end
  if not tbl.keys_loaded then
    add(vim.tbl_extend("force", base, { kind = "hint", detail = "loading keys…" }))
  end
end

local function schema_rows(add, source, model)
  local filter = ui.filter and ui.filter:lower()
  for _, item in ipairs(model.schemas) do
    local key = source.name .. "\n" .. item.name
    local base = { source = source, schema = item }
    add(vim.tbl_extend("error", base, {
      kind = "schema",
      icon = "schema",
      text = item.name,
      name = item.name,
      depth = 1,
      key = key,
      bold = item.name == model.current,
      detail = item.tables and #item.tables .. "" or nil,
    }))
    for _, tbl in ipairs((ui.open[key] or filter) and item.tables or {}) do
      if not filter or tbl.name:lower():find(filter, 1, true) then
        local table_key = key .. "\n" .. tbl.name
        base.table = tbl
        add(vim.tbl_extend("error", base, {
          kind = "table",
          icon = tbl.kind,
          text = tbl.name,
          name = tbl.name,
          depth = 2,
          key = table_key,
        }))
        if ui.open[table_key] then
          base.depth = 3
          table_rows(add, base, tbl)
          base.depth = nil
        end
      end
    end
  end
end

local function build_rows()
  local ctx, rows = ui.ctx, {}
  local function add(row)
    row.depth = row.depth or 0
    table.insert(rows, row)
  end
  for _, source in ipairs(ctx.sources) do
    local connection = ctx.connections[source.name]
    local used = connection and connection.source or source -- another profile may be active by now
    local notes = { used.kind == "spring" and table.concat(vim.list_extend({ "Spring" }, used.profiles), " ") or nil }
    if ctx.connecting[source.name] then
      table.insert(notes, "connecting…")
    elseif connection then
      table.insert(notes, connection.manual and "manual commit" or nil)
    end
    local warnings = {}
    if connection and connection.read_only then
      table.insert(warnings, "read-only")
    end
    if used.url ~= source.url or not vim.deep_equal(used.profiles, source.profiles) then
      table.insert(warnings, "configuration changed, reconnect (d)")
    end
    if connection and connection.dirty then
      table.insert(warnings, "● uncommitted changes")
    end
    add({
      kind = "source",
      icon = "source",
      off = not connection,
      text = source.name,
      name = source.name,
      key = connection and source.name,
      bold = source.name == ctx.active,
      detail = table.concat(notes, ", "),
      warning = table.concat(warnings, "  "),
      source = source,
    })
    if connection and connection.model.current and not connection.shown then
      connection.shown = true -- the current schema starts out open
      ui.open[source.name .. "\n" .. connection.model.current] = true
    end
    if connection and ui.open[source.name] then
      schema_rows(add, source, connection.model)
    end
  end
  if #ctx.sources == 0 then
    add({ kind = "hint", detail = "No data sources, a adds one" })
  end
  if ctx.hint then
    add({ kind = "hint", detail = ctx.hint })
  end
  return rows
end

--- Draws the window again, if it is open.
function M.refresh()
  if not is_open() then
    return
  end
  ui.rows = build_rows()
  local lines, marks = {}, {}
  for i, row in ipairs(ui.rows) do
    local line = ""
    local function put(text, group)
      if text and text ~= "" then
        if group then
          table.insert(marks, { i - 1, #line, #line + #text, group })
        end
        line = line .. text
      end
    end
    put(("  "):rep(row.depth) .. (row.key and (ui.open[row.key] and "▾ " or "▸ ") or "  "))
    if row.icon then
      put(ICONS[row.icon][1], row.off and "TestConsoleMuted" or ICONS[row.icon][2])
      put(" ")
      put(row.text, row.bold and "TestConsoleTab" or nil)
      put(row.detail and row.detail ~= "" and "  ")
    end
    put(row.detail, "TestConsoleMuted")
    if row.warning and row.warning ~= "" then
      put("  ")
      put(row.warning, "DiagnosticWarn")
    end
    lines[i] = line:gsub("%s+$", ""):gsub("\n", " ")
  end
  vim.bo[ui.buf].modifiable = true
  vim.api.nvim_buf_set_lines(ui.buf, 0, -1, false, lines)
  vim.bo[ui.buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(ui.buf, ns, 0, -1)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(
      ui.buf,
      ns,
      mark[1],
      mark[2],
      { end_col = mark[3], hl_group = mark[4], strict = false }
    )
  end
  local filter = ui.filter and "  %#DiagnosticWarn#/" .. ui.filter:gsub("%%", "%%%%") or ""
  vim.wo[ui.win].winbar = " %#TestConsoleTab#Database%*" .. filter .. "%=%#TestConsoleMuted#? help "
end

-- -- Actions ---------------------------------------------------------------

local function row_at_cursor()
  return ui.rows[vim.api.nvim_win_get_cursor(0)[1]] or {}
end

-- An action on the row under the cursor, if it has a `field`.
local function on(field, action)
  return function()
    local row = row_at_cursor()
    if row[field] then
      action(row)
    end
  end
end

-- The connection of the row's data source, which becomes the active one.
local function connected(row, callback)
  database.activate(ui.ctx, row.source.name)
  database.connect(ui.ctx, row.source.name, callback)
end

local function with_keys(connection, tbl)
  if not tbl.keys_loaded then
    schema.load_keys(connection.client, { tbl }, function(err)
      if err then
        vim.notify(err, vim.log.levels.WARN)
      end
      M.refresh()
    end)
  end
end

local function expand(row, open)
  if open == nil then
    open = not ui.open[row.key]
  end
  ui.open[row.key] = open or nil
  local connection = ui.ctx.connections[row.source.name]
  if open and row.kind == "table" then
    with_keys(connection, row.table)
  elseif open and row.kind == "schema" and not row.schema.tables then
    schema.load_tables(connection.client, row.schema, function(err)
      if err then
        vim.notify(err, vim.log.levels.ERROR)
      end
      M.refresh()
    end)
  end
  M.refresh()
end

local function open_source(row)
  connected(row, function(connection)
    ui.open[row.source.name] = true
    M.refresh()
  end)
end

local function enter(row)
  if row.kind == "source" then
    if ui.ctx.connections[row.source.name] then
      database.activate(ui.ctx, row.source.name)
      expand(row)
    else
      open_source(row)
    end
  elseif row.kind == "table" then
    connected(row, function(connection)
      require("config.database.grid").open_table(connection, row.table)
    end)
  elseif row.key then
    expand(row)
  end
end

local function open_console(row)
  if row.source then
    database.activate(ui.ctx, row.source.name)
  end
  require("config.database.console").open(ui.ctx)
end

local function refresh_all(row)
  database.refresh_sources(ui.ctx)
  local connection = row.source and ui.ctx.connections[row.source.name]
  if connection then
    database.refresh_schema(ui.ctx, connection)
  end
end

local function taken(name)
  return database.find_source(ui.ctx, name) ~= nil
end

local function add_source()
  local ctx = ui.ctx
  sources.edit(ctx.root, nil, taken, function()
    database.refresh_sources(ctx)
  end)
end

local function edit_source(row)
  local ctx, source = ui.ctx, row.source
  if source.kind == "spring" then
    vim.notify(source.name .. " comes from the application's properties, change it there")
    return
  end
  database.disconnect(ctx, source.name, function()
    sources.edit(ctx.root, source, taken, function(name)
      if name ~= source.name then
        require("config.database.console").renamed(ctx, source.name, name)
        ctx.active = ctx.active == source.name and name or ctx.active
      end
      ctx.passwords[source.name] = nil
      database.refresh_sources(ctx)
    end)
  end)
end

local function delete_source(row)
  local ctx, source = ui.ctx, row.source
  if source.kind == "spring" then
    vim.notify(source.name .. " comes from the application's properties, remove it there")
  elseif vim.fn.confirm("Delete the data source " .. source.name .. "?", "&Delete\n&Cancel", 2) == 1 then
    database.disconnect(ctx, source.name, function()
      sources.store(ctx.root, source.name, nil)
      ctx.active = ctx.active ~= source.name and ctx.active or nil
      ctx.passwords[source.name] = nil
      database.refresh_sources(ctx)
    end)
  end
end

local function copy_name(row)
  vim.fn.setreg('"', row.name)
  if vim.fn.has("clipboard") == 1 then
    vim.fn.setreg("+", row.name)
  end
  vim.notify(row.name .. " copied")
end

local function show_ddl(row)
  connected(row, function(connection)
    local function show()
      local text = schema.ddl(connection.model, row.table, true)
      if row.table.kind == "view" then
        text = "-- a view, its columns are:\n" .. text
      end
      cells.show({ name = row.table.name, type = "DDL" }, text, "sql")
    end
    if row.table.keys_loaded then
      show()
    else
      schema.load_keys(connection.client, { row.table }, show)
    end
  end)
end

local function filter()
  vim.ui.input({ prompt = "Tables containing (empty: all): ", default = ui.filter }, function(text)
    if text then
      ui.filter = text ~= "" and text or nil
      M.refresh()
    end
  end)
end

-- An action of init.lua on the connection of the row under the cursor.
local function on_connection(action, ...)
  local arguments = { ... }
  return on("source", function(row)
    local connection = ui.ctx.connections[row.source.name]
    if connection then
      database[action](connection, unpack(arguments))
    else
      vim.notify(row.source.name .. " is not connected")
    end
  end)
end

local function use_schema(row)
  connected(row, function(connection)
    database.use_schema(ui.ctx, connection, row.schema.name)
  end)
end

local KEYS = {
  { "<CR>", on("source", enter), "Connect, expand, or open the table's data" },
  {
    "l",
    on("key", function(row)
      expand(row, true)
    end),
    "Expand (columns, keys, indexes of a table)",
  },
  {
    "h",
    on("key", function(row)
      expand(row, false)
    end),
    "Collapse",
  },
  { "za", on("key", expand), "Expand or collapse" },
  {
    "c",
    function()
      open_console(row_at_cursor())
    end,
    "SQL console",
  },
  {
    "r",
    function()
      refresh_all(row_at_cursor())
    end,
    "Refresh",
  },
  { "a", add_source, "Add a data source" },
  { "e", on("source", edit_source), "Edit the data source" },
  { "x", on("source", delete_source), "Delete the data source" },
  {
    "d",
    on("source", function(row)
      database.disconnect(ui.ctx, row.source.name)
    end),
    "Disconnect",
  },
  { "y", on("name", copy_name), "Copy the name" },
  { "D", on("table", show_ddl), "Show the DDL" },
  { "s", on("schema", use_schema), "Make this the current schema" },
  { "/", filter, "Filter tables" },
  { "t", on_connection("toggle_auto_commit"), "Auto-commit on / off" },
  { "C", on_connection("end_transaction", "commit"), "Commit" },
  { "U", on_connection("end_transaction", "rollback"), "Roll back" },
  { "R", on_connection("toggle_read_only"), "Read-only on / off" },
}

-- -- Window ----------------------------------------------------------------

local function close()
  if is_open() then
    pcall(vim.api.nvim_win_close, ui.win, true)
  end
  ui.win = nil
end

local function ensure_buffer()
  if ui.buf and vim.api.nvim_buf_is_valid(ui.buf) then
    return
  end
  ui.buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(ui.buf, "java-analyzer-database://tree")
  vim.bo[ui.buf].bufhidden = "hide"
  vim.bo[ui.buf].modifiable = false
  vim.bo[ui.buf].filetype = "database-tree"
  for _, map in ipairs(vim.list_extend({ { "q", close, "Close" } }, KEYS)) do
    vim.keymap.set("n", map[1], map[2], { buffer = ui.buf, silent = true, nowait = true, desc = map[3] })
  end
  vim.keymap.set("n", "<2-LeftMouse>", "<CR>", { buffer = ui.buf, remap = true })
  vim.keymap.set("n", "?", function()
    cells.help(KEYS)
  end, { buffer = ui.buf, desc = "Help" })
end

--- :Database — opens the window for the project of the current buffer, or closes it.
function M.toggle()
  if is_open() and vim.api.nvim_win_get_tabpage(ui.win) == vim.api.nvim_get_current_tabpage() then
    close()
    return
  end
  close()
  ui.ctx = database.context()
  ensure_buffer()
  vim.b[ui.buf].database_root = ui.ctx.root
  require("config.spring_run.test_view").set_highlights()
  local width = math.max(30, math.min(50, math.floor(vim.o.columns / 4)))
  ui.win = output.open_window(ui.buf, { split = "left", win = -1, width = width })
  vim.wo[ui.win][0].winfixheight = false
  vim.wo[ui.win][0].winfixwidth = true
  vim.wo[ui.win][0].cursorline = true
  vim.api.nvim_set_current_win(ui.win)
  M.refresh()
  database.refresh_sources(ui.ctx)
end

return M
