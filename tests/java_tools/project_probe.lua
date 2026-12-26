-- Migration drafts, the pom, Docker Compose output.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local here = vim.fs.dirname(vim.env.PROBE_COMMON)
-- the database fixture has entities and H2
vim.system({ "sh", "-c", 'rm -rf "$1"/src "$1"/pom.xml && cp -r "$2"/../database/fixture/. "$1"', "sh", T.root, here }):wait()
os.remove(T.root .. "/src/main/java/demo/OrderItemRepository.java")
vim.fn.writefile({ "spring.datasource.url=jdbc:h2:mem:x;INIT=create table order_item (id bigint primary key)" }, T.root .. "/src/main/resources/application.properties")
vim.fn.mkdir(T.root .. "/src/main/resources/db/migration", "p")
vim.fn.writefile({ "create table order_item (id bigint primary key);" }, T.root .. "/src/main/resources/db/migration/V007__init.sql")
vim.fn.writefile({ vim.json.encode({ { name = "Shop", mainClass = "demo.App", module = "shop" } }) }, T.root .. "/.java-analyzer/run-configs.json")
T.edit("src/main/java/demo/App.java")
check(T.ready(), "the project is imported")
T.keys(" jm")
local ok, all = T.noted("not saved yet", 90000)
check(ok, "a migration is drafted", all)
local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
check(vim.fs.basename(vim.api.nvim_buf_get_name(0)) == "V008__entity_changes.sql", "with the next version", vim.api.nvim_buf_get_name(0))
check(text:find("alter table.*order_item.*add column.*product_name varchar%(255%)") and text:find("create table.*customers"), "with what is missing", text)
local next_name = require("config.migration").next_name
check(next_name({}) == "V1__entity_changes.sql" and next_name({ "V9__a.sql", "V10__b.sql", "R__x.sql" }) == "V11__entity_changes.sql", "versions count on")

local pom = require("config.pom")
vim.cmd("silent! edit! " .. T.root .. "/pom.xml")
T.answers = { "spring-boot-starter-validation  " }
pom.add()
wait(function() return vim.bo.modified end, 3000)
text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
check(text:find("<artifactId>spring-boot-starter-validation</artifactId>\n    </dependency>\n  </dependencies>", 1, true), "a starter is added", text)
check(T.asked[#T.asked]:find("Spring Boot 3.4.5) spring-boot-starter-web  ", 1, true), "common ones come first", T.asked[#T.asked]:sub(1, 200))
local _, why = pom.insert(vim.split(text, "\n"), { group = "g", artifact = "h2" })
check(why:find("already"), "nothing is added twice", why)
local conflicts = pom.conflicts("[INFO] |  +- (org.slf4j:slf4j-api:jar:2.0.1:compile - omitted for conflict with 2.0.17)\n[INFO] |  +- (a:b:jar:1:compile - omitted for duplicate)")
check(#conflicts == 1 and conflicts[1].used == "2.0.17" and conflicts[1].wanted[1] == "2.0.1", "version conflicts are read", conflicts)

conflicts = pom.conflicts("[INFO] |  +- a:b:jar:3.4.5:compile (version managed from 3.4.5; scope not updated to compile)\n[INFO] |  +- c:d:jar:2.18.3:compile (version managed from 2.17.0)\n[INFO] |  \\- (c:d:jar:2.18.3:compile - version managed from 2.16.1; omitted for duplicate)")
check(#conflicts == 1 and conflicts[1].artifact == "c:d" and conflicts[1].used == "2.18.3" and #conflicts[1].wanted == 2, "and versions that a BOM replaced", conflicts)

local services = require("config.compose").parse("redis\ndb\n", '{"Service":"db","State":"running","Status":"Up 2 minutes","Publishers":[{"PublishedPort":5432,"TargetPort":5432},{"PublishedPort":0,"TargetPort":1}]}\n')
check(#services == 2 and services[1].state == "running" and services[1].ports[1] == "5432→5432" and services[2].state == "not created", "Compose services are read", services)
if vim.system({ "docker", "compose", "version" }):wait().code == 0 then
  vim.fn.writefile({ "services:", "  cache:", "    image: redis", "  db:", "    image: postgres" }, T.root .. "/compose.yaml")
  T.keys(" jc")
  check(wait(function() return T.text("compose-services"):find("cache.*db") end, 10000), "the window lists them", { T.text("compose-services"), T.notes })
end
vim.cmd("silent! %bwipeout!")
T.done()
