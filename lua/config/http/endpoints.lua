-- The HTTP endpoints of the project: a list to search, and a ready request
-- for each, written to <root>/http/<Controller>.http.

local lsp = require("config.spring_run.lsp")
local panel = require("config.spring_run.panel")

local M = {}

local function fetch(root, params, callback)
  lsp.request("java-analyzer/springEndpoints", params, function(err, result)
    if not err and result then
      callback(result.endpoints)
    end
  end, root)
end

local function label(endpoint)
  local methods = #endpoint.methods > 0 and table.concat(endpoint.methods, ",") or "ANY"
  return ("%-7s %s%s   %s"):format(methods, endpoint.basePath or "", endpoint.path, endpoint.handler)
end

local function pick(endpoints, prompt, on_choice)
  table.sort(endpoints, function(a, b)
    return a.path == b.path and label(a) < label(b) or a.path < b.path
  end)
  vim.ui.select(endpoints, { prompt = prompt, format_item = label }, function(endpoint)
    if endpoint then
      on_choice(endpoint)
    end
  end)
end

-- -- The text of a request -------------------------------------------------

local function encode(text)
  return (tostring(text):gsub("[^%w%-._~{}]", function(c)
    return ("%%%02X"):format(c:byte())
  end))
end

local function pairs_of(parameters)
  return table.concat(vim.tbl_map(function(parameter)
    return encode(parameter.name) .. "=" .. encode(parameter.example)
  end, parameters), "&")
end

local TYPES = {
  txt = "text/plain", md = "text/markdown", csv = "text/csv", json = "application/json", xml = "application/xml",
  html = "text/html", pdf = "application/pdf", zip = "application/zip", png = "image/png", jpg = "image/jpeg",
  jpeg = "image/jpeg", gif = "image/gif", webp = "image/webp", svg = "image/svg+xml", mp4 = "video/mp4", mp3 = "audio/mpeg",
  docx = "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  xlsx = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
}

-- Asks for the files of an upload; without an answer a placeholder stays.
local function with_files(endpoint, callback)
  local parts = vim.tbl_filter(function(parameter)
    return parameter["in"] == "part"
  end, endpoint.parameters or {})
  local function next_one()
    local parameter = table.remove(parts, 1)
    if not parameter then
      return callback()
    end
    vim.ui.input({ prompt = ("File for %s (empty: later): "):format(parameter.name), completion = "file" }, function(path)
      parameter.file = path and path ~= "" and vim.fs.abspath(vim.fs.normalize(path)) or nil
      next_one()
    end)
  end
  next_one()
end

M.label = label

local cache = {} -- [root] = { at, list }

--- `callback(endpoints, root)` with those of the project of `buf`; none when
--- the language server does not run. Asked for at most every ten seconds.
function M.all(buf, callback)
  local root = lsp.project_root(buf)
  local cached = cache[root]
  if cached and vim.uv.now() - cached.at < 10000 then
    return callback(cached.list, root)
  end
  local client = lsp.client(root)
  if not client then
    return callback({}, root)
  end
  client:request("java-analyzer/springEndpoints", {}, function(err, result)
    local list = not err and result and result.endpoints or {}
    -- none may just mean that the project is still being read
    cache[root] = #list > 0 and { at = vim.uv.now(), list = list } or nil
    callback(list, root)
  end)
end

--- The lines of a request for `endpoint`; `chains` are the security rules.
function M.request(endpoint, chains)
  local by_place = { path = {}, query = {}, optional = {}, header = {}, cookie = {}, form = {}, part = {} }
  for _, parameter in ipairs(endpoint.parameters or {}) do
    local place = parameter["in"]
    if place == "query" and not parameter.required then
      place = "optional"
    end
    table.insert(by_place[place], parameter)
  end
  local path = (endpoint.basePath or "") .. endpoint.path
  for _, parameter in ipairs(by_place.path) do
    path = path:gsub("{%*?" .. vim.pesc(parameter.name) .. "}", (encode(parameter.example):gsub("%%", "%%%%")))
  end
  local lines = { "### " .. endpoint.handler }
  if #by_place.optional > 0 then
    table.insert(lines, "# optional: " .. pairs_of(by_place.optional))
  end
  local query = #by_place.query > 0 and "?" .. pairs_of(by_place.query) or ""
  local method = endpoint.methods[1] or (endpoint.body and "POST" or "GET")
  table.insert(lines, ("%s {{host}}%s%s"):format(method, path, query))
  local annotated = endpoint.secured and endpoint.secured ~= vim.NIL
  table.insert(lines, (require("config.http.security").header(chains or {}, method, endpoint.path, annotated)))
  for _, parameter in ipairs(by_place.header) do
    table.insert(lines, parameter.name .. ": " .. tostring(parameter.example))
  end
  if #by_place.cookie > 0 then
    table.insert(lines, "Cookie: " .. pairs_of(by_place.cookie):gsub("&", "; "))
  end
  if #(endpoint.produces or {}) > 0 then
    table.insert(lines, "Accept: " .. table.concat(endpoint.produces, ", "))
  end
  if #by_place.part > 0 then
    vim.list_extend(lines, { "Content-Type: multipart/form-data; boundary=boundary", "" })
    for _, parameter in ipairs(vim.list_extend(by_place.part, by_place.form)) do
      table.insert(lines, "--boundary")
      if parameter["in"] == "part" then
        local path = parameter.file or "./file.txt"
        local kind = path:match("%.(%w+)$")
        table.insert(lines, ('Content-Disposition: form-data; name="%s"; filename="%s"'):format(parameter.name, (vim.fs.basename(path):gsub('"', "%%22"))))
        table.insert(lines, "Content-Type: " .. (TYPES[(kind or ""):lower()] or "application/octet-stream"))
        vim.list_extend(lines, { "", "< " .. path })
      else
        table.insert(lines, ('Content-Disposition: form-data; name="%s"'):format(parameter.name))
        vim.list_extend(lines, { "", tostring(parameter.example) })
      end
    end
    table.insert(lines, "--boundary--")
  elseif #by_place.form > 0 then
    vim.list_extend(lines, { "Content-Type: application/x-www-form-urlencoded", "", pairs_of(by_place.form) })
  elseif endpoint.body then
    vim.list_extend(lines, { "Content-Type: " .. (endpoint.body.contentType or "application/json"), "" })
    local text = endpoint.body.exampleText or vim.json.encode(endpoint.body.example)
    vim.list_extend(lines, vim.split(text, "\n"))
  end
  return lines
