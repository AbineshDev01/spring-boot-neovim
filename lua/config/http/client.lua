-- Sends the requests of .http files: one, or all of a file. The parts:
-- file.lua reads them, prepare.lua fills them in, exec.lua, websocket.lua and
-- grpc.lua send, script.lua runs scripts, response.lua shows the answer.

local await = require("config.http.async").await
local exec = require("config.http.exec")
local file = require("config.http.file")
local history = require("config.http.history")
local include = require("config.http.include")
local marks = require("config.http.marks")
local navigate = require("config.http.navigate")
local oauth = require("config.http.oauth")
local prepare = require("config.http.prepare")
local script = require("config.http.script")
local session = require("config.http.session")
local window = require("config.http.response")

local M = {}

local cancel_current

local SAFE = { GET = true, HEAD = true, OPTIONS = true }
local RUNNERS = { WEBSOCKET = "config.http.websocket", GRPC = "config.http.grpc" }

--- What sending needs to know about a buffer.
function M.context(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return {
    buf = buf,
    lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false),
    dir = name ~= "" and vim.fs.dirname(name) or vim.uv.cwd(),
    env_dir = name ~= "" and vim.fs.dirname(name) or vim.uv.cwd(), -- also for files this one runs
    confirmed = {},
  }
end

-- The values of variables in `ctx` where nothing may be asked.
local function known(ctx)
  local values = vim.tbl_extend("force", session.asked, session.globals, ctx.overrides or {})
  return file.variables(ctx.lines, ctx.env_dir, session.env(ctx.env_dir), values)
end

-- Runs scripts and keeps what they set; nil and a message when one is missing.
local function run_scripts(ctx, scripts, request, body, response, variables, index)
  local sources, common = {}, file.common(ctx.lines)
  common = common ~= "" and common .. "\n" or ""
  for _, one in ipairs(scripts) do
    local path = one.path and file.expand(one.path, known(ctx), {})
    local source, problem = script.source({ text = one.text, path = path }, ctx.dir)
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
      environment = file.defined({}, ctx.env_dir, session.env(ctx.env_dir)),
      file = file.defined(ctx.lines, ctx.env_dir),
      headers = session.headers,
      iteration = index or request.iteration,
      templates = request.template_values,
      request = { method = request.method, url = request.url, headers = request.headers, body = body },
      response = response,
    }, callback)
  end)
  for _, name in ipairs(result.cleared) do
    session.globals[name] = nil
  end
  session.globals = vim.tbl_extend("force", session.globals, result.globals)
  session.headers = result.headers or session.headers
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
local function secrets(ctx, env_values)
  local found = {}
  local tokens = oauth.tokens(ctx.env_dir, session.env(ctx.env_dir))
  for _, values in ipairs({ session.asked, session.globals, session.headers, env_values, tokens }) do
    for name, value in pairs(values) do
      if session.is_secret(name) and #tostring(value) >= 6 then
        table.insert(found, tostring(value))
      end
    end
  end
  return found
end

-- Sends one request, in a coroutine; with lists in it the one for their
-- elements `index`. Returns "ok", "failed" or "cancelled", and how many
-- requests the lists make.
local function send(ctx, request, again, index)
  local variables = vim.deepcopy(ctx.overrides or {})
  if #request.before > 0 then
    local result, problem = run_scripts(ctx, request.before, request, table.concat(request.body, "\n"), nil, variables, index)
    problem = problem or result.error
    if problem then
      vim.notify(problem, vim.log.levels.ERROR)
      return "cancelled"
    end
    variables = vim.tbl_extend("force", variables, result.variables)
  end
  local expanded, body = prepare.expand(ctx, request, variables, index)
  if not expanded then
    if body then
      vim.notify(body, vim.log.levels.WARN)
    end
    return "cancelled"
  end
  expanded.batch, expanded.dir = ctx.batch or expanded.iterations > 1, ctx.dir
  expanded.env_values = vim.tbl_extend("keep", expanded.env_values, session.script_env)
  local host = exec.authority(expanded.url)
  local from_env = table.concat(vim.fn.sort(vim.tbl_keys(expanded.env_values)), ", ")
  local asks = from_env ~= "" or not SAFE[expanded.method] and not expanded.reads
  if from_env ~= "" and SAFE[expanded.method] and session.confirmed_env[host .. from_env] then
    asks = false
  end
  if asks and not exec.is_local(expanded.url) and not ctx.confirmed[host .. from_env] then
    local with = from_env ~= "" and ("\nIt may contain these environment variables of yours: %s"):format(from_env) or ""
    if vim.fn.confirm(("Send %s to %s?%s"):format(expanded.method, history.mask(expanded.url), with), "&Send\n&Cancel", 2) ~= 1 then
      return "cancelled"
    end
    ctx.confirmed[host .. from_env], session.confirmed_env[host .. from_env] = true, true
  end
  if cancel_current then
    cancel_current()
  end
  local mark = ctx.mark
  mark(expanded.method == "WEBSOCKET" and "open" or "…", "Comment")
  local around = { title = expanded.method .. " " .. expanded.url, again = again }
  local cancel
  local function show(response, arriving)
    response.arriving = arriving
    response.title, response.again, response.cancel, response.dir = around.title, around.again, cancel, ctx.dir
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
    update = history.add(ctx.dir, around.title, answer, holds_token(expanded, answer, before), secrets(ctx, expanded.env_values))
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
  return fine and "ok" or "failed", expanded.iterations
