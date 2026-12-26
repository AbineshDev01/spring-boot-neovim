-- Which value of a property wins: profiles, run configurations, the picker's
-- rows, hover, and the values of the running application.
local root = assert(vim.env.PROBE_ROOT, "run through run.sh")
local port = vim.env.PROBE_PORT
local app = root .. "/src/main/java/demo/App.java"
local resources = root .. "/src/main/resources"
local n, bad = 0, 0
local function check(ok, name, extra)
  n = n + 1
  if not ok then bad = bad + 1 end
  print((ok and "PASS " or "FAIL ") .. name .. ((not ok and extra ~= nil) and ("  -- " .. vim.inspect(extra)) or ""))
end
vim.o.columns, vim.o.lines = 180, 60
vim.env.PROBE_SHELL_PASSWORD = "from-shell"

local pom = table.concat(vim.fn.readfile(root .. "/pom.xml"), "\n")
local web = "<dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-%s</artifactId></dependency>"
pom = pom:gsub(vim.pesc(web:format("web")), function(found) return found .. web:format("actuator") end)
assert(pom:find("actuator"))
vim.fn.writefile(vim.split(pom, "\n"), root .. "/pom.xml")
vim.fn.delete(resources .. "/application.properties")
local base = {
  "server:", "  port: " .. port, "spring:", "  profiles:", "    active: dev",
  "app:", "  name: base", "  greeting: hello ${app.name}", "  password: ${PROBE_SHELL_PASSWORD}", "  only-base: 1.10",
}
vim.fn.writefile(base, resources .. "/application.yml")
vim.fn.delete(resources .. "/application-dev.properties")
vim.fn.writefile({ "app:", "  name: dev" }, resources .. "/application-dev.yml")
vim.fn.writefile({ "app:", "  name: prod", "  prodOnly: yes" }, resources .. "/application-prod.yml")
vim.fn.writefile({ "APP_NAME=from-env-file" }, root .. "/.env")

-- the fixture throws when it gets arguments
local source = table.concat(vim.fn.readfile(app), "\n")
vim.fn.writefile(vim.split((source:gsub("args.length > 0", "false")), "\n"), app)

local store = require("config.spring_run.store")
vim.lsp.config("java_analyzer", { init_options = { downloadSources = false } }) -- no network
vim.cmd("edit " .. app)
local client
assert(vim.wait(180000, function()
  client = vim.lsp.get_clients({ name = "java_analyzer" })[1]
  if not client then return false end
  local ok, r = pcall(function() return client:request_sync("java-analyzer/springBootMainClasses", {}, 15000) end)
  return ok and r and r.result and #r.result.mainClasses > 0
end, 500), "server not ready")

