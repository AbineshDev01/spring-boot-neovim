-- Debugging tests, and one run over several Maven modules: the fixture becomes
-- the module "one" of a two-module project.
local root = assert(vim.env.PROBE_ROOT, "run through run.sh")
local n, bad = 0, 0
local function check(ok, name, extra)
  n = n + 1
  if not ok then bad = bad + 1 end
  print((ok and "PASS " or "FAIL ") .. name .. ((not ok and extra) and ("  -- " .. vim.inspect(extra)) or ""))
end
local function put(path, text)
  vim.fn.mkdir(vim.fs.dirname(root .. "/" .. path), "p")
  vim.fn.writefile(vim.split(text, "\n"), root .. "/" .. path)
end
local pom = table.concat(vim.fn.readfile(root .. "/pom.xml"), "\n")
for _, module in ipairs({ "one", "two" }) do
  put(module .. "/pom.xml", (pom:gsub("bootrun%-probe", module)))
end
vim.uv.fs_rename(root .. "/src", root .. "/one/src")
vim.fn.delete(root .. "/one/src/test/java/demo/ProbeTests.java")
put("pom.xml", (pom:gsub("bootrun%-probe</artifactId><version>1</version>", "all</artifactId><version>1</version><packaging>pom</packaging><modules><module>one</module><module>two</module></modules>")))
put(".java-analyzer/run-configs.json", '[{"name":"one","mainClass":"demo.App","module":"one","env":{"PROBE_TEST_ENV":"from-config"}}]')
-- same class name in both modules, different outcome
for module, expected in pairs({ one = "from-config", two = "never set" }) do
  put(module .. "/src/test/java/demo/SharedTests.java", ([[
package demo;

import static org.junit.jupiter.api.Assertions.assertEquals;

import org.junit.jupiter.api.Test;

class SharedTests {

    @Test
    void readsEnv() {
        String value = System.getenv("PROBE_TEST_ENV");
        System.out.println("shared in %s, " + new java.io.File("").getAbsoluteFile().getName());
        assertEquals("%s", value);
    }

    @Test
    void other() {
        System.out.println("other in %s");
    }
}]]):format(module, expected, module))
end

vim.o.columns, vim.o.lines = 180, 50
local shared = root .. "/one/src/test/java/demo/SharedTests.java"
local twin = root .. "/two/src/test/java/demo/SharedTests.java"
vim.cmd("edit " .. shared)
assert(vim.wait(180000, function()
  local c = vim.lsp.get_clients({ name = "java_analyzer" })[1]
  if not c then return false end
  local ok, r = pcall(function() return c:request_sync("java-analyzer/junitTests", {}, 15000) end)
  return ok and r and r.result and #r.result.tests >= 5
end, 500), "server not ready")
require("lazy").load({ plugins = { "nvim-dap" } })
local dap = require("dap")
local neotest = require("neotest")
local console = require("config.spring_run.test_console")
local adapter = require("config.spring_run.neotest_adapter")
local results, finals = nil, 0
local orig = adapter.results
adapter.results = function(...)
  results = orig(...)
  finals = finals + 1
  return results
end
local function buf(name) return vim.fn.bufnr("java-analyzer-tests://" .. name) end
local function lines(name) return vim.api.nvim_buf_get_lines(buf(name), 0, -1, false) end
local function text(name) return table.concat(lines(name), "\n") end
local function win(name) return vim.fn.bufwinid(buf(name)) end
local function header(name)
  return vim.api.nvim_eval_statusline(vim.wo[win(name)].winbar, { winid = win(name), use_winbar = true, maxwidth = 200 }).str
end
local function row(pattern, from)
  for i, l in ipairs(lines("tree")) do if i >= (from or 1) and l:find(pattern) then return i end end
end
local function select(lnum)
  vim.api.nvim_set_current_win(win("tree"))
  vim.api.nvim_win_set_cursor(0, { lnum, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf("tree") })
end
local function settle(ms) vim.wait(ms or 500, function() return false end) end
local function wait_final(before) return vim.wait(90000, function() return finals > before end, 20) end
settle(4000) -- neotest discovery

-- debugging
local function set_breakpoint(pattern)
  dap.clear_breakpoints()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)) == shared then vim.api.nvim_set_current_win(w) end
  end
  vim.api.nvim_win_set_cursor(0, { vim.fn.search(pattern, "nw"), 0 })
  dap.toggle_breakpoint()
  return vim.fn.line(".")
