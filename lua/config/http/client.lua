-- Sends the request at the cursor of a .http file with curl and shows the
-- response next to it.

local file = require("config.http.file")
local prompts = require("config.spring_run.prompts")

local M = {}

local asked = {} -- [name] = value the user typed; only kept until Neovim ends
local cookies -- the file curl keeps them in; Neovim deletes it when it ends
local envs = {} -- [directory] = environment picked there
local running -- the curl process
local response = { headers = {} } -- the last response, for the window

local SAFE = { GET = true, HEAD = true, OPTIONS = true }
local SECRET = { "token", "password", "secret", "key", "credential" }

local function is_secret(name)
  return vim.iter(SECRET):any(function(word)
    return name:lower():find(word, 1, true) ~= nil
  end)
end

local function is_local(url)
  local authority = url:match("^%a[%w+.-]*://([^/?#]*)") or url:match("^([^/?#]*)")
  local host = authority:gsub("^.*@", ""):gsub(":%d+$", ""):lower()
  return host == "localhost" or host:find("%.localhost$") ~= nil or host:find("^127%.%d+%.%d+%.%d+$") ~= nil or host == "[::1]"
end

-- One option of a curl config file.
local function option(name, value)
  value = value:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t")
  return ('%s = "%s"'):format(name, value)
end

-- The body as bytes. Lines `< path` stand for the content of that file.
local function body_of(request, dir, get, missing)
  local parts = {}
  for _, line in ipairs(request.body) do
    local path = line:match("^<%s+(%S.*)$")
    if path then
      path = vim.trim(file.expand(path, get, missing))
      path = vim.startswith(path, "/") and path or vim.fs.joinpath(dir, path)
      local input = io.open(path, "rb")
      if not input then
        return nil, "Cannot read " .. path
      end
      table.insert(parts, input:read("*a"))
      input:close()
    else
      table.insert(parts, (file.expand(line, get, missing)))
    end
  end
  return table.concat(parts, request.multipart and "\r\n" or "\n") .. (request.multipart and "\r\n" or "")
end

--- Splits what curl printed: { status, reason, headers, body }.
function M.parse(output)
  local result = { headers = {} }
  -- "100 Continue" and proxies send a header block of their own
  while output:find("^HTTP/") do
    local head, rest = output:match("^(.-)\r?\n\r?\n(.*)$")
    if not head then
      break
    end
    local lines = vim.split(head, "\r?\n")
    result.status, result.reason = lines[1]:match("^%S+%s+(%d+)%s*(.*)$")
    result.headers = vim.list_slice(lines, 2)
    output = rest
  end
  result.body = output
  return result
end

local function header(headers, wanted)
  for _, line in ipairs(headers) do
    local name, value = line:match("^([^:]+):%s*(.-)%s*$")
    if name and name:lower() == wanted then
      return value
    end
  end
end

-- -- The response window ---------------------------------------------------

local function size(bytes)
  return bytes < 1024 and bytes .. " B" or ("%.1f KB"):format(bytes / 1024)
end

