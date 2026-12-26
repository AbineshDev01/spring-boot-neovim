-- Sends the requests of .http files: one, or all of a file. The parts:
-- file.lua reads them, exec.lua sends, script.lua runs scripts, response.lua
-- shows the answer.

local exec = require("config.http.exec")
local file = require("config.http.file")
local marks = require("config.http.marks")
local prompts = require("config.spring_run.prompts")
local script = require("config.http.script")
local window = require("config.http.response")

local M = {}

-- All of this is only kept until Neovim ends.
local asked = {} -- [name] = value the user typed
local globals = {} -- [name] = value a script or a login set
local envs = {} -- [directory] = environment picked there
local history = {} -- the newest first: { title, at, response }
local cancel_current

local HISTORY = 50
local SAFE = { GET = true, HEAD = true, OPTIONS = true }
local SECRET = { "token", "password", "secret", "key", "credential" }

local function is_secret(name)
  return vim.iter(SECRET):any(function(word)
    return name:lower():find(word, 1, true) ~= nil
  end)
end

-- Waits in a coroutine for what `start(callback)` calls back with.
local function await(start)
  local co, early = coroutine.running(), nil
  start(function(...)
    if coroutine.status(co) == "running" then
      early = { ... }
    else
      local ok, problem = coroutine.resume(co, ...)
      if not ok then
        error(debug.traceback(co, problem), 0) -- it would be lost otherwise
      end
    end
  end)
  if early then
    return unpack(early)
  end
  return coroutine.yield()
end

local function context(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return {
    buf = buf,
    lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false),
    dir = name ~= "" and vim.fs.dirname(name) or vim.uv.cwd(),
    confirmed = {},
  }
end

-- -- Preparing -------------------------------------------------------------

-- The body as bytes. Lines `< path` stand for the content of that file.
local function body_of(request, dir, get, missing)
  local parts = {}
  for _, line in ipairs(request.body) do
    local path = line:match("^<@?%s+(%S.*)$")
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
  if #parts == 0 then
    return ""
  end
  return table.concat(parts, request.multipart and "\r\n" or "\n") .. (request.multipart and "\r\n" or "")
end

-- The request with all variables filled in, and its body; asks for unknown
-- ones. nil when cancelled, plus a message when something is wrong.
local function expand(ctx, request, variables)
  while true do
    local missing = {}
    local known = vim.tbl_extend("force", asked, globals, variables or {})
    local get = file.variables(ctx.lines, ctx.dir, envs[ctx.dir], known)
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
    local body, problem = body_of(expanded, ctx.dir, get, missing)
    if not body then
      return nil, problem
    elseif #missing == 0 then
      if not expanded.url:find("^https?://") then
        if expanded.url:find("^%a[%w+.-]*://") then
          return nil, "Only http and https are supported: " .. expanded.url
        end
        expanded.url = "http://" .. expanded.url
      end
      return expanded, body
    end
    for _, name in ipairs(missing) do
      local value
      if is_secret(name) then
        value = vim.fn.inputsecret(name .. ": ")
        value = value ~= "" and value or nil
      else
        value = prompts.input({ prompt = name .. ": " })
      end
      if not value then
        return nil
      end
      asked[name] = value
    end
  end
end

-- Runs scripts and keeps what they set; nil and a message when one is missing.
local function run_scripts(ctx, scripts, request, body, response, variables)
  local sources = {}
  for _, one in ipairs(scripts) do
    local source, problem = script.source(one, ctx.dir)
    if not source then
      return nil, problem
    end
    table.insert(sources, source)
  end
  local result = await(function(callback)
    script.run(sources, {
      globals = globals,
      variables = variables,
      environment = file.defined({}, ctx.dir, envs[ctx.dir]),
      request = { method = request.method, url = request.url, headers = request.headers, body = body },
      response = response,
    }, callback)
  end)
  for _, name in ipairs(result.cleared) do
    globals[name] = nil
  end
  globals = vim.tbl_extend("force", globals, result.globals)
  return result
end

-- -- After the response ----------------------------------------------------

local function script_response(response)
  local headers = {}
  for _, line in ipairs(response.headers) do
    local name, value = line:match("^([^:]+):%s*(.-)%s*$")
    if name then
      table.insert(headers, { name, value })
    end
  end
  return { status = tonumber(response.status), headers = headers, body = response.body }
end

local function login_token(request, response)
  local ok, body = pcall(vim.json.decode, response.body, { luanil = { object = true, array = true } })
  local token = ok and tonumber(response.status) < 300 and file.login_token(request, body)
  if token then
    globals.token = token
    return "{{token}} is now the token of this response, until Neovim ends"
  end
end

