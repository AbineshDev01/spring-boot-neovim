-- build.compile on a Maven multi-module project, made here instead of the fixture:
-- app -> core -> api (provided); app's tests -> core's test-jar -> kit -> core
local root = assert(vim.env.PROBE_ROOT, "run through run.sh")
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
local function read(path) return table.concat(vim.fn.readfile(root .. "/" .. path), "\n") end
local function pom(name, deps, extra)
  local xml = "<project><modelVersion>4.0.0</modelVersion><groupId>g</groupId><artifactId>" .. name .. "</artifactId><version>1</version>"
    .. "<properties><maven.compiler.release>17</maven.compiler.release></properties>" .. (extra or "") .. "<dependencies>"
  for _, dep in ipairs(deps) do
    xml = xml .. "<dependency><groupId>g</groupId><artifactId>" .. dep[1] .. "</artifactId><version>1</version>" .. (dep[2] or "") .. "</dependency>"
  end
  return xml .. "</dependencies></project>"
end

rm("pom.xml") rm("src")
put("pom.xml", pom("parent", {}, "<packaging>pom</packaging><modules><module>app</module><module>core</module><module>kit</module><module>api</module></modules>"))
put("app/pom.xml", pom("app", { { "core" }, { "core", "<type>test-jar</type><scope>test</scope>" }, { "kit", "<scope>test</scope>" } }))
put("core/pom.xml", pom("core", { { "api", "<scope>provided</scope>" }, { "kit", "<scope>test</scope>" } }))
put("kit/pom.xml", pom("kit", { { "core" } }))
put("api/pom.xml", pom("api", {}))
put("api/src/main/java/api/Mark.java", "package api; public @interface Mark {}")
put("core/src/main/java/core/Greeting.java", 'package core; @api.Mark public class Greeting { public static String text() { return "one"; } }')
put("core/src/main/resources/core.txt", "core")
put("core/src/test/java/core/CoreFixture.java", "package core; public class CoreFixture extends kit.Kit {}")
put("kit/src/main/java/kit/Kit.java", "package kit; public class Kit { public String kit = core.Greeting.text(); }")
put("app/src/main/java/app/App.java", "package app; public class App { public static void main(String[] a) { System.out.print(core.Greeting.text()); } }")
put("app/src/main/java/app/Extra.java", "package app; public class Extra { class Inner {} }")
put("app/src/main/resources/kept.txt", "kept")
put("app/src/main/resources/gone.txt", "gone")
put("app/src/main/resources/rewritten.txt", "ours")
put("app/src/test/java/app/AppCheck.java", "package app; public class AppCheck { public static void main(String[] a) { App.main(a); System.out.print(new core.CoreFixture().kit); } }")
put("app/src/test/java/app/OldCheck.java", "package app; class OldCheck {}")
put("app/src/test/resources/check.txt", "check")

local app = root .. "/app/src/main/java/app/App.java"
local uri = vim.uri_from_fname(app)
vim.cmd("edit " .. root .. "/pom.xml")
vim.cmd("edit " .. app)
local lsp = require("config.spring_run.lsp")
local build = require("config.spring_run.build")
assert(vim.wait(120000, function()
  local client = vim.lsp.get_clients({ name = "java_analyzer" })[1]
  local r = client and client:request_sync("java-analyzer/projectClasspath", { uri = uri, scope = "test" }, 15000)
  return r and r.result ~= nil
end, 500), "server not ready")

-- modules javac ran for, in order
local ran = {}
local real_system = vim.system
vim.system = function(cmd, ...)
  local module = cmd[2] and cmd[2]:match("^@.*/(%w+)%-%x+%.args$")
  if module then table.insert(ran, module) end
  return real_system(cmd, ...)
end
local function compile(scope, opts)
  ran = {}
  local finished, info, lines
  build.compile(root, uri, scope, opts or { quiet = true }, function(...) finished, info, lines = true, ... end)
  assert(vim.wait(60000, function() return finished end, 10), "compile never finished")
  return info, table.concat(lines or {}, "\n")
end
local function runs(...) return vim.deep_equal(ran, { ... }) end
local function output(info, class)
  return real_system({ info.jdkHome .. "/bin/java", "-cp", table.concat(info.classPaths, ":"), class }, { text = true }):wait().stdout
end

-- nothing built yet
local info, lines = compile("runtime")
check(info and runs("api", "core", "app"), "unbuilt siblings compile, dependencies first", { ran, lines })
check(info and info.classPaths[1] == root .. "/app/target/classes" and vim.tbl_contains(info.classPaths, root .. "/core/target/classes"), "new output directories are on the class path", info and info.classPaths)
check(output(info, "app.App") == "one", "the app runs")
check(has("core/target/classes/core.txt") and has("app/target/classes/kept.txt"), "resources of every module")
check(compile("runtime") and runs(), "nothing changed: no javac", ran)

