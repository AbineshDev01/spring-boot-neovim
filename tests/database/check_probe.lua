-- Mistakes marked while typing in .sql buffers: by the connected database, and
-- by the language server when nothing is connected.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
vim.o.columns, vim.o.lines = 180, 50
local database = require("config.database")
local sources = require("config.database.sources")
sources.store(T.root, nil, { name = "h2", url = "jdbc:h2:file:./h2" })
sources.store(T.root, nil, { name = "lite", url = "jdbc:sqlite:lite.db" })
vim.fn.mkdir(T.root .. "/src/main/resources/db/migration", "p")
vim.fn.writefile({ "create table invoice (id bigint primary key, total numeric(10,2));" }, T.root .. "/src/main/resources/db/migration/V1__init.sql")
vim.cmd("edit " .. T.root .. "/scratch.sql")
local buf = vim.api.nvim_get_current_buf()
local ctx = database.context()

-- The marks of `sql` as "line:column-end message", once they are what `wanted`
-- says or time is up.
local function marks(sql, wanted, ms)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(sql, "\n"))
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
  vim.wait(400)
  local found
  vim.wait(ms or 4000, function()
    found = vim.tbl_map(function(d) return ("%d:%d-%d %s"):format(d.lnum + 1, d.col, d.end_col, d.message) end, vim.diagnostic.get(buf))
    table.sort(found)
    if #found ~= #wanted then return false end
    for i, text in ipairs(wanted) do if not found[i]:lower():find(text:lower(), 1, true) then return false end end
    return true
  end, 50)
  local ok = #found == #wanted
  for i, text in ipairs(wanted) do ok = ok and found[i]:lower():find(text:lower(), 1, true) ~= nil end
  return ok, found
end

-- the language server alone, started by the .sql file
check(wait(function()
  local client = vim.lsp.get_clients({ name = "java_analyzer" })[1]
  local ok, r = pcall(function() return client:request_sync("java-analyzer/springBootMainClasses", {}, 15000) end)
  return ok and r and r.result and #r.result.mainClasses > 0
end, 180000), "a .sql file starts the language server of its project")
vim.wait(1000)
do local ok, found = marks("select id from invoice;\nselect id, from invoice;\nselect 1;", { "2:" }) check(ok, "server: syntax, only in its statement", found) end
do local ok, found = marks("selct * from invoice", { "1:0-5" }) check(ok, "server: a misspelled first word", found) end
do local ok, found = marks("select id, totl from invoice where id = :id;\nselect * from invoices", { "1:11-15", "2:14-22" }) check(ok, "server: names, against the migrations", found) end
do local ok, found = marks("select id, total from invoice where id = :id order by total", {}) check(ok, "server: nothing on a good query", found) end

-- the connected database
for _, name in ipairs({ "h2", "lite" }) do
  T.confirms = { 1 }
  database.activate(ctx, name)
  local connection
  database.connect(ctx, name, function(c) connection = c end)
  wait(function() return connection and connection.loaded end)
  T.quiet(connection, "create table t (id int primary key, name varchar(20))")
  database.refresh_schema(ctx, connection)
  wait(function() return connection.loaded and #vim.iter(connection.model.schemas):map(function(s) return s.tables or {} end):flatten():totable() == 1 end)
  local function case(title, sql, wanted)
    local ok, found = marks(sql, wanted)
    check(ok, name .. ": " .. title, found)
  end
  case("a column without a qualifier", "select id,\n  nme\nfrom t", { "2:2-5" })
  case("a table, in the second statement", "select * from t;\nselect * from tt;", { "2:14-16" })
  case("syntax", "select * from t where;\nselect 1", { "1:" })
  case("an unknown function", "select nofunc(id) from t", { "nofunc" })
  case("DML", "insert into t (id, nam) values (1, 'x');\nupdate t set nam = 1", { "nam", "nam" })
  case("parameters are fine", "select * from t where id = :id and name in (:names) or name = ?", {})
  check(#T.quiet(connection, "select * from t").rows == 0, name .. ": nothing ran")
  case("what a script creates first is not missing", "create table later (x int);\nselect x from later;", {})
  T.quiet(connection, "create table tt (id int)")
  marks("select * from tt", {})
  database.refresh_schema(ctx, connection)
  case("a new table is noticed", "select * from tt", {})
  T.quiet(connection, "drop table tt")
end
T.done()