end

local function name_of(request)
  return request.name ~= "" and request.name or request.method .. " " .. request.url
end

-- Sends a request, or those a `run` line stands for. Returns like `send`, and
-- the names of the failed ones.
local function perform(ctx, entry, again)
  if not entry.run then
    local index, bad, mark = 0, 0, ctx.mark or marks.result(ctx.buf, entry.line)
    local marked = vim.tbl_extend("force", ctx, { mark = mark })
    while true do
      local outcome, count = send(marked, entry, again, index)
      index = index + 1
      bad = bad + (outcome == "failed" and 1 or 0)
      if outcome == "cancelled" then
        return outcome, {}
      elseif index >= count then
        if count > 1 and not ctx.mark then
          mark(bad == 0 and ("✔ all %d requests"):format(count) or ("✘ %d of %d requests failed"):format(bad, count), bad == 0 and "DiagnosticOk" or "DiagnosticError")
        end
        return bad == 0 and "ok" or "failed", bad > 0 and { name_of(entry) } or {}
      end
    end
  end
  local list, problem = include.resolve(ctx, entry, known(ctx))
  if not list then
    vim.notify(problem, vim.log.levels.WARN)
    return "cancelled", {}
  end
  local mark, failed = ctx.mark or marks.result(ctx.buf, entry.line), {}
  for _, one in ipairs(list) do
    one[1].mark, one[1].batch = mark, ctx.batch or #list > 1
    local outcome, names = perform(one[1], one[2], again)
    if outcome == "cancelled" then
      return outcome, failed
    end
    vim.list_extend(failed, names)
  end
  if #list > 1 then
    local text = #failed == 0 and ("✔ all %d requests"):format(#list) or ("✘ %d of %d requests failed: %s"):format(#failed, #list, table.concat(failed, ", "))
    mark(text, #failed == 0 and "DiagnosticOk" or "DiagnosticError")
  end
  return #failed == 0 and "ok" or "failed", failed
end

--- Sends the request at the cursor.
function M.send()
  local buf, at = vim.api.nvim_get_current_buf(), vim.api.nvim_win_get_cursor(0)[1]
  coroutine.wrap(function()
    local ctx = M.context(buf)
    local request, problem = file.request_at(ctx.lines, at)
    if not request then
      vim.notify(problem, vim.log.levels.WARN)
      return
    end
    perform(ctx, request, function()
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
    local ctx = M.context(buf)
    ctx.batch = true
    local all = file.requests(ctx.lines)
    local failed = {}
    for i, request in ipairs(all) do
      local outcome = perform(ctx, request)
      if outcome == "cancelled" then
        vim.notify(("Stopped at request %d of %d"):format(i, #all), vim.log.levels.WARN)
        return
      elseif outcome == "failed" then
        table.insert(failed, name_of(request))
      end
    end
    if #failed > 0 then
      vim.notify(("%d of %d requests failed: %s"):format(#failed, #all, table.concat(failed, ", ")), vim.log.levels.WARN)
    else
      vim.notify(("All %d requests succeeded"):format(#all))
    end
  end)()
end

--- Keys and icons of a .http buffer.
function M.attach(buf)
  local actions = require("config.http.actions")
  vim.bo[buf].commentstring = "# %s"
  vim.bo[buf].syntax = "http"
  local function map(key, action, desc)
    vim.keymap.set("n", key, action, { buffer = buf, desc = desc })
  end
  map("<CR>", M.send, "Send this request")
  map("<leader>jh", M.send, "Send this request")
  map("<leader>jA", M.send_all, "Send all requests of this file")
  map("<leader>jH", actions.history, "Sent requests")
  map("<leader>jv", actions.pick_environment, "Environment of the requests")
  map("<leader>jF", actions.forget, "Forget tokens, passwords, cookies")
  map("<leader>jT", actions.login, "New OAuth token")
  map("gd", navigate.go, "Go to the controller method")
  map("<leader>jy", actions.copy_curl, "Copy as curl")
  map("<leader>ji", actions.paste_curl, "Insert the copied curl command")
  map("]]", function()
    vim.fn.search("^###", "W")
  end, "Next request")
  map("[[", function()
    vim.fn.search("^###", "bW")
  end, "Previous request")
  marks.draw(buf)
  local waiting = vim.uv.new_timer()
  local function check()
    waiting:start(600, 0, vim.schedule_wrap(function()
      if vim.api.nvim_buf_is_valid(buf) then
        navigate.check(buf)
      end
    end))
  end
  check()
  vim.api.nvim_create_autocmd({ "TextChanged", "InsertLeave", "BufEnter" }, {
    group = vim.api.nvim_create_augroup("http-marks-" .. buf, {}),
    buffer = buf,
    callback = function()
      marks.draw(buf)
      check()
    end,
  })
end

return M
