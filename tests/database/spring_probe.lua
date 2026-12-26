-- Data sources from the application's properties, and queries from Java code,
-- with the real language server (SPRING_ANALYZER).
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local PASSWORD = "Qp7-battery-staple"
vim.o.columns, vim.o.lines = 180, 50
vim.env.DB_SHELL_NAME = "from_shell"
local lsp = require("config.spring_run.lsp")
local environment = require("config.spring_run.environment")
local resources = T.root .. "/src/main/resources/"

-- the password is a variable of the run configuration, in its env file
vim.fn.mkdir(T.root .. "/.java-analyzer", "p")
vim.fn.mkdir(T.root .. "/run")
vim.fn.writefile({ "SHOP_DB_PASSWORD=" .. PASSWORD }, T.root .. "/shop.env")
vim.fn.writefile({ '[{"name":"App","mainClass":"demo.App","module":"shop","envFile":"shop.env","workingDirectory":"run"}]' }, T.root .. "/.java-analyzer/run-configs.json")

local java = T.root .. "/src/main/java/demo/"
vim.cmd("edit " .. java .. "OrderItemRepository.java")
T.sql_win = vim.api.nvim_get_current_win()
assert(wait(function()
  local client = vim.lsp.get_clients({ name = "java_analyzer" })[1]
  local ok, r = pcall(function() return client:request_sync("java-analyzer/springBootMainClasses", {}, 15000) end)
  return ok and r and r.result and #r.result.mainClasses > 0
end, 180000), "server not ready")
vim.wait(1000)
T.notes = {}

local database = require("config.database")
local sources = require("config.database.sources")
local ctx = database.context()
local function list()
  local result
  sources.list(T.root, function(found) result = found end)
  wait(function() return result ~= nil end)
  return result
end

