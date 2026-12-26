-- The database context a project shares: its data sources, which of them is
-- active, and the connections. Consoles, .sql buffers, completion and queries
-- in Java code all go through here.
--
-- context: { root, sources, hint, active = source name, connections = by name,
--            passwords = by name, for this session only, ask = by name, whether to
--            ask for a password none is configured for }
-- connection: { name, source, client, model (see schema.lua), read_only,
--               manual = commits by hand, begun = after a typed BEGIN,
--               dirty = has uncommitted changes }

local client = require("config.database.client")
local lsp = require("config.spring_run.lsp")
local schema = require("config.database.schema")
local sources = require("config.database.sources")
local sql = require("config.database.sql")

local M = {}

local contexts = {} -- by root

--- Shows a new state in the windows that are open.
function M.changed()
  for _, name in ipairs({ "tree", "grid", "check" }) do
    local window = package.loaded["config.database." .. name]
    if window then
      window.refresh()
    end
  end
end

--- The context of a buffer (default: the current one).
function M.context(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local root = vim.b[bufnr].database_root or lsp.project_root(bufnr)
  contexts[root] = contexts[root]
    or { root = root, sources = {}, connections = {}, connecting = {}, passwords = {}, ask = {} }
  return contexts[root]
end

function M.find_source(ctx, name)
  for _, source in ipairs(ctx.sources) do
    if source.name == name then
      return source
    end
  end
end

--- The connection of the active data source, if there is one.
function M.connection(ctx)
  return ctx.active and ctx.connections[ctx.active]
end

--- What completion knows: the live structure, else the last one written.
function M.model(ctx)
  local connection = M.connection(ctx)
  if connection and #connection.model.schemas > 0 then
    return connection.model
  end
  local model = schema.offline(ctx.root)
  -- never the tables of another data source
  return model and (not ctx.active or model.source == ctx.active) and model or nil
end

--- Finds the data sources again. `callback()` is optional.
function M.refresh_sources(ctx, callback)
  sources.list(ctx.root, function(list, hint, choices)
    ctx.sources, ctx.hint, ctx.choices = list, hint, choices
    M.changed()
    if callback then
      callback()
    end
  end)
end

function M.activate(ctx, name)
  if ctx.active ~= name then
    ctx.active = name
    local connection = M.connection(ctx)
    if connection and connection.loaded then
      schema.write(ctx.root, name, connection.model)
    end
    M.changed()
  end
end

local function flush(connection)
  local waiting = connection.waiting
  connection.waiting = {}
  for _, callback in ipairs(waiting) do
    callback()
  end
end

--- Loads the structure again, and writes schema.sql when it is complete.
function M.refresh_schema(ctx, connection)
  local old = connection.model
  local model = { dialect = old.dialect, quote = old.quote, folding = old.folding, schemas = {} }
  connection.generation = (connection.generation or 0) + 1
  local generation = connection.generation
  schema.load(connection.client, model, function()
    return connection.generation == generation and not connection.client.gone
  end, function(loaded, done)
    -- keep the old one on display until there is something to see
    connection.model = loaded
    connection.loaded = done
    if done and ctx.active == connection.name then
      schema.write(ctx.root, connection.name, loaded)
    end
    M.changed()
    if done then
      flush(connection)
    end
  end, function(err)
    vim.notify("Could not read the database structure: " .. err, vim.log.levels.WARN)
    flush(connection)
  end)
end

--- Calls `callback()` once the structure of a new connection is there.
function M.when_loaded(connection, callback)
  table.insert(connection.waiting, callback)
  if connection.loaded then
    flush(connection)
  end
end

-- -- Connecting ------------------------------------------------------------

-- Fills in the placeholders of a source and asks for what is missing. Returns
-- the connect options, or nil and why not ("" when the user cancelled).
local function connect_options(ctx, source)
  if source.unlinked then
    return nil, ("%s: %s is not in the project's configuration"):format(source.name, source.link.prefix)
  elseif not source.url then
    return nil, source.name .. " has no url yet, e in the database window edits it"
  end
  for _, field in ipairs({ "url", "user" }) do
    if source.missing[field] then
      local text = "%s: %s is not set (used in its %s). e in the database window asks for it"
      return nil, text:format(source.name, source.missing[field], field)
    end
  end
  local options = { cwd = source.cwd, driver = source.driver, url = source.url, user = source.user }
  if sources.in_memory(options.url) then
    return nil,
      ("%s is an in-memory database: it only exists inside the running application, and connecting from here "):format(
        source.name
      ) .. "would show a new, empty one. Use a file (jdbc:h2:file:./data/app) or H2's TCP server to look into it."
  end
  local file = sources.missing_file(options.url, source.cwd)
  if file and vim.fn.confirm(file .. " does not exist. Create an empty database?", "&Create\n&Cancel", 2) ~= 1 then
    return nil, ""
  end
  options.password = source.password
  if source.ask_password or ctx.ask[source.name] or source.missing.password then
    options.password = ctx.passwords[source.name]
    if not options.password then
      local prompt = ("Password of %s for %s: "):format(options.user or "?", source.name)
      local typed = vim.fn.inputsecret({ prompt = prompt, cancelreturn = vim.NIL })
      if typed == vim.NIL then
        return nil, ""
      end
      options.password = typed
    end
    ctx.passwords[source.name] = options.password
  end
  options.read_only = source.read_only or sources.is_production(source)
  return options
end

local function opened(ctx, source, options, db, result)
  local connection = {
    name = source.name,
    source = source,
    client = db,
    waiting = {}, -- for the structure
    read_only = options.read_only,
    model = {
      dialect = sql.dialect(options.url),
      quote = result.quote ~= "" and result.quote or '"',
      folding = result.folding,
      schemas = {},
    },
  }
  ctx.connections[source.name] = connection
  if options.read_only and not source.read_only then
    vim.notify(source.name .. " looks like production: opened read-only (R in the database window changes that)")
  end
  M.refresh_schema(ctx, connection)
  return connection
end

local function connect_error(source, options, message)
  for _, secret in ipairs({ options.password or "", options.url }) do
    if secret ~= "" then
      message = message:gsub(vim.pesc(secret), function()
        return secret == options.url and sources.shown_url(secret) or "***"
      end)
    end
  end
  message = message:gsub("; SQL statement:.*$", "")
  if message:find("already in use", 1, true) then
    message = message .. "\nThe application has the file open. Adding ;AUTO_SERVER=TRUE to its url lets both in."
  end
  return ("Cannot connect to %s: %s"):format(source.name, message)
end

-- Starts a client for `source` with the driver of the project.
local function open_client(ctx, source, options, on_done)
  local function start(info)
    options.info = info
    client.connect(ctx.root, options, on_done)
  end
  local any = source.uri and source or vim.iter(ctx.sources):find(function(other)
    return other.uri
  end)
  if any and lsp.client(ctx.root) then
    lsp.classpath(any.uri, start, "runtime", ctx.root)
  else
    start()
  end
end

--- Tries whether `source` can be connected to. `callback(ok, message)`; no
--- callback when the user cancelled.
function M.test(ctx, source, callback)
  local options, problem = connect_options(ctx, source)
  if not options then
    if problem ~= "" then
      callback(false, problem)
    end
    return
  end
  options.on_exit = function() end
  open_client(ctx, source, options, function(db, result)
    if db then
      -- answered when the process ends: it may have a database file locked
      db.pending.closing = function()
        callback(true, ("%s: connected to %s %s"):format(source.name, result.product, result.version))
      end
      db:close()
    else
      ctx.passwords[source.name] = nil
      callback(false, connect_error(source, options, result))
    end
  end)
end

--- Connects a data source, whose definition is read again first: another
--- profile may be active now. `callback(connection)` only comes on success.
function M.connect(ctx, name, callback)
  if ctx.connections[name] then
    callback(ctx.connections[name])
    return
  elseif ctx.connecting[name] then
    table.insert(ctx.connecting[name], callback)
    return
  end
  local waiting = { callback }
  ctx.connecting[name] = waiting
  local function finish(connection, message)
    ctx.connecting[name] = nil
    M.changed()
    if message and message ~= "" then
      vim.notify(message, vim.log.levels.ERROR)
    end
    for _, waiter in ipairs(connection and waiting or {}) do
      waiter(connection)
    end
  end
  M.refresh_sources(ctx, function()
    local source = M.find_source(ctx, name)
    if not source then
      finish(nil, "There is no data source called " .. name .. " anymore")
      return
    end
    local options, problem = connect_options(ctx, source)
    if not options then
      finish(nil, problem)
      return
    end
    options.on_exit = function(message)
      ctx.connections[name] = nil
      M.changed()
      vim.notify(("Lost the connection to %s: %s"):format(name, message), vim.log.levels.ERROR)
    end
    open_client(ctx, source, options, function(db, result)
      if db then
        finish(opened(ctx, source, options, db, result))
        return
      end
      ctx.passwords[name] = nil -- it may have been the wrong one
      local message = connect_error(source, options, result)
      if options.user and not options.password then
        ctx.ask[name] = true -- the application may get it from somewhere we do not see
        message = message .. "\nIt was tried without a password; connecting again asks for one."
      end
      finish(nil, message)
    end)
  end)
end

--- Makes sure a data source is active: asks which one if none is yet and there
--- are several. `callback(name)`.
function M.pick_source(ctx, callback)
  local function use(name)
    M.activate(ctx, name)
    callback(name)
  end
  if ctx.active then
    callback(ctx.active)
    return
  end
  M.refresh_sources(ctx, function()
    local names = vim.tbl_map(function(source)
      return source.name
    end, ctx.sources)
    if #names == 0 then
      vim.notify("No data source here. a in :Database adds one. " .. (ctx.hint or ""), vim.log.levels.WARN)
    elseif #names == 1 then
      use(names[1])
    else
      vim.ui.select(names, { prompt = "Data source:" }, function(name)
        if name then
          use(name)
        end
      end)
    end
  end)
end

--- The connection of the active data source, connecting it if necessary.
function M.with_connection(ctx, callback)
  M.pick_source(ctx, function(name)
    M.connect(ctx, name, callback)
  end)
end

-- -- Transactions ----------------------------------------------------------

-- `callback()` on success only.
local function request(connection, command, arguments, callback)
  connection.client:request(command, arguments, function(result)
    if result.error then
      vim.notify(("%s: %s"):format(connection.name, result.error), vim.log.levels.ERROR)
    elseif callback then
      callback()
    end
    M.changed()
  end)
end

--- Ends the transaction; `how` is "commit" or "rollback".
function M.end_transaction(connection, how, callback)
  local function done()
    connection.dirty, connection.begun = false, false
    if callback then
      callback()
    end
  end
  if connection.begun then -- JDBC does not know about a transaction started in SQL
    request(connection, "run", { how, 0, 0, 0, 0 }, done)
  elseif connection.manual then
    request(connection, how, {}, done)
  else
    vim.notify("Nothing to " .. how .. ": every statement is committed at once (t changes that)")
  end
end

-- Calls `callback()` once there are no uncommitted changes, unless cancelled.
local function settle(connection, callback)
  if not connection.dirty then
    callback()
    return
  end
  local question = connection.name .. " has uncommitted changes."
  local choice = vim.fn.confirm(question, "&Commit\n&Roll back\nC&ancel", 3)
  if choice == 1 or choice == 2 then
    M.end_transaction(connection, choice == 1 and "commit" or "rollback", callback)
  end
end

function M.toggle_auto_commit(connection)
  settle(connection, function()
    request(connection, "autocommit", { connection.manual and 1 or 0 }, function()
      connection.manual = not connection.manual
    end)
  end)
end

--- For this session only.
function M.toggle_read_only(connection)
  if connection.read_only and sources.is_production(connection.source) then
    local question = connection.name .. " looks like production. Allow changes for this session?"
    if vim.fn.confirm(question, "&Allow\n&Cancel", 2) ~= 1 then
      return
    end
  end
  settle(connection, function()
    -- a query started the transaction already, and drivers refuse inside one
    local function set()
      request(connection, "readonly", { connection.read_only and 0 or 1 }, function()
        connection.read_only = not connection.read_only
      end)
    end
    if connection.manual then
      request(connection, "rollback", {}, set)
    else
      set()
    end
  end)
end

--- Makes another schema the current one.
function M.use_schema(ctx, connection, name)
  request(connection, "use", { name }, function()
    M.refresh_schema(ctx, connection)
  end)
end

--- Disconnects, after asking what to do with uncommitted changes.
function M.disconnect(ctx, name, callback)
  local connection = ctx.connections[name]
  if not connection then
    if callback then
      callback()
    end
    return
  end
  settle(connection, function()
    ctx.connections[name] = nil
    connection.client:close()
    M.changed()
    if callback then
      callback()
    end
  end)
end

-- -- Running ---------------------------------------------------------------

--- Whether `statements` may run: refuses changes on a read-only connection and
--- asks before the ones that are hard to undo.
function M.allowed(connection, statements)
  local dangers = {}
  for _, statement in ipairs(statements) do
    local class = sql.classify(statement)
    if connection.read_only and not class.reads then
      local text = "%s is read-only, not run: %s\nR in the database window allows changes for this session"
      vim.notify(text:format(connection.name, statement.text:sub(1, 200)), vim.log.levels.ERROR)
      return false
    elseif class.danger then
      table.insert(dangers, class.danger .. ":\n" .. statement.text:sub(1, 500))
    end
  end
  if #dangers == 0 then
    return true
  end
  return vim.fn.confirm(table.concat(dangers, "\n\n"), "&Run on " .. connection.name:gsub("&", "") .. "\n&Cancel", 2)
    == 1
end

--- Keeps track of the transaction after `statement` succeeded.
function M.ran(connection, statement)
  local class = sql.classify(statement)
  if class.first == "begin" or class.first == "start" then
    connection.begun = not connection.manual
  elseif class.first == "commit" or class.first == "end" or statement.text:lower():find("^rollback%s*%a*$") then
    connection.dirty, connection.begun = false, false
  elseif not class.reads and (connection.manual or connection.begun) then
    connection.dirty = true
  end
  return class
end

-- Exiting cannot be called off here, but nothing should get lost silently.
vim.api.nvim_create_autocmd("ExitPre", {
  callback = function()
    for _, ctx in pairs(contexts) do
      for _, connection in pairs(ctx.connections) do
        local question = connection.name .. " has uncommitted changes."
        if connection.dirty and vim.fn.confirm(question, "&Commit\n&Roll back", 1) == 1 then
          M.end_transaction(connection, "commit")
          vim.wait(10000, function()
            return not connection.dirty or connection.client.gone ~= nil
          end, 10)
        end
      end
    end
  end,
})

vim.api.nvim_create_autocmd("VimLeavePre", { callback = client.close_all })

return M
