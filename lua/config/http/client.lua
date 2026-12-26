-- Sends the requests of .http files: one, or all of a file. The parts:
-- file.lua reads them, prepare.lua fills them in, exec.lua, websocket.lua and
-- grpc.lua send, script.lua runs scripts, response.lua shows the answer.

local await = require("config.http.async").await
local exec = require("config.http.exec")
local file = require("config.http.file")
local history = require("config.http.history")
local marks = require("config.http.marks")
local oauth = require("config.http.oauth")
local prepare = require("config.http.prepare")
local script = require("config.http.script")
local session = require("config.http.session")
local window = require("config.http.response")

local M = {}

local cancel_current

local SAFE = { GET = true, HEAD = true, OPTIONS = true }
local RUNNERS = { WEBSOCKET = "config.http.websocket", GRPC = "config.http.grpc" }

local function context(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return {
    buf = buf,
    lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false),
    dir = name ~= "" and vim.fs.dirname(name) or vim.uv.cwd(),
    confirmed = {},
  }
end

-- Runs scripts and keeps what they set; nil and a message when one is missing.
local function run_scripts(ctx, scripts, request, body, response, variables)
  local sources, common = {}, file.common(ctx.lines)
  common = common ~= "" and common .. "\n" or ""
  for _, one in ipairs(scripts) do
    local source, problem = script.source(one, ctx.dir)
    if not source then
      return nil, problem
    end
    table.insert(sources, common .. source)
  end
  local result = await(function(callback)
    script.run(sources, {
      dir = ctx.dir,
      globals = session.globals,
      variables = variables,
      environment = file.defined({}, ctx.dir, session.envs[ctx.dir]),
      request = { method = request.method, url = request.url, headers = request.headers, body = body },
      response = response,
    }, callback)
  end)
  for _, name in ipairs(result.cleared) do
    session.globals[name] = nil
  end
  session.globals = vim.tbl_extend("force", session.globals, result.globals)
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
    session.globals.token = token
    return "{{token}} is now the token of this response, until Neovim ends"
  end
end

-- What a GraphQL server complains about; it does so with status 200.
local function graphql_errors(response)
  local ok, body = pcall(vim.json.decode, response.body, { luanil = { object = true, array = true } })
  local errors = ok and type(body) == "table" and type(body.errors) == "table" and body.errors or {}
  return vim.tbl_map(function(one)
    return "✘ GraphQL: " .. tostring(type(one) == "table" and one.message or one)
  end, errors)
end

