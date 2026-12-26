-- From an address to the method that answers it: a string in Java or front-end
-- code at the cursor, or one that was typed or pasted.

local endpoints = require("config.http.endpoints")
local lsp = require("config.spring_run.lsp")
local security = require("config.http.security")

local M = {}

local METHODS = { GET = true, POST = true, PUT = true, PATCH = true, DELETE = true, HEAD = true, OPTIONS = true }

-- The path of an address; nil when it is none. What is only known at run time
-- stands for one segment.
local function path_of(text)
  local path = vim.trim(text):gsub("^%a[%w+.-]*://[^/]*", ""):gsub("^{{[^}]*}}", ""):gsub("^%${[^}]*}", "")
  path = path:gsub("{{[^}]*}}", "x"):gsub("%${[^}]*}", "x"):gsub("[?#].*$", "")
  if not path:find("^/[^/]") or path:find("[%s\"'<>]") then
    return nil
  end
  return (path:gsub("(.)/$", "%1"))
end

-- The content of the string around `col` (from 0) and where it starts.
local function string_at(line, col)
  local i = 1
  while i <= #line do
    local quote = line:sub(i, i)
    if quote == '"' or quote == "'" or quote == "`" then
      local stop = i + 1
      while stop <= #line and line:sub(stop, stop) ~= quote do
        stop = stop + (line:sub(stop, stop) == "\\" and 2 or 1)
      end
      if col + 1 >= i and col + 1 <= stop then
        return line:sub(i + 1, stop - 1), i
      end
      i = stop
    end
    i = i + 1
  end
end

-- The HTTP method the code before the string names, nearest first.
local function method_before(text)
  local method, at = nil, 0
  for from, word in text:gmatch("()%f[%w](%a+)%s*%(") do
    local known = word:match("^(%l+)For%u") or word
    if METHODS[known:upper()] and from > at then
      method, at = known:upper(), from
    end
  end
  for from, word in text:gmatch("()HttpMethod%.(%u+)") do
    if METHODS[word] and from > at then
      method, at = word, from
    end
  end
  return method
end

local function answers(endpoint, method)
  return not method
    or #endpoint.methods == 0
    or vim.tbl_contains(endpoint.methods, method)
    or method == "HEAD" and vim.tbl_contains(endpoint.methods, "GET")
end

-- The most exact endpoints for `path`, with or without the context path, as
-- MockMvc leaves it out.
local function matching(all, method, path)
  local best, fewest = {}, math.huge
  for _, endpoint in ipairs(all) do
    local full = (endpoint.basePath or "") .. endpoint.path
    if answers(endpoint, method) and (security.covers(full, path) or security.covers(endpoint.path, path)) then
      local _, open = endpoint.path:gsub("[{*]", "")
      if open < fewest then
        best, fewest = {}, open
      end
      if open == fewest then
        table.insert(best, endpoint)
      end
    end
  end
  return best
end

-- A buffer of the project the server runs for: this one, or in a front-end
-- folder of its own a loaded Java file.
local function project_buffer()
  local buf = vim.api.nvim_get_current_buf()
  if lsp.client(lsp.project_root(buf)) then
    return buf
  end
  for _, client in ipairs(vim.lsp.get_clients({ name = "java_analyzer" })) do
    for other in pairs(client.attached_buffers) do
      if vim.api.nvim_buf_is_loaded(other) then
        return other
      end
    end
  end
  return buf
end

local function go(method, path)
  endpoints.all(project_buffer(), function(all, root)
    if #all == 0 then
      return vim.notify("The endpoints of the project are not known yet: open one of its Java files first", vim.log.levels.WARN)
    end
    local found = matching(all, method, path)
    if #found == 0 then
      local others = method and matching(all, nil, path) or {}
      local hint = others[1] and (", but %s answers %s"):format(others[1].handler, table.concat(others[1].methods, ", ")) or ""
      return vim.notify(("No method answers %s%s%s"):format(method and method .. " " or "", path, hint), vim.log.levels.WARN)
    end
    local function show(endpoint)
      local client = endpoint and lsp.client(root)
      if client then
        vim.cmd("normal! m'") -- <C-o> comes back
        vim.lsp.util.show_document(endpoint.location, client.offset_encoding, { focus = true })
      end
    end
    if #found == 1 then
      return show(found[1])
    end
    vim.ui.select(found, { prompt = "Handler of " .. path, format_item = endpoints.label }, show)
  end)
end

--- Follows the address in the string at the cursor. False when there is none,
--- or when it belongs to a mapping annotation itself.
function M.at_cursor()
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  local line = vim.api.nvim_get_current_line()
  if line:find("@[%w.]*Mapping") or line:find("@Path", 1, true) then
    return false
  end
  local text, from = string_at(line, col)
  local path = text and path_of(text)
  if not path then
    return false
  end
  -- a path that goes on behind a "+": the rest is one more segment
  local rest = line:sub(from + #text + 2)
  if text:find("/$") and rest:find("^%s*%+") then
    path = path .. "/x"
  end
  local before = vim.api.nvim_buf_get_lines(0, math.max(row - 3, 0), row - 1, false)
  -- only this statement
  local code = (table.concat(before, "\n") .. "\n" .. line:sub(1, from - 1)):match("[^;{}]*$")
  go(method_before(code), path)
  return true
end

--- :SpringEndpoint [METHOD] [address]
function M.command(args)
  local function run(text)
    local method, address = text:match("^%s*(%a+)%s+(%S+)")
    method = method and method:upper()
    if not METHODS[method] then
      method, address = nil, text
    end
    local path = path_of(address) or path_of("/" .. vim.trim(address))
    if not path then
      return vim.notify("Not an address: " .. text, vim.log.levels.WARN)
    end
    go(method, path)
  end
  if args ~= "" then
    return run(args)
  elseif M.at_cursor() then
    return
  end
  vim.ui.input({ prompt = "Go to the handler of (GET /path or a URL): " }, function(text)
    if text and vim.trim(text) ~= "" then
      run(text)
    end
  end)
end

--- <leader>jg in Java: an address at the cursor, else what Spring connects.
function M.go()
  if not M.at_cursor() then
    require("config.spring_gutter").go()
  end
end

return M
