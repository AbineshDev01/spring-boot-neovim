-- What else can be done in a .http buffer: earlier responses, environments,
-- logins, curl commands.

local client = require("config.http.client")
local exec = require("config.http.exec")
local file = require("config.http.file")
local history = require("config.http.history")
local oauth = require("config.http.oauth")
local prepare = require("config.http.prepare")
local session = require("config.http.session")
local window = require("config.http.response")

local M = {}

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
      entry.response.dir = name ~= "" and vim.fs.dirname(name) or nil
      window.show(entry.response)
    end
  end)
end

--- Compares `response` with an earlier one, side by side in a new tab.
function M.compare(response)
  local entries = vim.tbl_filter(function(entry)
    -- the newest one may be this very response
    return entry.response.ms ~= response.ms
  end, history.list(response.dir or vim.uv.cwd()))
  if #entries == 0 then
    vim.notify("There is no other response to compare with", vim.log.levels.INFO)
    return
  end
  -- answers to the same request first
  local title = history.mask(response.title or "")
  local same = vim.tbl_filter(function(entry)
    return entry.title == title
  end, entries)
  vim.list_extend(same, vim.tbl_filter(function(entry)
    return entry.title ~= title
  end, entries))
  vim.ui.select(same, {
    prompt = "Compare with",
    format_item = function(entry)
      return ("%s  %-26s %s"):format(os.date("%d %b %H:%M:%S", entry.at), entry.response.error and "failed" or window.status_text(entry.response), entry.title)
    end,
  }, function(entry)
    if not entry then
      return
    end
    for i, one in ipairs({ entry.response, response }) do
      vim.cmd(i == 1 and "tabnew" or "rightbelow vnew")
      local buf = vim.api.nvim_get_current_buf()
      vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = "nofile", "wipe", false
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, window.lines(one))
      vim.bo[buf].modifiable = false
      vim.wo.winbar = i == 1 and " " .. os.date("%d %b %H:%M:%S", entry.at) or " this response"
      vim.keymap.set("n", "q", "<cmd>tabclose<cr>", { buffer = buf, nowait = true, desc = "Close" })
      vim.cmd("diffthis")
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
      session.set_env(dir, name)
      vim.notify("Requests of this directory use " .. name)
    end
  end)
end

--- The names of the variables known in `buf`, for completion.
function M.variable_names(buf)
  local ctx = client.context(buf)
  local names = {}
  for _, values in ipairs({ file.defined(ctx.lines, ctx.dir, session.env(ctx.env_dir)), session.asked, session.globals }) do
    for name in pairs(values) do
      names[name] = true
    end
  end
  for _, id in ipairs(file.auth_ids(ctx.dir, session.env(ctx.env_dir))) do
    names[('$auth.token("%s")'):format(id)] = true
  end
  return vim.tbl_keys(names)
end

--- Forgets tokens, passwords, cookies and earlier responses.
function M.forget()
  session.forget()
  oauth.forget()
  history.forget(client.context(0).dir)
  exec.forget_cookies()
  vim.notify("Tokens, passwords, cookies and the earlier responses of this project are forgotten")
end

--- Copies the request at the cursor as a curl command, variables filled in.
function M.copy_curl()
  local buf, at = vim.api.nvim_get_current_buf(), vim.api.nvim_win_get_cursor(0)[1]
  coroutine.wrap(function()
    local ctx = client.context(buf)
    local request, problem = file.request_at(ctx.lines, at)
    local body
    if request and request.run then
      request, problem = nil, "Go to the request itself to copy it"
    elseif request then
      request, body = prepare.expand(ctx, request)
      problem = not request and body
    end
    if request then
      if request.method == "WEBSOCKET" or request.method == "GRPC" then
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

--- Logs in anew for the {{$auth.token("id")}} of this request, or one picked.
function M.login()
  local ctx, at = client.context(vim.api.nvim_get_current_buf()), vim.api.nvim_win_get_cursor(0)[1]
  local function login(id)
    coroutine.wrap(function()
      local ok, problem = prepare.login(ctx, id)
      vim.notify(ok and "Got a new token for " .. id or problem or "Cancelled", ok and vim.log.levels.INFO or vim.log.levels.WARN)
    end)()
  end
  local request = file.request_at(ctx.lines, at)
  local text = request and table.concat(vim.list_slice(ctx.lines, request.first or at, request.last or at), "\n") or ""
  local id = text:match("%$auth%.%a+%(%s*[\"']([^\"']+)")
  local ids = file.auth_ids(ctx.env_dir, session.env(ctx.env_dir))
  if id then
    login(id)
  elseif #ids == 0 then
    vim.notify("No Security.Auth in the environment; <leader>jv picks one", vim.log.levels.INFO)
  else
    vim.ui.select(ids, { prompt = "Log in" }, function(choice)
      if choice then
        login(choice)
      end
    end)
  end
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

return M