local found = list()
check(#found == 1 and found[1].name == "shop" and found[1].url == "jdbc:h2:file:./data/shop" and found[1].user == "sa", "the application's data source", found)
check(found[1].password == PASSWORD, "its password comes from the env file, through the server")

T.confirms = { 1 }
local connection
database.with_connection(ctx, function(c) connection = c end)
check(wait(function() return connection end), "connects without asking for the password", T.notes)
check(T.asked[#T.asked]:find(T.root .. "/run/data/shop.mv.db", 1, true), "in the working directory of the run configuration", T.asked)
check(vim.system({ "ps", "axww" }, { text = true }):wait().stdout:find("h2%-2%.3%.232%.jar"), "with the project's driver")
T.quiet(connection, "create table order_item (id bigint primary key, product_name varchar(40))")
T.quiet(connection, "create table customers (id bigint primary key)")
T.quiet(connection, "insert into order_item values (1, 'pen'), (2, 'ink'), (3, 'it''s \"x\"')")
database.refresh_schema(ctx, connection)
wait(function() return connection.loaded and #connection.model.schemas[1].tables == 2 end)
check(vim.fn.readfile(T.root .. "/.java-analyzer/database/schema.sql")[1] == "-- live schema: shop", "schema.sql")

-- @Query
local function at(pattern, command)
  vim.api.nvim_set_current_win(T.sql_win)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  assert(vim.fn.search(pattern) > 0, pattern)
  T.notes = {}
  vim.cmd(command)
  vim.wait(300)
  T.idle()
end
T.inputs = { "1, 2, 3" }
at("product_name <>", "DatabaseRunQuery")
check(#T.lines("result") == 3 and T.row("result", "pen"), "a text block, with a list parameter", T.lines("result"))
T.inputs = { "1" }
at("long concatenated", "DatabaseRunQuery")
check(T.lines("result")[2] == "     2 ", "concatenated literals, from the method", T.lines("result"))
at("jpql", "DatabaseRunQuery")
check(T.noted("This is JPQL"), "JPQL is refused")
at("Constants", "DatabaseRunQuery")
check(T.noted("Constants"), "so is what is not a literal")
at("import java", "DatabaseRunQuery")
check(T.noted("No @Query"), "and nothing")

-- the server checks queries against the schema
local repository = vim.api.nvim_get_current_buf()
local client = lsp.client(T.root)
local function warnings(line)
  vim.api.nvim_buf_set_lines(repository, -2, -1, false, { line, "    List<OrderItem> checked();", "}" })
  local function messages()
    local all = {}
    for _, item in ipairs(vim.diagnostic.get(repository)) do
      if tostring(item.code):find("unknown%-") then table.insert(all, item.message) end
    end
    return table.concat(all, "\n")
  end
  vim.wait(2500)
  local text = messages()
  vim.api.nvim_buf_set_lines(repository, -4, -1, false, { "}" })
  return text
end
local WRONG = '    @Query(value = "select o.id, o.colour from order_item o", nativeQuery = true)'
local RIGHT = '    @Query(value = "select o.id, o.product_name from order_item o", nativeQuery = true)'
check(warnings(WRONG):find("colour"), "a wrong column in a native @Query gets a warning", warnings(WRONG))
check(warnings(RIGHT) == "", "the right one does not", warnings(RIGHT))
T.quiet(connection, "alter table order_item add colour varchar(10)")
database.refresh_schema(ctx, connection)
wait(function() return table.concat(vim.fn.readfile(T.root .. "/.java-analyzer/database/schema.sql")):find("COLOUR") end)
check(warnings(WRONG) == "", "nor does the wrong one once the column exists", warnings(WRONG))

-- a second data source does not mix with it
sources.store(T.root, nil, { name = "second", url = "jdbc:sqlite:second.db", readOnly = false })
T.confirms = { 1 }
local second
database.activate(ctx, "second")
check(database.model(ctx) == nil, "completion does not offer one source's tables for another")
database.connect(ctx, "second", function(c) second = c end)
wait(function() return second and second.loaded end)
T.quiet(second, "create table only_second (id integer primary key)")
database.refresh_schema(ctx, second)
local function written() return table.concat(vim.fn.readfile(T.root .. "/.java-analyzer/database/schema.sql"), "\n") end
check(wait(function() return written():find("only_second") end, 5000) and written():find("^%-%- live schema: second\n") and not written():find("ORDER_ITEM"), "schema.sql has the active source only", written())
database.refresh_schema(ctx, connection)
vim.wait(500)
check(not written():find("ORDER_ITEM"), "refreshing the other one leaves it alone")
check(warnings(RIGHT):find("order_item"), "the server follows: the table is unknown now", warnings(RIGHT))
database.activate(ctx, "shop")
check(written():find("^%-%- live schema: shop\n") and not written():find("only_second"), "and back", written())
check(warnings(RIGHT) == "", "for the server as well", warnings(RIGHT))
database.disconnect(ctx, "second")
sources.store(T.root, "second", nil)
vim.cmd("silent! edit!")

-- @Entity
vim.api.nvim_set_current_win(T.sql_win)
vim.cmd("edit " .. java .. "OrderItem.java")
at("productName", "DatabaseTable")
check(T.text("result"):find("PRODUCT_NAME") and #T.lines("result") == 4, "the table of an entity, in snake case", T.lines("result"))
at("@Table", "DatabaseTable")
check(T.winbar("result"):find("CUSTOMERS") and #T.lines("result") == 1, "and by @Table", T.winbar("result"))

-- the bottom area is shared
require("config.spring_run.panel").begin(T.root, { name = "App" }, function() end)
check(T.win("result") == -1, "the run window replaces the results")
vim.cmd("DatabaseResults")
check(T.win("result") ~= -1 and vim.fn.bufwinid("java-analyzer-run://" .. T.root .. "/App") == -1, "and the other way round")

-- another profile, and properties in other places
vim.fn.writefile({ "spring.datasource.hikari.jdbc-url=jdbc:h2:file:./data/shop", "spring.datasource.hikari.username=sa", "spring.datasource.password=${NOT_SET_ANYWHERE}",
  "spring.datasource.reporting.jdbc-url=jdbc:postgresql://${DB_HOST:localhost}/${DB_SHELL_NAME}", "spring.datasource.reporting.username=r" }, resources .. "application-prod.properties")
vim.fn.writefile({ "spring.datasource.reporting.username=r" }, resources .. "application.properties")
client:notify("workspace/didChangeWatchedFiles", { changes = {
  { uri = vim.uri_from_fname(resources .. "application-prod.properties"), type = 1 }, { uri = vim.uri_from_fname(resources .. "application.properties"), type = 2 } } })
environment.use_profiles(T.root, { "prod" })
check(wait(function() found = list() return #found == 2 end, 10000), "a named data source of a profile", found)
table.sort(found, function(a, b) return a.name < b.name end)
check(found[2] and found[2].name == "shop.reporting" and found[2].url == "jdbc:postgresql://localhost/from_shell" and found[2].user == "r", "placeholders with a default and from the shell", found)
check(found[1].url == "jdbc:h2:file:./data/shop" and found[1].user == "sa" and found[1].profiles[1] == "prod", "hikari properties", found[1])
vim.cmd("Database")
database.refresh_sources(ctx)
check(wait(function() return T.row("tree", "shop .*configuration changed, reconnect") end, 5000), "a connection from before says so", T.lines("tree"))
database.disconnect(ctx, "shop")
T.notes, T.secrets = {}, { PASSWORD }
connection = nil
database.connect(ctx, "shop", function(c) connection = c end)
check(wait(function() return connection end) and #T.secrets == 0, "a password that cannot be resolved is asked for", T.notes)
check(connection.read_only and T.noted("looks like production"), "a production profile opens read-only")
check(wait(function() return T.row("tree", "shop  Spring prod  read%-only") end, 5000), "and says so", T.lines("tree"))
check(vim.deep_equal(T.files_with(T.root, PASSWORD), { "shop.env" }), "the password is only where it was", T.files_with(T.root, PASSWORD))
database.disconnect(ctx, "shop")
vim.fn.writefile({ "spring.datasource.url=jdbc:h2:mem:shop" }, resources .. "application-prod.properties")
client:notify("workspace/didChangeWatchedFiles", { changes = { { uri = vim.uri_from_fname(resources .. "application-prod.properties"), type = 2 } } })
wait(function() local first = list()[1] return first and first.url:find("mem") end, 10000)
T.notes = {}
database.connect(ctx, "shop", function() end)
check(T.noted("only exists inside the running application"), "in-memory H2 is explained", T.notes)
T.done()