end
local function stopped_frame()
  local frame
  vim.wait(90000, function()
    frame = dap.session() and dap.session().current_frame
    return frame ~= nil
  end, 20)
  return frame
end
local ns = shared .. "::demo.SharedTests"
for _, case in ipairs({ { "test", ns .. "::readsEnv", 1 }, { "class", ns, 2 }, { "file", shared, 2 } }) do
  local line = set_breakpoint("assertEquals(")
  local before = finals
  neotest.run.run({ case[2], strategy = "dap" })
  local frame = stopped_frame()
  check(frame and frame.line == line and frame.source.path == shared, case[1] .. ": breakpoint hit", frame)
  settle(300)
  check(finals == before and header("output"):find("of " .. case[3], 1, true) and text("output"):find("shared in one, one", 1, true),
    case[1] .. ": the console shows the run so far", { header("output"), text("output") })
  dap.continue()
  check(wait_final(before) and results[ns .. "::readsEnv"].status == "passed", case[1] .. ": result reported, stored env used", results)
  settle()
  check(header("output"):find(case[3] .. " passing", 1, true) and dap.session() == nil, case[1] .. ": console finished", header("output"))
end
set_breakpoint("assertEquals(")
local before = finals
neotest.run.run({ shared, strategy = "dap" })
check(stopped_frame(), "stopped at the breakpoint again")
local pid = vim.trim(vim.fn.system({ "pgrep", "-f", "JavaAnalyzerTestBootstrap.*" .. root:gsub("%.", "\\.") }))
console.stop()
check(wait_final(before), "stop ends the debug run")
settle(1500)
check(dap.session() == nil and header("output"):find("not run", 1, true), "and the console says so", header("output"))
check(pid ~= "" and vim.fn.system({ "pgrep", "-f", "JavaAnalyzerTestBootstrap.*" .. root:gsub("%.", "\\.") }) == "", "the JVM is gone", pid)
dap.clear_breakpoints()

-- several modules
before = finals
neotest.run.run(root)
check(wait_final(before), "run over two modules finished")
settle(1000)
check(finals == before + 1 and lines("tree")[1]:find("Test Results", 1, true) and row(" one$") and row(" two$"), "one session, a row per module", lines("tree"))
check(results[ns .. "::readsEnv"].status == "passed" and results[twin .. "::demo.SharedTests::readsEnv"].status == "failed", "same class name, own result and env per module")
check(results[ns .. "::other"].output ~= results[twin .. "::demo.SharedTests::other"].output
  and vim.fn.readfile(results[ns .. "::other"].output)[1] == "other in one", "own logs per module", results[ns .. "::other"])
select(row(" readsEnv$", row(" two$")))
check(text("output"):find("^shared in two, two") and text("output"):find("D compares", 1, true), "output of a test in the second module", text("output"))
vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
check(vim.api.nvim_buf_get_name(0) == twin, "<CR> opens the right one of them", vim.api.nvim_buf_get_name(0))
select(row(" one$"))
check(text("output"):find("other in one", 1, true) and not text("output"):find("other in two", 1, true), "a module's output")
select(1)
check(text("output"):find("other in one.*other in two.*Process finished with exit code 1$"), "the whole run's output")

before = finals
console.rerun_failed()
wait_final(before)
settle()
check(row("same%(TestInfo%)") and row("readsEnv") > row(" two$") and not row("other"), "rerun failed tells the modules apart", lines("tree"))

put("two/src/test/java/demo/BrokenTests.java", "package demo;\nclass BrokenTests { int x = nonsense; }")
before = finals
neotest.run.run(root)
wait_final(before)
settle(1000)
check(results[ns .. "::readsEnv"].status == "passed" and results[twin .. "::demo.SharedTests::other"].status == "failed", "a module that does not compile fails, the other one runs")
select(row("\u{f057} two$"))
check(text("output"):find("BrokenTests.java:2: error:", 1, true), "javac's output on the module's row", text("output"))

before = finals
neotest.run.run({ shared, strategy = "dap" })
check(wait_final(before) and results[ns .. "::other"].status == "passed", "debugging without a breakpoint just runs")
print("probe done: " .. n .. " checks, " .. bad .. " failed")
vim.cmd(bad > 0 and "cquit 1" or "qa!")
