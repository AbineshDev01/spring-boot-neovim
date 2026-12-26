-- The Run Configurations dialog: configurations on the left, the fields of
-- the selected one on the right. Every change is saved right away.

local env_file = require("config.spring_run.env_file")
local store = require("config.spring_run.store")
local prompts = require("config.spring_run.prompts")

local M = {}

local ns = vim.api.nvim_create_namespace("spring-boot-configs")
local LABEL_WIDTH = 20

-- { root, configs, text = file content they came from, index, list = { buf, win }, form = { buf, win, rows }, reveal }
local ui = nil

local function config()
  return ui.configs[ui.index]
end

local function variable(c, key)
  local value = c.env[key]
  return value == vim.NIL and "" or tostring(value)
end

local function unique_name(base)
  local name, i = base, 2
  while store.find(ui.configs, name) do
    name = string.format("%s (%d)", base, i)
    i = i + 1
  end
  return name
end

-- -- Rendering -------------------------------------------------------------

local function set_lines(buf, lines, marks)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(buf, ns, mark[1] - 1, mark[2], { end_col = mark[3], hl_group = mark[4] })
  end
end

-- Form rows: { label, value, placeholder, env = key, edit = fn (in a
-- coroutine; may return a function to call once the change is saved) }
local function form_rows(c)
  local function text(field, label, placeholder, opts)
    return {
      label = label,
      value = c[field] or "",
      placeholder = placeholder,
      edit = function()
        local value = prompts.input(vim.tbl_extend("force", { prompt = label .. ": ", default = c[field] or "" }, opts or {}))
        if value then
          c[field] = vim.trim(value)
        end
      end,
    }
  end
  local function path(field, label, placeholder, completion)
    local row = text(field, label, placeholder, { completion = completion })
    local edit_text = row.edit
    row.edit = function()
      edit_text()
      if c[field] == "" then
        c[field] = nil
      end
    end
    return row
  end
  local for_tests = store.for_tests(ui.configs, c.module) == c
  local rows = {
    {
      label = "Name",
      value = c.name,
      edit = function()
        local name = prompts.input({ prompt = "Name: ", default = c.name })
        name = name and vim.trim(name)
        if not name or name == "" or name == c.name then
          return
        elseif store.find(ui.configs, name) then
          vim.notify("There already is a configuration named " .. name, vim.log.levels.WARN)
          return
        end
        local old, root = c.name, ui.root
        c.name = name
        return function()
          require("config.spring_run.panel").renamed(root, old, name)
        end
      end,
    },
    {
      label = "Main class",
      value = c.mainClass,
      edit = function()
        local entry = prompts.main_class(ui.root)
        if entry then
          if entry.module ~= c.module then
            c.useForTests = nil -- that module may have its own
          end
          c.mainClass, c.module = entry.mainClass, entry.module
        end
      end,
    },
    { label = "Module", value = c.module, placeholder = "—" },
    {
      label = "Active profiles",
      value = table.concat(c.activeProfiles, ", "),
      placeholder = "default",
      edit = function()
        c.activeProfiles = prompts.profiles(c.activeProfiles, ui.root, c.mainClass)
      end,
    },
    text("vmArgs", "VM options", "—"),
    text("args", "Program arguments", "—"),
    path("workingDirectory", "Working directory", "project root", "dir"),
    {
      label = "Used for tests",
      value = c.useForTests and "yes" or for_tests and "yes (first of the module)" or "no",
      edit = function()
        local use = not c.useForTests or nil
        for _, other in ipairs(ui.configs) do
          if other.module == c.module then
            other.useForTests = nil
          end
        end
        c.useForTests = use
      end,
    },
    path("envFile", "Env file", "—", "file"),
  }
  local keys = vim.tbl_keys(c.env)
  table.sort(keys)
  table.insert(rows, {
    label = "Environment",
    value = "",
    placeholder = "<CR> to add variables",
    edit = function()
      local entered = prompts.input({ prompt = "KEY=VALUE (several with , or ;): " })
      local parsed = prompts.parse_env_pairs(entered)
      if parsed then
        c.env = vim.tbl_extend("force", c.env, parsed)
      else
        vim.notify("Expected KEY=VALUE (for example SERVER_PORT=8081)", vim.log.levels.WARN)
      end
    end,
  })
  for _, key in ipairs(keys) do
    local value = variable(c, key)
    table.insert(rows, {
      label = "  " .. key,
      value = (not ui.reveal and env_file.is_secret(key, value)) and "••••••••" or value,
      placeholder = "(empty)",
      env = key,
      edit = function()
        local entered = prompts.input({ prompt = key .. "=", default = value })
        if entered then
          c.env[key] = entered
        end
      end,
    })
  end
  return rows
end

