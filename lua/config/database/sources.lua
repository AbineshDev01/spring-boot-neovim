-- Where data sources come from: spring.datasource of the project's
-- applications, and the ones added by hand, which are stored in
-- <root>/.java-analyzer/data-sources.json:
--
--   [{ "name": "local", "url": "jdbc:...", "user": "app",
--      "password": "${DB_PASSWORD}", "readOnly": false }]
--
-- A password in there is always a reference to an environment variable.
--
-- source: { name, kind = "spring" | "manual", url, user, password (as defined,
--           maybe ${...}), ask_password, driver, read_only, profiles, module,
--           uri = a file of the application, cwd }

local files = require("config.database.files")
local lsp = require("config.spring_run.lsp")
local process = require("config.spring_run.process")
local store = require("config.spring_run.store")

local M = {}

local REFERENCE = "^%${[%a_][%w_]*}$"

--- Whether a data source looks like the one real users depend on.
function M.is_production(source)
  local names = { source.name }
  vim.list_extend(names, source.profiles or {})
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
  return text:find("//[^/@]*:[^/@]+@") ~= nil or text:find("^jdbc:oracle:[^@]*/[^@]+@") ~= nil
end

--- The url without secrets, for the screen.
function M.shown_url(url)
  if not has_password(url) then
    return url
  end
  return (url:gsub("[?;].*$", ""):gsub("//[^/@]*@", "//"):gsub("^(jdbc:oracle:%w+:)[^@]*@", "%1@"))
end

-- -- Placeholders ----------------------------------------------------------

-- What the application would see: the run configuration's variables (and its
-- env file) on top of Neovim's own environment.
local function environment(root, module)
  local configs = store.read(root).configs
  local config = module and store.for_tests(configs, module) or configs[1]
  local env = config and store.env(root, config) or {}
  return function(name)
    local relaxed = name:gsub("[.]", "_"):gsub("-", ""):upper() -- db.password -> DB_PASSWORD
    return env[name] or vim.env[name] or env[relaxed] or vim.env[relaxed]
  end
end

--- Fills in ${NAME} and ${NAME:default}. Returns the text and the name of a
--- variable that is not set, if any.
function M.resolve(root, source, text)
  local lookup, missing = environment(root, source.module), nil
  for _ = 1, 10 do -- defaults can be placeholders too
    local count
    text, count = text:gsub("%${([^${}]*)}", function(inner)
      local name, default = inner:match("^([^:]*):(.*)$")
      local value = lookup(name or inner) or default
      if not value then
        missing = inner
      end
      return value
    end)
    if count == 0 or missing then
      break
    end
  end
  return text, missing
end

-- -- Spring ----------------------------------------------------------------

-- Below spring.datasource, these are connection pools, not data sources.
local POOLS = { hikari = true, tomcat = true, dbcp2 = true, oracleucp = true, xa = true, embedded = true }
local FIELDS = { url = "url", jdbcurl = "url", username = "user", password = "password", driverclassname = "driver" }