-- Tests, logs and hints for the top of the window. Returns whether all is well.
local function finish(ctx, request, body, response, variables)
  local notes, passed, failed = {}, 0, 0
  if response.error then
    if response.code == 7 then
      vim.list_extend(notes, { "Nothing answers there. Is the application running (:SpringBootRun)?" })
    end
  else
    if #request.after > 0 then
      local result, problem = run_scripts(ctx, request.after, request, body, script_response(response), variables)
      for _, test in ipairs(result and result.tests or {}) do
        passed, failed = passed + (test.ok and 1 or 0), failed + (test.ok and 0 or 1)
        table.insert(notes, test.ok and "✔ " .. test.name or ("✘ %s: %s"):format(test.name, test.message))
      end
      for _, line in ipairs(result and result.logs or {}) do
        vim.list_extend(notes, vim.split(line, "\n"))
      end
      problem = problem or result.error
      if problem then
        failed = failed + 1
        table.insert(notes, "✘ " .. problem)
      end
    end
    if #request.after == 0 or not globals.token then
      notes[#notes + 1] = login_token(request, response)
    end
    if request.save then
      table.insert(notes, window.save_to(ctx.dir, request.save, response.body))
    end
    if response.status == "401" then
      table.insert(
        notes,
        (next(asked) or next(globals)) and "Not logged in. Wrong or expired? <leader>jF in the request forgets the token or password."
          or "Not logged in. Add a header: Authorization: Bearer {{token}} or Basic {{username}} {{password}}"
      )
    end
  end
  response.notes = notes
  if passed + failed > 0 then
    response.summary = ("%d of %d tests passed"):format(passed, passed + failed)
  end
  -- tests decide if there are any: one may well expect a 404
  if passed + failed > 0 then
    return failed == 0 and not response.error
  end
  return not response.error and tonumber(response.status) < 400
end

-- -- Sending ---------------------------------------------------------------

-- Sends one request, in a coroutine. Returns "ok", "failed" or "cancelled".
local function send(ctx, request, again)
  local variables = {}
  if #request.before > 0 then
    local result, problem = run_scripts(ctx, request.before, request, table.concat(request.body, "\n"), nil, variables)
    problem = problem or result.error
    if problem then
      vim.notify(problem, vim.log.levels.ERROR)
      return "cancelled"
    end
    variables = result.variables
  end
  local expanded, body = expand(ctx, request, variables)
  if not expanded then
    if body then
      vim.notify(body, vim.log.levels.WARN)
    end
    return "cancelled"
  end
  local host = expanded.url:match("^%a+://([^/?#]*)")
  if not SAFE[expanded.method] and not exec.is_local(expanded.url) and not ctx.confirmed[host] then
    if vim.fn.confirm(("Send %s to %s?"):format(expanded.method, expanded.url), "&Send\n&Cancel", 2) ~= 1 then
      return "cancelled"
    end
    ctx.confirmed[host] = true
  end
  if cancel_current then
    cancel_current()
  end
  local mark = marks.result(ctx.buf, request.line)
  mark("…", "Comment")
  local around = { title = expanded.method .. " " .. expanded.url, again = again }
  local cancel
  local function show(response, arriving)
    response.arriving = arriving
    response.title, response.again, response.cancel = around.title, around.again, cancel
    window.show(response)
  end
  local watch = require("config.http.sql").watch(expanded.url)
  local answer = await(function(callback)
    cancel = exec.run(expanded, body, function(partial)
      if cancel_current == cancel then
        show(partial, true)
      end
    end, function(response)
      callback(response)
    end)
    cancel_current = cancel
    show({ headers = {}, body = "" }, true)
  end)
  if cancel_current == cancel then
    cancel_current = nil
  elseif answer.cancelled then
    mark("cancelled", "Comment")
    return "cancelled" -- another request took its place
  end
  if answer.cancelled then
    mark("cancelled", "Comment")
    show(answer, false)
    return "cancelled"
  end
  local fine = finish(ctx, expanded, body, answer, variables)
  local status = answer.error and "failed" or window.status_text(answer)
  mark(("%s %s  %d ms%s"):format(fine and "✔" or "✘", status, answer.ms or 0, answer.summary and "  " .. answer.summary or ""), fine and "DiagnosticOk" or "DiagnosticError")
  show(answer, false)
  table.insert(history, 1, { title = around.title, at = os.date("%H:%M:%S"), response = answer })
  history[HISTORY + 1] = nil
  -- the log lines of the request may come after its response
  vim.defer_fn(function()
    local notes, summary = watch()
    if summary then
      answer.summary = answer.summary and answer.summary .. ", " .. summary or summary
      vim.list_extend(answer.notes, notes)
      if window.is_shown(answer) then
        window.show(answer)
      end
    end
  end, 250)
  return fine and "ok" or "failed"
end

--- Sends the request at the cursor.
function M.send()
  local buf, at = vim.api.nvim_get_current_buf(), vim.api.nvim_win_get_cursor(0)[1]
  coroutine.wrap(function()
    local ctx = context(buf)
    local request, problem = file.request_at(ctx.lines, at)
    if not request then
      vim.notify(problem, vim.log.levels.WARN)
      return
    end
    send(ctx, request, function()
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

--- Sends all requests of the buffer, one after the other.
function M.send_all()
  local buf = vim.api.nvim_get_current_buf()
  coroutine.wrap(function()
    local ctx = context(buf)
    local all = file.requests(ctx.lines)
    local failed = {}
    for i, request in ipairs(all) do
      local outcome = send(ctx, request)
      if outcome == "cancelled" then
        vim.notify(("Stopped at request %d of %d"):format(i, #all), vim.log.levels.WARN)
        return
      elseif outcome == "failed" then
        table.insert(failed, request.name ~= "" and request.name or request.method .. " " .. request.url)
      end
    end
    if #failed > 0 then
      vim.notify(("%d of %d requests failed: %s"):format(#failed, #all, table.concat(failed, ", ")), vim.log.levels.WARN)
    else
      vim.notify(("All %d requests succeeded"):format(#all))
    end
  end)()
end

-- -- Around it -------------------------------------------------------------

--- Lets the user look at an earlier response.
function M.history()
  if #history == 0 then
    vim.notify("Nothing was sent yet", vim.log.levels.INFO)
    return
  end
  vim.ui.select(history, {
    prompt = "Sent requests",
    format_item = function(entry)
      return ("%s  %-26s %s"):format(entry.at, entry.response.error and "failed" or window.status_text(entry.response), entry.title)
    end,
  }, function(entry)
    if entry then
      window.show(entry.response)
    end
  end)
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

--- The names of the variables known in `buf`, for completion.
function M.variable_names(buf)
  local ctx = context(buf)
  local names = {}
  for _, values in ipairs({ file.defined(ctx.lines, ctx.dir, envs[ctx.dir]), asked, globals }) do
    for name in pairs(values) do
      names[name] = true
    end
  end
  return vim.tbl_keys(names)
end

--- Forgets tokens, passwords, cookies and earlier responses.
function M.forget()
  asked, globals, history = {}, {}, {}
  exec.forget_cookies()
  vim.notify("Tokens, passwords, cookies and earlier responses are forgotten")
end

--- Copies the request at the cursor as a curl command, variables filled in.
function M.copy_curl()
  local buf, at = vim.api.nvim_get_current_buf(), vim.api.nvim_win_get_cursor(0)[1]
  coroutine.wrap(function()
    local ctx = context(buf)
    local request, problem = file.request_at(ctx.lines, at)
    local body
    if request then
      request, body = expand(ctx, request)
      problem = not request and body
    end
    if request then
      vim.fn.setreg("+", require("config.http.curl").command(request, body))
      vim.notify("Copied as curl, with the real values of its variables")
    elseif problem then
      vim.notify(problem, vim.log.levels.WARN)
    end
  end)()
end

--- Adds the curl command in the clipboard as a request to this buffer.
function M.paste_curl()
  local lines, problem = require("config.http.curl").parse(vim.fn.getreg("+"))
  if not lines then
    vim.notify(problem .. ": copy one first", vim.log.levels.WARN)
    return
  end
  local count = vim.api.nvim_buf_line_count(0)
  local empty = count == 1 and vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] == ""
  vim.api.nvim_buf_set_lines(0, empty and 0 or count, -1, false, empty and lines or vim.list_extend({ "" }, lines))
  vim.api.nvim_win_set_cursor(0, { (empty and 0 or count + 1) + 2, 0 })
  if #problem > 0 then
    vim.notify("Left out: " .. table.concat(problem, " "), vim.log.levels.WARN)
  end
end

--- Keys and icons of a .http buffer.
function M.attach(buf)
  vim.bo[buf].commentstring = "# %s"
  vim.bo[buf].syntax = "http"
  local function map(key, action, desc)
    vim.keymap.set("n", key, action, { buffer = buf, desc = desc })
  end
  map("<CR>", M.send, "Send this request")
  map("<leader>jh", M.send, "Send this request")
  map("<leader>jA", M.send_all, "Send all requests of this file")
  map("<leader>jH", M.history, "Sent requests")
  map("<leader>jv", M.pick_environment, "Environment of the requests")
  map("<leader>jF", M.forget, "Forget tokens, passwords, cookies")
  map("<leader>jy", M.copy_curl, "Copy as curl")
  map("<leader>ji", M.paste_curl, "Insert the copied curl command")
  map("]]", function()
    vim.fn.search("^###", "W")
  end, "Next request")
  map("[[", function()
    vim.fn.search("^###", "bW")
  end, "Previous request")
  marks.draw(buf)
  vim.api.nvim_create_autocmd({ "TextChanged", "InsertLeave" }, {
    group = vim.api.nvim_create_augroup("http-marks-" .. buf, {}),
    buffer = buf,
    callback = function()
      marks.draw(buf)
    end,
  })
end

return M
