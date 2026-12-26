-- From a request to the controller method that answers it, and a hint at
-- requests no method answers.

local endpoints = require("config.http.endpoints")
local file = require("config.http.file")
local lsp = require("config.spring_run.lsp")
local security = require("config.http.security")
local session = require("config.http.session")

local M = {}

local namespace = vim.api.nvim_create_namespace("http-endpoints")
local addresses = {} -- [root] = { at, address }

local function address_of(root, uri, callback)
  local cached = addresses[root]
  if cached and vim.uv.now() - cached.at < 10000 then
    return callback(cached.address)
  end
  endpoints.host(root, uri, function(address)
    addresses[root] = { at = vim.uv.now(), address = address }
    callback(address)
  end)
end

-- "host:port" and the path of a request; nil when its host is not known.
local function place(buf, request)
  local name = vim.api.nvim_buf_get_name(buf)
  local dir = vim.fs.dirname(name)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local get = file.variables(lines, dir, session.env(dir), session.asked)
  -- what is still unknown stands for one segment of the path
  local url = file.expand(request.url, get, {}):gsub("^http://", ""):gsub("^https://", ""):gsub("[?#].*$", "")
  local host, path = url:match("^([^/]+)(/.*)$")
  if not host or host:find("{{", 1, true) or host:find("://", 1, true) then
    return nil
  end
  return (host:gsub("^127%.0%.0%.1", "localhost")), (path:gsub("{{[^}]*}}", "x"))
end

-- The endpoints for `path`, the most exact first, and whether the project has
-- others that start alike.
local function matching(all, path)
  local found, alike = {}, false
  local first = path:match("^/[^/]+/[^/]+") or path
  for _, endpoint in ipairs(all) do
    local pattern = (endpoint.basePath or "") .. endpoint.path
    if security.covers(pattern, path) then
      local _, open = pattern:gsub("[{*]", "")
      table.insert(found, { endpoint, open })
    end
    alike = alike or pattern:match("^/[^/]+/[^/]+") == first
  end
  table.sort(found, function(a, b)
    return a[2] < b[2]
  end)
  return vim.tbl_map(function(one)
    return one[1]
  end, found), alike
end

local function answers(endpoint, method)
  return #endpoint.methods == 0
    or vim.tbl_contains(endpoint.methods, method)
    or method == "HEAD" and vim.tbl_contains(endpoint.methods, "GET")
end

--- Goes to the method that answers the request at the cursor.
function M.go()
  local buf = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local request = file.request_at(lines, vim.api.nvim_win_get_cursor(0)[1])
  local _, path = nil, nil
  if request and request.url then
    _, path = place(buf, request)
    -- the host does not matter for this
    path = path or request.url:gsub("[?#].*$", ""):gsub("^{{[^}]*}}", ""):gsub("{{[^}]*}}", "x")
  end
  if not path then
    vim.notify("There is no HTTP request here", vim.log.levels.WARN)
    return
  end
  endpoints.all(buf, function(all, root)
    local found = matching(all, path)
    local best = vim.iter(found):find(function(endpoint)
      return answers(endpoint, request.method)
    end) or found[1]
    if best then
      vim.lsp.util.show_document(best.location, lsp.client(root).offset_encoding, { focus = true })
    elseif #all == 0 then
      vim.notify("The endpoints of the project are not known yet: open one of its Java files first", vim.log.levels.WARN)
    else
      vim.notify("No controller method answers " .. path, vim.log.levels.WARN)
    end
  end)
end

--- Marks the requests of `buf` to this application that none of its methods
--- answers. Filters, libraries and files answer some too, so only paths that
--- start like those of a controller count.
function M.check(buf)
  endpoints.all(buf, function(all, root)
    if #all == 0 or not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    address_of(root, all[1].location.uri, function(address)
      if not vim.api.nvim_buf_is_valid(buf) then
        return
      end
      local hints = {}
      for _, request in ipairs(file.requests(vim.api.nvim_buf_get_lines(buf, 0, -1, false))) do
        local host, path
        if request.url and answers({ methods = { "GET", "POST", "PUT", "PATCH", "DELETE" } }, request.method) then
          host, path = place(buf, request)
        end
        if host and host == address:gsub("^%a+://", "") then
          local found, alike = matching(all, path)
          local message
          if #found == 0 and alike then
            message = "No controller method answers " .. path
          elseif #found > 0 and not vim.iter(found):any(function(endpoint)
            return answers(endpoint, request.method)
          end) then
            message = ("%s answers this path, but not %s"):format(found[1].handler, request.method)
          end
          if message then
            table.insert(hints, {
              lnum = request.line - 1,
              col = 0,
              message = message,
              severity = vim.diagnostic.severity.HINT,
              source = "http",
            })
          end
        end
      end
      vim.diagnostic.set(namespace, buf, hints)
    end)
  end)
end

return M