local function render_form()
  local lines, marks = {}, {}
  ui.form.rows = {}
  if config() then
    ui.form.rows = form_rows(config())
    for i, row in ipairs(ui.form.rows) do
      local label = " " .. row.label .. string.rep(" ", LABEL_WIDTH - vim.fn.strdisplaywidth(row.label)) .. " "
      local value = (row.value ~= "" and row.value or row.placeholder or ""):gsub("\n", " ")
      lines[i] = label .. value
      table.insert(marks, { i, 0, #label, row.env and "Identifier" or "Function" })
      if row.value == "" or not row.edit then
        table.insert(marks, { i, #label, #lines[i], "Comment" })
      end
    end
  else
    lines = { "", "  No configurations yet — press a to add one" }
  end
  set_lines(ui.form.buf, lines, marks)
end

local function render()
  if not ui then
    return
  end
  ui.index = math.max(1, math.min(ui.index, #ui.configs))
  local lines = {}
  for i, c in ipairs(ui.configs) do
    lines[i] = " \u{f04b} " .. c.name
  end
  local marks = {}
  for i in ipairs(lines) do
    marks[i] = { i, 1, 4, "DiagnosticOk" }
  end
  set_lines(ui.list.buf, lines, marks)
  if #lines > 0 then
    vim.api.nvim_win_set_cursor(ui.list.win, { ui.index, 0 })
  end
  render_form()
end

-- -- Actions ---------------------------------------------------------------

-- Returns whether the configurations as shown are stored.
local function save()
  local stored = store.read(ui.root)
  if stored.error then
    M.close()
    vim.notify("Last change not saved. " .. stored.error, vim.log.levels.ERROR)
    return false
  end
  local saved = stored.text == ui.text
  if saved then
    saved = store.save(ui.root, ui.configs)
    require("config.spring_run.environment").sync(ui.root)
    stored = store.read(ui.root)
  else
    vim.notify("The run configurations were changed outside this dialog: reloaded, last change not applied", vim.log.levels.WARN)
  end
  ui.configs, ui.text = stored.configs, stored.text
  render()
  return saved
end

-- Prompts yield, so they run in a coroutine; the dialog may be gone by the
-- time they return. `fn` may return a function to call after saving.
local function action(fn)
  return function()
    local mine = ui
    coroutine.wrap(function()
      local after = fn()
      if ui == mine and ui and save() and after then
        after()
      end
    end)()
  end
end

local add = action(function()
  local mine = ui
  local entry = prompts.main_class(mine.root)
  if entry and ui == mine then
    local name = unique_name(entry.mainClass:match("([^.]+)$"))
    table.insert(ui.configs, store.default(name, entry.mainClass, entry.module))
    ui.index = #ui.configs
  end
end)

local copy = action(function()
  if config() then
    local duplicate = vim.deepcopy(config())
    duplicate.name = unique_name(duplicate.name)
    duplicate.useForTests = nil
    table.insert(ui.configs, ui.index + 1, duplicate)
    ui.index = ui.index + 1
  end
end)

local delete = action(function()
  local target = config()
  if target and prompts.select({ "Delete", "Keep" }, { prompt = "Delete " .. target.name .. "?" }) == "Delete" and ui then
    for i, c in ipairs(ui.configs) do
      if c == target then
        table.remove(ui.configs, i)
      end
    end
  end
end)

local function row_at_cursor()
  return ui.form.rows[vim.api.nvim_win_get_cursor(ui.form.win)[1]]
end

local edit = action(function()
  local row = row_at_cursor()
  if row and row.edit then
    return row.edit()
  end
end)

local remove_variable = action(function()
  local row = row_at_cursor()
  if row and row.env then
    config().env[row.env] = nil
  end
end)

local move_secrets = action(function()
  local c, root = config(), ui.root
  local secrets = {}
  for key in pairs(c and c.env or {}) do
    if env_file.is_secret(key, variable(c, key)) then
      secrets[key] = variable(c, key)
    end
  end
  local keys = vim.tbl_keys(secrets)
  if #keys == 0 then
    vim.notify("No secret-looking variables to move", vim.log.levels.INFO)
    return
  end
  table.sort(keys)
  local name, path = c.envFile or ".env", store.env_path(root, c)
  local prompt = "Move " .. table.concat(keys, ", ") .. " to " .. name
  local existing = env_file.parse(env_file.read_text(path) or "")
  local replaced = vim.tbl_filter(function(key)
    return existing[key] and existing[key] ~= secrets[key]
  end, keys)
  if #replaced > 0 then
    prompt = prompt .. ", replacing " .. table.concat(replaced, ", ") .. " there"
  end
  local choices, ignore = { "Move", "Cancel" }, "Move and add it to .gitignore"
  if env_file.is_exposed(root, path) then
    prompt = prompt .. " (NOT ignored by git)"
    if vim.fs.relpath(root, path) then
      choices = { ignore, "Cancel" }
    end
  end
  local choice = prompts.select(choices, { prompt = prompt .. "?" })
  if choice ~= "Move" and choice ~= ignore then
    return
  end
  local err = choice == ignore and env_file.ignore(root, path) or env_file.update(path, secrets)
  if err then
    vim.notify("Nothing moved: " .. err, vim.log.levels.ERROR)
    return
  end
  c.envFile = name
  for _, key in ipairs(keys) do
    c.env[key] = nil
  end
end)

function M.close()
  local closing = ui
  ui = nil
  for _, pane in ipairs(closing and { closing.list, closing.form } or {}) do
    if vim.api.nvim_win_is_valid(pane.win) then
      vim.api.nvim_win_close(pane.win, true)
    end
  end
  if closing and vim.api.nvim_win_is_valid(closing.origin) then
    vim.api.nvim_set_current_win(closing.origin)
  end
end

local function launch(how)
  return function()
    local c, root = config(), ui.root
    if c then
      M.close()
      require("config.spring_run")[how](c.name, root)
    end
  end
end

-- -- Windows ---------------------------------------------------------------

local function pane(opts)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "spring-boot-configs"
  local win = vim.api.nvim_open_win(buf, opts.focus, {
    relative = "editor",
    row = opts.row,
    col = opts.col,
    width = opts.width,
    height = opts.height,
    style = "minimal",
    border = "rounded",
    title = opts.title,
    footer = opts.footer,
  })
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      vim.schedule(function()
        if ui and (ui.list.win == win or ui.form.win == win) then
          M.close()
        end
      end)
    end,
  })
  return { buf = buf, win = win }
end

local function map(buf, maps)
  for keys, fn in pairs(maps) do
    vim.keymap.set("n", keys, fn, { buffer = buf, silent = true, nowait = true })
  end
end

-- Offers to open the file that cannot be parsed, at the error.
local function offer_repair(root, stored)
  coroutine.wrap(function()
    if prompts.select({ "Open the file", "Cancel" }, { prompt = stored.error }) == "Open the file" then
      vim.cmd("topleft split " .. vim.fn.fnameescape(store.path(root)))
      if stored.position then
        pcall(vim.cmd.goto, stored.position)
      end
    end
  end)()
end

--- Opens the dialog for `root`, on the configuration `name` if given. Returns
--- false when the stored configurations cannot be read.
function M.open(root, name)
  if ui then
    M.close()
  end
  local stored = store.read(root)
  if stored.error then
    offer_repair(root, stored)
    return false
  elseif #stored.unknown > 0 then
    vim.notify(#stored.unknown .. " entries of " .. store.path(root) .. " are not understood; they are kept but not shown", vim.log.levels.WARN)
  end
  local origin = vim.api.nvim_get_current_win()
  local width = math.min(120, vim.o.columns - 6)
  local height = math.min(20, vim.o.lines - 8)
  local list_width = math.floor(width * 0.3)
  local place = { row = math.floor((vim.o.lines - height) / 2) - 1, col = math.floor((vim.o.columns - width) / 2) }
  ui = { root = root, configs = stored.configs, text = stored.text, index = 1, reveal = false, origin = origin }
  for i, c in ipairs(ui.configs) do
    if c.name == name then
      ui.index = i
    end
  end
  ui.list = pane({
    focus = true,
    row = place.row,
    col = place.col,
    width = list_width,
    height = height,
    title = " Run Configurations ",
    footer = " a add  c copy  x delete ",
  })
  ui.form = pane({
    focus = false,
    row = place.row,
    col = place.col + list_width + 2,
    width = width - list_width - 2,
    height = height,
    footer = " <CR> edit  x remove  v show / m move secrets  │  r run  d debug  q close ",
  })
  local function focus(which)
    return function()
      vim.api.nvim_set_current_win(ui[which].win)
    end
  end
  local shared = { r = launch("run"), d = launch("debug"), q = M.close, ["<Esc>"] = M.close, a = add, m = move_secrets }
  shared.v = function()
    ui.reveal = not ui.reveal
    render_form()
  end
  map(ui.list.buf, vim.tbl_extend("force", shared, {
    ["<CR>"] = focus("form"),
    ["<Tab>"] = focus("form"),
    l = focus("form"),
    c = copy,
    x = delete,
  }))
  map(ui.form.buf, vim.tbl_extend("force", shared, {
    ["<CR>"] = edit,
    ["<2-LeftMouse>"] = edit,
    ["<Tab>"] = focus("list"),
    h = focus("list"),
    x = remove_variable,
  }))
  vim.api.nvim_create_autocmd("CursorMoved", {
    buffer = ui.list.buf,
    callback = function()
      local line = ui and vim.api.nvim_win_get_cursor(ui.list.win)[1]
      if line and line ~= ui.index and ui.configs[line] then
        ui.index = line
        render_form()
      end
    end,
  })
  render()
  return true
end

--- Opens the dialog and starts adding a configuration.
function M.new(root)
  if M.open(root) then
    add()
  end
end

return M
