-- The dialog of a data source: every setting with where it comes from. What
-- is not set here follows the project's application*.yml / .properties, and
-- every change is saved right away.

local database = require("config.database")
local env_file = require("config.spring_run.env_file")
local form = require("config.spring_run.form")
local project = require("config.database.project")
local prompts = require("config.spring_run.prompts")
local sources = require("config.database.sources")
local variables = require("config.database.variables")

local M = {}

local HIDDEN = "••••••"
local TEMPLATES = {
  { "PostgreSQL", "jdbc:postgresql://localhost:5432/%s" },
  { "MySQL", "jdbc:mysql://localhost:3306/%s" },
  { "MariaDB", "jdbc:mariadb://localhost:3306/%s" },
  { "SQL Server", "jdbc:sqlserver://localhost:1433;databaseName=%s;encrypt=false" },
  { "Oracle", "jdbc:oracle:thin:@//localhost:1521/%s" },
  { "H2 file", "jdbc:h2:file:./data/%s" },
  { "SQLite file", "jdbc:sqlite:%s.db" },
}

-- { ctx, name = of the source shown, buf, win, rows, reveal, origin }
local ui = nil

local function current()
  return ui and database.find_source(ui.ctx, ui.name)
end

local function taken(ctx, name)
  return database.find_source(ctx, name) ~= nil
end

local function unique_name(ctx, base)
  local name, i = base, 2
  while taken(ctx, name) do
    name, i = base .. " " .. i, i + 1
  end
  return name
end

local function group_label(group)
  local place = group.fields.url.place
  local profile = group.profile and " [" .. group.profile .. "]" or ""
  return ("%s%s — %s"):format(group.prefix, profile, place)
end

-- -- Saving ----------------------------------------------------------------

-- The stored entry of `source`; one linked to the project if there is none.
local function entry_of(source)
  return vim.deepcopy(source.entry) or { name = source.name, link = source.link }
end

-- Reads everything again and shows the result.
local function refresh()
  local mine = ui
  database.refresh_sources(ui.ctx, function()
    if ui == mine then
      M.render()
    end
  end)
end

-- Stores `entry` in place of `source`.
local function save(source, entry)
  local mine, ctx = ui, ui.ctx
  if not sources.store(ctx.root, source.entry and source.name, entry) then
    return
  end
  if entry.name ~= source.name then
    require("config.database.console").renamed(ctx, source.name, entry.name)
    ctx.active = ctx.active == source.name and entry.name or ctx.active
    mine.name = entry.name
  end
  refresh()
end

local function change(source, field, value)
  local entry = entry_of(source)
  entry[field] = value
  save(source, entry)
end

-- -- Variables -------------------------------------------------------------

-- Asks for the value of a variable and where to keep it.
local function edit_variable(source, name)
  local root = ui.ctx.root
  local value
  if env_file.is_secret(name, "x") then
    value = vim.fn.inputsecret({ prompt = name .. " = ", cancelreturn = vim.NIL })
    value = value ~= vim.NIL and value or nil
  else
    local old = source.lookup(name)
    value = prompts.input({ prompt = name .. " = ", default = old })
  end
  if not value then
    return false
  end
  local path = variables.file(root, source)
  local shown = vim.fs.relpath(root, path) or path
  local ignore = env_file.is_exposed(root, path) and vim.fs.relpath(root, path) ~= nil
  local keep = "Save in " .. shown .. (ignore and " and add it to .gitignore" or "")
  local choice = prompts.select({ keep, "Only until Neovim closes" }, { prompt = "Where to keep " .. name .. "?" })
  if choice == keep then
    local err = ignore and env_file.ignore(root, path) or env_file.update(path, { [name] = value })
    if err then
      vim.notify("Not saved: " .. err, vim.log.levels.ERROR)
      return false
    end
    variables.set_for_session(root, name, nil)
  elseif choice then
    variables.set_for_session(root, name, value)
  end
  return choice ~= nil
end

