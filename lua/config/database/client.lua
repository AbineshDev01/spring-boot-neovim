-- The Java helper process of a connected data source: finding the driver,
-- compiling the helper once, and requests to it.

local JDBC = { main = "NvimDatabaseHelper", source = require("config.database.helper") }

local M = {}

-- By the word after "jdbc:": the driver's jar name and where Maven keeps it.
local DRIVERS = {
  postgresql = { "org/postgresql/postgresql" },
  mysql = { "com/mysql/mysql-connector-j", "mysql/mysql-connector-java" },
  mariadb = { "org/mariadb/jdbc/mariadb-java-client" },
  h2 = { "com/h2database/h2" },
  sqlite = { "org/xerial/sqlite-jdbc" },
  sqlserver = { "com/microsoft/sqlserver/mssql-jdbc" },
  oracle = { "com/oracle/database/jdbc/ojdbc17", "com/oracle/database/jdbc/ojdbc11", "com/oracle/database/jdbc/ojdbc8" },
  db2 = { "com/ibm/db2/jcc" },
}

local clients = {} -- running ones

--- The jar of `artifact` ("org/postgresql/postgresql") among `class_paths`.
function M.on_classpath(class_paths, artifact)
  for _, path in ipairs(class_paths) do
    if vim.fs.basename(path):find("^" .. vim.pesc(vim.fs.basename(artifact)) .. "%-%d.*%.jar$") then
      return path
    end
  end
end

--- The jar of an artifact in ~/.m2, if it is there.
function M.in_m2(artifact, version)
  local base = vim.fs.normalize("~/.m2/repository/" .. artifact)
  local jar = ("%s/%s/%s-%s.jar"):format(base, version, vim.fs.basename(artifact), version)
  return vim.uv.fs_stat(jar) and jar or nil
end

--- The versions of an artifact whose jar is in ~/.m2, newest first.
function M.versions_in_m2(artifact)
  local versions, keys = {}, {}
  for version in vim.fs.dir(vim.fs.normalize("~/.m2/repository/" .. artifact)) do
    if M.in_m2(artifact, version) then
      table.insert(versions, version)
      -- numbers compare as numbers once they are equally long
      keys[version] = version:gsub("%d+", function(number)
        return ("%010d"):format(tonumber(number))
      end)
    end
  end
  table.sort(versions, function(a, b)
    return keys[a] > keys[b]
  end)
  return versions
end

local function newest_in_m2(artifact)
  local version = M.versions_in_m2(artifact)[1]
  return version and M.in_m2(artifact, version)
end

--- The class path entries for `url`: the driver the project uses, else the
--- newest one in ~/.m2. nil and a message when there is none.
function M.driver(url, class_paths)
  local dialect = url:match("^jdbc:(%w+)")
  local artifacts = DRIVERS[dialect]
  if not artifacts then
    if #class_paths > 0 then
      return class_paths -- some other database: its driver is in there somewhere
    end
    return nil, ("No driver known for %s; open a Java file of the project so its class path can be used"):format(url)
  end
  for _, find in ipairs({
    function(artifact)
      return M.on_classpath(class_paths, artifact)
    end,
    newest_in_m2,
  }) do
    for _, artifact in ipairs(artifacts) do
      local jar = find(artifact)
      if jar then
        local paths = { jar }
        if dialect == "sqlite" then -- some versions cannot do without it
          local slf4j = "org/slf4j/slf4j-api"
          table.insert(paths, M.on_classpath(class_paths, slf4j) or newest_in_m2(slf4j))
        end
        return paths
      end
    end
  end
  return nil,
    ("No JDBC driver for %s: %s is neither on the project's class path nor in ~/.m2"):format(
      dialect,
      artifacts[1]:gsub("/([^/]+)$", ":%1"):gsub("/", ".")
    )
end

-- Compiles a helper, once per JDK, version of its source and what it needs.
-- `on_done(class_dir)` or `on_done(nil, message)`.
local function ensure_compiled(root, helper, javac, on_done)
  local needs = helper.needs and table.concat(helper.needs, ":") or ""
  local classes = require("config.database.files").path(root, "database/helper/x"):sub(1, -2)
    .. vim.fn.sha256(helper.source .. javac .. needs):sub(1, 16)
  if vim.uv.fs_stat(classes) then
    on_done(classes)
    return
  end
  -- renamed when complete, so a killed javac leaves nothing half-done behind
  local work = classes .. "." .. vim.uv.hrtime()
  vim.fn.mkdir(work, "p")
  local source = work .. "/" .. helper.main .. ".java"
  vim.fn.writefile(vim.split(helper.source, "\n"), source)
  local command = { javac, "-encoding", "UTF-8", "-nowarn", "-cp", needs, "-d", work, source }
  local started, err = pcall(
    vim.system,
    command,
    { text = true },
    vim.schedule_wrap(function(result)
      if result.code ~= 0 then
        vim.fn.delete(work, "rf")
        on_done(nil, "The database helper does not compile: " .. vim.trim(result.stdout .. result.stderr))
        return
      end
      vim.uv.fs_rename(work, classes)
      on_done(classes)
    end)
  )
  if not started then
    vim.fn.delete(work, "rf")
    on_done(nil, "Could not start javac: " .. tostring(err))
  end
