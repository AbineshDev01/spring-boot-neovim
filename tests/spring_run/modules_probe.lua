-- End to end on a Spring Boot project of two modules, made here instead of the
-- fixture: app -> core, both with Lombok, run and rerun from the run window.
local root = assert(vim.env.PROBE_ROOT, "run through run.sh")
local port = vim.env.PROBE_PORT
local n, bad = 0, 0
local function check(ok, name, extra)
  n = n + 1
  if not ok then bad = bad + 1 end
  print((ok and "PASS " or "FAIL ") .. name .. ((not ok and extra ~= nil) and ("  -- " .. vim.inspect(extra)) or ""))
end
local function put(path, text)
  vim.fn.mkdir(vim.fs.dirname(root .. "/" .. path), "p")
  vim.fn.writefile(vim.split(text, "\n"), root .. "/" .. path)
end
local function rm(path) assert(vim.fn.delete(root .. "/" .. path, "rf") == 0, path) end
local function has(path) return vim.uv.fs_stat(root .. "/" .. path) ~= nil end

local function pom(parent, name, body)
  return '<project xmlns="http://maven.apache.org/POM/4.0.0"><modelVersion>4.0.0</modelVersion>' .. parent
    .. "<artifactId>" .. name .. "</artifactId>" .. body .. "</project>"
end
local function dep(group, name, extra)
  return "<dependency><groupId>" .. group .. "</groupId><artifactId>" .. name .. "</artifactId>" .. (extra or "") .. "</dependency>"
end
local lombok = dep("org.projectlombok", "lombok", "<optional>true</optional>")
local parent = "<parent><groupId>demo</groupId><artifactId>parent</artifactId><version>1</version></parent>"

rm("pom.xml") rm("src")
put("pom.xml", pom("<parent><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-parent</artifactId><version>3.4.5</version><relativePath/></parent><groupId>demo</groupId>",
  "parent", "<version>1</version><packaging>pom</packaging><modules><module>core</module><module>app</module></modules>"
  .. "<properties><java.version>17</java.version><lombok.version>1.18.48</lombok.version></properties>"))
put("core/pom.xml", pom(parent, "core", "<dependencies>" .. dep("org.springframework.boot", "spring-boot-starter") .. lombok .. "</dependencies>"))
put("app/pom.xml", pom(parent, "app", "<dependencies>" .. dep("demo", "core", "<version>1</version>")
  .. dep("org.springframework.boot", "spring-boot-starter-web") .. lombok .. "</dependencies>"))

local item = "core/src/main/java/core/Item.java"
local service = "core/src/main/java/core/ItemService.java"
local function item_source(fields) return "package core;\n@lombok.Data @lombok.Builder\npublic class Item {\n" .. fields .. "\n}" end
local function service_source(build)
  return [[
package core;
@lombok.extern.slf4j.Slf4j
@org.springframework.stereotype.Component
public class ItemService {
    public Item item() {
        log.info("making an item");
        return Item.builder()]] .. build .. [[.build();
    }
}]]
end
put(item, item_source("    private String name;"))
put(service, service_source('.name("one")'))
put("core/src/main/java/core/Extra.java", "package core;\n@org.springframework.stereotype.Component\npublic class Extra {}")
put("app/src/main/java/app/Reply.java", "package app;\n@lombok.Value\npublic class Reply {\n    core.Item item;\n    boolean extra;\n}")
put("app/src/main/java/app/App.java", [[
package app;

import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;

@SpringBootApplication(scanBasePackages = { "app", "core" })
@org.springframework.web.bind.annotation.RestController
public class App {
    private final core.ItemService service;
    private final org.springframework.context.ApplicationContext context;

    public App(core.ItemService service, org.springframework.context.ApplicationContext context) {
        this.service = service;
        this.context = context;
    }

    @org.springframework.web.bind.annotation.GetMapping("/item")
    public Reply item() {
        return new Reply(service.item(), context.containsBean("extra"));
    }

    public static void main(String[] args) {
        SpringApplication.run(App.class, args);
    }
}]])
put("app/src/main/resources/application.properties", "server.port=" .. port)

local app = root .. "/app/src/main/java/app/App.java"
local uri = vim.uri_from_fname(app)
vim.lsp.config("java_analyzer", { init_options = { downloadSources = false } }) -- no network
vim.cmd("edit " .. app)
local lsp = require("config.spring_run.lsp")
local build = require("config.spring_run.build")
local store = require("config.spring_run.store")
local panel = require("config.spring_run.panel")
local classpath
assert(vim.wait(180000, function()
  local c = vim.lsp.get_clients({ name = "java_analyzer" })[1]
  if not c then return false end
  local ok, r = pcall(function() return c:request_sync("java-analyzer/springBootMainClasses", {}, 15000) end)
  if not (ok and r and r.result and #r.result.mainClasses > 0) then return false end
  r = c:request_sync("java-analyzer/projectClasspath", { uri = uri, scope = "runtime" }, 15000)
  classpath = r and r.result
  return classpath ~= nil
end, 500), "server not ready")
print("jdk: " .. tostring(classpath.jdkHome))
check(vim.iter(classpath.classPaths):any(function(p) return p:find("lombok%-1%.18%.48%.jar$") end), "Lombok is on the class path", classpath.classPaths)

-- modules javac ran for, in order
local ran = {}
local real_system = vim.system
vim.system = function(cmd, ...)
  local module = cmd[2] and cmd[2]:match("^@.*/(%w+)%-%x+%.args$")
  if module then table.insert(ran, module) end
  return real_system(cmd, ...)
end

-- run configs live at the reactor root
check(lsp.project_root() == root, "the project root of an app/ file is the reactor", lsp.project_root())
store.save(lsp.project_root(), { { name = "App", mainClass = "app.App", module = "app" } })
check(has(".java-analyzer/run-configs.json") and not has("app/.java-analyzer"), "run configs are stored at the reactor root")

local function buffer()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b) == "java-analyzer-run://" .. root .. "/App" then return b end
  end
