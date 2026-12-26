-- Actuator behind a login (needs spring-boot-starter-security in ~/.m2).
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local pom = T.read("pom.xml"):gsub("  </dependencies>", "    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-security</artifactId></dependency>\n  </dependencies>", 1)
vim.fn.writefile(vim.split(pom, "\n"), T.root .. "/pom.xml")
vim.fn.writefile({ vim.json.encode({ { name = "Shop", mainClass = "shop.ShopApplication", module = "java-tools-probe", args = "--management.endpoints.web.exposure.include=health,loggers --spring.security.user.name=ann --spring.security.user.password=pw" } }) }, T.root .. "/.java-analyzer/run-configs.json")
T.edit("src/main/java/shop/OrderController.java")
check(T.ready(), "the project is imported")
local panel = require("config.spring_run.panel")
require("config.spring_run").run("Shop", T.root)
check(wait(function() return panel.running()[1] and panel.running()[1].state == "running" and panel.running()[1].port end, 90000), "the application runs")
vim.fn.inputsecret = function() return "wrong" end
T.notes, T.answers = {}, { "Log level", "ann" }
T.keys(" jo")
check(T.noted("needs a login"), "a wrong password is reported", T.notes)
vim.fn.inputsecret = function() return "pw" end
T.answers = { "Log level", "ann", "shop  ", "DEBUG" }
T.keys(" jo")
local ok, all = T.noted("CSRF protection")
check(#T.asked > 3 and ok, "with the right one reading works; a refused change says why", { all, T.asked })
panel.stop()
wait(function() return #panel.running() == 0 end, 20000)
vim.cmd("silent! %bwipeout!")
T.done()