local function parse_spring(root, uri, result)
  local groups = {}
  for _, property in ipairs(result.properties or {}) do
    local parts = vim.split(property.key:gsub("^spring%.datasource%.", ""), ".", { plain = true })
    local field = FIELDS[table.remove(parts):gsub("[-_]", ""):lower()]
    local pooled = POOLS[parts[#parts]]
    if pooled then
      table.remove(parts)
    end
    if field and #parts <= 1 then
      local name = parts[1] or ""
      groups[name] = groups[name] or {}
      -- the plain property wins over the pool's
      if not pooled or not groups[name][field] then
        groups[name][field] = property
      end
    end
  end
  local module = type(result.module) == "string" and result.module ~= "" and result.module or nil
  local config = module and store.for_tests(store.read(root).configs, module)
  local sources = {}
  for name, group in pairs(groups) do
    local function value(field)
      local text = group[field] and group[field].value
      return type(text) == "string" and text or nil
    end
    if value("url") then
      table.insert(sources, {
        name = (module or "spring") .. (name ~= "" and "." .. name or ""),
        kind = "spring",
        uri = uri,
        url = value("url"),
        user = value("user"),
        password = value("password"),
        ask_password = group.password ~= nil and value("password") == nil,
        driver = value("driver"),
        profiles = result.activeProfiles or {},
        module = module,
        cwd = config and process.working_directory(root, config) or root,
      })
    end
  end
  table.sort(sources, function(a, b)
    return a.name < b.name
  end)
  return sources
end

local unsupported = false

--- The data sources of the application `uri` belongs to, for the active
--- profile. `callback(sources)`.
function M.from_spring(root, uri, callback)
  local params = { uri = uri, prefix = "spring.datasource" }
  lsp.request("java-analyzer/springEnvironment", params, function(err, result)
    -- a server from before this request: said once, not on every refresh
    unsupported = type(err) == "table" and err.code == -32601
    callback(result and parse_spring(root, uri, result) or {})
  end, root)
end

-- One file per application, as their data sources can differ.
local function applications(root, callback)
  lsp.request("java-analyzer/springBootMainClasses", {}, function(_, result)
    local uris, seen = {}, {}
    for _, entry in ipairs(result and result.mainClasses or {}) do
      if not seen[entry.module] then
        seen[entry.module] = true
        table.insert(uris, vim.startswith(entry.file, "file:") and entry.file or vim.uri_from_fname(entry.file))
      end
    end
    callback(uris)
  end, root)
end

-- -- By hand ---------------------------------------------------------------

local function manual_path(root)
  return files.path(root, "data-sources.json")
end

local function read_manual(root)
  local entries, err = files.read_list(manual_path(root))
  if not entries then
    vim.notify(err, vim.log.levels.ERROR)
    return nil
  end
  return entries
end

local function manual(root)
  local sources = {}
  for _, entry in ipairs(read_manual(root) or {}) do
    if type(entry) == "table" and type(entry.name) == "string" and type(entry.url) == "string" then
      local reference = type(entry.password) == "string" and entry.password:match(REFERENCE)
      table.insert(sources, {
        name = entry.name,
        kind = "manual",
        url = entry.url,
        user = entry.user,
        password = reference,
        ask_password = entry.user ~= nil and not reference,
        read_only = entry.readOnly == true,
        cwd = root,
      })
    end
  end
  return sources
end

--- Replaces the stored entry called `name` (nil: adds one) by `entry` (nil:
--- deletes it). Returns whether it is stored.
function M.store(root, name, entry)
  local entries = read_manual(root)
  if not entries then
    return false -- never overwrite what cannot be read
  end
  entries = vim.tbl_filter(function(other)
    return other.name ~= name
  end, entries)
  table.insert(entries, entry)
  local json = #entries == 0 and "[]" or vim.json.encode(entries, { indent = "  ", sort_keys = true })
  return files.write(manual_path(root), json .. "\n")
end

--- All data sources. `callback(sources, hint)`: `hint` says why the Spring ones
--- are missing.
function M.list(root, callback)
  local sources = manual(root)
  if not lsp.client(root) then
    callback(sources, "Spring: open a Java file first")
    return
  elseif unsupported then
    callback(sources, "Spring: language server too old")
    return
  end
  applications(root, function(uris)
    local names = {}
    for _, source in ipairs(sources) do
      names[source.name] = true
    end
    local spring, left = {}, #uris
    if left == 0 then
      callback(sources, "Spring: no application found")
    end
    for i, uri in ipairs(uris) do
      M.from_spring(root, uri, function(found)
        spring[i] = found
        left = left - 1
        if left == 0 then
          for _, source in ipairs(vim.iter(spring):flatten():totable()) do
            source.name = names[source.name] and source.name .. " (Spring)" or source.name
            names[source.name] = true
            table.insert(sources, source)
          end
          callback(sources)
        end
      end)
    end
  end)
end

-- -- The dialog ------------------------------------------------------------

-- Must run in a coroutine; nil when cancelled.
local function ask(prompt, default)
  local co = coroutine.running()
  vim.ui.input({ prompt = prompt, default = default }, function(text)
    vim.schedule(function()
      coroutine.resume(co, text)
    end)
  end)
  local text = coroutine.yield()
  return text and vim.trim(text)
end

--- Asks for a data source, starting from `source`, and stores it.
--- `taken(name)`: whether another one has that name. `on_done(name)`.
function M.edit(root, source, taken, on_done)
  local function reject(message)
    vim.fn.histdel("input", -1) -- could be a password, and history is saved
    vim.notify(message, vim.log.levels.ERROR)
  end
  coroutine.wrap(function()
    local old = source or { url = "jdbc:" }
    local name = ask("Name: ", old.name)
    if not name or name == "" then
      return
    elseif name ~= old.name and taken(name) then
      vim.notify("There already is a data source called " .. name, vim.log.levels.ERROR)
      return
    end
    local url = ask("JDBC url: ", old.url)
    if not url or url == "" then
      return
    elseif not url:find("^jdbc:%w+:") then
      reject("A JDBC url looks like jdbc:postgresql://localhost:5432/shop")
      return
    elseif has_password(url) then
      reject("Not stored: leave the password out of the url, it is asked for when connecting")
      return
    end
    local user = ask("User (empty: none): ", old.user)
    if not user then
      return
    end
    local password
    if user ~= "" then
      password = ask("Password as ${ENV_VAR} (empty: ask when connecting): ", old.password)
      if not password then
        return
      elseif password ~= "" and not password:find(REFERENCE) then
        reject("Passwords are never stored: name an environment variable as ${DB_PASSWORD}, or leave it empty")
        return
      end
    end
    local co = coroutine.running()
    local choices = old.read_only and { "Read-only", "Read and write" } or { "Read and write", "Read-only" }
    vim.ui.select(choices, { prompt = "Open it for:" }, function(choice)
      vim.schedule(function()
        coroutine.resume(co, choice)
      end)
    end)
    local access = coroutine.yield()
    local entry = {
      name = name,
      url = url,
      user = user ~= "" and user or nil,
      password = password ~= "" and password or nil,
      readOnly = access == "Read-only",
    }
    if access and M.store(root, old.name, entry) then
      on_done(name)
    end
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