local function variable_rows(source)
  local rows, seen = {}, {}
  for _, field in ipairs({ "url", "user", "password", "driver" }) do
    local names = variables.names(source.raw[field])
    vim.list_extend(names, variables.names(source[field]))
    for _, name in ipairs(names) do
      if not seen[name] then
        seen[name] = true
        local value, origin = source.lookup(name)
        local secret = value and (field == "password" or env_file.is_secret(name, value)) and not ui.reveal
        table.insert(rows, {
          label = "  " .. name,
          group = "Identifier",
          value = value and (secret and HIDDEN or value) or "",
          placeholder = source.missing[field] == name and "not set, <CR> to set it" or "not set, its default is used",
          warn = source.missing[field] == name,
          note = origin,
          edit = function()
            if edit_variable(source, name) then
              refresh()
            end
          end,
        })
      end
    end
  end
  if #rows > 0 then
    table.insert(rows, 1, { label = "Variables", value = "" })
  end
  return rows
end

-- -- Settings --------------------------------------------------------------

local function choose_link(source)
  local choices = {}
  for _, group in ipairs(ui.ctx.choices or {}) do
    table.insert(choices, { label = group_label(group), link = { module = group.module, prefix = group.prefix, profile = group.profile } })
  end
  if source.link then
    table.insert(choices, { label = "Nowhere: copy the settings here", unlink = true })
  end
  if #choices == 0 then
    vim.notify("No data source in the project's configuration. " .. (ui.ctx.hint or ""), vim.log.levels.WARN)
    return
  end
  local choice = prompts.select(choices, {
    prompt = "Take the settings from:",
    format_item = function(item)
      return item.label
    end,
  })
  if not choice then
    return
  end
  local entry = entry_of(source)
  if choice.unlink then
    entry.link = nil
    for _, field in ipairs({ "url", "user", "driver" }) do
      entry[field] = source.raw[field]
    end
    local password = source.raw.password
    if password and sources.is_reference(password) then
      entry.password = password
    elseif password then
      vim.notify("The password was not copied: it is written out in the project's configuration")
    end
  else
    entry = { name = entry.name, link = choice.link, readOnly = entry.readOnly, envFile = entry.envFile }
  end
  save(source, entry)
end

local function edit_url(source)
  local url = prompts.input({ prompt = "URL: ", default = source.raw.url or "jdbc:" })
  url = url and vim.trim(url)
  if not url or url == source.raw.url then
    return
  elseif url == "" then
    change(source, "url", nil)
  elseif sources.has_password(url) then
    vim.fn.histdel("input", -1) -- the history is saved
    vim.notify("Not stored: leave the password out of the url, it has its own row", vim.log.levels.ERROR)
  elseif not (url:find("^%a[%w+]*:") or url:find("^%${")) then
    vim.notify("A url looks like jdbc:postgresql://localhost:5432/shop or ${DB_URL}", vim.log.levels.ERROR)
  else
    change(source, "url", url)
  end
end

local function edit_password(source)
  local ctx = ui.ctx
  local variable = source.name:upper():gsub("[^%w]+", "_"):gsub("^(%d)", "_%1") .. "_PASSWORD"
  local TYPE, SAVE = "Type it, keep it until Neovim closes", "Type it, save it as ${" .. variable .. "}"
  local NAME, ASK = "Name the variable that has it", "Ask when connecting"
  local choices = { TYPE, SAVE, NAME, ASK }
  local theirs = source.group and source.group.fields.password
  if theirs and source.entry and (source.entry.password or source.entry.askPassword) then
    table.insert(choices, 1, "As in " .. theirs.place)
  end
  local choice = prompts.select(choices, { prompt = "Password:" })
  local entry = entry_of(source)
  entry.password, entry.askPassword = nil, nil
  if not choice then
    return
  elseif choice == TYPE then
    local typed = vim.fn.inputsecret({ prompt = "Password: ", cancelreturn = vim.NIL })
    if typed == vim.NIL then
      return
    end
    ctx.passwords[source.name] = typed
    entry.askPassword = true
  elseif choice == SAVE then
    if not edit_variable(source, variable) then
      return
    end
    entry.password = "${" .. variable .. "}"
  elseif choice == NAME then
    local name = prompts.input({ prompt = "Variable: ", default = variable })
    name = name and vim.trim(name):gsub("^%${", ""):gsub("}$", "")
    if not name then
      return
    elseif not sources.is_reference("${" .. name .. "}") then
      vim.fn.histdel("input", -1) -- could be the password itself
      vim.notify("Not the name of a variable", vim.log.levels.ERROR)
      return
    end
    entry.password = "${" .. name .. "}"
  elseif choice == ASK then
    ctx.passwords[source.name] = nil
    entry.askPassword = true
  end
  save(source, entry)
