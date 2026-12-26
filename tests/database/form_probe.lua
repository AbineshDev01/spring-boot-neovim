-- The data source dialog: settings from the project's configuration, changes
-- on top of them, and ${VARIABLES}, with the real language server.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local PASSWORD = "Qp7-battery-staple"
vim.o.columns, vim.o.lines = 180, 50
vim.env.FORM_DB_USER, vim.env.FORM_DB_PASSWORD, vim.env.FORM_DB_FILE = nil, nil, nil
local resources = T.root .. "/src/main/resources/"
vim.fn.delete(resources .. "application.properties")
vim.fn.writefile(vim.split([[
spring:
  datasource:
    url: jdbc:h2:file:./${FORM_DB_FILE:shop}
    username: ${FORM_DB_USER}
    password: ${FORM_DB_PASSWORD}
  data:
    redis:
      host: ${CACHE_HOST:cache.local}
      database: 2
app:
  reports-datasource:
    jdbc-url: jdbc:sqlite:reports.db
  documents:
    uri: mongodb://ignored]], "\n"), resources .. "application.yml")
vim.fn.writefile(vim.split([[
spring:
  datasource:
    url: jdbc:h2:file:./production
    username: boss
    password: literal-secret]], "\n"), resources .. "application-prod.yml")
vim.system({ "git", "init", "-q", T.root }):wait()

vim.cmd("edit " .. T.root .. "/src/main/java/demo/App.java")
assert(wait(function()
  local client = vim.lsp.get_clients({ name = "java_analyzer" })[1]
  local ok, r = pcall(function() return client:request_sync("java-analyzer/springBootMainClasses", {}, 15000) end)
  return ok and r and r.result and #r.result.mainClasses > 0
end, 180000), "server not ready")
vim.wait(1000)
local database = require("config.database")
local ctx = database.context()
local store_file = T.root .. "/.java-analyzer/data-sources.json"
local function stored() return vim.uv.fs_stat(store_file) and vim.json.decode(table.concat(vim.fn.readfile(store_file), "\n")) or {} end
local function lines() return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n") end
local function form(keys, label)
  if label then assert(vim.fn.search("^ \\+" .. label, "w") > 0, "no row " .. label .. " in\n" .. lines()) end
  vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
  vim.wait(1500, function() return false end, 50)
end
-- choices are tables with a label here
vim.ui.select = function(items, opts, callback)
  table.insert(T.asked, opts.prompt)
  local wanted = table.remove(T.choices, 1)
  T.offered = vim.tbl_map(opts.format_item or tostring, items)
  for i, label in ipairs(T.offered) do if wanted and label:find(wanted, 1, true) then return vim.schedule(function() callback(items[i], i) end) end end
  vim.schedule(callback)
end
local input = vim.ui.input
vim.ui.input = function(opts, callback) vim.schedule(function() input(opts, callback) end) end

vim.cmd("Database")
check(wait(function() return T.row("tree", "shop.reports") or T.row("tree", "redis") end), "lists the project's data sources", T.lines("tree"))
check(T.row("tree", "^%s+%S+ shop%s.*FORM_DB_USER is not set"), "says which variable is missing", T.lines("tree"))
check(not T.text("tree"):find("documents"), "not every url is one", T.lines("tree"))
T.press("tree", "e", "^%s+%S+ shop%s")
local text = lines()
check(vim.bo.filetype == "database-source" and text:find("spring.datasource — application.yml:3", 1, true), "e opens the settings", text)
check(text:find("jdbc:h2:file:./${FORM_DB_FILE:shop}  →  jdbc:h2:file:./shop   application.yml:3", 1, true), "as written, as resolved, and where", text)
check(text:find("FORM_DB_FILE +not set, its default is used") and text:find("FORM_DB_USER +not set, <CR> to set it"), "variables and their state", text)
check(#stored() == 0, "looking changes nothing")

-- variables
T.inputs, T.choices = { "sa" }, { "Only until" }
form("<CR>", "FORM_DB_USER")
check(lines():find("${FORM_DB_USER}  →  sa", 1, true) and lines():find("FORM_DB_USER +sa   this session"), "a variable for the session", lines())
T.secrets, T.choices = { PASSWORD }, { "Save in .env and add it to .gitignore" }
form("<CR>", "FORM_DB_PASSWORD")
check(vim.fn.readfile(T.root .. "/.env")[1] == "FORM_DB_PASSWORD=" .. PASSWORD and table.concat(vim.fn.readfile(T.root .. "/.gitignore")):find("/.env", 1, true), "or in .env, which git ignores then")
check(lines():find("FORM_DB_PASSWORD +••••••   %.env") and not lines():find(PASSWORD, 1, true), "secrets are hidden", lines())
form("v")
check(lines():find(PASSWORD, 1, true), "until asked for") form("v")
check(#stored() == 0, "none of it is in data-sources.json", stored())
T.confirms, T.notes = { 1 }, {}
form("t")
check(T.noted("shop: connected to H2"), "t tests the connection", T.notes)
form("o")
check(wait(function() return ctx.connections.shop end, 10000), "o connects", T.notes)
database.disconnect(ctx, "shop")

-- on top of the project
T.press("tree", "e", "^%s+%S+ shop%s")
T.inputs = { "reader" }
form("<CR>", "User")
check(lines():find("User +reader   set here") and stored()[1].link.prefix == "spring.datasource" and stored()[1].user == "reader" and stored()[1].url == nil, "only the change is stored", stored())
form("x", "User")
check(lines():find("${FORM_DB_USER}", 1, true) and stored()[1].user == nil, "x goes back to the project's", lines())
T.inputs = { "jdbc:postgresql://u:" .. PASSWORD .. "@h/x" }
form("<CR>", "URL")
check(T.noted("leave the password out"), "no password in the url")
T.choices, T.inputs = { "Name the variable" }, { PASSWORD }
form("<CR>", "Password")
check(T.noted("Not the name of a variable"), "nor as a variable's name")
T.choices, T.secrets = { "Type it, save it as ${SHOP_PASSWORD}", "Save in .env" }, { "other" }
form("<CR>", "Password")
check(stored()[1].password == "${SHOP_PASSWORD}" and vim.tbl_contains(vim.fn.readfile(T.root .. "/.env"), "SHOP_PASSWORD=other"), "its own password, saved as a variable", stored())
T.choices = { "As in application.yml" }
form("<CR>", "Password")
check(stored()[1].password == nil and lines():find("${FORM_DB_PASSWORD}", 1, true), "and back", stored())
form("q")

-- adding
T.choices = { "[prod]" }
T.press("tree", "a")
vim.wait(2000, function() return vim.bo.filetype == "database-source" end)
vim.wait(300)
text = lines()
if T.offered and table.concat(T.offered, "\n"):find("[prod]", 1, true) then
  check(text:find("spring.datasource [prod] — application-prod.yml:3", 1, true) and text:find("jdbc:h2:file:./production", 1, true), "a data source of another profile", text)
  check(not text:find("literal-secret", 1, true) and text:find("read-only (looks like production)", 1, true), "its password hidden, read-only", text)
  T.choices = { "Nowhere" }
  form("<CR>", "Settings from")
  check(stored()[2].url == "jdbc:h2:file:./production" and stored()[2].password == nil and stored()[2].link == nil and T.noted("password was not copied"), "copied instead of linked", stored())
  form("q")
else
  check(false, "the server can look at other profiles", T.offered)
end
T.choices = { "PostgreSQL" }
T.press("tree", "a")
vim.wait(2000, function() return vim.bo.filetype == "database-source" end)
vim.wait(300)
check(lines():find("jdbc:postgresql://localhost:5432/", 1, true), "a new one from a template", lines())
T.choices = { "spring.datasource — application.yml" }
form("<CR>", "Settings from")
check(lines():find("${FORM_DB_FILE:shop}", 1, true), "linked to the project later", lines())
form("q")
local redis = database.find_source(ctx, "shop.redis") or vim.iter(ctx.sources):find(function(s) return (s.url or ""):find("^redis") end)
check(redis and redis.url == "redis://cache.local:6379/2" and redis.raw.url == "redis://${CACHE_HOST:cache.local}:6379/2", "redis from host and database", redis and redis.raw)
check(#T.files_with(T.root .. "/.java-analyzer", PASSWORD) == 0, "the password is only in .env")
T.done()