info, lines = compile("test")
check(info and runs("kit", "core", "app"), "test scope: the test-jar's module and what it needs", { ran, lines })
check(info and info.classPaths[1] == root .. "/app/target/test-classes" and output(info, "app.AppCheck") == "oneone", "tests run", info and info.classPaths)
check(has("app/target/test-classes/check.txt") and not has("app/target/classes/app/AppCheck.class"), "test output stays separate")
check(compile("test") and runs(), "test scope unchanged: no javac", ran)
check(compile("runtime") and runs(), "alternating scopes: no javac", ran)

-- edits
put("core/src/main/java/core/Greeting.java", 'package core; @api.Mark public class Greeting { public static String text() { return "two"; } }')
info = compile("runtime")
check(info and runs("core", "app") and output(info, "app.App") == "two", "a sibling's edit is picked up", ran)
vim.uv.fs_utime(app, os.time() + 5, os.time() + 5)
check(compile("runtime") and runs("app"), "a touched source recompiles its module only", ran)
put("app/src/main/resources/kept.txt", "changed!")
check(compile("runtime") and runs() and read("app/target/classes/kept.txt") == "changed!", "resources update without javac", ran)

-- deletions
put("app/target/classes/maven.properties", "by=maven")
check(has("app/target/classes/app/Extra$Inner.class") and has("app/target/classes/gone.txt"), "(before deleting)")
rm("app/src/main/java/app/Extra.java") rm("app/src/main/resources/gone.txt") rm("app/src/main/resources/rewritten.txt")
put("app/target/classes/rewritten.txt", "by a Maven plugin")
rm("app/src/test/java/app/OldCheck.java")
check(compile("test") ~= nil, "compiles after deletions")
check(not has("app/target/classes/app/Extra.class") and not has("app/target/classes/app/Extra$Inner.class"), "classes of a deleted source are gone")
check(not has("app/target/test-classes/app/OldCheck.class") and has("app/target/test-classes/app/AppCheck.class"), "test classes too")
check(not has("app/target/classes/gone.txt"), "a deleted resource is gone")
check(has("app/target/classes/maven.properties") and has("app/target/classes/rewritten.txt"), "files we did not write stay")

-- a class javac did not make from .java is kept, and usable
local kotlin = "\202\254\1\0\7Tool.kt"
local file = assert(io.open(root .. "/app/target/classes/app/ToolKt.class", "wb")) file:write(kotlin) file:close()
check(compile("runtime") and runs("app") and has("app/target/classes/app/ToolKt.class"), "a Kotlin class survives", ran)
rm("app/target/classes/app/ToolKt.class")

-- failures
compile("runtime")
put("app/src/main/java/app/Broken.java", 'package app; class Broken { int x = "s"; }')
info, lines = compile("runtime")
check(info == nil and lines:find("Broken.java:1: error", 1, true), "a failed compile reports javac's output", lines)
check(has("app/target/classes/app/App.class") and not has("app/target/classes/app/Broken.class"), "and keeps the old classes")
check(#vim.fn.getqflist() > 0 and vim.fn.getqflist({ winid = 0 }).winid == 0, "quickfix filled, not opened when quiet")
compile("runtime", {})
check(vim.fn.getqflist({ winid = 0 }).winid ~= 0, "quickfix opens when not quiet")
vim.cmd("cclose")
check(compile("runtime") == nil and runs("app"), "still failing the next time", ran)
rm("app/src/main/java/app/Broken.java")
check(compile("runtime") ~= nil, "fixed again")
put("core/src/main/java/core/Greeting.java", "package core; class Greeting { oops }")
info, lines = compile("runtime")
check(info == nil and runs("core") and lines:find("Greeting.java:1: error", 1, true), "a sibling's error stops the build", { ran, lines })
rm("core/src/main/java/core/Greeting.java")
put("core/src/main/java/core/Other.java", "package core; public class Other {}")
info, lines = compile("runtime")
check(info == nil and lines:find("App.java:1: error", 1, true), "using a deleted sibling class fails", lines)
put("core/src/main/java/core/Greeting.java", 'package core; public class Greeting { public static String text() { return "three"; } }')
check(compile("runtime") ~= nil, "and compiles once it is back")

-- somebody else changed the output
rm("app/target")
check(compile("runtime") and runs("app") and has("app/target/classes/app/App.class") and has("app/target/classes/kept.txt"), "cleaned output is rebuilt", ran)
vim.uv.fs_utime(root .. "/core/target/classes/core/Other.class", 1, 1)
check(compile("runtime") and runs("core", "app"), "foreign changes to a sibling's classes recompile", ran)

-- a server without buildOrder
local request = lsp.classpath
lsp.classpath = function(u, callback, ...)
  request(u, function(result) result.buildOrder = nil callback(result) end, ...)
end
vim.uv.fs_utime(app, 1000, 1000)
check(compile("test") and runs("app", "app"), "an older server: the module itself", ran)
lsp.classpath = request

rm("core/src/main/java/core")
rm("app/src/main/java/app/App.java")
put("app/src/main/java/app/App.java", "package app; public class App {}")
check(compile("runtime") and not has("core/target/classes/core/Other.class"), "the last source of a module deleted")
print("probe done: " .. n .. " checks, " .. bad .. " failed")
vim.cmd(bad > 0 and "cquit 1" or "qa!")
