-- Whether an endpoint needs a login, and which: read from the rules in the
-- project's SecurityFilterChain beans. What is not understood stays unknown.

local M = {}

-- Without comments; strings may contain "//" and "/*".
local function strip(text)
  local out, i = {}, 1
  while i <= #text do
    local c, two = text:sub(i, i), text:sub(i, i + 1)
    if c == '"' then
      local j = i + 1
      while j <= #text and text:sub(j, j) ~= '"' do
        j = j + (text:sub(j, j) == "\\" and 2 or 1)
      end
      table.insert(out, text:sub(i, j))
      i = j + 1
    elseif two == "//" then
      i = text:find("\n", i, true) or #text + 1
    elseif two == "/*" then
      i = (select(2, text:find("*/", i + 2, true)) or #text) + 1
    else
      table.insert(out, c)
      i = i + 1
    end
  end
  return table.concat(out)
end

local function strings(text)
  local found = {}
  for value in text:gmatch('"([^"]*)"') do
    table.insert(found, value)
  end
  return found
end

-- The paths in the arguments of a matcher; nil when something in there is not
-- a string or a constant of this file.
local function paths(arguments, text)
  local found = strings(arguments)
  local rest = arguments:gsub('"[^"]*"', ""):gsub("HttpMethod%.%u+", "")
  for name in rest:gmatch("[%a_][%w_.]*") do
    local constant = name:match("[%w_]+$")
    local value = text:match("String[%s%[%]]+" .. constant .. "[%s%[%]]*=%s*([^;]*);")
    if not value or rest:find(vim.pesc(name) .. "%s*%(") then
      return nil
    end
    vim.list_extend(found, strings(value))
  end
  return found
end

local function login(body)
  local function on(method)
    local arguments = body:match("%." .. method .. "%s*(%b())%s*%.?%s*")
    return arguments ~= nil and not arguments:find("disable") and not body:find("%." .. method .. "%s*%(%s*%)%s*%.disable")
  end
  if on("oauth2ResourceServer") or body:find("%.addFilter%w*%s*%(") then
    return "bearer"
  elseif on("httpBasic") then
    return "basic"
  elseif on("formLogin") or on("oauth2Login") then
    return "session"
  end
  return "bearer"
end

--- The chains of a source file: { login, only = paths or nil, rules =
--- { { method, paths = nil when not understood, open } } }.
function M.parse(source)
  local text = strip(source)
  local chains, at = {}, 1
  while true do
    local _, header_end = text:find("SecurityFilterChain%s+[%w_]+%s*%b()[^{;]*", at)
    if not header_end then
      return chains
    end
    local body = text:match("^%b{}", header_end + 1)
    at = header_end + 1
    if body then
      local chain = { login = login(body), rules = {} }
      local only = body:match("%.securityMatchers?%s*(%b())")
      chain.only = only and paths(only:sub(2, -2), text) or nil
      local i = 1
      while true do
        local first, last, name, arguments = body:find("%.(%a+)%s*(%b())", i)
        if not first then
          break
        end
        i = last + 1
        if name == "requestMatchers" or name == "antMatchers" or name == "mvcMatchers" or name == "anyRequest" then
          local decision = body:match("^%s*%.(%a+)", last + 1)
          table.insert(chain.rules, {
            method = arguments:match("HttpMethod%.(%u+)"),
            paths = name == "anyRequest" and { "/**" } or paths(arguments:sub(2, -2), text),
            open = decision == "permitAll" or decision == "anonymous",
          })
        elseif not name:find("^addFilter") then
          i = first + #name + 1 -- the rules are inside the arguments of others
        end
      end
      table.insert(chains, chain)
    end
  end
end

--- Whether a pattern like "/api/{id}/items/**" covers `path`.
function M.covers(pattern, path)
  local wanted = vim.split(pattern:gsub("^/", ""), "/")
  local have = vim.split(path:gsub("^/", ""), "/")
  local function match(i, j)
    if i > #wanted then
      return j > #have
    elseif wanted[i] == "**" or wanted[i]:find("^{%*") then
      for k = j, #have + 1 do
        if match(i + 1, k) then
          return true
        end
      end
      return false
    elseif j > #have then
      return false
    end
    -- "{id}" and "*" stand for anything in one segment
    local segment = wanted[i]:gsub("{[^}]*}", "*")
    local expression = "^" .. vim.pesc(segment):gsub("%%%*", ".*"):gsub("%%%?", ".") .. "$"
    return have[j]:find(expression) ~= nil and match(i + 1, j + 1)
  end
  return match(1, 1)
end

--- "open", "secured" or "unknown" for a request, and how to log in.
function M.decide(chains, method, path)
  local unsure = false
  for _, chain in ipairs(chains) do
    local applies = not chain.only or vim.iter(chain.only):any(function(pattern)
      return M.covers(pattern, path)
    end)
    if applies then
      for _, rule in ipairs(chain.rules) do
        if not rule.method or rule.method == method then
          if not rule.paths then
            unsure = true
          elseif vim.iter(rule.paths):any(function(pattern)
            return M.covers(pattern, path)
          end) then
            return unsure and "unknown" or rule.open and "open" or "secured", chain.login
          end
        end
      end
      return "unknown", chain.login
    end
  end
  return #chains == 0 and "open" or "unknown", chains[1] and chains[1].login
end

--- The chains of the main sources of `root`: `callback(chains)`.
function M.read(root, callback)
  local cmd = { "grep", "-rl", "--include=*.java", "--exclude-dir=test", "--exclude-dir=target", "SecurityFilterChain", root }
  vim.system(cmd, { text = true }, vim.schedule_wrap(function(result)
    local chains = {}
    for path in (result.stdout or ""):gmatch("[^\n]+") do
      vim.list_extend(chains, M.parse(table.concat(vim.fn.readfile(path), "\n")))
    end
    callback(chains)
  end))
end

local HEADERS = {
  basic = "Authorization: Basic {{username}} {{password}}",
  bearer = "Authorization: Bearer {{token}}",
}

--- The line for the headers of a request, or nil. `annotated`: the method has
--- @PreAuthorize or the like.
function M.header(chains, method, path, annotated)
  local answer, how = M.decide(chains, method, path)
  how = how or "bearer"
  if annotated and answer ~= "secured" then
    answer = "secured"
  end
  if answer == "open" then
    return nil
  elseif how == "session" then
    return "# needs a login in the application; its cookie is kept once a request here logged in"
  end
  return (answer == "unknown" and "# may need " or "") .. HEADERS[how]
end

return M
