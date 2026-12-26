-- No database: splitting, classifying, parameters, offline schema, completion.
local T = dofile(vim.env.PROBE_COMMON)
local check = T.check
local sql = require("config.database.sql")

local function split(text, dialect)
  return vim.tbl_map(function(s) return s.text end, sql.statements(text, dialect))
end
local function splits(name, text, dialect, expected)
  local got = split(text, dialect)
  check(vim.deep_equal(got, expected), "split: " .. name, got)
end
splits("quotes and comments", "select ';', \"a;b\" -- ;\n; /* ; */ select 2 /* x */;;\n-- only a comment", nil,
  { "select ';', \"a;b\"", "select 2" })
splits("doubled quotes", "select 'it''s; fine'; select 2", nil, { "select 'it''s; fine'", "select 2" })
local body = "create function f() returns trigger as $$\nbegin\n  new.x := 1; return new;\nend;\n$$ language plpgsql"
splits("$$ body", body .. ";\nselect 1", "postgresql", { body, "select 1" })
local tagged = "do $body$ begin perform '$$;'; execute $$ a; b $$; end $body$"
splits("tagged $body$ with $$ inside", tagged .. "; select 2;", "postgresql", { tagged, "select 2" })
splits("nested comments", "/* a /* ; */ ; */ select 1; select 2", "postgresql", { "select 1", "select 2" })
splits("E'' strings", "select E'a\\';b'; select 2", "postgresql", { "select E'a\\';b'", "select 2" })
splits("standard strings keep the backslash", "select 'a\\'; select 2", "postgresql", { "select 'a\\'", "select 2" })
splits("MySQL escapes, # and backticks", "select 'a\\';b', `x;y`; # ; no\nselect 2", "mysql", { "select 'a\\';b', `x;y`", "select 2" })
local trigger = "create trigger t after insert on a begin update b set c = case when 1 then 2 end; delete from x; end"
splits("trigger body", trigger .. ";\nselect 1", "sqlite", { trigger, "select 1" })
splits("$1 is no quote", "select $1; select $2", "postgresql", { "select $1", "select $2" })

