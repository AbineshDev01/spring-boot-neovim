-- What goes wrong around the Java tools: odd poms, no JPA, no tests, files changed outside.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
-- pom written compactly
local pom = require("config.pom")
local l, why = pom.insert({ "<project>", "  <build><plugins/></build>", "  <dependencies>", "  </dependencies>", "</project>" }, { group = "g", artifact = "a" })
check(l, "pom: one-line <build> before the dependencies", why)
l, why = pom.insert({ "<project>", "  <dependencies>", "    <dependency><groupId>x</groupId><artifactId>y</artifactId><exclusions><exclusion><artifactId>a</artifactId></exclusion></exclusions></dependency>", "  </dependencies>", "</project>" }, { group = "g", artifact = "a" })
check(l, "pom: an excluded artifact can be added", why)
l, why = pom.insert({ "<project>", "  <dependencies>", "    <!-- <artifactId>a</artifactId> -->", "  </dependencies>", "</project>" }, { group = "g", artifact = "a" })
check(l, "pom: a commented artifact can be added", why)
vim.fn.writefile({ vim.json.encode({ { name = "Shop", mainClass = "shop.ShopApplication", module = "java-tools-probe" } }) }, T.root .. "/.java-analyzer/run-configs.json")
T.edit("src/main/java/shop/OrderController.java")
check(T.ready(), "imported")
-- no JPA at all
T.notes = {}
T.keys(" jm")
wait(function() return #T.notes > 1 end, 60000)
check(not table.concat(T.notes, "|"):find("has everything"), "migration: a project without JPA is not told that all is well", T.notes)
check(vim.fn.isdirectory(T.root .. "/src/main/resources/db") == 0, "migration: no directory left behind")
-- coverage without tests in the file, then a normal run
local coverage = require("config.spring_run.coverage")
vim.fn.confirm = function() return 1 end
coverage.run()
T.settle(5000)
check(#coverage.arguments({ sourceRoots = {}, outputDirs = {} }) == 0, "coverage: a run that found no tests does not stay armed", T.notes)
-- a file changed on disk behind the editor is not overwritten
local path = T.root .. "/src/main/java/shop/pricing/PriceService.java"
T.edit("src/main/java/shop/pricing/PriceService.java")
T.settle(1200)
local text = T.read("src/main/java/shop/pricing/PriceService.java"):gsub('"EUR"', '"USD"')
local f = io.open(path, "w") f:write(text) f:close()
T.at("isCheap(String") T.answers = { "Invert", "isDear" } T.keys(" jf")
wait(function() return T.win("diff") end, 8000)
if T.win("diff") then vim.api.nvim_set_current_win(T.win("diff")) T.keys("<CR>") T.settle(2000) end
check(T.read("src/main/java/shop/pricing/PriceService.java"):find('"USD"', 1, true), "refactoring: a change made outside survives", T.notes)
-- http
local file = require("config.http.file")
local r = file.request_at({ "### a", "# @no-redirect", "GET http://x/a", "  ?b=1", "  &c=2", "A: b" }, 3)
check(r and r.url == "http://x/a?b=1&c=2" and #r.headers == 1, "http: long urls", r)
vim.cmd("silent! %bwipeout!")
T.done()
