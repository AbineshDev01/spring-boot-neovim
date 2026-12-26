-- The window with the response: grows while a stream arrives.

local exec = require("config.http.exec")

local M = {}

local shown = { headers = {} } -- the response in the window, plus what surrounds it
local buffer

local REASONS = {
  ["200"] = "OK", ["201"] = "Created", ["202"] = "Accepted", ["204"] = "No Content", ["301"] = "Moved Permanently",
  ["302"] = "Found", ["304"] = "Not Modified", ["400"] = "Bad Request", ["401"] = "Unauthorized", ["403"] = "Forbidden",
  ["404"] = "Not Found", ["405"] = "Method Not Allowed", ["406"] = "Not Acceptable", ["409"] = "Conflict",
  ["415"] = "Unsupported Media Type", ["422"] = "Unprocessable Content", ["429"] = "Too Many Requests",
  ["500"] = "Internal Server Error", ["502"] = "Bad Gateway", ["503"] = "Service Unavailable",
}

--- "404 Not Found"; Tomcat sends no reason.
function M.status_text(response)
  if not response.status then
    return nil
  end
  local reason = response.reason ~= "" and response.reason or REASONS[response.status] or ""
  return vim.trim(response.status .. " " .. reason)
end

local function size(bytes)
  return bytes < 1024 and bytes .. " B" or ("%.1f KB"):format(bytes / 1024)
end