end

local function rename(source)
  local name = prompts.input({ prompt = "Name: ", default = source.name })
  name = name and vim.trim(name)
  if not name or name == "" or name == source.name then
    return
  elseif taken(ui.ctx, name) then
    vim.notify("There already is a data source called " .. name, vim.log.levels.ERROR)
    return
  end
  -- the connection, its console and its schema go by the name
  database.disconnect(ui.ctx, source.name, function()
    ui.ctx.passwords[name] = ui.ctx.passwords[source.name]
    local entry = entry_of(source)
    entry.name = name
    save(source, entry)
  end)
end

-- The value of a setting, with what its variables stand for.
local function shown(source, field)
  local raw, value = source.raw[field], source[field]
  if not raw then
    return ""
  end
  local function mask(text)
    local secret = field == "password" or field == "url" and sources.shown_url(text) ~= text
    if ui.reveal or not secret or (field == "password" and sources.is_reference(text)) then
      return text
    end
    return field == "password" and HIDDEN or sources.shown_url(text)
  end
  return mask(raw) .. (value ~= raw and not source.missing[field] and "  →  " .. mask(value) or "")
end

local function form_rows(source)
  local entry = source.entry or {}
  -- `x` on a row with `own` goes back to what the project says
  local function row(field, label, placeholder, edit)
    return {
      label = label,
      value = shown(source, field),
      placeholder = placeholder,
      note = source.places[field] or (source.link and entry[field] and "set here") or nil,
      own = field,
      edit = function()
        edit(source)
      end,
    }
  end
  local function plain(field, label, opts)
    return function()
      local default = field == "envFile" and entry.envFile or source.raw[field]
      local text = prompts.input(vim.tbl_extend("force", { prompt = label .. ": ", default = default }, opts or {}))
      if text and vim.trim(text) ~= (default or "") then
        change(source, field, vim.trim(text) ~= "" and vim.trim(text) or nil)
      end
    end
  end
  local link = source.group and group_label(source.group)
    or source.link and source.link.prefix .. " (not found)"
    or ""
  local production = sources.is_production(source)
  local rows = {
    {
      label = "Name",
      value = source.name,
      edit = function()
        rename(source)
      end,
    },
    {
      label = "Settings from",
      value = link,
      placeholder = "this form, <CR> to take them from the project",
      warn = source.unlinked,
      edit = function()
        choose_link(source)
      end,
    },
    row("url", "URL", "<CR> to set it", edit_url),
    row("user", "User", "none", plain("user", "User")),
    row("password", "Password", ui.ctx.passwords[source.name] and "typed" or source.ask_password and "asked for when connecting" or "none", edit_password),
    row("driver", "Driver class", "found by the url", plain("driver", "Driver class")),
    {
      label = "Access",
      value = entry.readOnly and "read-only" or production and "read-only (looks like production)" or "read and write",
      edit = function()
        change(source, "readOnly", not entry.readOnly or nil)
      end,
    },
    {
      label = "Env file",
      value = entry.envFile or "",
      placeholder = "that of the run configuration, and .env",
      own = "envFile",
      edit = plain("envFile", "Env file", { completion = "file" }),
    },
  }
  if source.url and not source.url:find("^jdbc:") and not source.raw.driver then
    table.remove(rows, 6) -- a driver class is a JDBC thing
  end
  return vim.list_extend(rows, variable_rows(source))
end

