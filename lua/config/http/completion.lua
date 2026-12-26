-- Completion in .http files (a source of blink.cmp): methods, the project's
-- endpoints, headers and their values, variables.

local M = {}

local METHODS = { "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "GRAPHQL", "WEBSOCKET", "GRPC" }
local TYPES = { "application/json", "application/x-www-form-urlencoded", "multipart/form-data; boundary=boundary", "text/plain", "application/xml", "text/event-stream" }
local HEADERS = {
  ["Accept"] = TYPES,
  ["Accept-Language"] = { "en", "de" },
  ["Authorization"] = { "Bearer {{token}}", "Basic {{username}} {{password}}" },
  ["Cache-Control"] = { "no-cache", "no-store" },
  ["Content-Type"] = TYPES,
  ["Cookie"] = {},
  ["If-Match"] = {},
  ["If-None-Match"] = {},
  ["Origin"] = {},
  ["Referer"] = {},
  ["User-Agent"] = {},
  ["X-Forwarded-For"] = {},
  ["X-Requested-With"] = { "XMLHttpRequest" },
}
local DYNAMIC = { "$uuid", "$timestamp", "$isoTimestamp", "$randomInt", "$random.integer(1, 100)", "$random.float(0, 1)", "$random.alphabetic(10)", "$random.alphanumeric(10)", "$random.hexadecimal(16)", "$random.email" }
local OPTIONS = { "name ", "no-redirect", "no-log", "no-cookie-jar", "timeout 30", "connection-timeout 5" }
local KIND = vim.lsp.protocol.CompletionItemKind

local endpoints = {} -- [root] = { at, list }

local function with_endpoints(buf, callback)
  local lsp = require("config.spring_run.lsp")
  local root = lsp.project_root(buf)
  local cached = endpoints[root]
  if cached and vim.uv.now() - cached.at < 10000 then
    return callback(cached.list)
  end
  local client = lsp.client(root)
  if not client then
    return callback({})
  end
  client:request("java-analyzer/springEndpoints", {}, function(err, result)
    endpoints[root] = { at = vim.uv.now(), list = not err and result and result.endpoints or {} }
    callback(endpoints[root].list)
  end)
end

--- What fits at the end of `before`, the text left of the cursor, on line
--- `row` of `lines`: { from = column, kind, values } or { from, path = true }.
function M.at(lines, row, before)
  local open = before:match(".*{{()[^}]*$")
  if open then
    return { from = open - 1, kind = "variable" }
  end
  local option = before:match("^[#/]+%s*@()[%w-]*$")
  if option then
    return { from = option - 1, kind = "option", values = OPTIONS }
  end
  -- how far the request has come decides what the line is
  local seen_request, in_body = false, false
  for i = row - 1, 1, -1 do
    local line = lines[i]
    if line:find("^###") then
      break
    elseif line:find("^%s*$") then
      in_body = in_body or false
      -- a blank line after the request line starts the body
      for j = i - 1, 1, -1 do
        if lines[j]:find("^###") then
          break
        elseif lines[j]:find("^%u+%s+%S") then
          in_body = true
          break
        end
      end
      if in_body then
        return nil
      end
    elseif line:find("^%u+%s+%S") then
      seen_request = true
    end
  end
  if not seen_request then
    if before:find("^%u*$") then
      return { from = 0, kind = "method", values = METHODS }
    end
    local path = before:match("^%u+%s+{{[^}]*}}()%S*$") or before:match("^%u+%s+https?://[^/%s]+()/%S*$")
    if path then
      return { from = path - 1, kind = "path", method = before:match("^%u+") }
    end
    return nil
  end
  local name, value = before:match("^([%w-]+):%s*()")
  if name then
    for known, values in pairs(HEADERS) do
      if known:lower() == name:lower() then
        return { from = value - 1, kind = "value", values = values }
      end
    end
    return nil
  elseif before:find("^[%w-]*$") then
    return { from = 0, kind = "header", values = vim.tbl_keys(HEADERS) }
  end
end

function M.new()
  return setmetatable({}, { __index = M })
end

function M:get_trigger_characters()
  return { "{", "/", "@", ":", " ", "$" }
end

function M:get_completions(ctx, callback)
  local buf, row, column = ctx.bufnr, ctx.cursor[1], ctx.cursor[2]
  local place = M.at(vim.api.nvim_buf_get_lines(buf, 0, -1, false), row, ctx.line:sub(1, column))
  local function answer(entries)
    local items = {}
    for i, entry in ipairs(entries) do
      table.insert(items, {
        label = entry.label,
        kind = entry.kind,
        detail = entry.detail,
        sortText = ("%04d"):format(i),
        filterText = entry.label,
        textEdit = {
          newText = entry.text or entry.label,
          range = { start = { line = row - 1, character = place.from }, ["end"] = { line = row - 1, character = entry.to or column } },
        },
      })
    end
    callback({ items = items, is_incomplete_forward = false, is_incomplete_backward = false })
  end
  if not place then
    return answer({})
  end
  local entries = {}
  if place.kind == "variable" then
    local closed = ctx.line:sub(column + 1):find("^%s*}}") and "" or "}}"
    local names = require("config.http.client").variable_names(buf)
    table.sort(names)
    for _, name in ipairs(vim.list_extend(names, DYNAMIC)) do
      table.insert(entries, { label = name, text = name .. closed, kind = KIND.Variable })
    end
  elseif place.kind == "path" then
    return with_endpoints(buf, function(list)
      for _, endpoint in ipairs(list) do
        if #endpoint.methods == 0 or vim.tbl_contains(endpoint.methods, place.method) then
          table.insert(entries, { label = (endpoint.basePath or "") .. endpoint.path, detail = endpoint.handler, kind = KIND.Function })
        end
      end
      answer(entries)
    end)
  else
    local values = vim.deepcopy(place.values)
    if place.kind == "header" then
      table.sort(values)
    end
    for _, value in ipairs(values) do
      local suffix = place.kind == "header" and ": " or place.kind == "method" and " " or ""
      table.insert(entries, { label = value, text = value .. suffix, kind = KIND.Keyword })
    end
  end
  answer(entries)
end

return M