-- Tests, logs and hints for the top of the window. Returns whether all is well.
local function finish(ctx, request, body, response, variables)
  local notes, passed, failed = {}, 0, 0
  body = type(body) == "string" and body or ""
  if request.graphql and not response.error then
    notes = graphql_errors(response)
    response.failed = #notes > 0
  end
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
    if #request.after == 0 or not session.globals.token then
      notes[#notes + 1] = login_token(request, response)
    end
    if request.save then
      table.insert(notes, window.save_to(ctx.dir, request.save, response.body))
    end
    if response.status == "401" then
      table.insert(
        notes,
        (next(session.asked) or next(session.globals) or oauth.any()) and "Not logged in. Wrong or expired? <leader>jF in the request forgets the token or password."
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
  return not response.error and not response.failed and (request.method == "GRPC" or tonumber(response.status) < 400)
end

-- -- Sending ---------------------------------------------------------------

-- Whether a response has a token or the like in it, which must not be saved.
local function holds_token(request, response, before)
  local ok, body = pcall(vim.json.decode, response.body, { luanil = { object = true, array = true } })
  if ok and file.login_token(request, body) then
    return true
  end
  return vim.iter(session.globals):any(function(name, value)
    return session.is_secret(name) and before[name] ~= value
  end)
end

-- The passwords and tokens in use; short ones would match by accident.
local function secrets(ctx)
  local found = {}
  local env = session.envs[ctx.dir]
  local known = vim.tbl_extend("force", session.asked, session.globals, env and oauth.tokens(ctx.dir, env) or {})
  for name, value in pairs(known) do
    if session.is_secret(name) and #tostring(value) >= 6 then
      table.insert(found, tostring(value))
    end
  end
  return found
end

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
  local expanded, body = prepare.expand(ctx, request, variables)
  if not expanded then
    if body then
      vim.notify(body, vim.log.levels.WARN)
    end
    return "cancelled"
  end
  expanded.batch, expanded.dir = ctx.batch, ctx.dir
  local host = exec.authority(expanded.url)
  if not SAFE[expanded.method] and not expanded.reads and not exec.is_local(expanded.url) and not ctx.confirmed[host] then
    if vim.fn.confirm(("Send %s to %s?"):format(expanded.method, expanded.url), "&Send\n&Cancel", 2) ~= 1 then
      return "cancelled"
    end
    ctx.confirmed[host] = true
  end
  if cancel_current then
    cancel_current()
  end
  local mark = marks.result(ctx.buf, request.line)
  mark(expanded.method == "WEBSOCKET" and "open" or "…", "Comment")
  local around = { title = expanded.method .. " " .. expanded.url, again = again }
  local cancel
  local function show(response, arriving)
    response.arriving = arriving
    response.title, response.again, response.cancel = around.title, around.again, cancel
    window.show(response)
  end
  local watch = require("config.http.sql").watch(expanded.url)
  local answer = await(function(callback)
    local runner = RUNNERS[expanded.method]
    cancel = (runner and require(runner) or exec).run(expanded, body, function(partial)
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
  else
    mark(answer.cancelled and "cancelled" or "closed", "Comment")
    return "cancelled" -- another request took its place
  end
  if answer.cancelled then
    mark("cancelled", "Comment")
    show(answer, false)
    return "cancelled"
  end
  local before = vim.deepcopy(session.globals)
  local fine = finish(ctx, expanded, body, answer, variables)
  local status = answer.error and "failed" or window.status_text(answer)
  mark(("%s %s  %d ms%s"):format(fine and "✔" or "✘", status, answer.ms or 0, answer.summary and "  " .. answer.summary or ""), fine and "DiagnosticOk" or "DiagnosticError")
  show(answer, false)
  local update = function() end
  if not request.options["no-log"] then
    update = history.add(ctx.dir, around.title, answer, holds_token(expanded, answer, before), secrets(ctx))
  end
  -- the log lines of the request may come after its response
  vim.defer_fn(function()
    local notes, summary = watch()
    if summary then
      answer.summary = answer.summary and answer.summary .. ", " .. summary or summary
      vim.list_extend(answer.notes, notes)
      update()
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
    ctx.batch = true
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
  local name = vim.api.nvim_buf_get_name(0)
  local entries = history.list(name ~= "" and vim.fs.dirname(name) or vim.uv.cwd())
  if #entries == 0 then
    vim.notify("Nothing was sent yet in this project", vim.log.levels.INFO)
    return
  end
  local today = os.date("%Y-%m-%d")
  vim.ui.select(entries, {
    prompt = "Sent requests",
    format_item = function(entry)
      return ("%s  %-26s %s"):format(os.date(os.date("%Y-%m-%d", entry.at) == today and "%H:%M:%S" or "%d %b %H:%M", entry.at), entry.response.error and "failed" or window.status_text(entry.response), entry.title)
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
      session.envs[dir] = name
      vim.notify("Requests of this directory use " .. name)
    end
  end)
end

--- The names of the variables known in `buf`, for completion.
function M.variable_names(buf)
  local ctx = context(buf)
  local names = {}
  for _, values in ipairs({ file.defined(ctx.lines, ctx.dir, session.envs[ctx.dir]), session.asked, session.globals }) do
    for name in pairs(values) do
      names[name] = true
    end
  end
  for _, id in ipairs(file.auth_ids(ctx.dir, session.envs[ctx.dir])) do
    names[('$auth.token("%s")'):format(id)] = true
  end
  return vim.tbl_keys(names)
end

--- Forgets tokens, passwords, cookies and earlier responses.
function M.forget()
  session.forget()
  oauth.forget()
  history.forget(context(0).dir)
  exec.forget_cookies()
  vim.notify("Tokens, passwords, cookies and the earlier responses of this project are forgotten")
end

--- Copies the request at the cursor as a curl command, variables filled in.
function M.copy_curl()
  local buf, at = vim.api.nvim_get_current_buf(), vim.api.nvim_win_get_cursor(0)[1]
  coroutine.wrap(function()
    local ctx = context(buf)
    local request, problem = file.request_at(ctx.lines, at)
    local body
    if request then
      request, body = prepare.expand(ctx, request)
      problem = not request and body
    end
    if request then
      if RUNNERS[request.method] then
        vim.notify("curl cannot send this kind of request", vim.log.levels.WARN)
        return
      end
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