end
local function text()
  local b = buffer()
  return b and table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") or ""
end
local function header()
  local w = buffer() and vim.fn.bufwinid(buffer()) or -1
  return w == -1 and "" or vim.api.nvim_eval_statusline(vim.wo[w].winbar, { winid = w, use_winbar = true, maxwidth = 220 }).str
end
local function until_header(pat) return vim.wait(90000, function() return header():find(pat) ~= nil end, 30) end
local function get()
  local r = real_system({ "curl", "-s", "-m", "10", "http://localhost:" .. port .. "/item" }, { text = true }):wait()
  local ok, body = pcall(vim.json.decode, r.stdout or "")
  return ok and body or { raw = r.stdout }
end
local function item_of(body) return body.item or {} end
local function start(how, label)
  ran = {}
  how()
  local up = until_header("Running on :" .. port)
  check(up, label .. ": runs", { header(), text():sub(-3000) })
  return up and get() or {}
end

check(not has("core/target") and not has("app/target"), "(never built)")
local body = start(function() vim.cmd("SpringBootRun App") end, "first run")
check(item_of(body).name == "one" and body.extra == true, "the endpoint serves what core made", body)
check(vim.deep_equal(ran, { "core", "app" }), "core compiles before app", ran)
check(vim.wait(10000, function() return text():find("making an item", 1, true) ~= nil end, 30), "Slf4j log from core", text():sub(-2000))

body = start(panel.rerun, "rerun without changes")
check(#ran == 0, "rerun without changes skips javac", ran)
check(item_of(body).name == "one", "and serves the same", body)

check(vim.api.nvim_buf_get_name(vim.fn.bufnr(app)) == app, "(app/ file open)")
put(item, item_source("    private String name;\n    private int count;"))
put(service, service_source('.name("two").count(2)'))
body = start(panel.rerun, "rerun after editing core")
check(item_of(body).name == "two" and item_of(body).count == 2, "the new Lombok field shows", body)
check(vim.deep_equal(ran, { "core", "app" }), "both modules recompile", ran)

rm("core/src/main/java/core/Extra.java")
body = start(panel.rerun, "rerun after deleting a component")
check(body.extra == false, "its bean is gone", body)
check(not has("core/target/classes/core/Extra.class"), "and its class")

put(service, service_source(".nope()"))
ran = {}
panel.rerun()
check(until_header("Build failed") or vim.wait(1000, function() return text():find("Build failed", 1, true) ~= nil end), "a compile error in core: header or trailer", header())
check(vim.wait(60000, function() return text():find("Build failed", 1, true) ~= nil end, 30), "run window says Build failed", text())
check(text():find("ItemService.java:%d+: error"), "with javac's error", text())
check(vim.deep_equal(ran, { "core" }), "app is not compiled", ran)
put(service, service_source('.name("three")'))
body = start(panel.rerun, "rerun after the fix")
check(item_of(body).name == "three", "serves the fix", body)
panel.stop()
until_header("Stopped")

-- two compiles of the same module at once
local classes = { "core/target/classes/core/Item.class", "core/target/classes/core/ItemService.class",
  "app/target/classes/app/App.class", "app/target/classes/app/Reply.class" }
local function twice(label, prepare)
  prepare()
  ran = {}
  local results = {}
  local function missing() return vim.tbl_filter(function(c) return not has(c) end, classes) end
  for i = 1, 2 do
    build.compile(root, uri, "runtime", { quiet = true }, function(info, lines)
      results[i] = { info = info, lines = lines, missing = missing() }
    end)
  end
  check(vim.wait(90000, function() return results[1] and results[2] end, 10), label .. ": both finish", ran)
  for i = 1, 2 do
    local r = results[i] or {}
    check(r.info ~= nil, label .. ": compile " .. i .. " succeeds", r.lines)
    check(r.missing and #r.missing == 0, label .. ": output is complete when compile " .. i .. " returns", { r.missing, ran })
  end
  check(#missing() == 0, label .. ": and stays complete", { missing(), ran })
end
twice("together, unbuilt", function() rm("core/target") rm("app/target") end)
twice("together, after edits", function()
  put(item, item_source("    private String name;\n    private int count;\n    private int more;"))
  vim.uv.fs_utime(app, os.time() + 5, os.time() + 5)
end)
body = start(function() vim.cmd("SpringBootRun App") end, "run after concurrent compiles")
check(item_of(body).more == 0, "serves the latest", body)
check(not has("app/.java-analyzer") and not has("core/.java-analyzer"), "nothing was written into the modules' .java-analyzer")
panel.stop()
until_header("Stopped")
print("probe done: " .. n .. " checks, " .. bad .. " failed")
vim.cmd(bad > 0 and "cquit 1" or "qa!")
