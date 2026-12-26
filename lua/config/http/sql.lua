-- The SQL a request makes the application run, from the output in the run
-- window: how many statements, and those that repeat (the N+1 problem).

local M = {}

local function statements(lines)
  local found, i = {}, 1
  while i <= #lines do
    local line = lines[i]
    -- org.hibernate.SQL and JdbcTemplate loggers, or spring.jpa.show-sql
    local sql = line:match("org%.hibernate%.SQL%s*:%s*(.*)$")
      or line:match("JdbcTemplate%s*:%s*Executing prepared SQL statement %[(.*)%]%s*$")
      or line:match("^Hibernate:%s*(.*)$")
    if sql then
      -- hibernate.format_sql puts the statement on the lines below
      while lines[i + 1] and lines[i + 1]:find("^%s+%S") do
        i = i + 1
        sql = sql .. " " .. vim.trim(lines[i])
      end
      sql = vim.trim((sql:gsub("%s+", " ")))
      if sql ~= "" then
        table.insert(found, sql)
      end
    end
    i = i + 1
  end
  return found
end

--- Counts them: the lines of a report and "12 SQL statements"; nil for none.
function M.report(lines)
  local all = statements(lines)
  if #all == 0 then
    return nil
  end
  local counts, order = {}, {}
  for _, sql in ipairs(all) do
    if not counts[sql] then
      table.insert(order, sql)
    end
    counts[sql] = (counts[sql] or 0) + 1
  end
  local notes, repeated = {}, 0
  for _, sql in ipairs(order) do
    if counts[sql] > 2 then
      repeated = repeated + 1
      table.insert(notes, ("! %d× %s"):format(counts[sql], sql))
    end
  end
  if repeated > 0 then
    table.insert(notes, 1, "The same statement runs again and again: probably one query per row (N+1).")
    table.insert(notes, "")
  end
  return notes, #all .. " SQL " .. (#all == 1 and "statement" or "statements")
end

--- Starts watching the application that listens at `url`. The returned
--- function ends that and returns the report.
function M.watch(url)
  local port = url:match("^%a+://[^/]-:(%d+)")
  local log = port and require("config.spring_run.panel").output_since(port)
  return function()
    local lines = log and log()
    if lines then
      return M.report(lines)
    end
  end
end

return M
