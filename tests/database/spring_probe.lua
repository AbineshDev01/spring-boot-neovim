-- Data sources from the application's properties, and queries from Java code,
-- with the language server running. Its springEnvironment answer is scripted.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local PASSWORD = "Qp7-battery-staple"
vim.o.columns, vim.o.lines = 180, 50
local lsp = require("config.spring_run.lsp")
local properties, profiles, params_seen = {}, {}, nil
local request = lsp.request
lsp.request = function(method, params, callback, root)
  if method == "java-analyzer/springEnvironment" then
    params_seen = params
    callback(nil, { module = "shop", activeProfiles = profiles, properties = vim.tbl_map(function(p)
      return { key = p[1], value = p[2], source = "application.properties", secret = p[1]:find("password") ~= nil }
    end, properties) })
    return
  end
  return request(method, params, callback, root)
end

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

properties = {
  { "spring.datasource.url", "jdbc:h2:file:./data/shop" }, { "spring.datasource.username", "sa" },
  { "spring.datasource.password", "${SHOP_DB_PASSWORD}" }, { "spring.datasource.driver-class-name", "org.h2.Driver" },
  { "spring.datasource.hikari.maximum-pool-size", "5" },
  { "spring.datasource.reporting.jdbc-url", "jdbc:postgresql://${DB_HOST:localhost}/r" }, { "spring.datasource.reporting.username", "r" },
}
profiles = { "dev" }
local found = list()
check(#found == 2 and found[1].name == "shop" and found[2].name == "shop.reporting" and found[1].driver == "org.h2.Driver", "main and named data source", found)
check(params_seen.prefix == "spring.datasource" and params_seen.uri:find("App.java$"), "asked for the application", params_seen)
check(sources.resolve(T.root, found[2], found[2].url) == "jdbc:postgresql://localhost/r", "defaults of placeholders")
properties = { { "spring.datasource.hikari.jdbc-url", "jdbc:h2:./x" }, { "spring.datasource.hikari.username", "h" }, { "spring.datasource.password" } }
found = list()
check(#found == 1 and found[1].url == "jdbc:h2:./x" and found[1].user == "h" and found[1].ask_password, "hikari properties, a password without value is asked for", found)

-- connecting: the password is a variable of the run configuration
local env_file = require("config.spring_run.env_file")
env_file.write_private(T.root .. "/shop.env", "SHOP_DB_PASSWORD=" .. PASSWORD .. "\n")
vim.fn.mkdir(T.root .. "/.java-analyzer", "p")
vim.fn.writefile({ '[{"name":"App","mainClass":"demo.App","module":"shop","envFile":"shop.env","workingDirectory":"run"}]' }, T.root .. "/.java-analyzer/run-configs.json")
vim.fn.mkdir(T.root .. "/run")
properties = { { "spring.datasource.url", "jdbc:h2:file:./data/shop" }, { "spring.datasource.username", "sa" }, { "spring.datasource.password", "${SHOP_DB_PASSWORD}" } }
T.confirms = { 1 }
local connection
database.with_connection(ctx, function(c) connection = c end)
check(wait(function() return connection end), "connects without asking for the password", T.notes)
check(T.asked[#T.asked]:find(T.root .. "/run/data/shop.mv.db", 1, true), "in the working directory of the run configuration", T.asked)
check(vim.system({ "pgrep", "-af", "NvimDatabaseHelper" }, { text = true }):wait().stdout:find("h2%-2%.3%.232%.jar"), "with the project's driver")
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

-- another profile
database.disconnect(ctx, "shop")
profiles = { "prod" }
T.notes = {}
connection = nil
database.with_connection(ctx, function(c) connection = c end)
check(wait(function() return connection end) and connection.read_only and T.noted("looks like production"), "a production profile opens read-only")
vim.cmd("Database")
check(wait(function() return T.row("tree", "shop  Spring prod  read%-only") end, 5000), "and says so", T.lines("tree"))
check(vim.deep_equal(T.files_with(T.root, PASSWORD), { "shop.env" }), "the password is only where it was", T.files_with(T.root, PASSWORD))
database.disconnect(ctx, "shop")
properties = { { "spring.datasource.url", "jdbc:h2:mem:shop" } }
T.notes = {}
database.with_connection(ctx, function() end)
check(T.noted("only exists inside the running application"), "in-memory H2 is explained")

-- without the scripted answer: a server that does not know the request
lsp.request = request
T.notes = {}
database.refresh_sources(ctx)
vim.wait(3000)
print("server: " .. table.concat(T.notes, " / ") .. " hint: " .. tostring(ctx.hint) .. " sources: " .. #ctx.sources)
T.done()