end

-- "http://localhost:8080", of the running application or as configured.
function M.host(root, uri, callback)
  for _, entry in ipairs(panel.running()) do
    if entry.root == root and entry.url then
      return callback((entry.url:match("^%a+://[^/]+")))
    end
  end
  local client = lsp.client(root)
  client:request("java-analyzer/springEnvironment", { uri = uri, prefix = "server" }, function(_, result)
    local port, ssl = "8080", false
    for _, property in ipairs(result and result.properties or {}) do
      if property.key == "server.port" and tostring(property.value):find("^%d+$") and property.value ~= "0" then
        port = property.value
      elseif property.key == "server.ssl.enabled" or property.key == "server.ssl.key-store" then
        ssl = property.value ~= vim.NIL and property.value ~= "false"
      end
    end
    callback((ssl and "https" or "http") .. "://localhost:" .. port)
  end)
end

--- Shows the request with the title `title` in <root>/http/<stem>.http, added
--- by `make(done)` unless it is there; `address` is the @host of a new file.
function M.add(root, stem, title, method, address, make)
  vim.cmd("edit " .. vim.fn.fnameescape(root .. "/http/" .. stem .. ".http"))
  local buf = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local at
  title = "### " .. title
  for i, line in ipairs(lines) do
    -- the same method may be mapped to several paths
    if line == title and (lines[i + 1] or ""):find(method, 1, true) then
      at = i
    end
  end
  local function show()
    vim.api.nvim_win_set_cursor(0, { at + 1, 0 })
    vim.notify("<CR> sends this request")
  end
  if at then
    return show()
  end
  make(function(new)
    if #lines == 1 and lines[1] == "" then
      lines = address and { "@host = " .. address } or {}
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    end
    while #lines > 0 and lines[#lines]:find("^%s*$") do
      table.remove(lines)
    end
    at = #lines + (#lines > 0 and 2 or 1)
    vim.api.nvim_buf_set_lines(buf, #lines, -1, false, vim.list_extend(#lines > 0 and { "" } or {}, new))
    show()
  end)
end

local function open_request(root, endpoint)
  require("config.http.security").read(root, function(chains)
    M.host(root, endpoint.location.uri, function(address)
      M.add(root, endpoint.handler:match("^[^.]+"), endpoint.handler, endpoint.methods[1] or "", address, function(done)
        with_files(endpoint, function()
          done(M.request(endpoint, chains))
        end)
      end)
    end)
  end)
end

--- Search all endpoints; the chosen one is shown.
function M.list()
  local root = lsp.project_root()
  fetch(root, {}, function(endpoints)
    if #endpoints == 0 then
      vim.notify("No endpoints found in this project", vim.log.levels.INFO)
      return
    end
    pick(endpoints, "Endpoints", function(endpoint)
      vim.lsp.util.show_document(endpoint.location, lsp.client(root).offset_encoding, { focus = true })
    end)
  end)
end

local function has_mappings(buf)
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  return vim.iter({ "Request", "Get", "Post", "Put", "Patch", "Delete" }):any(function(kind)
    return text:find("@" .. kind .. "Mapping", 1, true) ~= nil
  end)
end

--- Opens the request of the handler method at the cursor, or of one picked
--- from this file or, outside of a controller, from the project.
function M.open_request()
  local root, buf = lsp.project_root(), vim.api.nvim_get_current_buf()
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local java = vim.bo[buf].filetype == "java"
  local handlers = require("config.http.handlers")
  local others = handlers.entries(root, buf)
  local near = handlers.here(others)
  if #near == 1 then
    return handlers.open(root, near[1])
  elseif #near > 1 or #others > 0 and not (java and has_mappings(buf)) then
    return vim.ui.select(#near > 0 and near or others, {
      prompt = "Request for",
      format_item = function(entry)
        return entry.label
      end,
    }, function(entry)
      if entry then
        handlers.open(root, entry)
      end
    end)
  elseif not java then
    vim.notify("Nothing to send a request to in this file", vim.log.levels.INFO)
    return
  end
  local params = java and { textDocument = vim.lsp.util.make_text_document_params(buf) } or {}
  fetch(root, params, function(endpoints)
    if #endpoints == 0 and java then
      return fetch(root, {}, function(all)
        if #all == 0 then
          vim.notify("No endpoints found in this project", vim.log.levels.INFO)
        else
          pick(all, "Request for", function(endpoint)
            open_request(root, endpoint)
          end)
        end
      end)
    end
    local here = vim.tbl_filter(function(endpoint)
      return java and endpoint.range.start.line <= row and row <= endpoint.range["end"].line
    end, endpoints)
    if #here == 1 then
      return open_request(root, here[1])
    end
    pick(#here > 0 and here or endpoints, "Request for", function(endpoint)
      open_request(root, endpoint)
    end)
  end)
end

return M
