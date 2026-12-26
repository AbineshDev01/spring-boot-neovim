-- .http files as IntelliJ writes them: requests after `###` lines, variables
-- as {{name}} from `@name = value` lines and http-client.env.json.

local M = {}

-- {{name}}, {{$random.integer(1, 5)}}
local VARIABLE = "{{%s*(%$?[%w_.-]+%(?[%d%s.,-]*%)?)%s*}}"
local RUN = "^run%s+(%S.*)$"
local IMPORT = "^import%s+(%S.-)%s*$"

-- Replaces every {{…}} that `value_of` knows. OAuth tokens, as in
-- {{$auth.token("id")}}, are asked for as "$auth.token:id".
local function replace(text, value_of)
  return (text:gsub("{{[^{}]*}}", function(whole)
    local kind, id = whole:match("^{{%s*%$auth%.(%a+)%(%s*[\"']([^\"']+)[\"']%s*%)%s*}}$")
    local name = kind and "$auth." .. kind .. ":" .. id or whole:match("^" .. VARIABLE .. "$")
    return name and value_of(name)
  end))
end

-- "2 m" or "100 ms" in seconds, for curl.
local function seconds(value)
  local number, unit = value:match("^([%d.]+)%s*(%a*)$")
  local factor = ({ ms = 0.001, s = 1, [""] = 1, m = 60 })[unit or ""]
  return tonumber(number) and factor and ("%g"):format(tonumber(number) * factor) or nil
end