end

local function encode(argument)
  if argument == nil or argument == vim.NIL then
    return "-"
  end
  return vim.base64.encode(tostring(argument))
end

local Client = {}
Client.__index = Client

--- Sends a request; `n` arguments, as nil is one too. Returns its id, for
--- cancel(). `callback(result)`, with `error` set if it failed.
function Client:request(command, arguments, callback, n)
  self.last_id = self.last_id + 1
  local id = self.last_id
  if self.gone then
    vim.schedule(function()
      callback({ error = self.gone })
    end)
    return id
  end
  local fields = { tostring(id), command }
  for i = 1, n or #arguments do
    fields[i + 2] = encode(arguments[i])
  end
  self.pending[id] = callback
  self.process:write(table.concat(fields, "\t") .. "\n")
  return id
end

function Client:cancel(id)
  if self.pending[id] then
    self.process:write(("0\tcancel\t%s\n"):format(encode(id)))
  end
end

--- Ends the process; the end of its input also ends a running statement.
function Client:close()
  if not self.gone then
    self.gone = "Disconnected"
    self.process:write(nil)
    vim.defer_fn(function()
      self.process:kill("sigkill")
    end, 5000)
  end
end

local function on_line(client, line)
  local ok, result = pcall(vim.json.decode, line)
  if not ok then
    return
  end
  local callback = client.pending[result.id]
  client.pending[result.id] = nil
  if callback then
    callback(result)
  end
end

local function start(java, main, class_paths, cwd, on_exit)
  local client = setmetatable({ last_id = 0, pending = {} }, Client)
  local partial, errors = {}, ""
  local started, process = pcall(
    vim.system,
    {
      java,
      "-Xmx512m",
      "-Duser.language=en", -- sql.locate reads the messages
      "-cp",
      table.concat(class_paths, ":"),
      main,
    },
    {
      cwd = cwd,
      stdin = true,
      stdout = function(_, data)
        local from = 1
        while data do
          local newline = data:find("\n", from, true)
          table.insert(partial, data:sub(from, (newline or #data + 1) - 1))
          if not newline then
            return
          end
          local line = table.concat(partial)
          partial, from = {}, newline + 1
          vim.schedule(function()
            on_line(client, line)
          end)
        end
      end,
      stderr = function(_, data)
        errors = (errors .. (data or "")):sub(-2000)
      end,
    },
    vim.schedule_wrap(function(result)
      clients[client] = nil
      local why = client.gone or ("The database process ended (exit code %d) %s"):format(result.code, vim.trim(errors))
      local expected = client.gone ~= nil
      client.gone = why
      local pending = client.pending
      client.pending = {}
      for _, callback in pairs(pending) do
        callback({ error = why })
      end
      if not expected then
        on_exit(why)
      end
    end)
  )
  if not started then
    return nil, "Could not start java: " .. tostring(process)
  end
  client.process = process
  clients[client] = true
  return client
end

--- Compiles `helper`, { main, source, needs = jars it compiles against }, with the
--- JDK of the project. `on_done(java, class_dir)` or `on_done(nil, message)`.
function M.compile(root, helper, info, on_done)
  local jdk = info and info.jdkHome
  local home = type(jdk) == "string" and jdk ~= "" and jdk .. "/bin/" or ""
  ensure_compiled(root, helper, home .. "javac", function(classes, problem)
    on_done(classes and home .. "java", classes or problem)
  end)
end

--- Starts `helper` with `class_paths` and sends it "connect" with `arguments`.
--- `options` and `on_done` as for connect().
function M.open(root, helper, class_paths, options, arguments, on_done)
  M.compile(root, helper, options.info, function(java, classes)
    if not java then
      on_done(nil, classes)
      return
    end
    local client, problem =
      start(java, helper.main, vim.list_extend({ classes }, class_paths), options.cwd, options.on_exit)
    if not client then
      on_done(nil, problem)
      return
    end
    client:request("connect", arguments, function(result)
      if result.error then
        client:close()
        on_done(nil, result.error)
      else
        on_done(client, result)
      end
    end, 5)
  end)
end

--- Opens a connection. `options`: { url, user, password, driver, read_only,
--- cwd, info = projectClasspath response or nil, on_exit(message) }.
--- `on_done(client, result)` or `on_done(nil, message)`.
function M.connect(root, options, on_done)
  local class_paths, problem = M.driver(options.url, (options.info or {}).classPaths or {})
  if not class_paths then
    on_done(nil, problem)
    return
  end
  local arguments = { options.url, options.user, options.password, options.driver, options.read_only and 1 or 0 }
  M.open(root, JDBC, class_paths, options, arguments, on_done)
end

--- Leaves no process behind when Neovim exits.
function M.close_all()
  for client in pairs(clients) do
    client.gone = client.gone or "Disconnected"
    client.process:write(nil)
  end
  vim.wait(1000, function()
    return next(clients) == nil
  end, 10)
  for client in pairs(clients) do
    client.process:kill("sigkill")
  end
end

return M
