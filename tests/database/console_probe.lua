-- SQL buffers and the result grid, on an H2 file and a SQLite file.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait, run = T.check, T.wait, T.run
local PASSWORD = "Zx9-correct-horse"
vim.o.columns, vim.o.lines = 180, 50
vim.env.PROBE_LITE_FILE = "lite.db"
local database = require("config.database")
local grid = require("config.database.grid")

vim.cmd("edit " .. T.root .. "/scratch.sql")
T.sql_win = vim.api.nvim_get_current_win()
local ctx = database.context()
check(ctx.root == T.root, "the project's context", ctx.root)

-- a data source by hand
local sources = require("config.database.sources")
local function add(...)
  local name
  T.inputs = { ... }
  sources.edit(T.root, nil, function(taken) return taken == "shop" and name == "shop" end, function(stored) name = stored end)
  wait(function() return name ~= nil or #T.notes > 0 end, 2000)
  return name
end
T.choices = { "Read and write" }
check(add("shop", "jdbc:h2:file:./data/shop", "sa", "") == "shop", "added by hand")
check(not add("bad", "jdbc:h2:file:./x;PASSWORD=" .. PASSWORD) and T.noted("leave the password out"), "a password in the url is refused")
check(not add("bad", "jdbc:postgresql://u:" .. PASSWORD .. "@h/x") and T.noted("leave the password out"), "also as user:password@")
check(not add("bad", "jdbc:h2:file:./x", "sa", PASSWORD) and T.noted("never stored"), "a literal password is refused")
T.choices = { "Read and write" }
add("lite", "jdbc:sqlite:lite.db", "")
T.choices = { "Read and write" }
add("memory", "jdbc:h2:mem:x", "")
T.choices = { "Read-only" }
add("live lite", "jdbc:sqlite:${PROBE_LITE_FILE}", "")
local stored = vim.json.decode(table.concat(vim.fn.readfile(T.root .. "/.java-analyzer/data-sources.json"), "\n"))
check(#stored == 4 and stored[1].password == nil and stored[4].readOnly, "stored without it", stored)

-- connecting
T.choices, T.confirms, T.secrets = { "shop" }, { 2 }, {}
run("select 1")
check(not next(ctx.connections) and T.asked[#T.asked]:find("data/shop.mv.db does not exist", 1, true), "asks before creating a database file", T.asked)
T.confirms, T.secrets = { 1 }, { PASSWORD }
local text = run("select 1 as one")
check(text:find("ONE") and T.winbar("result"):find("1 row"), "connects and runs", text)
check(vim.api.nvim_get_current_win() == T.sql_win, "focus stays in the SQL buffer")
local ps = vim.system({ "ps", "axeww" }, { text = true }):wait().stdout
check(ps:find("NvimDatabaseHelper", 1, true) and not ps:find(PASSWORD, 1, true), "the password is not in ps, arguments and environment")

-- several statements
text = run([[
create table customers (id bigint primary key, name varchar(40), note varchar, data json, photo varbinary(10), balance numeric(10,2), vip boolean);
create table orders (id bigint auto_increment primary key, customer_id bigint not null references customers(id), state varchar(10) default 'new');
create unique index orders_state on orders(state, id);
create view vips as select * from customers where vip;
insert into customers values (1, 'Zoë', '', json '{"a":[1,{"b":null}],"big":12345678901234567890}', X'00ff', 10.50, true),
  (2, null, null, null, null, null, false), (3, '日本語 テキスト', 'two' || char(10) || 'lines', null, null, -3, null), (4, 'null', repeat('x', 300), null, null, 100, true);
select * from customers order by id;]])
check(#vim.split(T.winbar("result"), "│") == 6, "a tab per statement", T.winbar("result"))
local lines = T.lines("result")
check(#lines == 5 and lines[1]:find("^ ID │ NAME "), "header and rows", lines)
local widths = vim.tbl_map(vim.api.nvim_strwidth, lines)
check(widths[1] == widths[2] and widths[1] == widths[4] and widths[1] == widths[5], "aligned with wide characters", widths)
check(lines[2]:find("Zoë", 1, true) and not lines[2]:find("<null>", 1, true) and lines[3]:find("<null>.*<null>"), "NULL is not the empty string", lines)
check(lines[4]:find("two↵lines", 1, true) and lines[5]:find("x…", 1, true) and lines[5]:find(" null ", 1, true), "line breaks and long values are shortened")
T.press("result", "<S-Tab>")
check(T.text("result") == "4 rows affected", "the tab of the INSERT", T.text("result"))
T.press("result", "<Tab>")
T.press("result", "<CR>", "Zoë", '{"a"')
local float = vim.api.nvim_buf_get_lines(0, 0, -1, false)
check(table.concat(float, "\n") == '{\n  "a": [\n    1,\n    {\n      "b": null\n    }\n  ],\n  "big": 12345678901234567890\n}', "a cell in full, JSON indented", float)
vim.api.nvim_feedkeys("q", "xt", false)
T.press("result", "<CR>", "日本語", "two")
check(#vim.api.nvim_buf_get_lines(0, 0, -1, false) == 2, "several lines in full")
vim.api.nvim_feedkeys("q", "xt", false)
T.press("result", "y", "日本語", "日本")
check(vim.fn.getreg('"') == "日本語 テキスト", "copies the cell", vim.fn.getreg('"'))
T.press("result", "Y", "Zoë")
check(vim.fn.getreg('"'):find("^1\tZoë\t\t{"), "copies the row", vim.fn.getreg('"'))
T.press("result", "ss", "ID", "BALANCE")
check(T.row("result", "^  4") == 2 and T.row("result", "^  2") == 5, "sorts numbers, nulls last", T.lines("result"))
T.press("result", "s", "ID", "BALANCE")
check(T.row("result", "^  1") == 2, "and back")

-- schema.sql
local schema_file = T.root .. "/.java-analyzer/database/schema.sql"
check(wait(function() return vim.uv.fs_stat(schema_file) and table.concat(vim.fn.readfile(schema_file), "\n"):find("ORDERS", 1, true) and
  table.concat(vim.fn.readfile(schema_file), "\n"):find("foreign key", 1, true) end, 10000), "schema.sql follows the DDL")
local ddl = vim.fn.readfile(schema_file)
check(ddl[1] == "-- live schema: shop" and vim.tbl_contains(ddl, "  foreign key (CUSTOMER_ID) references PUBLIC.CUSTOMERS(ID)")
  and vim.tbl_contains(ddl, "  STATE CHARACTER VARYING(10),") and vim.tbl_contains(ddl, "create table PUBLIC.VIPS ("), "its content", ddl)

-- one statement, parameters
vim.api.nvim_set_current_win(T.sql_win)
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "select 1;", "select name from customers", " where id = :id or name = :name;", "select 3" })
vim.api.nvim_win_set_cursor(0, { 3, 5 })
T.inputs = { "3", "Zoë" }
vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
wait(function() return #T.inputs == 0 end) T.idle()
check(#T.lines("result") == 3 and T.row("result", "Zoë"), "runs the statement under the cursor with parameters", T.lines("result"))
T.inputs = { true, "null" }
vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
wait(function() return #T.inputs == 0 end) T.idle()
check(#T.lines("result") == 2, "remembers the last value, takes null", T.lines("result"))
T.inputs = { "2, 3" }
check(select(2, run("select id from customers where id in (:ids)"):gsub("\n", "")) == 2, "a list")

-- errors
local function mark() return vim.diagnostic.get(vim.api.nvim_win_get_buf(T.sql_win))[1] or {} end
text = run("select 1;\nselect *\n form customers;\nselect 2")
check(text:find("Syntax error", 1, true) and T.winbar("result"):find("Error"), "an error is shown", text)
check(mark().lnum == 2 and mark().col == 1, "and marked where it is", mark())
check(grid.current().title:find("^2"), "the rest does not run")
run("select nope from customers")
check(mark().lnum == 0 and mark().col == 7 and mark().end_col == 11, "a wrong name is marked", mark())
run("select 1")
check(not mark().lnum, "the next run clears it")

-- cancel
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "select count(*) from system_range(1, 1000000) a, system_range(1, 1000000) b" })
local started = vim.uv.now()
vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
wait(function() return T.win("result") ~= -1 and T.winbar("result"):find("Running…") ~= nil end)
vim.wait(1000)
check(T.winbar("result"):find("Running… 1 s", 1, true), "the seconds count", T.winbar("result"))
vim.api.nvim_feedkeys(vim.keycode("<C-c>"), "xt", false)
T.idle()
check(vim.uv.now() - started < 5000 and T.winbar("result"):find("Cancelled"), "a long query can be cancelled", T.winbar("result"))
check(run("select 7 as still"):find("7"), "and the connection still works")

-- pages
run("select x from system_range(1, 1200)")
check(#T.lines("result") == 501 and T.winbar("result"):find("rows 1–500 of more", 1, true), "the first page", T.winbar("result"))
T.press("result", "]") T.idle()
T.press("result", "]") T.idle()
check(#T.lines("result") == 201 and T.winbar("result"):find("rows 1001–1200 ", 1, true), "the last page", T.winbar("result"))
T.press("result", "]")
check(T.noted("last page"), "says so")
T.press("result", "[") T.idle()
check(T.row("result", "^ +501 $") == 2, "back", T.lines("result")[2])

-- export
local function export(format, name)
  T.choices, T.inputs = { format }, { T.root .. "/" .. name }
  T.press("result", "E")
  wait(function() return vim.uv.fs_stat(T.root .. "/" .. name) ~= nil end, 5000)
  return table.concat(vim.fn.readfile(T.root .. "/" .. name), "\n")
end
local _, count = export("CSV", "all.csv"):gsub("\n", "")
check(count == 1200, "exports all rows, not only the page", count)
run("select id, name, note, photo, balance, vip from customers where id < 4 order by id")
local csv = export("CSV", "out.csv")
check(csv == 'ID,NAME,NOTE,PHOTO,BALANCE,VIP\n1,Zoë,"",0x00ff,10.50,TRUE\n2,,,,,FALSE\n3,日本語 テキスト,"two\nlines",,-3.00,', "CSV", csv)
local json = vim.json.decode(export("JSON", "out.json"))
check(json[1].BALANCE == 10.5 and json[1].VIP == true and json[1].NOTE == "" and json[2].NAME == vim.NIL and json[3].NOTE == "two\nlines", "JSON", json)
local inserts = export("INSERT statements", "out.sql")
check(inserts:find("insert into table_name (ID, NAME, NOTE, PHOTO, BALANCE, VIP) values (1, 'Zoë', '', X'00ff', 10.50, 'TRUE');", 1, true)
  and inserts:find("(2, null, null, null, null, 'FALSE')", 1, true), "INSERT", inserts)

-- dangerous statements
T.confirms, T.asked = { 2 }, {}
run("update customers set note = 'gone'")
check(T.asked[1]:find("UPDATE without WHERE", 1, true) and not run("select note from customers"):find("gone"), "UPDATE without WHERE asks", T.asked)
T.confirms = { 2, 2 }
run("select 1; drop table orders")
run("truncate table orders")
check(#T.confirms == 0 and run("select * from orders"):find("STATE"), "so do DROP and TRUNCATE")
T.confirms = { 1 }
run("delete from orders")
check(T.text("result") == "0 rows affected", "confirmed ones run")

-- transactions
local connection = database.connection(ctx)
T.press("result", "t")
wait(function() return connection.manual end, 3000)
run("insert into orders (customer_id) values (1)")
check(connection.dirty and T.winbar("result"):find("uncommitted changes"), "manual commit: uncommitted changes are visible", T.winbar("result"))
T.confirms = { 3 }
database.disconnect(ctx, "shop")
check(database.connection(ctx) == connection, "disconnecting asks, and can be cancelled")
T.press("result", "U")
wait(function() return not connection.dirty end, 3000)
check(run("select * from orders") == T.lines("result")[1], "rolled back", T.text("result"))
run("insert into orders (customer_id) values (2)")
T.press("result", "C")
wait(function() return not connection.dirty end, 3000)
T.press("result", "t")
wait(function() return not connection.manual end, 3000)
check(#vim.split(run("select * from orders"), "\n") == 2, "committed")
run("begin; insert into orders (customer_id) values (3)")
check(connection.dirty, "a typed BEGIN counts too")
run("rollback")
check(not connection.dirty and #vim.split(run("select * from orders"), "\n") == 2, "and its ROLLBACK")

-- explain, history
vim.api.nvim_buf_set_lines(vim.api.nvim_win_get_buf(T.sql_win), 0, -1, false, { "select * from orders where id = 1" })
vim.api.nvim_set_current_win(T.sql_win)
require("config.database.console").explain()
vim.wait(100) T.idle()
check(#T.lines("result") > 4 and T.text("result"):find("PUBLIC.PRIMARY_KEY", 1, true), "explain, readable", T.text("result"))
run("select 'alter user sa set password', 1")
T.choices = { 1 }
vim.api.nvim_set_current_win(T.sql_win)
vim.cmd("DatabaseHistory")
check(vim.api.nvim_buf_get_lines(0, -2, -1, false)[1] == "select * from orders;", "history, without what mentions passwords", vim.api.nvim_buf_get_lines(0, 0, -1, false))
local keys = vim.tbl_keys(vim.json.decode(table.concat(vim.fn.readfile(T.root .. "/.java-analyzer/database/history.json")))[1])
table.sort(keys)
check(vim.deep_equal(keys, { "source", "sql", "time" }), "and without results", keys)

-- in-memory, SQLite, read-only
database.activate(ctx, "memory")
run("select 1")
check(T.noted("only exists inside the running application"), "an in-memory database is not opened")
database.activate(ctx, "lite")
T.confirms = { 1 }
run("create table t (id integer primary key, v); insert into t values (1, 'a'), (2, null), (3, x'01'); select * from t")
check(T.row("result", "0x01") and T.row("result", "<null>"), "SQLite works", T.text("result"))
run("select v form t")
check(mark().col == 14 or mark().col == 9, "SQLite error position", mark())
vim.api.nvim_buf_set_lines(vim.api.nvim_win_get_buf(T.sql_win), 0, -1, false, { "with recursive c(x) as (select 1 union all select x + 1 from c) select count(*) from c" })
vim.api.nvim_set_current_win(T.sql_win)
vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
vim.wait(500)
vim.api.nvim_feedkeys(vim.keycode("<C-c>"), "xt", false)
T.idle()
check(T.winbar("result"):find("Cancelled"), "SQLite cancels too", T.winbar("result"))
T.notes = {}
database.activate(ctx, "live lite")
run("select * from t")
check(T.winbar("result"):find("read%-only"), "read-only is visible", T.winbar("result"))
run("select 1; insert into t values (4, 'b')")
check(T.noted("is read-only, not run"), "a change is refused")
local live, refused = database.connection(ctx), nil
live.client:request("run", { "insert into t values (4, 'b')", 0, 0, 0, 0 }, function(r) refused = r.error end)
check(wait(function() return refused end, 3000) and refused:find("readonly"), "by the database as well", refused)
T.confirms = { 1 }
T.press("result", "R")
wait(function() return not live.read_only end, 3000)
run("insert into t values (4, 'b')")
check(T.text("result") == "1 row affected", "until switched off for the session", T.text("result"))

-- the password
database.activate(ctx, "shop")
check(#T.files_with(T.root, PASSWORD) == 0, "the password is in no file", T.files_with(T.root, PASSWORD))
local function helpers() return #vim.split(vim.system({ "pgrep", "-P", tostring(vim.uv.os_getpid()), "-f", "NvimDatabaseHelper" }, { text = true }):wait().stdout, "\n", { trimempty = true }) end
check(helpers() == 3, "a process per connection", helpers())
database.disconnect(ctx, "lite")
check(wait(function() return helpers() == 2 end, 5000), "disconnecting ends it", helpers())
T.secrets = { "wrong" }
database.disconnect(ctx, "shop")
ctx.passwords.shop = nil
T.notes = {}
run("select 1")
local ok, all = T.noted("Cannot connect to shop")
check(ok and not all:find("wrong[^ ]*pass") and not ctx.passwords.shop, "a wrong password is reported and forgotten", all)
vim.api.nvim_exec_autocmds("VimLeavePre", {})
check(helpers() == 0, "nothing is left on exit", helpers())
T.done()
