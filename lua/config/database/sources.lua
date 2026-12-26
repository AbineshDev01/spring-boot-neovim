-- Where data sources come from: spring.datasource of the project's
-- applications, and the ones added by hand, which are stored in
-- <root>/.java-analyzer/data-sources.json:
--
--   [{ "name": "local", "url": "jdbc:...", "user": "app",
--      "password": "${DB_PASSWORD}", "driver": null, "readOnly": false,
--      "envFile": ".env" },
--    { "name": "shop", "link": { "module": "shop", "prefix":
--      "spring.datasource", "profile": "prod" }, "user": "reader" }]
--
-- With a `link`, what the entry does not say comes from the project's
-- application*.yml / .properties. A password in there is always a reference to
-- a variable.
--
-- source: { name, kind = "spring" | "manual", url, user, password, driver =
--           with their variables filled in, raw = as written, places = where
--           in the project, missing = field -> variable that is not set,
--           ask_password, read_only, profiles, module, uri = a file of the
--           application, cwd, entry = as stored, link, group, lookup }

local environment = require("config.spring_run.environment")
local files = require("config.database.files")
local lsp = require("config.spring_run.lsp")
local process = require("config.spring_run.process")
local project = require("config.database.project")
local variables = require("config.database.variables")

local M = {}

local REFERENCE = "^%${[%a_][%w_]*}$"

--- Whether a data source looks like the one real users depend on.
function M.is_production(source)
  local names = { source.name }
  vim.list_extend(names, source.profiles or {})
  local host = (source.url or ""):match("//([^?;]*)") or ""
  if not host:find("localhost", 1, true) and not host:find("127.0.0.1", 1, true) then
    table.insert(names, host)
  end
  local text = table.concat(names, " "):lower()
  -- "product-service" and "delivery" are not
  text = text:gsub("production", "prod "):gsub("product", ""):gsub("deliver", ""):gsub("alive", "")
  return text:find("prod", 1, true) ~= nil or text:find("live", 1, true) ~= nil
end

--- Whether a url has a password in it that is not a ${REFERENCE}.
local function has_password(url)
  local text = url:gsub("%${[^}]*}", ""):lower()
  for _, word in ipairs({ "password", "passwd", "pwd", "passphrase" }) do
    if text:find(word .. "%s*=%s*[^%s&;)]") then
      return true
    end
  end
  return text:find("//[^/@]*:[^/@]+@") ~= nil
    or text:find("^rediss?://[^/]+@") ~= nil -- may be only the password
    or text:find("^%a[%w+]*://[^/]*:[^/]*@") ~= nil
    or text:find("^jdbc:oracle:[^@]*/[^@]+@") ~= nil
end

--- The url without secrets, for the screen.
function M.shown_url(url)
  if not has_password(url) then
    return url
  end
  return (url:gsub("[?;].*$", ""):gsub("//[^/]*@", "//"):gsub("^(jdbc:oracle:%w+:)[^@]*@", "%1@"))
end

-- -- Stored -----------------------------------------------------------------

local function manual_path(root)
  return files.path(root, "data-sources.json")
end

--- The stored entries as they are, or nil when the file is broken.
function M.stored(root)
  local entries, err = files.read_list(manual_path(root))
  if not entries then
    vim.notify(err, vim.log.levels.ERROR)
    return nil
  end
  return vim.tbl_filter(function(entry)
    return type(entry) == "table" and type(entry.name) == "string"
  end, entries)
end

--- Replaces the stored entry called `name` (nil: adds one) by `entry` (nil:
--- deletes it). Returns whether it is stored.
function M.store(root, name, entry)
  local entries = M.stored(root)
  if not entries then
    return false -- never overwrite what cannot be read
  end
  local at = #entries + 1
  for i, other in ipairs(entries) do
    if other.name == name then
      at = i
      table.remove(entries, i)
      break
    end
  end
  if entry then
    table.insert(entries, at, entry)
  end
  local json = #entries == 0 and "[]" or vim.json.encode(entries, { indent = "  ", sort_keys = true })
  return files.write(manual_path(root), json .. "\n")
end

--- Whether a password may be stored: only as a reference to a variable.
function M.is_reference(text)
  return text:find(REFERENCE) ~= nil
end

M.has_password = has_password

-- -- Building ---------------------------------------------------------------