local environment = require("config.spring_run.environment")
local view = require("config.spring_run.config_view")
local live_config = require("config.spring_run.live_config")
local picks, notes = {}, {}
Snacks.picker.pick = function(opts) table.insert(picks, opts) end
vim.notify = function(msg) table.insert(notes, msg) end
local function open(command)
  picks, notes = {}, {}
  vim.cmd(command)
  vim.wait(15000, function() return #picks > 0 or #notes > 0 end, 20)
  local rows = {}
  for _, item in ipairs(picks[1] and picks[1].items or {}) do rows[item.key or item.text] = item end
  return rows, picks[1]
end

-- the files alone
local rows, pick = open("SpringConfig")
check(rows["app.name"] and rows["app.name"].value == "dev", "the active profile wins", { rows["app.name"], notes })
check(rows["app.name"].file == resources .. "/application-dev.yml" and rows["app.name"].pos[1] == 2, "the row jumps to the winner", rows["app.name"])
check(rows["app.greeting"].value == "hello dev", "placeholders are resolved", rows["app.greeting"])
check(rows["app.only-base"].value == "1.1", "values are what Spring reads", rows["app.only-base"])
check(rows["app.prodOnly"].value == nil and rows["app.prodOnly"].display == "not set", "keys of other profiles are listed as not set")
local preview = rows["app.name"].preview.text
check(preview:find("✓ **application-dev.yml:2**", 1, true) and preview:find("application.yml:7: `base` (overridden)", 1, true)
  and preview:find("application-prod.yml:2: `prod` (needs profile prod)", 1, true), "the preview explains", preview)
check(rows["PATH"] == nil and rows["HOME"] == nil, "variables of the shell are no rows")
check(pick.title:find("dev") and pick.title:find("files only"), "the title says what decides", pick.title)
local password = rows["app.password"]
check(password.value == "from-shell" and password.display == "••••••" and not password.text:find("from-shell")
  and not password.preview.text:find("from-shell"), "secrets are masked, variables of the shell count", password)
pick.actions.reveal({ close = function() end })
for _, item in ipairs(picks[2].items) do if item.key == "app.password" then password = item end end
check(password.display == "from-shell", "and shown on demand", password)

-- hover, in the file and with other profiles
local function hover(file, line, col)
  local r = client:request_sync("textDocument/hover", { textDocument = { uri = vim.uri_from_fname(file) }, position = { line = line, character = col } }, 15000)
  return r and r.result and r.result ~= vim.NIL and r.result.contents.value or ""
end
local yml = resources .. "/application.yml"
vim.cmd("edit " .. yml)
check(vim.wait(10000, function() return client.attached_buffers[vim.api.nvim_get_current_buf()] end, 50), "the server handles application.yml")
check(hover(yml, 6, 3):find("`dev` with profile `dev`", 1, true), "hover shows the value that wins", hover(yml, 6, 3))
check(not hover(yml, 8, 3):find("from-shell", 1, true), "hover does not show a secret from the shell", hover(yml, 8, 3))

rows, pick = open("SpringProfiles")
check(rows["dev"] and rows["dev"].active and rows["prod"] and not rows["prod"].active, "profiles are found in the project", vim.tbl_keys(rows))
pick.confirm({ selected = function() return { rows["prod"] } end, close = function() end })
check(hover(yml, 6, 3):find("`prod` with profile `prod` (picked)", 1, true), "hover follows a picked profile", hover(yml, 6, 3))
rows = open("SpringConfig")
check(rows["app.name"].value == "prod" and rows["app.prodOnly"].value == "true", "so does the view", rows["app.prodOnly"])

-- a run configuration
store.save(root, {
  { name = "Shop", mainClass = "demo.App", module = "bootrun-probe", activeProfiles = { "prod" }, envFile = ".env",
    vmArgs = '-Xmx256m -Dapp.greeting="good day"' },
  { name = "Other", mainClass = "demo.App", module = "bootrun-probe",
    args = "--management.endpoints.web.exposure.include=env --management.endpoint.env.show-values=always --app.only-base=9" },
})
rows, pick = open("SpringProfiles")
check(rows["As Shop starts it"] and rows["As Other starts it"] and rows["As the files say"], "run configurations are offered", vim.tbl_keys(rows))
pick.confirm({ selected = function() return { rows["As Shop starts it"] } end, close = function() end })
rows, pick = open("SpringConfig")
check(rows["app.name"].value == "from-env-file" and rows["app.name"].source == "Shop: environment", "its env file counts", rows["app.name"])
check(rows["app.greeting"].value == "good day" and rows["app.greeting"].source == "Shop: VM options", "so do VM options", rows["app.greeting"])
check(pick.title:find("prod") and pick.title:find("Shop"), "the title names it", pick.title)
vim.cmd("edit " .. root .. "/.env")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "APP_NAME=edited" })
vim.cmd("silent write")
vim.cmd("edit " .. yml)
check(hover(yml, 6, 3):find("`edited`", 1, true), "editing the env file is noticed", hover(yml, 6, 3))
environment.use_config(root, false)
check(hover(yml, 6, 3):find("`dev` with profile `dev`", 1, true), "back to the files", hover(yml, 6, 3))

-- the running application
open("SpringConfig live")
check(#picks == 0 and table.concat(notes, "\n"):find("start the application first", 1, true), "live without an application says so", notes)
local panel = require("config.spring_run.panel")
require("config.spring_run").run("Other", root)
check(vim.wait(120000, function() return panel.port(root, "Other") ~= nil end, 100), "the application starts", vim.api.nvim_buf_get_lines(vim.fn.bufnr("java-analyzer-run://" .. root .. "/Other"), 0, 60, false))
check(environment.describe(root) == "Other", "running a configuration selects it")
vim.cmd("wincmd p")
rows, pick = open("SpringConfig live")
check(rows["app.name"] and rows["app.name"].value == "dev" and rows["app.name"].source:find("application%-dev.yml"), "live values with their origin", { rows["app.name"], notes })
check(rows["app.only-base"] and rows["app.only-base"].value == "9" and not rows["app.only-base"].differs, "arguments win there too", rows["app.only-base"])
local wrong = {}
for key, row in pairs(rows) do if row.differs then table.insert(wrong, { key, row.value, row.preview.text }) end end
check(#wrong == 0, "every resolved value is the application's", wrong)
-- changed on disk while it runs
vim.fn.writefile({ "app:", "  name: newer" }, resources .. "/application-dev.yml")
client:notify("workspace/didChangeWatchedFiles", { changes = { { uri = vim.uri_from_fname(resources .. "/application-dev.yml"), type = 2 } } })
vim.wait(5000, function() return hover(yml, 6, 3):find("`newer`", 1, true) ~= nil end, 100)
rows = open("SpringConfig live")
check(rows["app.name"].differs and rows["app.name"].preview.text:find("**The files say:** `newer`", 1, true), "a restart is due: the difference shows", rows["app.name"])
panel.stop()
vim.wait(15000, function() return panel.port(root, "Other") == nil end, 50)

-- where Actuator is
local function url(values, p) return live_config.url(function(key) return values[key] end, p) end
check(url({}, nil) == "http://localhost:8080/actuator/env", "url: defaults")
check(url({ ["server.servlet.context-path"] = "/shop" }, "9") == "http://localhost:9/shop/actuator/env", "url: context path")
check(url({ ["server.servlet.context-path"] = "/shop", ["management.server.port"] = "7", ["management.endpoints.web.base-path"] = "/" }, "9")
  == "http://localhost:7/env", "url: own port and base path")
check(live_config.parse("<html>") == nil and live_config.parse('{"a":1}') == nil, "other answers are refused")

print(("probe done: %d checks, %d failed"):format(n, bad))
vim.cmd("qa!")
