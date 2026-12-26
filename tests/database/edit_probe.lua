-- The database window and editing table data, on H2 and SQLite files.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
vim.o.columns, vim.o.lines = 180, 50
local database = require("config.database")
local grid = require("config.database.grid")
local sources = require("config.database.sources")
sources.store(T.root, nil, { name = "shop", url = "jdbc:h2:file:./shop", readOnly = false })
sources.store(T.root, nil, { name = "lite", url = "jdbc:sqlite:lite.db", readOnly = false })
vim.cmd("edit " .. T.root .. "/pom.xml")
local code_win = vim.api.nvim_get_current_win()

vim.cmd("Database")
check(T.win("tree") == vim.api.nvim_get_current_win() and vim.api.nvim_win_get_position(0)[2] == 0, "opens on the left")
check(T.row("tree", "shop") and T.row("tree", "lite") and T.row("tree", "open a Java file"), "lists the sources", T.lines("tree"))
T.confirms = { 1 }
T.press("tree", "<CR>", "shop")
check(wait(function() return T.row("tree", "PUBLIC") end), "connects and shows the schema", T.lines("tree"))
check(not T.row("tree", "INFORMATION_SCHEMA"), "without the system's")
local ctx = database.context()
local shop = database.connection(ctx)
T.quiet(shop, [[create table "Order Items" (id bigint, pos int, note varchar(100), "Weird ""Name" int, amount numeric(10,2) default 1.5 not null, at timestamp, data json, primary key (id, pos))]])
T.quiet(shop, [[insert into "Order Items" values (1, 1, 'first', null, 1, timestamp '2026-01-02 03:04:05', null), (1, 2, '', 5, 2, null, null), (2, 1, null, 7, 3, null, null)]])
T.quiet(shop, "create table parts (id bigint primary key, item bigint, pos int, foreign key (item, pos) references \"Order Items\"(id, pos))")
T.quiet(shop, "create index parts_pos on parts(pos)")
T.quiet(shop, "create table loose (a int)")
T.quiet(shop, "insert into loose select x from system_range(1, 700)")
T.quiet(shop, "create view v as select * from loose")
T.quiet(shop, "create schema other")
T.quiet(shop, "create table other.elsewhere (id int primary key)")
T.press("tree", "r", "PUBLIC")
check(wait(function() return T.row("tree", "PARTS") and T.row("tree", "OTHER  1") end), "r refreshes, the current schema is open", T.lines("tree"))
T.press("tree", "l", "PARTS")
wait(function() return T.row("tree", "PARTS_POS") end, 5000)
check(T.row("tree", "\u{f084} ID  BIGINT$") and T.row("tree", "\u{f0c1} ITEM  BIGINT%?$"), "columns with key and nullable marks", T.lines("tree"))
check(T.row("tree", "primary key %(ID%)") and T.row("tree", "%(ITEM, POS%) → Order Items%(ID, POS%)") and T.row("tree", "PARTS_POS %(POS%)$"), "keys and indexes", T.lines("tree"))
T.press("tree", "y", "PARTS$")
check(vim.fn.getreg('"') == "PARTS", "y copies the name")
T.press("tree", "h", "PARTS$")
check(not T.row("tree", "PARTS_POS"), "h collapses")
T.press("tree", "D", "Order Items")
local ddl = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
check(ddl:find('create table PUBLIC."Order Items" (', 1, true) and ddl:find('"Weird ""Name" INTEGER,', 1, true) and ddl:find("AMOUNT NUMERIC(10,2) default 1.5 not null", 1, true)
  and ddl:find("primary key (ID, POS)", 1, true), "D shows the DDL", ddl)
vim.api.nvim_feedkeys("q", "xt", false)
T.inputs = { "ELSE" }
T.press("tree", "/")
check(T.row("tree", "ELSEWHERE") and not T.row("tree", "PARTS"), "/ filters", T.lines("tree"))
T.inputs = { "" }
T.press("tree", "/")
check(T.row("tree", "PARTS"), "and stops")
T.press("tree", "s", "OTHER")
check(wait(function() return shop.model.current == "OTHER" and shop.loaded end, 5000), "s changes the current schema")
T.press("tree", "s", "PUBLIC")
wait(function() return shop.model.current == "PUBLIC" and shop.loaded end, 5000)

