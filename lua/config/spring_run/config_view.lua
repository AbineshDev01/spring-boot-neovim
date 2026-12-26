-- The configuration the application ends up with, searchable: which value
-- wins, where it comes from, and what it hides.
--
--   :SpringConfig        as the files, profiles and run configuration say
--   :SpringConfig live   as the running application says (Actuator)
--   :SpringProfiles      which profiles / run configuration to look with

local environment = require("config.spring_run.environment")
local live_config = require("config.spring_run.live_config")
local lsp = require("config.spring_run.lsp")
local prompts = require("config.spring_run.prompts")

local M = {}

local HIDDEN = "••••••"

-- What to ask the server about: the buffer's application, or else the one of
-- the run configuration, or the one the user picks.
local function with_uri(root, callback)
  local name = vim.api.nvim_buf_get_name(0)
  if vim.bo.buftype == "" and name ~= "" and vim.fs.relpath(root, name) then
    callback(vim.uri_from_fname(name))
    return
  end
  coroutine.wrap(function()
    local classes = prompts.main_classes(root)
    local config = environment.config(root)
    for _, class in ipairs(classes) do
      if #classes == 1 or config and config.mainClass == class.mainClass then
        callback(class.file:find("^file:") and class.file or vim.uri_from_fname(class.file))
        return
      end
    end
    if #classes == 0 then
      callback(vim.uri_from_fname(root))
      return
    end
    vim.ui.select(classes, {
      prompt = "Application:",
      format_item = function(class)
        return class.mainClass
      end,
    }, function(class)
      if class then
        callback(class.file:find("^file:") and class.file or vim.uri_from_fname(class.file))
      end
    end)
  end)()
end

local function request(root, callback)
  with_uri(root, function(uri)
    environment.sync(root)
    lsp.request("java-analyzer/springEnvironment", { uri = uri }, function(err, result)
      if not err and result then
        callback(result)
      end
    end, root)
  end)
end

local function describe(candidate)
  local note = candidate.status == "inactive" and "needs profile " .. candidate.profile
    or candidate.status == "shadowed" and "not read: another module has this file earlier on the class path"
    or nil
  local line = candidate.location ~= vim.NIL and candidate.location and candidate.location.range.start.line + 1
  return candidate.source .. (line and ":" .. line or ""), note
end

--- The rows of the picker. `live` (see live_config.parse) replaces the values
--- by what the application reported.
function M.items(result, live, reveal)
  local items, seen = {}, {}
  local function add(property, actual)
    local first = property.candidates[1]
    local from_files = vim.iter(property.candidates):any(function(candidate)
      return candidate.location ~= nil and candidate.location ~= vim.NIL
    end)
    -- PATH, HOME, ...: only of interest where a file sets the same key
    if not from_files and first and first.source == "shell environment" then
      return
    end
    local value = property.value ~= vim.NIL and property.value or nil
    local shown = actual and actual.value or value
    local secret = property.secret and not reveal
    local item = {
      key = property.key,
      value = shown,
      display = shown == nil and "not set" or secret and HIDDEN or (shown:gsub("\n", "⏎")),
      source = actual and actual.origin or value and first.source or "",
      differs = actual ~= nil and #property.candidates > 0 and actual.value ~= value and actual.value ~= "******",
      secret = property.secret,
      overridden = #property.candidates > 1,
    }
    local text = { "# " .. property.key, "" }
    local function line(...)
      table.insert(text, table.concat({ ... }))
    end
    if actual then
      line("**Running:** `", item.display, "` from ", actual.origin)
      line("")
      if item.differs then
        line("**The files say:** `", value and (secret and HIDDEN or value) or "not set", "`")
        line("")
      end
    else
      line("**Value:** `", item.display, "`")
      line("")
    end
    for i, candidate in ipairs(property.candidates) do
      local place, note = describe(candidate)
      local raw = secret and HIDDEN or candidate.value
      if candidate.status == "active" and i == 1 and value then
        line("- ✓ **", place, "**: `", raw, "`")
      else
        line("- ", place, ": `", raw, "` (", note or "overridden", ")")
      end
      if not item.file and candidate.location and candidate.location ~= vim.NIL then
        item.file = vim.uri_to_fname(candidate.location.uri)
        item.pos = { candidate.location.range.start.line + 1, candidate.location.range.start.character }
      end
    end
    item.text = table.concat({ item.key, item.display, item.source }, " ")
    item.preview = { text = table.concat(text, "\n"), ft = "markdown" }
    table.insert(items, item)
  end
  for _, property in ipairs(result.properties) do
    local id = live_config.canonical(property.key)
    seen[id] = true
    add(property, live and live.properties[id])
  end
  for id, actual in pairs(live and live.properties or {}) do
    -- only the running application knows these: a config server, defaults, ...
    if not seen[id] and not vim.startswith(actual.source, "system") then
      add({ key = actual.key, candidates = {}, secret = actual.key:lower():find("password") ~= nil }, actual)
    end
  end
  table.sort(items, function(a, b)
    return a.key < b.key
  end)
  return items
