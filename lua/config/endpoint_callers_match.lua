-- Finds in the text of one file what may call an HTTP endpoint, and compares
-- paths. What is not understood is left out rather than guessed.

local M = {}

local VAR = "\1" -- a variable part of a path
local VERBS = { get = "GET", post = "POST", put = "PUT", patch = "PATCH", delete = "DELETE", head = "HEAD", options = "OPTIONS" }

-- A path in the arguments of these is a rule, a stub or an expectation.
local NOT_CALLS = {}
for name in ([[requestMatchers antMatchers mvcMatchers securityMatcher securityMatchers antMatcher regexMatchers
  ignoringRequestMatchers ignoringAntMatchers pathMatchers addMapping addPathPatterns excludePathPatterns
  addResourceHandler addViewController registerCorsConfiguration urlEqualTo urlPathEqualTo urlMatching urlPathMatching
  urlPathTemplate requestTo header string redirectedUrl forwardedUrl isEqualTo isNotEqualTo assertEquals equalTo is value
  contains startsWith endsWith toBe toEqual toHaveBeenCalledWith loginPage loginProcessingUrl logoutUrl logoutSuccessUrl
  defaultSuccessUrl println log info debug warn error trace require import
  of asList listOf setOf arrayOf]]):gmatch("%S+") do
  NOT_CALLS[name] = true
end

local function variables(text)
  text = text:gsub("{%*[^}]*}", "**")
  return (text:gsub("%$?%b{}", VAR):gsub(VAR .. "}", VAR):gsub("%$[%a_][%w_]*", VAR):gsub("%%[sd]", VAR))
end

--- The segments of the path in a string, or nil when it is not one.
function M.segments(text)
  text = variables(text:gsub("^@{([^(]*).*}$", "%1"))
  text = text:gsub("^%a[%w+.-]*://[^/?#]*", ""):gsub("^" .. VAR .. "/", "/"):gsub("[?#].*$", "")
  if text:sub(1, 1) ~= "/" or text:find("[%s\"'`\\<>]") then
    return nil
  end
  return vim.split(text:sub(2), "/", { plain = true })
end

-- How many literal segments are equal, or nil when the paths differ.
local function compare(wanted, have)
  local function match(i, j)
    if i > #wanted then
      return j > #have and 0 or nil
    elseif wanted[i] == "**" then
      for k = j, #have + 1 do
        local count = match(i + 1, k)
        if count then
          return count
        end
      end
      return nil
    elseif j > #have or have[j]:find("*", 1, true) then
      return nil
    end
    local literal = wanted[i] == have[j] and wanted[i] ~= VAR
    local pattern = "^" .. vim.pesc(wanted[i]):gsub("%%%*", VAR):gsub(VAR, ".+") .. "$"
    if not literal and not have[j]:find(pattern) then
      return nil
    end
    local rest = match(i + 1, j + 1)
    return rest and rest + (literal and 1 or 0)
  end
  return match(1, 1)
end

local function same_method(endpoint, method)
  method = method == "HEAD" and "GET" or method
  return not method or #endpoint.methods == 0 or vim.list_contains(endpoint.methods, method)
end

local function score(endpoint, segments, method)
  if not same_method(endpoint, method) then
    return nil
  end
  local best
  for _, path in ipairs({ endpoint.path, (endpoint.basePath or "") .. endpoint.path }) do
    local wanted = vim.split(variables(path):gsub("^/", ""), "/", { plain = true })
    local count = compare(wanted, segments)
    best = count and math.max(best or 0, count) or best
  end
  return best
end

--- Whether a request goes to `endpoint` and not to a more exact one of `all`:
--- "/users/search" is not a use of "/users/{id}" when it has its own method.
function M.calls(endpoint, all, segments, method)
  local own = score(endpoint, segments, method)
  return own ~= nil and not vim.iter(all):any(function(other)
    return (score(other, segments, method) or -1) > own
  end)
end

--- The longest run of fixed segments, to search for; nil when there is none.
function M.fixed(path)
  local best, run = "", {}
  for _, segment in ipairs(vim.split(variables(path), "/", { plain = true })) do
    if segment == "" or segment:find("[%*%?" .. VAR .. "]") then
      run = {}
    else
      table.insert(run, segment)
      local text = "/" .. table.concat(run, "/")
      best = #text > #best and text or best
    end
  end
  return best ~= "" and best or nil
