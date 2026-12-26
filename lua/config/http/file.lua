-- .http files as IntelliJ writes them: requests after `###` lines, variables
-- as {{name}} from `@name = value` lines and http-client.env.json.

local M = {}

local METHODS = { GET = true, POST = true, PUT = true, PATCH = true, DELETE = true, HEAD = true, OPTIONS = true, TRACE = true }

--- The request the line `at` belongs to: { name, method, url, headers =
--- { { name, value } }, body = lines, first, last }, or nil and what is wrong.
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
  local request = { headers = {}, body = {}, first = first, last = last }
  request.name = vim.trim((lines[first]:match("^###(.*)$") or ""))
  local i = first
  while i <= last do
    local line = lines[i]
    if line:find("^%s*$") or line:find("^#") or line:find("^//") or line:find("^@") then
      i = i + 1
    else
      break
    end
  end
  if i > last then
    return nil, "There is no request here"
  end
  local method, url = lines[i]:match("^(%u+)%s+(%S.*)$")
  if not METHODS[method or ""] then
    method, url = "GET", vim.trim(lines[i])
  end
  request.method, request.line = method, i
  url = vim.trim((url:gsub("%s+HTTP/[%d.]+%s*$", "")))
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
  for j = i + 1, last do
    -- what IntelliJ runs or saves after the response is not part of the body
    if lines[j]:find("^> ") or lines[j]:find("^>> ") or lines[j]:find("^<> ") then
      request.handler = table.concat(vim.list_slice(lines, j, last), "\n")
      break
    end
    table.insert(request.body, lines[j])
  end
  while #request.body > 0 and request.body[#request.body]:find("^%s*$") do
    table.remove(request.body)
  end
  return request
end

-- The variables of the environment `name` in the files next to `dir` or above.
local function environment(dir, name)
  local values = {}
  for _, file in ipairs({ "http-client.env.json", "http-client.private.env.json" }) do
    local path = vim.fs.find(file, { path = dir, upward = true })[1]
    if path then
      local ok, all = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
      if not ok or type(all) ~= "table" then
        vim.notify("Cannot parse " .. path, vim.log.levels.WARN)
      else
        values = vim.tbl_extend("force", values, type(all[name]) == "table" and all[name] or {})
      end
    end
  end
  return values
end

--- The names of the environments of the files next to `dir` or above, sorted.
function M.environments(dir)
  local names = {}
  for _, file in ipairs({ "http-client.env.json", "http-client.private.env.json" }) do
    local path = vim.fs.find(file, { path = dir, upward = true })[1]
    local ok, all = pcall(vim.json.decode, path and table.concat(vim.fn.readfile(path), "\n") or "{}")
    for name in pairs(ok and type(all) == "table" and all or {}) do
      names[name] = true
    end
  end
  return vim.fn.sort(vim.tbl_keys(names))
end

--- What {{name}} stands for in a file: a function returning nil for unknown
--- names. `asked` holds values the user typed.
function M.variables(lines, dir, env, asked)
  local values = env and environment(dir, env) or {}
  for _, line in ipairs(lines) do
    local name, value = line:match("^@([%w_.-]+)%s*=%s*(.-)%s*$")
    if name then
      values[name] = value
    end
  end
  local function get(name, depth)
    local value = asked[name]
    if value == nil then
      value = values[name]
    end
    if value == nil then
      if name == "$uuid" or name == "$random.uuid" then
        math.randomseed(vim.uv.hrtime())
        return (("xxxxxxxx-xxxx-4xxx-8xxx-xxxxxxxxxxxx"):gsub("x", function()
          return ("%x"):format(math.random(0, 15))
        end))
      elseif name == "$timestamp" then
        return tostring(os.time())
      elseif name == "$isoTimestamp" then
        return os.date("!%Y-%m-%dT%H:%M:%SZ")
      elseif name == "$randomInt" then
        return tostring(math.random(0, 1000))
      end
      return nil
    end
    -- variables may use others
    return depth > 5 and tostring(value) or (tostring(value):gsub("{{%s*([%w_.$-]+)%s*}}", function(inner)
      return get(inner, depth + 1)
    end))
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
  return (text:gsub("{{%s*([%w_.$-]+)%s*}}", function(name)
    local value = get(name)
    if value == nil and not vim.tbl_contains(missing, name) then
      table.insert(missing, name)
    end
    return value
  end))
end

return M