end

local function title(root, result, live)
  local profiles = table.concat(live and live.profiles or result.activeProfiles, ", ")
  return ("%s · %s (%s)"):format(live and "Running configuration" or "Spring configuration", profiles, live and "live" or environment.describe(root))
end

local function pick(root, result, live, reveal)
  local items = M.items(result, live, reveal)
  local width = 20
  for _, item in ipairs(items) do
    width = math.min(math.max(width, vim.api.nvim_strwidth(item.key)), 48)
  end
  if #result.imports > 0 and not live then
    vim.notify("Not read (spring.config.import): " .. table.concat(result.imports, ", "))
  end
  Snacks.picker.pick({
    title = title(root, result, live),
    items = items,
    preview = "preview",
    format = function(item)
      local key = Snacks.picker.util.align(item.key, width, { truncate = true })
      return {
        { key, "@property" },
        { "  " },
        { item.display, item.value == nil and "Comment" or item.differs and "DiagnosticWarn" or "String" },
        { "  " .. item.source, "Comment" },
        { item.overridden and " ±" or "", "DiagnosticHint" },
      }
    end,
    confirm = function(picker, item)
      if not (item and item.file) then
        vim.notify("Not set in a file of this project")
        return
      end
      picker:close()
      vim.cmd.edit(vim.fn.fnameescape(item.file))
      vim.api.nvim_win_set_cursor(0, item.pos)
    end,
    actions = {
      reveal = function(picker)
        picker:close()
        pick(root, result, live, not reveal)
      end,
      profiles = function(picker)
        picker:close()
        M.profiles(root)
      end,
    },
    win = {
      input = {
        keys = {
          ["<a-s>"] = { "reveal", mode = { "i", "n" }, desc = "Show / hide secrets" },
          ["<c-e>"] = { "profiles", mode = { "i", "n" }, desc = "Change profiles" },
        },
      },
    },
  })
end

-- :SpringConfig [live]
function M.open(live, root)
  root = root or lsp.project_root()
  request(root, function(result)
    if not live then
      pick(root, result)
      return
    end
    local values = {}
    for _, property in ipairs(result.properties) do
      values[live_config.canonical(property.key)] = property.value ~= vim.NIL and property.value or nil
    end
    live_config.fetch(root, function(key)
      return values[live_config.canonical(key)]
    end, function(answer)
      pick(root, result, answer)
    end)
  end)
end

--- The profiles the project mentions, sorted.
function M.known_profiles(root, result)
  local known = {}
  local function add(expression)
    for name in expression:gmatch("[^!&|(),%s]+") do
      known[name] = true
    end
  end
  for _, property in ipairs(result.properties) do
    for _, candidate in ipairs(property.candidates) do
      if candidate.profile and candidate.profile ~= vim.NIL then
        add(candidate.profile)
      end
      add(candidate.source:match("^application%-(.+)%.%w+$") or candidate.source:match("^config/application%-(.+)%.%w+$") or "")
    end
  end
  for _, profile in ipairs(result.activeProfiles) do
    add(profile)
  end
  for _, config in ipairs(require("config.spring_run.store").read(root).configs) do
    vim.iter(config.activeProfiles):each(add)
  end
  known.default = nil
  local names = vim.tbl_keys(known)
  table.sort(names)
  return names
end

-- :SpringProfiles [name...]. Only changes what is shown; how the application
-- starts is up to the run configuration.
function M.profiles(root)
  root = root or lsp.project_root()
  request(root, function(result)
    local items = {}
    local active = {}
    for _, name in ipairs(result.activeProfiles) do
      active[name] = true
    end
    for _, config in ipairs(require("config.spring_run.store").read(root).configs) do
      table.insert(items, { text = "As " .. config.name .. " starts it", config = config.name })
    end
    table.insert(items, { text = "As the files say", config = false })
    for _, name in ipairs(M.known_profiles(root, result)) do
      table.insert(items, { text = name, profile = name, active = active[name] })
    end
    Snacks.picker.pick({
      title = "Show configuration with (Tab: several profiles)",
      items = items,
      layout = { preset = "select" },
      format = function(item)
        return {
          { item.active and "● " or "  ", "DiagnosticOk" },
          { item.text, item.profile and "Normal" or "Title" },
        }
      end,
      confirm = function(picker)
        local selected = picker:selected({ fallback = true })
        picker:close()
        M.choose(root, selected)
      end,
    })
  end)
end

--- Applies rows of the profile picker.
function M.choose(root, items)
  local names = {}
  for _, item in ipairs(items) do
    if item.profile then
      table.insert(names, item.profile)
    else
      environment.use_config(root, item.config)
      vim.notify("Configuration shown: " .. environment.describe(root))
      return
    end
  end
  if #names > 0 then
    environment.use_profiles(root, names)
    vim.notify("Configuration shown with profile " .. table.concat(names, ", "))
  end
end

return M