-- -- Window ----------------------------------------------------------------

--- Draws the dialog again, if it is open.
function M.render()
  local source = current()
  if source then
    ui.rows = form_rows(source)
    form.set_rows(ui.buf, ui.rows)
  elseif ui then
    M.close()
  end
end

function M.close()
  local closing = ui
  ui = nil
  if closing and vim.api.nvim_win_is_valid(closing.win) then
    vim.api.nvim_win_close(closing.win, true)
  end
  if closing and vim.api.nvim_win_is_valid(closing.origin) then
    vim.api.nvim_set_current_win(closing.origin)
  end
end

local function on_row(action)
  return function()
    local row = ui.rows[vim.api.nvim_win_get_cursor(ui.win)[1]]
    if row then
      coroutine.wrap(action)(row)
    end
  end
end

local function test()
  local source = current()
  vim.notify("Connecting to " .. source.name .. "…")
  database.test(ui.ctx, source, function(ok, message)
    vim.notify(message, ok and vim.log.levels.INFO or vim.log.levels.ERROR)
    M.render()
  end)
end

--- Opens the dialog on the data source called `name`.
function M.open(ctx, name)
  M.close()
  local width = math.min(120, vim.o.columns - 6)
  local height = math.min(18, vim.o.lines - 8)
  ui = { ctx = ctx, name = name, origin = vim.api.nvim_get_current_win() }
  local mine = ui
  local pane = form.pane({
    focus = true,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    filetype = "database-source",
    title = " Data Source ",
    footer = " <CR> edit  x back to the project's value  v show secrets  t test  o connect  q close ",
    on_closed = function()
      if ui == mine then
        M.close()
      end
    end,
  })
  ui.buf, ui.win = pane.buf, pane.win
  form.map(ui.buf, {
    ["<CR>"] = on_row(function(row)
      if row.edit then
        row.edit()
      end
    end),
    x = on_row(function(row)
      local source = current()
      if row.own and source.entry and (source.entry[row.own] or row.own == "password") then
        local entry = entry_of(source)
        entry[row.own] = nil
        entry.askPassword = row.own ~= "password" and entry.askPassword or nil
        save(source, entry)
      end
    end),
    v = function()
      ui.reveal = not ui.reveal
      M.render()
    end,
    t = test,
    o = function()
      M.close()
      database.activate(ctx, name)
      database.connect(ctx, mine.name, function() end)
    end,
    q = M.close,
    ["<Esc>"] = M.close,
  })
  vim.keymap.set("n", "<2-LeftMouse>", "<CR>", { buffer = ui.buf, remap = true })
  M.render()
end

--- Asks what to add, a data source of the project or a new one, and opens it.
function M.add(ctx)
  coroutine.wrap(function()
    local choices = {}
    for _, group in ipairs(ctx.choices or {}) do
      table.insert(choices, { label = "From the project: " .. group_label(group), group = group })
    end
    for _, template in ipairs(TEMPLATES) do
      table.insert(choices, { label = template[1], url = template[2] })
    end
    table.insert(choices, { label = "Another url" })
    local choice = prompts.select(choices, {
      prompt = "Add a data source:",
      format_item = function(item)
        return item.label
      end,
    })
    if not choice then
      return
    end
    local group, entry = choice.group, nil
    if group then
      local listed = vim.iter(ctx.sources):find(function(source)
        return source.group == group and not source.entry
      end)
      if listed then -- it is there already; saved once something is changed
        M.open(ctx, listed.name)
        return
      end
      local link = { module = group.module, prefix = group.prefix, profile = group.profile }
      entry = { name = unique_name(ctx, project.name(group)), link = link }
    else
      local base = vim.fs.basename(ctx.root)
      entry = { name = unique_name(ctx, choice.url and base:lower() or "database") }
      entry.url = choice.url and choice.url:format((base:lower():gsub("[^%w]+", "_")))
    end
    if sources.store(ctx.root, nil, entry) then
      database.refresh_sources(ctx, function()
        M.open(ctx, entry.name)
      end)
    end
  end)()
end

return M