local text = "select 1;  \n\nselect\n 2 ;\n\nselect 3"
local function at(offset) return sql.statement_at(text, offset).text end
check(at(3) == "select 1" and at(9) == "select 1" and at(11) == "select 1", "cursor on and right behind a statement")
check(at(13) == "select\n 2" and at(15) == "select\n 2" and at(#text) == "select 3", "cursor before and in the next ones")

local function class(query, dialect) return sql.classify(sql.statements(query, dialect)[1]) end
for _, query in ipairs({ "select 1", "(select 1) union select 2", "with a as (select 1) select * from a",
  "select * from t for update", "explain delete from t", "select t.update from t", "pragma table_info(t)", "values (1)" }) do
  check(class(query).reads and not class(query).danger, "reads: " .. query)
end
for _, query in ipairs({ "insert into t values (1)", "with a as (delete from t where x returning *) select * from a",
  "explain analyze delete from t where a = 1", "select * into copy from t", "pragma journal_mode = wal", "call f()",
  "set role admin", "/*! delete from t where a */ select 1", "select 1 /*!50000 into outfile 'x' */", "vacuum" }) do
  check(not class(query, "mysql").reads, "changes: " .. query)
end
for _, query in ipairs({ "delete from t", "update t set a = (select 1 from b where c)", "drop table t", "truncate t",
  "alter table t drop column a", "with a as (delete from t) select 1 where 1 = 1", "DELETE FROM t -- where" }) do
  check(class(query).danger ~= nil, "asks: " .. query)
end
for _, query in ipairs({ "delete from t where a", "update t set a = 1 where b", "create table t (a int references b on delete cascade)",
  "insert into t values (1) on conflict do update set a = 1", "insert into t values (1)" }) do
  check(class(query).danger == nil, "does not ask: " .. query, class(query))
end

local function bind(query, values)
  local statement = sql.statements(query, "postgresql")[1]
  local labels = vim.tbl_map(function(p) return p.key end, sql.parameters(statement))
  local bound, arguments = sql.bind(statement, values)
  return labels, bound, arguments
end
local labels, bound, arguments = bind("select ':no', a::text, b[1:2] from t where x = :id and y = :id and z in (:ids) -- :no",
  { [":id"] = "7", [":ids"] = "1, 'b,'" })
check(vim.deep_equal(labels, { ":id", ":ids" }), "named parameters", labels)
labels, bound, arguments = bind("select * from t where a = :name and b = ?", { [":name"] = "null", ["? 1"] = "'5'" })
check(bound == "select * from t where a = ?     and b = ?" and vim.deep_equal(arguments, { vim.NIL, "s5" }), "positions and values", { bound, arguments })
labels, bound, arguments = bind("select 1 where 1 in :ids", { [":ids"] = "1,2" })
check(bound == "select 1 where 1 in (?,?)" and #arguments == 2, "a list for IN", bound)
check(#bind("create trigger x as :new.id := 1", {}) == 0, "no parameters in DDL")

local function locate(query, message, position) return (sql.locate(query, message, position)) end
check(locate("select ü, nope", "x", 11) == #"select ü, ", "PostgreSQL's character position", locate("select ü, nope", "x", 11))
check(locate("select a, nope from t", "Unknown column 'nope' in 'field list'") == 10, "MySQL column")
check(locate("select a form t limit", "You have an error in your SQL syntax; right syntax to use near 't limit' at line 1") == 14, "MySQL syntax")

-- schema.sql, written and read back
local schema = require("config.database.schema")
local model = { dialect = "h2", quote = '"', folding = "upper", current = "PUBLIC", schemas = { { name = "PUBLIC", tables = {
  { name = "CUSTOMERS", schema = "PUBLIC", kind = "table", primary = { columns = { "ID" } }, foreign = {}, indexes = {},
    columns = { { name = "ID", type = "BIGINT", not_null = true }, { name = "full name", type = "CHARACTER VARYING(40)" } } },
  { name = "ORDERS", schema = "PUBLIC", kind = "table", primary = { columns = { "ID", "ORDER" } }, indexes = {},
    foreign = { { columns = { "CUSTOMER_ID" }, schema = "PUBLIC", table = "CUSTOMERS", references = { "ID" } } },
    columns = { { name = "ID", type = "BIGINT", not_null = true }, { name = "ORDER", type = "NUMERIC(10,2)", not_null = true },
      { name = "CUSTOMER_ID", type = "BIGINT" } } } } } } }
schema.write(T.root, "my shop", model)
local written = table.concat(vim.fn.readfile(T.root .. "/.java-analyzer/database/schema.sql"), "\n")
check(written == [[
-- live schema: my shop
create table PUBLIC.CUSTOMERS (
  ID BIGINT not null,
  "full name" CHARACTER VARYING(40),
  primary key (ID)
);
create table PUBLIC.ORDERS (
  ID BIGINT not null,
  "ORDER" NUMERIC(10,2) not null,
  CUSTOMER_ID BIGINT,
  primary key (ID, "ORDER"),
  foreign key (CUSTOMER_ID) references PUBLIC.CUSTOMERS(ID)
);]], "schema.sql", written)
check(vim.fn.readfile(T.root .. "/.java-analyzer/.gitignore")[1] == "*", "the folder ignores itself")
local offline = schema.offline(T.root)
local orders = schema.find_table(offline, "orders")
check(orders and orders.columns[2].name == "ORDER" and orders.columns[2].type == "NUMERIC(10,2)" and orders.columns[2].not_null
  and orders.foreign[1].table == "CUSTOMERS" and #orders.primary.columns == 2, "read back offline", orders)

-- completion
local items = require("config.database.completion").items
local function complete(query, m)
  local offset = query:find("|", 1, true) - 1
  local labels = {}
  for _, item in ipairs(items(m or offline, (query:gsub("|", "", 1)), offset)) do labels[item.insertText] = item end
  return labels
end
local got = complete("select * from |")
check(got.CUSTOMERS and got.ORDERS and got.PUBLIC and not got.ID and not got.select, "tables after from", vim.tbl_keys(got))
check(complete("insert into OR|").ORDERS and complete("update |").ORDERS and complete("select 1 from a, |").ORDERS, "tables after into, update and a comma")
got = complete("select | from customers c")
check(got.ID and got['"full name"'] and got.c and got.where and not got.CUSTOMER_ID, "columns of the statement's tables, before from", vim.tbl_keys(got))
got = complete("select 1 from customers c join orders o on o.|; select 2")
check(got.CUSTOMER_ID and not got['"full name"'] and not got.select, "alias.", vim.tbl_keys(got))
got = complete("select orders.cu| from orders")
check(got.CUSTOMER_ID, "table.")
check(complete("select * from public.|").ORDERS, "schema.")
got = complete("select * from customers c join orders o on |")
check(got["o.CUSTOMER_ID = c.ID"], "join condition from the foreign key", vim.tbl_keys(got))
got = complete("select * from orders o join customers on |")
check(got["o.CUSTOMER_ID = customers.ID"], "and the other way round", vim.tbl_keys(got))
check(next(complete("select 'from |' from orders")) == nil and next(complete("select 1 -- from |")) == nil, "nothing in strings and comments")
got = complete("select 1 from orders; |")
check(got.select and not got.CUSTOMER_ID, "a new statement starts empty")
check(complete("select * from customers where id = 1 AN|").AND, "upper case when typed so")

-- names
local sources = require("config.database.sources")
for name, expected in pairs({ prod = true, ["shop-production"] = true, ["live-eu"] = true, ["product-service"] = false, delivery = false, local_dev = false, preprod2 = true }) do
  check(sources.is_production({ name = name }) == expected, "production? " .. name)
end
check(sources.is_production({ name = "shop", profiles = { "eu", "prod" } }), "by profile")
check(sources.shown_url("jdbc:postgresql://u:pw@db/x?password=pw") == "jdbc:postgresql://db/x", "no secrets in a shown url", sources.shown_url("jdbc:postgresql://u:pw@db/x?password=pw"))
T.done()