--- A source from a stored entry, a group of the project (see project.lua), or
--- an entry on top of the group it is linked to.
function M.build(root, entry, group, properties)
  entry = entry or {}
  local config = environment.config(root)
  if config and group and group.module and config.module ~= group.module then
    config = nil
  end
  local source = {
    name = entry.name or project.name(group),
    kind = group and "spring" or "manual",
    entry = entry.name and entry or nil,
    link = entry.link or group and { module = group.module, prefix = group.prefix },
    group = group,
    uri = group and group.uri,
    module = group and group.module,
    profiles = group and (group.profile and { group.profile } or group.active) or {},
    read_only = entry.readOnly == true,
    env_file = entry.envFile,
    cwd = config and group and process.working_directory(root, config) or root,
    raw = {},
    places = {},
    missing = {},
  }
  source.lookup = variables.lookup(root, source, properties)
  for _, field in ipairs({ "url", "user", "password", "driver" }) do
    local own, theirs = entry[field], group and group.fields[field]
    if field == "password" and own and not M.is_reference(own) then
      own = nil -- somebody typed one into the file
    end
    local raw = own or theirs and theirs.raw
    if field == "password" and entry.askPassword then
      raw = nil
    end
    if raw and raw ~= "" then
      source.raw[field] = raw
      source.places[field] = not own and theirs.place or nil
      source[field], source.missing[field] = variables.resolve(raw, source.lookup)
    end
  end
  source.ask_password = entry.askPassword or (source.user ~= nil and not source.password and (not group or entry.user ~= nil))
  return source
end

local unsupported = false

local function same_link(link, group)
  return link.prefix == group.prefix and (link.module or "") == (group.module or "")
end

--- All data sources. `callback(sources, hint, choices)`: `hint` says why the
--- project's are missing, `choices` are the groups that can be linked to.
function M.list(root, callback)
  coroutine.wrap(function()
    local entries = M.stored(root) or {}
    local hint, uris
    local groups, properties, choices = {}, {}, {}
    if not lsp.client(root) then
      hint = "Spring: open a Java file first"
    elseif unsupported then
      hint = "Spring: language server too old"
    else
      environment.sync(root) -- which profiles, arguments and variables count
      uris = project.applications(root)
      hint = #uris == 0 and "Spring: no application found" or nil
    end
    for _, uri in ipairs(uris or {}) do
      local found, values, others = project.read(root, uri)
      unsupported = not found and values == true
      for _, group in ipairs(found or {}) do
        properties[group.module or ""] = values
        table.insert(groups, group)
        table.insert(choices, group)
      end
      -- what a profile that is not active would connect to
      for prefix, names in vim.spairs(others or {}) do
        for name in vim.spairs(names) do
          for _, group in ipairs(project.read(root, uri, name) or {}) do
            if group.prefix == prefix then
              table.insert(choices, group)
            end
          end
        end
      end
    end

    local sources, names, replaced = {}, {}, {}
    for _, entry in ipairs(entries) do
      local group
      if entry.link then
        group = vim.iter(choices):find(function(choice)
          return same_link(entry.link, choice) and choice.profile == entry.link.profile
        end)
        if group and not group.profile then
          replaced[group] = true
        end
      end
      local source = M.build(root, entry, group, group and properties[group.module or ""])
      source.unlinked = entry.link ~= nil and group == nil
      names[source.name] = true
      table.insert(sources, source)
    end
    for _, group in ipairs(groups) do
      if not replaced[group] and project.is_listed(group) then
        local source = M.build(root, nil, group, properties[group.module or ""])
        source.name = names[source.name] and source.name .. " (Spring)" or source.name
        names[source.name] = true
        table.insert(sources, source)
      end
    end
    callback(sources, hint, choices)
  end)()
end

-- -- Databases that are files or memory ------------------------------------

--- Whether the database lives inside the process that opens it.
function M.in_memory(url)
  return url:find("^jdbc:h2:mem:") ~= nil
    or url:find("^jdbc:hsqldb:mem:") ~= nil
    or url:find("^jdbc:derby:memory:") ~= nil
    or url:find("^jdbc:sqlite::memory:") ~= nil
    or url == "jdbc:sqlite:"
end

--- The path of a database file that does not exist (connecting creates it).
function M.missing_file(url, cwd)
  local path = url:match("^jdbc:sqlite:([^?]+)")
  if path then
    path = path:gsub("^file:", "")
  else
    path = url:match("^jdbc:h2:file:([^;]+)") or url:match("^jdbc:h2:([.~/][^;]*)")
    path = path and path .. ".mv.db"
  end
  if not path or path:find("^:") then
    return nil
  end
  path = path:find("^[/~]") and path or cwd .. "/" .. path
  path = vim.fs.normalize(path)
  return not vim.uv.fs_stat(path) and path or nil
end

return M