-- The lines of a body, formatted, and their syntax.
local function body_lines(response)
  local kind = exec.header(response.headers, "content-type") or ""
  local body = response.body or ""
  if body:find("%z") then
    return { ("Binary content (%s, %s); s saves it"):format(kind, size(#body)) }, "text"
  end
  local json = not response.arriving and #body < 2000000 and require("config.http.json").format(body)
  local syntax = json and "json" or kind:find("html") and "html" or kind:find("xml") and "xml" or "text"
  return json or vim.split((body:gsub("\r\n", "\n"):gsub("\n$", "")), "\n"), syntax
end

--- The status, headers and formatted body, for comparing.
function M.lines(response)
  local lines = { response.error or M.status_text(response) or "" }
  vim.list_extend(vim.list_extend(lines, response.headers), { "" })
  return vim.list_extend(lines, (body_lines(response)))
end

local function filtered(body, path)
  local found, problem = require("config.http.jsonpath").query(body, path)
  if not found then
    return { "Filter " .. path .. ": " .. problem }, "text"
  elseif #found == 0 then
    return { "Nothing matches " .. path }, "text"
  end
  local text = #found == 1 and found[1] or "[" .. table.concat(found, ",") .. "]"
  return require("config.http.json").format(text) or vim.split(text, "\n"), "json"
end

local function content()
  if shown.filter and not shown.show_headers and not shown.arriving then
    return filtered(shown.body or "", shown.filter)
  elseif shown.show_headers then
    local lines = vim.deepcopy(shown.redirects or {})
    return vim.list_extend(vim.list_extend(lines, { M.status_text(shown) or "" }), shown.headers), "text"
  end
  local lines, syntax = body_lines(shown)
  if shown.error and not shown.cancelled then
    lines = vim.list_extend(vim.list_extend(vim.split(shown.error, "\n"), { "" }), lines)
  end
  if shown.notes and #shown.notes > 0 then
    lines, syntax = vim.list_extend(vim.list_extend(vim.deepcopy(shown.notes), { "" }), lines), "text"
  end
  return lines, syntax
end

local function winbar()
  local code = tonumber(shown.status) or 0
  local group = shown.error and "DiagnosticError"
    or (shown.failed or code >= 400) and "DiagnosticError"
    or code >= 300 and "DiagnosticWarn"
    or code == 0 and "Comment"
    or "DiagnosticOk"
  local info = {}
  if shown.arriving then
    table.insert(info, shown.status and "receiving…" or "sending…")
  elseif shown.cancelled then
    table.insert(info, "cancelled")
  end
  if shown.ms then
    table.insert(info, ("%d ms"):format(shown.ms))
    table.insert(info, size(#(shown.body or "")))
  end
  if shown.summary then
    table.insert(info, shown.summary)
  end
  if shown.filter then
    table.insert(info, "only " .. shown.filter)
  end
  local title = M.status_text(shown) or shown.error and "Failed" or shown.title or ""
  return ("%%#%s# %s %%* %s  %%=%%#Comment#%sH %s  F filter  d compare  s save  r again  q close "):format(
    group,
    title:gsub("%%", "%%%%"),
    table.concat(info, ", "):gsub("%%", "%%%%"),
    shown.arriving and (shown.send and "i write  x close  " or "x cancel  ") or "",
    shown.show_headers and "body" or "headers"
  )
end

local function render()
  if not (buffer and vim.api.nvim_buf_is_valid(buffer)) then
    return
  end
  local win = vim.fn.bufwinid(buffer)
  -- at the end of a stream the window follows it
  local follow = win ~= -1 and vim.api.nvim_win_get_cursor(win)[1] >= vim.api.nvim_buf_line_count(buffer) and shown.arriving
  local lines, syntax = content()
  vim.bo[buffer].modifiable = true
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  vim.bo[buffer].modifiable = false
  -- not `filetype`: language servers and linters have no business here
  if vim.bo[buffer].syntax ~= syntax then
    vim.bo[buffer].syntax = syntax
  end
  if win ~= -1 then
    vim.wo[win].winbar = winbar()
    if follow then
      vim.api.nvim_win_set_cursor(win, { #lines, 0 })
    end
  end
end

local function save()
  vim.ui.input({ prompt = "Save the body to: ", completion = "file" }, function(path)
    local out = path and path ~= "" and io.open(vim.fs.normalize(path), "wb")
    if out then
      out:write(shown.body or "")
      out:close()
      vim.notify("Saved " .. path)
    elseif path and path ~= "" then
      vim.notify("Cannot write " .. path, vim.log.levels.ERROR)
    end
  end)
end

local function ensure_window()
  if not (buffer and vim.api.nvim_buf_is_valid(buffer)) then
    buffer = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buffer, "http://response")
    vim.bo[buffer].bufhidden = "hide"
    local maps = {
      q = function()
        vim.api.nvim_win_close(0, true)
      end,
      H = function()
        shown.show_headers = not shown.show_headers
        render()
      end,
      r = function()
        if shown.again then
          shown.again()
        else
          vim.notify("This response is from an earlier session: send the request from its file", vim.log.levels.INFO)
        end
      end,
      x = function()
        if shown.arriving and shown.cancel then
          shown.cancel()
        end
      end,
      i = function()
        if shown.arriving and shown.send then
          local send = shown.send
          vim.ui.input({ prompt = "Message: " }, function(text)
            if text and text ~= "" then
              send(text)
            end
          end)
        end
      end,
      s = save,
      F = function()
        vim.ui.input({ prompt = "JSONPath (empty: all): ", default = shown.filter or "$." }, function(path)
          if path then
            shown.filter = path ~= "" and path ~= "$" and path ~= "$." and path or nil
            render()
          end
        end)
      end,
      d = function()
        require("config.http.actions").compare(shown)
      end,
    }
    for key, action in pairs(maps) do
      vim.keymap.set("n", key, action, { buffer = buffer, nowait = true, silent = true })
    end
  end
  if vim.fn.bufwinid(buffer) == -1 then
    vim.api.nvim_open_win(buffer, false, { split = "right", win = 0 })
  end
  local win = vim.fn.bufwinid(buffer)
  vim.wo[win].number, vim.wo[win].relativenumber, vim.wo[win].signcolumn = false, false, "no"
end

--- Shows `response` (see exec.run), with { title, arriving, again, cancel,
--- notes, summary } in it. The same table again updates the window.
function M.show(response)
  if response ~= shown then
    ensure_window()
    -- the same request again keeps its filter
    if response.filter == nil and response.title ~= nil and response.title == shown.title then
      response.filter = shown.filter
    end
  end
  shown = response
  render()
end

--- `>> path` keeps what is there and writes path-1, `>>! path` overwrites.
function M.save_to(dir, save, body)
  local path = save.path
  path = vim.startswith(path, "/") and path or vim.fs.joinpath(dir, path)
  if not save.overwrite then
    local stem, extension = path:match("^(.-)(%.[^./]*)$")
    stem, extension = stem or path, extension or ""
    local n = 0
    while vim.uv.fs_stat(path) do
      n = n + 1
      path = stem .. "-" .. n .. extension
    end
  end
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local out = io.open(path, "wb")
  if not out then
    return "Cannot write " .. path
  end
  out:write(body)
  out:close()
  return "Saved to " .. path
end

function M.is_shown(response)
  return shown == response
end

return M