-- table data
T.press("tree", "<CR>", "LOOSE$")
wait(function() return T.win("result") ~= -1 end) T.idle()
check(#T.lines("result") == 501 and vim.api.nvim_get_current_win() == T.win("result"), "<CR> opens the data", #T.lines("result"))
T.press("result", "s") T.idle()
T.press("result", "s") T.idle()
check(T.lines("result")[2]:find("700"), "sorting a table goes through the server", T.lines("result")[2])
T.inputs = { "a % 100 = 7 -- comment" }
T.press("result", "f") T.idle()
check(#T.lines("result") == 8 and T.winbar("result"):find("where a % 100 = 7", 1, true), "filter", T.winbar("result"))
T.inputs = { "a = 1); delete from loose; --" }
T.press("result", "f") T.idle()
check(T.noted("Not a condition") and #T.lines("result") == 8, "a filter cannot be another statement")
T.press("result", "i")
check(T.noted("no primary key"), "not editable without a primary key")
T.press("tree", "<CR>", "\u{f06e} V") T.idle()
T.press("result", "i")
check(T.noted("is a view"), "nor is a view")

-- editing
local function type_value(text)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(text, "\n"))
  vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "xt", false)
end
local function open_items()
  T.press("tree", "<CR>", "Order Items$") vim.wait(50) T.idle()
end
local function submit()
  T.press("result", "W")
  local shown = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
  vim.wait(200) T.idle()
  return shown
end
local function rows() return T.quiet(shop, 'select * from "Order Items" order by id, pos').rows end
open_items()
T.press("result", "i", "first", "first")
check(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "first", "i edits the value")
type_value("it's\nnew")
check(T.row("result", "it's↵new") and T.winbar("result"):find("1 pending", 1, true) and rows()[1][3] == "first", "pending, not written yet", T.winbar("result"))
T.press("result", "N", "it's", "2026")
T.press("result", "i", "^  1 │   2", "5")
type_value("6")
T.press("result", "dd", "^  2 │   1")
T.press("result", "o")
T.press("result", "i") type_value("3")
T.press("result", "i", "<default>.*<default>", "<default>") type_value("9")
local marks = vim.api.nvim_buf_get_extmarks(T.buf("result"), vim.api.nvim_get_namespaces()["database-grid"], 0, -1, { details = true })
local groups = {}
for _, mark in ipairs(marks) do local g = mark[4].line_hl_group or mark[4].hl_group groups[g] = (groups[g] or 0) + 1 end
check(groups.DiffChange == 3 and groups.DiffDelete == 1 and groups.DiffAdd == 1, "changes are highlighted", groups)
T.confirms = { 2 }
T.press("result", "s")
check(T.asked[#T.asked]:find("4 pending changes", 1, true), "sorting would drop them, so it asks")
local shown = submit()
check(vim.deep_equal(shown, {
  [[update "Order Items" set NOTE = 'it''s]], [[new', AT = null where ID = 1 and POS = 1;]],
  [[update "Order Items" set "Weird ""Name" = 6 where ID = 1 and POS = 2;]],
  [[delete from "Order Items" where ID = 2 and POS = 1;]],
  [[insert into "Order Items" (ID, POS) values (3, 9);]],
}), "W shows the exact SQL", shown)
local after = rows()
check(#after == 3 and after[1][3] == "it's\nnew" and after[1][6] == vim.NIL and after[2][4] == "6" and after[2][3] == "" and after[3][1] == "3" and after[3][5] == "1.50", "and submits it", after)
check(not T.winbar("result"):find("pending"), "nothing is pending then")
T.press("result", "i", "^  1 │   1", "<null>") type_value("8")
T.press("result", "u")
check(not T.winbar("result"):find("pending") and T.row("result", "^  1 │   1.*<null>"), "u drops the changes")
T.press("result", "i", "^  1 │   1", "it's")
vim.api.nvim_feedkeys(vim.keycode("q"), "xt", false)
check(not T.winbar("result"):find("pending"), "q leaves the value alone")

-- somebody else was faster
T.press("result", "i", "^  1 │   1", "it's") type_value("mine")
T.press("result", "i", "^  1 │   2", "6") type_value("66")
T.quiet(shop, 'delete from "Order Items" where id = 1 and pos = 2')
T.notes = {}
submit()
check(T.noted("Nothing was changed: Change 2 matches 0 rows"), "a row deleted meanwhile is a conflict")
check(rows()[1][3] == "it's\nnew" and T.winbar("result"):find("2 pending", 1, true), "everything is rolled back, the changes stay", rows()[1])
check(shop.client:request("commit", {}, function() end) and T.quiet(shop, "select 1"), "auto-commit is back on")
T.press("result", "u")
T.press("result", "i", "^  1 │   1", "it's") type_value(("x"):rep(101))
T.notes = {}
submit()
check(T.noted("Value too long"), "the database's own errors are shown")
T.press("result", "u")

-- json, manual commit, read-only
vim.api.nvim_win_set_cursor(T.win("result"), { 2, #T.lines("result")[2] - 2 })
T.press("result", "i") type_value('{"a": 1}')
check(submit()[1]:find("format json", 1, true) and rows()[1][7] == '{"a": 1}' or rows()[1][7] == '{"a":1}', "JSON stays JSON", rows()[1])
T.press("result", "t")
wait(function() return shop.manual end, 3000)
T.press("result", "i", "^  1 │   1", "it's") type_value("tx")
submit()
check(shop.dirty and rows()[1][3] == "tx", "submitted but not committed")
T.press("result", "i", "^  3 │", "1.50") type_value("none")
T.notes = {}
submit()
check(T.noted("Nothing was changed") and rows()[1][3] == "tx", "a failure keeps what the transaction had")
T.press("result", "u")
T.press("result", "U")
wait(function() return not shop.dirty end, 3000)
check(rows()[1][3] == "it's\nnew", "rolled back")
T.press("tree", "t", "shop")
wait(function() return not shop.manual end, 3000)
T.press("tree", "R", "shop")
check(wait(function() return shop.read_only and T.row("tree", "shop  read%-only") end, 3000), "R in the tree", T.lines("tree"))
T.press("result", "i")
check(T.noted("is read-only"), "no editing when read-only")

-- SQLite: values have types, not columns
T.confirms = { 1 }
T.press("tree", "<CR>", "lite")
wait(function() local c = database.connection(ctx) return c and c.name == "lite" and c.loaded end)
local lite = database.connection(ctx)
T.quiet(lite, "create table t (id integer primary key, n integer, r numeric, s text)")
T.quiet(lite, "insert into t values (1, 5, 1.5, 'a')")
T.press("tree", "r", "lite")
wait(function() return T.row("tree", " t$") end)
T.press("tree", "<CR>", " t$") vim.wait(50) T.idle()
T.press("result", "i", "^  1", "5") type_value("6")
T.press("result", "i", "^  1", "1.5") type_value("2.5")
T.press("result", "i", "^  1", "a") type_value("7")
submit()
local types = T.quiet(lite, "select typeof(n), typeof(r), typeof(s), n, r, s from t").rows[1]
check(vim.deep_equal(types, { "integer", "real", "text", "6", "2.5", "7" }), "types survive an edit in SQLite", types)

-- the window
T.confirms = { 1 }
T.press("tree", "x", "lite")
check(wait(function() return not T.row("tree", "lite") end, 3000) and not table.concat(vim.fn.readfile(T.root .. "/.java-analyzer/data-sources.json")):find("lite"), "x deletes the source")
T.press("tree", "e", "shop")
local function form(keys, label)
  if label then vim.fn.search("^ " .. label) end
  vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
  vim.wait(50)
end
T.inputs = { "shop2" }
form("<CR>", "Name")
wait(function() return T.row("tree", "shop2") end, 5000)
form("<CR>", "Access")
form("q")
check(T.row("tree", "shop2") and not database.connection(ctx), "e edits it", T.lines("tree"))
T.press("tree", "<CR>", "shop2")
check(wait(function() local c = database.connection(ctx) return c and c.read_only end), "opened as edited")
T.press("tree", "d", "shop2")
check(wait(function() return not database.connection(ctx) end, 5000), "d disconnects")
require("config.spring_run.panel").show()
vim.api.nvim_set_current_win(code_win)
vim.cmd("Database") vim.cmd("Database")
check(T.win("tree") ~= -1, "toggles")
T.press("tree", "q")
check(T.win("tree") == -1, "q closes")
T.done()