-- Reads a script at line `i`: `mark {% … %}`, over several lines, or
-- `mark path.js`. Returns { text } or { path }, and the line after it.
local function read_script(lines, i, last, mark)
  local rest = lines[i]:match("^" .. mark .. "%s*(.*)$")
  if not rest:find("^{%%") then
    return rest:find("%.m?js%s*$") and { path = vim.trim(rest) } or nil, i + 1
  end
  local text = { (rest:gsub("^{%%", "")) }
  while not text[#text]:find("%%}%s*$") and i < last do
    i = i + 1
    table.insert(text, lines[i])
  end
  text[#text] = text[#text]:gsub("%%}%s*$", "")
  return { text = table.concat(text, "\n") }, i + 1
end

-- The `run` line at or above `at`; the lines i to last may hold several.
local function run_at(lines, i, last, at, name)
  local all, here = {}, nil
  for line = i, last do
    local run = lines[line]:match(RUN)
    if run then
      table.insert(all, { run = vim.trim(run), line = line, name = name ~= "" and name or "run " .. vim.trim(run) })
      here = (line <= at or not here) and all[#all] or here
    end
  end
  here.siblings = all
  return here
end

--- A `run` line is { run = what, line, name, siblings = all of its block }.
--- The request the line `at` belongs to: { name, method, url, headers =
--- { { name, value } }, body = lines, options = { ["no-redirect"] = true, … },
--- version = "2" or, without an upgrade, "2+", before, after = scripts, save = { path, overwrite }, line, first, last }, or
--- nil and what is wrong.
function M.request_at(lines, at)
  local first, last = 1, #lines
  for i = at, 1, -1 do
    if lines[i]:find("^###") then
      first = i
      break
    end
  end
  for i = math.max(at, first) + 1, #lines do
    if lines[i]:find("^###") then
      last = i - 1
      break
    end
  end
  local request = { headers = {}, body = {}, options = {}, before = {}, after = {}, first = first, last = last }
  request.name = vim.trim((lines[first]:match("^###(.*)$") or ""))
  local i = first
  while i <= last do
    local line = lines[i]
    if line:find("^%s*$") or line:find("^#") or line:find("^//") or line:find("^@") or line:find(IMPORT) then
      local option, value = line:match("^[#/]+%s*@([%w-]+)%s*(.-)%s*$")
      if option == "name" then
        request.name = value:gsub("^=%s*", "")
      elseif option then
        request.options[option] = value ~= "" and value or true
        if option == "timeout" or option == "connection-timeout" then
          request.options[option] = seconds(value)
        end
      end
      i = i + 1
    elseif line:find("^<%s") then
      local script
      script, i = read_script(lines, i, last, "<")
      table.insert(request.before, script)
    elseif line:find("^={%%") then
      i = select(2, read_script(lines, i, last, "=")) -- see M.common
    else
      break
    end
  end
  if i > last then
    return nil, "There is no request here"
  elseif lines[i]:find(RUN) then
    return run_at(lines, i, last, at, request.name)
  end
  -- others than the known ones, like PURGE, are sent as they are
  local method, url = lines[i]:match("^(%u[%u%d_-]+)%s+(%S.*)$")
  method, url = method or "GET", url or vim.trim(lines[i])
  request.method, request.line = method, i
  local version
  url, version = url:gsub("%s+%(Prior Knowledge%)%s*$", "+"):match("^(.-)%s+HTTP/([%d.]+%+?)%s*$")
  url = url or vim.trim(lines[i]:match("^%u[%u%d_-]+%s+(%S.*)$") or lines[i])
  request.version = version
  if method == "GET" and not lines[i]:find("^GET%s") and url:gsub("{{.-}}", ""):find("%s") then
    return nil, ("Line %d is not a request: %s"):format(i, lines[i])
  end
  i = i + 1
  -- a long url goes on in indented lines
  while i <= last and lines[i]:find("^%s+%S") do
    url = url .. vim.trim(lines[i])
    i = i + 1
  end
  request.url = url
  while i <= last and not lines[i]:find("^%s*$") do
    if not lines[i]:find("^#") and not lines[i]:find("^//") then
      local name, value = lines[i]:match("^([%w!#$%%&'*+.^_`|~-]+):%s*(.-)%s*$")
      if not name then
        return nil, ("Line %d is not a header (Name: value)"):format(i)
      end
      table.insert(request.headers, { name, value })
    end
    i = i + 1
  end
  local j, tail = i + 1, false
  while j <= last do
    local line = lines[j]
    -- what runs, or is saved, after the response is not part of the body
    if line:find("^>%s+{%%") or line:find("^>%s+%S+%.m?js%s*$") then
      local script
      script, j = read_script(lines, j, last, ">")
      table.insert(request.after, script)
      tail = true
    elseif line:find("^>>!?%s+%S") then
      local overwrite, path = line:match("^>>(!?)%s+(.-)%s*$")
      request.save, tail, j = { path = path, overwrite = overwrite == "!" }, true, j + 1
    elseif line:find("^<> ") then
      tail, j = true, j + 1
    else
      if not tail then
        table.insert(request.body, line)
      end
      j = j + 1
    end
  end
  while #request.body > 0 and request.body[#request.body]:find("^%s*$") do
    table.remove(request.body)
  end
  return request
end

--- The code of the `={% … %}` blocks, which all scripts of a file share.
function M.common(lines)
  local parts, i = {}, 1
  while i <= #lines do
    if lines[i]:find("^={%%") then
      local script
      script, i = read_script(lines, i, #lines, "=")
      table.insert(parts, script.text)
    else
      i = i + 1
    end
  end
  return table.concat(parts, "\n")
end

--- The files `import` lines name.
function M.imports(lines)
  local found = {}
  for _, line in ipairs(lines) do
    found[#found + 1] = line:match(IMPORT)
  end
  return found
end

--- All requests and `run` lines of a file, in order.
function M.requests(lines)
  local found = {}
  for i, line in ipairs(lines) do
    if i == 1 or line:find("^###") then
      local request = M.request_at(lines, i)
      if request and request.siblings then
        vim.list_extend(found, request.siblings)
      elseif request then
        table.insert(found, request)
      end
    end
  end
  return found
end

-- Everything the environment `name` has in the files next to `dir` or above;
-- without a name only what `$shared` has for all of them.
local function environment(dir, name)
  local layers = {}
  name = name or ""
  for _, file in ipairs({ "http-client.env.json", "http-client.private.env.json" }) do
    local path = vim.fs.find(file, { path = dir, upward = true })[1]
    if path then
      local ok, all = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
      if not ok or type(all) ~= "table" then
        vim.notify("Cannot parse " .. path, vim.log.levels.WARN)
      else
        for _, part in ipairs({ "$shared", name }) do
          local own = type(all[part]) == "table" and all[part] or {}
          -- paths of certificates are relative to this file
          for key, value in pairs(type(own.SSLConfiguration) == "table" and own.SSLConfiguration or {}) do
            local file_path = type(value) == "table" and value.path or value
            if key:find("^clientCertificate") and type(file_path) == "string" and not vim.startswith(file_path, "/") then
              own.SSLConfiguration[key] = vim.fs.joinpath(vim.fs.dirname(path), file_path)
            elseif type(value) == "table" then
              own.SSLConfiguration[key] = value.path
            end
          end
          layers[part] = vim.tbl_deep_extend("force", layers[part] or {}, own)
        end
      end
    end
  end
  return vim.tbl_deep_extend("force", layers["$shared"] or {}, layers[name] or {})
end

--- The certificate settings of an environment, or nil.
function M.tls(dir, env)
  local settings = environment(dir, env).SSLConfiguration
  return type(settings) == "table" and settings or nil
end

-- The authentication settings of an environment: [id] = settings.
local function auths(dir, env)
  local security = environment(dir, env).Security
  local all = type(security) == "table" and security.Auth
  return type(all) == "table" and all or {}
end

function M.auth(dir, env, id)
  local settings = auths(dir, env)[id]
  return type(settings) == "table" and settings or nil
end

function M.auth_ids(dir, env)
  return vim.fn.sort(vim.tbl_keys(auths(dir, env)))
end

--- The names of the environments of the files next to `dir` or above, sorted.
function M.environments(dir)
  local names = {}
  for _, file in ipairs({ "http-client.env.json", "http-client.private.env.json" }) do
    local path = vim.fs.find(file, { path = dir, upward = true })[1]
    local ok, all = pcall(vim.json.decode, path and table.concat(vim.fn.readfile(path), "\n") or "{}")
    for name in pairs(ok and type(all) == "table" and all or {}) do
      names[name] = name ~= "$shared" or nil
    end
  end
  return vim.fn.sort(vim.tbl_keys(names))
end

local LETTERS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"

local function random_text(from, length)
  local out = {}
  for i = 1, math.min(tonumber(length) or 10, 10000) do
    local at = math.random(#from)
    out[i] = from:sub(at, at)
  end
  return table.concat(out)
end

-- The value of one of IntelliJ's dynamic variables, or nil. `used` gets the
-- values that come from the environment of the user.
local function dynamic(name, dir, used)
  local from_env = name:match("^%$env%.([%w_]+)$")
  if from_env then
    local value = vim.env[from_env]
    used[from_env] = value
    return value
  elseif name == "$projectRoot" or name == "$historyFolder" then
    local root = vim.fs.root(dir, ".git") or vim.fs.root(dir, { "pom.xml", "build.gradle", "build.gradle.kts" }) or dir
    return name == "$projectRoot" and root or root .. "/.idea/httpRequests"
  end
  math.randomseed(vim.uv.hrtime() % 2 ^ 31)
  local what, arguments = name:match("^%$random%.(%a+)%(?([^)]*)%)?$")
  local first, second = (arguments or ""):match("^%s*(-?[%d.]*)%s*,?%s*(-?[%d.]*)")
  if name == "$uuid" or what == "uuid" then
    return (("xxxxxxxx-xxxx-4xxx-8xxx-xxxxxxxxxxxx"):gsub("x", function()
      return ("%x"):format(math.random(0, 15))
    end))
  elseif name == "$timestamp" then
    return tostring(os.time())
  elseif name == "$isoTimestamp" then
    return os.date("!%Y-%m-%dT%H:%M:%SZ")
  elseif name == "$randomInt" then
    return tostring(math.random(0, 1000))
  elseif what == "integer" or what == "float" then
    local low, high = tonumber(first) or 0, tonumber(second) or 1000
    if low >= high then
      return nil
    end
    -- the upper end is not included, as in IntelliJ
    return what == "float" and tostring(low + math.random() * (high - low)) or tostring(math.random(low, high - 1))
  elseif what == "alphabetic" then
    return random_text(LETTERS, first)
  elseif what == "alphanumeric" then
    return random_text(LETTERS .. "0123456789_", first)
  elseif what == "hexadecimal" then
    return random_text("0123456789abcdef", first)
  elseif what == "email" then
    return random_text(LETTERS:sub(1, 26), 8) .. "@example.com"
  end
end

--- The variables a file and its environment `env` define.
function M.defined(lines, dir, env)
  local values = environment(dir, env)
  values.Security, values.SSLConfiguration = nil, nil -- see M.auth, M.tls
  for _, line in ipairs(lines) do
    local name, value = line:match("^@([%w_.-]+)%s*=%s*(.-)%s*$")
    if name then
      values[name] = value
    end
  end
  return values
end

--- What {{name}} stands for in a file: a function returning nil for unknown
--- names. `asked` holds values the user typed or a script set; they win.
--- `used`, if given, gets the values of {{$env.NAME}}.
function M.variables(lines, dir, env, asked, used)
  local values = M.defined(lines, dir, env)
  local function get(name, depth)
    if asked[name] ~= nil then
      return tostring(asked[name]) -- as it is: it may come from a server
    elseif values[name] == nil then
      return dynamic(name, dir, used or {})
    end
    -- variables of files may use others
    local value = tostring(values[name])
    return depth > 5 and value or replace(value, function(inner)
      return get(inner, depth + 1)
    end)
  end
  return function(name)
    return get(name, 0)
  end
end

-- response.body.data.token -> the value in the decoded body
local function lookup(body, path)
  for key in path:gsub('%[["\']([^"\']+)["\']%]', ".%1"):gsub("%[(%d+)%]", ".%1"):gmatch("[^.]+") do
    if type(body) ~= "table" then
      return nil
    end
    body = body[key] or tonumber(key) and body[tonumber(key) + 1]
  end
  return (type(body) == "string" or type(body) == "number") and tostring(body) or nil
end

--- The variables a response handler sets: of IntelliJ's scripts only
--- `client.global.set("name", response.body.path)` is understood.
function M.captures(handler, body)
  local found = {}
  for name, path in handler:gmatch("client%.global%.set%(%s*[\"']([^\"']+)[\"']%s*,%s*response%.body([^,)]*)%)") do
    found[name] = lookup(body, path)
  end
  return found
end

local TOKENS = { "access_token", "accessToken", "token", "jwt", "jwtToken", "id_token", "idToken" }

--- The token in the answer to a login; nil when the request was none.
function M.login_token(request, body)
  local path = request.url:gsub("^%a+://[^/]*", ""):gsub("[?#].*$", ""):lower()
  if request.method ~= "POST" or type(body) ~= "table" then
    return nil
  elseif not (path:find("login") or path:find("sign%-?in") or path:find("auth") or path:find("token")) then
    return nil
  end
  -- { "token": … } or one level down: { "data": { "token": … } }
  local places = { body }
  for _, value in pairs(body) do
    if type(value) == "table" then
      table.insert(places, value)
    end
  end
  for _, place in ipairs(places) do
    for _, name in ipairs(TOKENS) do
      if type(place[name]) == "string" and place[name] ~= "" then
        return place[name]
      end
    end
  end
end

--- Replaces the variables of `text`; unknown names are added to `missing`.
function M.expand(text, get, missing)
  return replace(text, function(name)
    local value = get(name)
    if value == nil and not vim.tbl_contains(missing, name) then
      table.insert(missing, name)
    end
    return value
  end)
end

return M
