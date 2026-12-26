-- Hot swap under the debugger, SQL per request, version conflicts from Maven,
-- and Compose services on a real Docker (PROBE_IMAGE = a local image).
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local src = T.root .. "/src/main/java/shop/"
local pom = T.read("pom.xml"):gsub("  </dependencies>", [[
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-data-jpa</artifactId></dependency>
    <dependency><groupId>com.h2database</groupId><artifactId>h2</artifactId><scope>runtime</scope></dependency>
  </dependencies>]], 1)
vim.fn.writefile(vim.split(pom, "\n"), T.root .. "/pom.xml")
vim.fn.writefile(vim.split([[
package shop;

import jakarta.persistence.*;
import org.springframework.web.bind.annotation.*;

@RestController
class ItemController {
    @PersistenceContext
    private EntityManager entities;

    @GetMapping("/items")
    String items() {
        for (long i = 0; i < 4; i++) {
            entities.find(Item.class, i);
        }
        return "first";
    }
}

@Entity
class Item {
    @Id
    Long id;
}]], "\n"), src .. "ItemController.java")
vim.fn.mkdir(T.root .. "/.java-analyzer", "p")
vim.fn.writefile({ vim.json.encode({ { name = "Shop", mainClass = "shop.ShopApplication", module = "java-tools-probe", args = "--management.endpoints.web.exposure.include=health,loggers" } }) }, T.root .. "/.java-analyzer/run-configs.json")
T.edit("src/main/java/shop/ItemController.java")
check(T.ready(), "the project is imported")
local panel = require("config.spring_run.panel")
require("config.spring_run").debug("Shop", T.root)
check(wait(function() return panel.running()[1] and panel.running()[1].port end, 90000), "the application runs under the debugger")
T.settle(2000)
local function code() vim.api.nvim_set_current_win(vim.fn.bufwinid(vim.fn.bufnr("ItemController.java"))) end
code()
T.answers = { "Log SQL" } T.notes = {}
T.keys(" jo")
check(T.noted("org.hibernate.SQL logs DEBUG"), "SQL logging is on", T.notes)
code() T.at("entities.find") T.keys(" jh")
wait(function() return vim.bo.filetype == "http" end, 8000)
local request = vim.api.nvim_get_current_win()
T.keys("<CR>")
local function response() local b = vim.fn.bufnr("http://response") return b ~= -1 and table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") or "" end
check(wait(function() return response():find("4× select", 1, true) end, 10000), "repeated SQL is counted", { response(), T.notes })

T.edit("src/main/java/shop/ItemController.java")
T.at('"first"')
vim.api.nvim_set_current_line('        return "second";')
T.notes = {}
vim.cmd("silent write")
local ok, all = T.noted("Reloaded", 40000)
check(ok, "saving replaces the method", all)
local port = panel.running()[1].port
local answer = vim.system({ "curl", "-s", "http://localhost:" .. port .. "/items" }, { text = true }):wait().stdout
check(answer == "second", "without a restart", answer)
T.at("String items()")
vim.api.nvim_buf_set_lines(0, 9, 9, false, { "    String more() { return \"\"; }" })
T.notes = {}
vim.cmd("silent write")
ok, all = T.noted("more than method bodies", 40000)
check(ok, "a new method is refused with a reason", all)
panel.stop()
wait(function() return #panel.running() == 0 end, 20000)

code()
T.notes, T.asked, T.answers = {}, {}, { false }
T.keys(" jx")
check(wait(function() return #T.asked > 0 or table.concat(T.notes):find("mvn dependency:tree") or table.concat(T.notes):find("Every library") end, 90000), "Maven answers")
print("conflicts: " .. (T.asked[1] or table.concat(T.notes, " | ")):sub(1, 400))

if vim.env.PROBE_IMAGE then
  vim.fn.writefile({ "name: javatoolsprobe", "services:", "  one:", "    image: " .. vim.env.PROBE_IMAGE, "    pull_policy: never", "    entrypoint: ['sleep', '300']" }, T.root .. "/compose.yaml")
  code() T.keys(" jc")
  local function shows(text) return wait(function() return T.text("compose-services"):find(text, 1, true) end, 40000) end
  check(shows("not created"), "a service is listed", T.notes)
  T.keys("u")
  check(shows("● one") and shows("Up "), "it starts", { T.text("compose-services"), T.notes })
  T.keys("s")
  check(shows("Exited"), "and stops", { T.text("compose-services"), T.notes })
  vim.system({ "docker", "compose", "-f", T.root .. "/compose.yaml", "down", "-t", "1" }):wait()
end
vim.cmd("silent! %bwipeout!")
T.done()