local function render()
  local buf = response.buf
  local lines, filetype = {}, "text"
  if response.show_headers then
    lines = vim.list_extend({ ("%s %s"):format(response.status or "", response.reason or "") }, response.headers)
  else
    local content = header(response.headers, "content-type") or ""
    local body = response.body or ""
    if body:find("%z") then
      lines = { ("Binary content (%s, %s); s saves it"):format(content, size(#body)) }
    else
      local json = #body < 2000000 and require("config.http.json").format(body)
      lines = json or vim.split((body:gsub("\r\n", "\n"):gsub("\n$", "")), "\n")
      filetype = json and "json" or content:find("html") and "html" or content:find("xml") and "xml" or "text"
    end
  end
  if response.notes and not response.show_headers then
    lines = vim.list_extend(vim.deepcopy(response.notes), lines)
    filetype = "text"
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  -- not `filetype`: language servers and linters have no business here
  vim.bo[buf].syntax = filetype
  local win = vim.fn.bufwinid(buf)
  if win ~= -1 then
    local code = tonumber(response.status) or 0
    local group = code >= 400 and "DiagnosticError" or code >= 300 and "DiagnosticWarn" or code == 0 and "Comment" or "DiagnosticOk"
    vim.wo[win].winbar = ("%%#%s# %s %%* %s  %%=%%#Comment#H %s  s save  r again  q close "):format(
      group,
      (response.title or ""):gsub("%%", "%%%%"),
      (response.info or ""):gsub("%%", "%%%%"),
      response.show_headers and "body" or "headers"
    )
  end
end

local function open_window()
  if not (response.buf and vim.api.nvim_buf_is_valid(response.buf)) then
    local buf = vim.api.nvim_create_buf(false, true)
    response.buf = buf
    vim.api.nvim_buf_set_name(buf, "http://response")
    vim.bo[buf].bufhidden = "hide"
    local maps = {
      q = function()
        vim.api.nvim_win_close(0, true)
      end,
      H = function()
        response.show_headers = not response.show_headers
        render()
      end,
      r = function()
        if response.again then
          response.again()
        end
      end,
      s = function()
        vim.ui.input({ prompt = "Save the body to: ", completion = "file" }, function(path)
          local out = path and path ~= "" and io.open(vim.fs.normalize(path), "wb")
          if out then
            out:write(response.body or "")
            out:close()
            vim.notify("Saved " .. path)
          elseif path and path ~= "" then
            vim.notify("Cannot write " .. path, vim.log.levels.ERROR)
          end
        end)
      end,
    }
    for key, action in pairs(maps) do
      vim.keymap.set("n", key, action, { buffer = buf, nowait = true, silent = true })
    end
  end
  if vim.fn.bufwinid(response.buf) == -1 then
    vim.api.nvim_open_win(response.buf, false, { split = "right", win = 0 })
  end
  local win = vim.fn.bufwinid(response.buf)
  vim.wo[win].number, vim.wo[win].relativenumber, vim.wo[win].signcolumn = false, false, "no"
end

-- Keeps what later requests need: what the handler of the request sets, or
-- else the token of a login.
local function keep(request, answer)
  local ok, body = pcall(vim.json.decode, answer.body or "", { luanil = { object = true, array = true } })
  if not ok or tonumber(answer.status) >= 300 then
    return
  end
  local found = request.handler and file.captures(request.handler, body) or {}
  if not next(found) then
    found = { token = file.login_token(request, body) }
  end
  for name, value in pairs(found) do
    asked[name] = value
    vim.notify(("{{%s}} is now the value from this response, until Neovim ends"):format(name))
  end
end

-- -- Sending ---------------------------------------------------------------

local function send(request, body, again)
  local config = { option("url", (request.url:gsub(" ", "%%20"))), option("request", request.method) }
  local has_type = false
  for _, pair in ipairs(request.headers) do
    has_type = has_type or pair[1]:lower() == "content-type"
    -- "Name;" is how curl sends a header without a value
    table.insert(config, option("header", pair[2] == "" and pair[1] .. ";" or pair[1] .. ": " .. pair[2]))
  end
  -- a login may answer with a session cookie
  cookies = cookies or vim.fn.tempname()
  vim.list_extend(config, { option("cookie", cookies), option("cookie-jar", cookies) })
  if not vim.uv.fs_stat(cookies) then
    vim.uv.fs_close(assert(vim.uv.fs_open(cookies, "w", 384)))
  end
  local temporary
  if #request.body > 0 then
    if not has_type then
      table.insert(config, option("header", "Content-Type: " .. (body:find("^%s*[%[{]") and "application/json" or "text/plain")))
    end
    temporary = vim.fn.tempname()
    local fd = assert(vim.uv.fs_open(temporary, "w", 384)) -- only readable by the user
    vim.uv.fs_write(fd, body)
    vim.uv.fs_close(fd)
    table.insert(config, option("data-binary", "@" .. temporary))
  end
  if request.method == "HEAD" then
    table.insert(config, "head")
  end
  if running then
    running:kill("sigterm")
  end
  open_window()
  response.title, response.info, response.status = request.method .. " " .. request.url, "sending…", nil
  response.headers, response.body, response.notes = {}, "", nil
  response.show_headers, response.again = false, again
  render()
  local watch = require("config.http.sql").watch(request.url)
  local cmd = { "curl", "--disable", "-sS", "-i", "-g", "--max-time", "120" }
  if is_local(request.url) then
    -- development certificates are self-signed, and proxies do not know us
    vim.list_extend(cmd, { "-k", "--noproxy", "*" })
  end
  vim.list_extend(cmd, { "-w", "%{stderr}\n%{time_total}", "-K", "-" })
  local mine
  mine = vim.system(cmd, { stdin = table.concat(config, "\n") }, vim.schedule_wrap(function(result)
    if temporary then
      os.remove(temporary)
    end
    if running ~= mine then
      return -- another request took its place
    end
    running = nil
    local problem, seconds = (result.stderr or ""):match("^(.-)\n?([%d.]+)%s*$")
    if result.code ~= 0 then
      response.info = "failed"
      response.body = vim.trim(problem or result.stderr or "curl failed")
      if result.code == 7 then
        response.body = response.body .. "\n\nNothing answers there. Is the application running (:SpringBootRun)?"
      end
      response.headers = {}
    else
      for key, value in pairs(M.parse(result.stdout or "")) do
        response[key] = value
      end
      response.title = response.status .. " " .. (response.reason ~= "" and response.reason or M.reason(response.status))
      keep(request, response)
      if response.status == "401" then
        response.notes = {
          next(asked) and "Not logged in. Wrong or expired? <leader>jF in the request forgets the token or password."
            or "Not logged in. Add a header: Authorization: Bearer {{token}} or Basic {{username}} {{password}}",
          "",
        }
      end
      response.info = ("%d ms, %s"):format((tonumber(seconds) or 0) * 1000, size(#response.body))
    end
    render()
    -- the log lines of the request may come after its response
    vim.defer_fn(function()
      local notes, summary = watch()
      if summary and response.again == again then
        response.info = response.info .. ", " .. summary
        response.notes = vim.list_extend(response.notes or {}, notes)
        render()
      end
    end, 250)
  end))
  running = mine
end

local REASONS = {
  ["200"] = "OK", ["201"] = "Created", ["202"] = "Accepted", ["204"] = "No Content", ["301"] = "Moved Permanently",
  ["302"] = "Found", ["304"] = "Not Modified", ["400"] = "Bad Request", ["401"] = "Unauthorized", ["403"] = "Forbidden",
  ["404"] = "Not Found", ["405"] = "Method Not Allowed", ["406"] = "Not Acceptable", ["409"] = "Conflict",
  ["415"] = "Unsupported Media Type", ["422"] = "Unprocessable Content", ["429"] = "Too Many Requests",
  ["500"] = "Internal Server Error", ["502"] = "Bad Gateway", ["503"] = "Service Unavailable",
}

--- Tomcat sends no reason.
function M.reason(status)
  return REASONS[status] or ""
end

--- Sends the request at the cursor.
function M.send()
  local buf, at = vim.api.nvim_get_current_buf(), vim.api.nvim_win_get_cursor(0)[1]
  local origin = vim.api.nvim_get_current_win()
  coroutine.wrap(function()
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local request, problem = file.request_at(lines, at)
    if not request then
      vim.notify(problem, vim.log.levels.WARN)
      return
    end
    local name = vim.api.nvim_buf_get_name(buf)
    local dir = name ~= "" and vim.fs.dirname(name) or vim.uv.cwd()
    local body
    while true do
      local missing = {}
      local get = file.variables(lines, dir, envs[dir], asked)
      local expanded = vim.deepcopy(request)
      expanded.url = file.expand(request.url, get, missing)
      for _, pair in ipairs(expanded.headers) do
        pair[2] = file.expand(pair[2], get, missing)
        -- as in IntelliJ: "Basic user password" is encoded here
        local user, password = pair[2]:match("^[Bb]asic%s+(%S+)%s+(.+)$")
        if pair[1]:lower() == "authorization" and user and #missing == 0 then
          pair[2] = "Basic " .. vim.base64.encode(user .. ":" .. password)
        end
        if pair[1]:lower() == "content-type" and pair[2]:lower():find("^multipart/") then
          expanded.multipart = true
        end
      end
      body, problem = body_of(expanded, dir, get, missing)
      if not body then
        vim.notify(problem, vim.log.levels.WARN)
        return
      elseif #missing == 0 then
        request = expanded
        break
      end
      for _, variable in ipairs(missing) do
        local value
        if is_secret(variable) then
          value = vim.fn.inputsecret(variable .. ": ")
          value = value ~= "" and value or nil
        else
          value = prompts.input({ prompt = variable .. ": " })
        end
        if not value then
          return
        end
        asked[variable] = value
      end
    end
    if not request.url:find("^https?://") then
      if request.url:find("^%a[%w+.-]*://") then
        vim.notify("Only http and https are supported: " .. request.url, vim.log.levels.WARN)
        return
      end
      request.url = "http://" .. request.url
    end
    if not SAFE[request.method] and not is_local(request.url) then
      local question = ("Send %s to %s?"):format(request.method, request.url)
      if vim.fn.confirm(question, "&Send\n&Cancel", 2) ~= 1 then
        return
      end
    end
    if vim.api.nvim_win_is_valid(origin) then
      vim.api.nvim_set_current_win(origin)
    end
    send(request, body, function()
      local win = vim.fn.bufwinid(buf)
      if win ~= -1 then
        vim.api.nvim_win_call(win, function()
          vim.api.nvim_win_set_cursor(win, { math.min(at, vim.api.nvim_buf_line_count(buf)), 0 })
          M.send()
        end)
      end
    end)
  end)()
end

--- Lets the user pick the environment of http-client.env.json.
function M.pick_environment()
  local dir = vim.fs.dirname(vim.api.nvim_buf_get_name(0))
  local names = file.environments(dir)
  if #names == 0 then
    vim.notify('No http-client.env.json here. It looks like { "dev": { "host": "http://localhost:8080" } }', vim.log.levels.INFO)
    return
  end
  vim.ui.select(names, { prompt = "Environment" }, function(name)
    if name then
      envs[dir] = name
      vim.notify("Requests of this directory use " .. name)
    end
  end)
end

--- Forgets the values typed for variables, such as an expired token.
function M.forget()
  asked = {}
  if cookies then
    os.remove(cookies)
  end
  vim.notify("Tokens, passwords, cookies and other typed values are forgotten")
end

--- Keys of a .http buffer.
function M.attach(buf)
  vim.bo[buf].commentstring = "# %s"
  local function map(key, action, desc)
    vim.keymap.set("n", key, action, { buffer = buf, desc = desc })
  end
  map("<CR>", M.send, "Send this request")
  map("<leader>jh", M.send, "Send this request")
  map("<leader>jv", M.pick_environment, "Environment of the requests")
  map("<leader>jF", M.forget, "Forget typed values (tokens)")
  map("]]", function()
    vim.fn.search("^###", "W")
  end, "Next request")
  map("[[", function()
    vim.fn.search("^###", "bW")
  end, "Previous request")
end

return M
