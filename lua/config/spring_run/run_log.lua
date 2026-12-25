-- The output of one Run window tab: everything the process wrote, and the
-- part of it that the level / text filter lets into the buffer.

local output = require("config.spring_run.test_output")

local M = {}

local ns = vim.api.nvim_create_namespace("spring-boot-run")
local MAX_LINES = 50000 -- as many as test_output keeps in the buffer

local RANK = { TRACE = 1, DEBUG = 1, INFO = 2, WARN = 3, ERROR = 4, FATAL = 4 }

local function plain(line)
  return (line:gsub("\27%[[%d;?]*%a", ""):gsub("\r$", ""))
end

-- The level of a line that starts a log record, nil for its continuation
-- (stack traces, multi-line messages).
local function rank_of(text)
  if text:find('^Exception in thread "') then
    return RANK.ERROR
  end
  if text:find("^%[?%d%d") then -- a timestamp
    for word in text:sub(1, 120):gmatch("%f[%w]%u+%f[%W]") do
      if RANK[word] then
        return RANK[word]
      end
    end
  end
  return RANK[text:match("^%[?(%u+)[%]%s]")]
end

-- The lines the filter lets through. A record matches the text as a whole, so
-- its lines are held back until one of them does.
local function select_lines(log, items)
  local filter, record = log.filter, log.record
  local shown = {}
  for _, item in ipairs(items) do
    if type(item) == "table" then
      table.insert(shown, item[1])
    else
      local text = plain(item)
      local rank = rank_of(text)
      if rank or not record.rank then
        -- before the first record (banner, println) every line is on its own
        record = { rank = rank, held = {} }
      end
      if (record.rank or RANK.INFO) >= filter.rank then
        if record.matched then
          table.insert(shown, item)
        else
          table.insert(record.held, item)
          if text:lower():find(filter.text:lower(), 1, true) then
            vim.list_extend(shown, record.held)
            record.matched, record.held = true, {}
          end
        end
      end
    end
  end
  log.record = record
  return shown
end

local function put(log, items)
  local lines = select_lines(log, items)
  if #lines == 0 then
    return
  end
  local first = output.write(log.view, lines)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(log.buf, first, -1, false)) do
    if M.startup_time(line) then
      vim.api.nvim_buf_set_extmark(log.buf, ns, first + i - 1, 0, { end_col = #line, hl_group = "TestConsolePassed" })
    end
  end
end

local function render(log)
  vim.api.nvim_buf_clear_namespace(log.buf, ns, 0, -1)
  log.record = { held = {} }
  log.view = output.show(log.buf, { source_roots = log.view.source_roots })
  put(log, log.items)
  if log.closed then
    output.close(log.view, log.trailer)
  end
end

function M.new(buf)
  local log = { buf = buf, view = {}, items = {}, filter = { rank = 0, text = "" } }
  render(log)
  return log
end

--- Forgets the output; `closed` stays unless a new process is about to write.
function M.clear(log, reopen)
  log.items, log.trailer = {}, nil
  log.closed = log.closed and not reopen
  render(log)
end

--- `pinned` lines (command line, build errors) are shown whatever the filter.
function M.write(log, lines, pinned)
  local items = pinned and vim.tbl_map(function(line)
    return { line }
  end, lines) or lines
  vim.list_extend(log.items, items)
  if #log.items > MAX_LINES then
    log.items = vim.list_slice(log.items, #log.items - MAX_LINES + 10000)
  end
  put(log, items)
end

function M.close(log, trailer)
  log.closed, log.trailer = true, trailer
  output.close(log.view, trailer)
end

--- level: "INFO", "WARN", "ERROR" or nil for everything.
function M.set_filter(log, level, text)
  log.filter = { level = level, rank = RANK[level] or 0, text = text or "" }
  render(log)
end

--- For the header; nil without a filter.
function M.describe_filter(log)
  local parts = {}
  if log.filter.level then
    table.insert(parts, log.filter.level .. (log.filter.level == "ERROR" and "" or "+"))
  end
  if log.filter.text ~= "" then
    table.insert(parts, '"' .. log.filter.text .. '"')
  end
  return #parts > 0 and "Filter: " .. table.concat(parts, " ") or nil
end

function M.startup_time(line)
  return plain(line):match("Started %S+ in ([%d.,]+) seconds")
end

--- `Tomcat started on port 8443 (https) with context path '/x'` -> port, url.
--- Also `port(s): 8080 (http)` and `ports 8080 (http), 8081 (http)`, where the
--- first one is server.port.
function M.endpoint(line)
  line = plain(line)
  local server, port, rest = line:match("(%a+) started on ports?%(?s?%)?:? (%d+)(.*)")
  -- by name: "Netty RSocket started on port …" is no web server
  if not vim.list_contains({ "Tomcat", "Jetty", "Undertow", "Netty" }, server) then
    return nil
  end
  local protocol = rest:match("^ %((.-)%)") or ""
  local secure = protocol:find("https", 1, true) or protocol:find("ssl", 1, true)
  local path = rest:match("with context path '(.-)'") or ""
  return port, (secure and "https" or "http") .. "://localhost:" .. port .. (path == "/" and "" or path)
end

return M