end

-- "/a/" + id + "/b" as one string.
local function join(line)
  line = line:gsub('"%s*%+%s*"', "")
  for _, quote in ipairs({ '"', "'" }) do
    line = line:gsub(quote .. "%s*%+%s*[%a_][%w_.]*%s*%+%s*" .. quote, "{+}")
    line = line:gsub(quote .. "%s*%+%s*[%a_][%w_.]*%b()%s*%+%s*" .. quote, "{+}")
  end
  return line
end

local function blank(text)
  return (text:gsub("\\.", ""):gsub('"[^"\n]*"', '""'):gsub("'[^'\n]*'", "''"):gsub("`[^`\n]*`", "``"))
end

-- The name of the call whose arguments `before` ends in, like "get" or "@GetMapping".
local function enclosing(before)
  local depth = 0
  for i = #before, 1, -1 do
    local c = before:sub(i, i)
    if c == ")" then
      depth = depth + 1
    elseif c == "(" and depth > 0 then
      depth = depth - 1
    elseif c == "(" then
      return before:sub(1, i - 1):gsub("%s*%b<>$", ""):match("(@?[%w_$]+)%s*$") or ""
    end
  end
  return ""
end

local function method_of(name, before, raw, after, following)
  local verb = VERBS[name:lower()] or VERBS[(name:match("^(%l+)For%u") or "")]
  if verb then
    return verb
  elseif name == "multipart" then
    return nil -- POST unless told otherwise
  elseif name == "uri" or name == "url" or name == "path" then
    local found
    for word in before:gmatch("%.(%l+)%s*%(%s*%)") do
      found = VERBS[word] or found
    end
    return found or before:match(".*HttpMethod%.(%u+)")
  elseif name == "open" or name == "request" and not before:find("HttpMethod%.") then
    return raw:match("[\"'](%u+)[\"']%s*,%s*[\"'`]$")
  elseif name == "exchange" then
    return (after .. "\n" .. following):match("^[^;]-HttpMethod%.(%u+)")
  elseif name == "request" then
    return before:match(".*HttpMethod%.(%u+)")
  end
  local htmx = raw:match("hx%-(%l+)%s*=%s*[\"']$")
  if htmx then
    return VERBS[htmx]
  end
  local pattern = "%f[%w]method%s*[:=]%s*[\"'](%a+)[\"']"
  local told = after:match(pattern) or name ~= "fetch" and raw:match(".*" .. pattern .. "[^)]*$")
  if not told and name == "fetch" then
    told = following:match("^[^;)]-" .. pattern) or after:find("^%s*%)") and "GET"
  end
  return VERBS[(told or ""):lower()]
end

-- The whole string from `first` to `last` of `line`, with what is added to it by +.
local function complete(line, first, last, following)
  local text = line:sub(first, last)
  local before, after = line:sub(1, first - 2), line:sub(last + 2)
  if before:find("%+%s*$") then
    local rest = before:match("^(.-)[%a_][%w_.]*%s*%+%s*$") or before:match("^(.-)[%a_][%w_.]*%b()%s*%+%s*$")
    if not rest or not rest:find("[=(,:]%s*$") and not rest:find("return%s+$") then
      return nil
    end
  end
  local added = after:match("^%s*%+%s*(.*)$")
  if not added then
    return not (after:find("^%s*$") and following:find("^%s*%+")) and text or nil
  elseif text:find("?", 1, true) then
    return text
  elseif text:sub(-1) ~= "/" then
    return nil
  end
  local rest = added:match("^[%a_][%w_.]*%b()(.*)$") or added:match("^[%a_][%w_.]*(.*)$")
  if not rest or not rest:find("^%s*[,);}%]]") and not (rest:find("^%s*$") and not following:find("^%s*[+.]")) then
    return nil
  end
  return text .. "{+}"
end

local function string_uses(lines, piece, quotes, add)
  for row, original in ipairs(lines) do
    if #original < 2000 and original:find(piece, 1, true) and not original:find("^%s*[/*#]") and not original:find("^%s*<!%-%-")
      and not original:find("^%s*import%s") and not original:find("%sfrom%s+[\"']") then
      local line, from = join(original), 1
      while true do
        local at, stop = line:find(piece, from, true)
        if not at then
          break
        end
        from = stop + 1
        local open = line:sub(1, at - 1):match("^.*()" .. quotes)
        local close = open and line:find(line:sub(open, open), stop + 1, true)
        if close and line:sub(open - 1, open - 1) ~= "\\" and close > open + 1 then
          local following = (lines[row + 1] or "") .. "\n" .. (lines[row + 2] or "")
          local text = complete(line, open + 1, close - 1, following)
          local context = table.concat(lines, "\n", math.max(1, row - 30), row - 1) .. "\n"
          local before = blank(context .. line:sub(1, open - 1)):gsub("//[^\n]*", ""):gsub("^.*;", "")
          local name = enclosing(before)
          local comment = blank(line:sub(1, open - 1)):find("//", 1, true)
          local listed = quotes == '"' and name == "" and before:find("[{,]%s*$") -- a table of paths
          if text and not comment and not listed and not NOT_CALLS[name] and name:sub(1, 1) ~= "@" then
            local near = (lines[row - 1] or "") .. "\n" .. line:sub(1, open)
            add(row, original:find(piece, 1, true), text, method_of(name, before, near, line:sub(close + 1), following))
          end
          from = close + 1
        end
      end
    end
  end
end

local function argument(arguments, names)
  for _, name in ipairs(names) do
    local value = arguments:match("%f[%w]" .. name .. "%s*=%s*[{%[]?%s*\"([^\"]*)\"")
    if value then
      return value
    end
  end
  return arguments:match("^%(%s*[{%[]?%s*\"([^\"]*)\"")
end

-- The mappings of @FeignClient and @HttpExchange interfaces.
local function interface_uses(text, add)
  local starts = text:find("%f[%w]interface%s+[%w_]+")
  if not starts then
    return
  end
  local head = text:sub(1, starts)
  if not head:find("@FeignClient") and not text:find("@%a*Exchange%f[%W]") then
    return
  end
  local prefix = ""
  local function append(value)
    value = (value or ""):gsub("^%a+://[^/]*", ""):gsub("^%${[^}]*}", ""):gsub("/$", "")
    prefix = prefix .. (value ~= "" and value:sub(1, 1) ~= "/" and "/" or "") .. value
  end
  local feign = head:match("@FeignClient%s*(%b())")
  if feign then
    append(feign:match('%f[%w]url%s*=%s*"([^"]*)"'))
    append(feign:match('%f[%w]path%s*=%s*"([^"]*)"'))
  end
  local class = head:match("@HttpExchange%s*(%b())") or head:match("@RequestMapping%s*(%b())")
  append(class and argument(class, { "value", "url", "path" }))
  for at, kind, arguments in text:gmatch("()@(%a+)%s*(%b())") do
    local verb = kind:match("^(%a-)Mapping$") or kind:match("^(%a-)Exchange$")
    if at > starts and verb then
      local path = argument(arguments, { "value", "url", "path" })
      -- a path in a constant is not known
      if path or not arguments:find("[%u][%u_]+") and arguments:find("^%(%s*%)") then
        path = path or ""
        path = path ~= "" and path:sub(1, 1) ~= "/" and "/" .. path or path
        local method = VERBS[verb:lower()] or arguments:match("RequestMethod%.(%u+)") or arguments:match('method%s*=%s*"(%u+)"')
        local row = select(2, text:sub(1, at):gsub("\n", "")) + 1
        add(row, 1, prefix .. path, method)
      end
    end
  end
end

local function request_uses(lines, add)
  for row, line in ipairs(lines) do
    local method, url = line:match("^%s*(%u+)%s+(.+)$")
    if not method then
      method, url = "GET", line:match("^%s*(https?://.+)$")
    end
    if url and VERBS[method:lower()] then
      add(row, 1, vim.trim((url:gsub("%s+HTTP/[%d.]+%s*$", ""))), method)
    end
  end
end

--- Calls `add(row, column, text, method)` for the paths in a file; `piece` is
--- what they contain, `own` that the file is the controller itself.
function M.scan(file, text, piece, own, add)
  local kind = file:match("%.(%w+)$")
  local lines = vim.split(text, "\r?\n")
  if kind == "http" or kind == "rest" then
    return request_uses(lines, add)
  end
  local java = kind == "java" or kind == "kt" or kind == "kts"
  if java and not own then
    interface_uses(text, add)
  end
  string_uses(lines, piece, java and '"' or "[\"'`]", add)
end

return M
