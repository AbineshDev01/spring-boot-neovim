local root = assert(vim.env.PROBE_ROOT, "run through run.sh")
local f = root .. "/src/test/java/demo/ProbeTests.java"
local n, bad = 0, 0
local function check(ok, name, extra)
  n = n + 1
  if not ok then bad = bad + 1 end
  print((ok and "PASS " or "FAIL ") .. name .. ((not ok and extra) and ("  -- " .. vim.inspect(extra)) or ""))
end
vim.o.columns, vim.o.lines = 180, 50
vim.fn.writefile({ '[{"name":"probe","mainClass":"demo.App","module":"bootrun-probe","env":{"PROBE_TEST_ENV":"from-config"}}]' }, root .. "/.java-analyzer/run-configs.json")
vim.cmd("edit " .. f)
local code_win = vim.api.nvim_get_current_win()
assert(vim.wait(180000, function()
  local c = vim.lsp.get_clients({ name = "java_analyzer" })[1]
  if not c then return false end
  local ok, r = pcall(function() return c:request_sync("java-analyzer/junitTests", {}, 15000) end)
  return ok and r and r.result and #r.result.tests >= 4
end, 500), "server not ready")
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
local function row(pattern)
  for i, l in ipairs(lines("tree")) do if l:find(pattern) then return i, l end end
end
local function select(pattern)
  vim.api.nvim_set_current_win(win("tree"))
  vim.api.nvim_win_set_cursor(0, { row(pattern), 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf("tree") })
end
local function run(args, wait_ms)
  local before = finals
  neotest.run.run(args)
  local ok = vim.wait(wait_ms or 90000, function() return finals > before end, 50)
  vim.wait(500, function() return false end)
  return ok
end
local function durations()
  local ns = vim.api.nvim_get_namespaces()["java-analyzer-test-tree"]
  local c = 0
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf("tree"), ns, 0, -1, { details = true })) do
    if m[4].virt_text and m[4].virt_text[1][1]:find("%d+ ms") then c = c + 1 end
  end
  return c
end

vim.wait(4000, function() return false end) -- neotest discovery

-- live
neotest.run.run(f)
check(vim.wait(60000, function()
  return buf("tree") ~= -1 and row("⠋ slowPasses") or buf("tree") ~= -1 and (row("slowPasses") and header("output"):find("of 9") ~= nil)
end, 20), "console opened by itself and shows progress while running")
check(vim.api.nvim_get_current_win() == code_win, "focus stays in the code window")
check(finals == 0 and vim.wait(5000, function() return text("output"):find("slow test starting", 1, true) ~= nil end, 20)
  and not text("output"):find("slow test done", 1, true), "output appears live, before the slow test is done")
vim.wait(30000, function() return finals == 1 end, 50)
vim.wait(500, function() return false end)

-- finished
check(header("output"):find("2 failing, 6 passing, 1 ignored", 1, true), "header counts", header("output"))
check(lines("tree")[1]:find("▾ \u{f057} demo.ProbeTests", 1, true), "root row: chevron, failed icon, qualified class", lines("tree")[1])
check(row("\u{f058} passes$") and row("\u{f05e} ignored$") and row("\u{f057} %[2%] 2"), "per-test icons, parameterized invocations")
check(durations() >= 9, "durations right-aligned", durations())
check(text("output"):find("^about to fail") and not text("output"):find("hello from passes", 1, true), "first failed test selected, only its output")
select("demo.ProbeTests")
check(text("output"):find("9 tests completed, 2 failed, 1 skipped", 1, true)
  and lines("output")[#lines("output")] == "Process finished with exit code 1", "class node: whole run with the trailer", vim.list_slice(lines("output"), #lines("output") - 3))
check(not text("output"):find("NEOTEST", 1, true), "no protocol lines")
check(text("output"):find("no newline at the end\n", 1, true) and results[f .. "::demo.ProbeTests::passes"].status == "passed", "a test's unterminated line does not swallow its result")
check(results[f .. "::demo.ProbeTests::sees_config_env"].status == "passed", "method names with underscores report")
select("passes$")
check(text("output") == "hello from passes\nand stderr from passes\nno newline at the end", "leaf output only", text("output"))
select("ignored$")
check(text("output") == "Ignored: not today", "ignored test shows the reason", text("output"))
select("Inner$")
check(text("output"):find("hello from innerPasses", 1, true) and not text("output"):find("value", 1, true), "container output is its subtree")
local plog = results[f .. "::demo.ProbeTests::parameterized"].output
local pl = table.concat(vim.fn.readfile(plog), "\n")
check(pl:find("value 1") and pl:find("value 3"), "<leader>to log keeps every parameterized invocation")

-- folding, filters
select("parameterized")
vim.cmd("normal h")
check(not row("%[1%] 1"), "h collapses")
vim.cmd("normal l")
check(row("%[1%] 1"), "l expands")
vim.cmd("normal p")
check(not row(" passes$") and row("failsOnPurpose"), "p hides passed tests")
vim.cmd("normal p")

-- links and jumps
select("failsOnPurpose")
local ons = vim.api.nvim_get_namespaces()["java-analyzer-test-output"]
local own, lib = 0, 0
for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf("output"), ons, 0, -1, { details = true })) do
  if m[4].hl_group == "TestConsoleOwnLink" then own = own + 1 elseif m[4].hl_group == "TestConsoleLink" then lib = lib + 1 end
end
check(own >= 2 and lib >= 2, "frames are links, project ones distinct", { own, lib })
vim.api.nvim_set_current_win(win("output"))
for i, l in ipairs(lines("output")) do if l:find("demo.App.explode", 1, true) then vim.api.nvim_win_set_cursor(0, { i, 0 }) end end
vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
check(vim.api.nvim_get_current_win() == code_win and vim.api.nvim_buf_get_name(0):find("App.java$") and vim.fn.getline("."):find("IllegalStateException"), "<CR> on a frame opens the source in the code window")
select("failsOnPurpose")
vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
check(vim.api.nvim_buf_get_name(0) == f and vim.fn.getline("."):find("failsOnPurpose"), "<CR> on a test opens it", vim.fn.getline("."))
vim.api.nvim_set_current_win(win("output"))
for i, l in ipairs(lines("output")) do if l:find("java.base/java.util.ArrayList.forEach", 1, true) then vim.api.nvim_win_set_cursor(0, { i, 0 }) end end
vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
check(vim.wait(20000, function() return vim.api.nvim_buf_get_name(0):find("ArrayList%.java$") ~= nil end, 50), "<CR> on a library frame opens its source", vim.api.nvim_buf_get_name(0))
vim.cmd("edit " .. f)
check(#vim.tbl_filter(function(w) return vim.api.nvim_win_get_config(w).relative ~= "" end, vim.api.nvim_list_wins()) == 0, "no output float")

-- rerun failed
local before = finals
console.rerun_failed()
vim.wait(60000, function() return finals > before end, 50)
vim.wait(500, function() return false end)
check(header("output"):find("2 failing, 2 passing", 1, true) and not row("slowPasses"), "rerun failed runs only failed methods (parameterized included)", header("output"))
check(results[f .. "::demo.ProbeTests::slowPasses"].status == "passed", "other results are kept")

-- one test
check(run(f .. "::demo.ProbeTests::failsOnPurpose") and header("tree"):find("ProbeTests.failsOnPurpose", 1, true), "single test title Class.method", header("tree"))
check(#lines("tree") == 2 and text("output"):find("1 test completed, 1 failed\n\nProcess finished with exit code 1", 1, true), "single test shows the trailer too")

-- stop
neotest.run.run(f)
vim.wait(60000, function() return text("output"):find("slow test starting", 1, true) ~= nil end, 20)
before = finals
console.stop()
check(vim.wait(10000, function() return finals > before end, 20), "stop ends the run")
vim.wait(500, function() return false end)
check(header("output"):find("stopped, %d+ not run"), "header says stopped", header("output"))

-- directory: one session for all classes
before = finals
check(run(root .. "/src/test/java"), "directory run finished")
vim.wait(3000, function() return false end)
check(finals == before + 1, "a directory is one run", finals - before)
check(lines("tree")[1]:find("Test Results", 1, true) and row("demo.more.AppContextTests") and row("demo.more.OffTests"), "directory: all classes under Test Results", lines("tree"))
local off = root .. "/src/test/java/demo/more/OffTests.java::demo.more.OffTests::never"
check(results[off] and results[off].status == "skipped", "@Disabled class is skipped, not failed", results[off])
select("AppContextTests")
check(text("output"):find("Started AppContextTests", 1, true) and not text("output"):find("\27", 1, true), "Spring startup log belongs to its class, no escape codes")
local colored = 0
for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf("output"), ons, 0, -1, { details = true })) do
  if m[4].hl_group == "DiagnosticError" or m[4].hl_group == "Bold" then colored = colored + 1 end
end
check(text("output"):find("plain red ok end", 1, true) and colored >= 2, "ANSI colors become highlights", colored)

-- overloads, diff
local function press(name, key)
  vim.api.nvim_set_current_win(win(name))
  vim.api.nvim_feedkeys(vim.keycode(key), "xt", false)
end
local over = root .. "/src/test/java/demo/more/OverloadTests.java"
vim.api.nvim_set_current_win(code_win)
vim.cmd("edit " .. over)
vim.wait(4000, function() return false end)
check(run(over), "overloads run finished")
local restored_time = header("tree"):match("%d%d:%d%d:%d%d")
check(restored_time and header("tree"):find("6/6", 1, true), "header has the time and place in the history", header("tree"))
local merged = results[over .. "::demo.more.OverloadTests::same"]
check(merged.status == "failed" and merged.output:find("same(TestInfo)", 1, true) == nil and merged.output:find("same(org.junit.jupiter.api.TestInfo).log", 1, true),
  "a failing overload is not hidden by the passing one", merged)
check(row("\u{f058} same$") and row("\u{f057} same%(TestInfo%)"), "both overloads are in the tree", lines("tree"))
select("same$")
check(text("output"):find("^plain overload") and not text("output"):find("injected", 1, true), "own output of the first overload", text("output"))
select("same%(TestInfo%)")
check(text("output"):find("^injected overload") and text("output"):find("D compares expected and actual", 1, true), "own output of the second, with the diff hint", text("output"))
for _, pane in ipairs({ "tree", "output" }) do
  local tabs = #vim.api.nvim_list_tabpages()
  press(pane, "D")
  local shown = vim.tbl_map(function(w)
    return (vim.wo[w].diff and "diff " or "") .. table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false), "/")
  end, vim.api.nvim_tabpage_list_wins(0))
  check(#vim.api.nvim_list_tabpages() == tabs + 1 and vim.deep_equal(shown, { "diff one/two/three", "diff one/2/three" }), "D in the " .. pane .. " pane opens the diff", shown)
  vim.api.nvim_feedkeys("q", "xt", false)
  check(#vim.api.nvim_list_tabpages() == tabs and vim.api.nvim_get_current_win() == win(pane), "q closes it again")
end

-- sorting
local function order()
  return { (row("quick$")), (row("slowest$")) }
end
check(order()[1] < order()[2], "declaration order first", lines("tree"))
press("tree", "t")
check(order()[1] > order()[2] and lines("tree")[1]:find("OverloadTests"), "t sorts by duration, longest first", lines("tree"))
press("tree", "t")

-- rerun one overload only
before = finals
console.rerun_failed()
vim.wait(60000, function() return finals > before end, 50)
vim.wait(500, function() return false end)
check(#lines("tree") == 2 and row("same%(TestInfo%)"), "rerun failed picks the failed overload", lines("tree"))

-- history
press("tree", "[")
check(row("slowest") and header("tree"):find("6/7", 1, true) and header("tree"):find(restored_time, 1, true), "[ shows the run before", header("tree"))
select("quick$")
check(text("output"):find("quick output", 1, true), "its output is still there", text("output"))
press("output", "[")
check(row("demo.ProbeTests") and header("tree"):find("5/7", 1, true), "[ in the output pane")
for _ = 1, 9 do press("tree", "[") end
check(header("tree"):find("1/7", 1, true), "[ stops at the first run")
for _ = 1, 9 do press("tree", "]") end
check(#lines("tree") == 2 and header("tree"):find("7/7", 1, true), "] goes forward again")
for _ = 1, 10 do run(over .. "::demo.more.OverloadTests::quick", 30000) end
check(header("tree"):find("10/10", 1, true) and #vim.fn.readdir(root .. "/.java-analyzer/test/logs") == 10, "ten runs are kept, on disk too", header("tree"))

-- the build
local function edit_source(from, to)
  local src = table.concat(vim.fn.readfile(over), "\n")
  vim.fn.writefile(vim.split((src:gsub(vim.pesc(from), to)), "\n"), over)
end
edit_source("// broken", "int broken = nonsense;")
vim.fn.setqflist({})
neotest.run.run(over)
check(vim.wait(20000, function() return header("output"):find("Building…", 1, true) end, 5), "header says Building…", header("output"))
before = finals
vim.wait(60000, function() return finals > before end, 50)
vim.wait(500, function() return false end)
check(header("output"):find("Build failed", 1, true) and text("output"):find("OverloadTests.java:%d+: error: cannot find symbol")
  and text("output"):find("Process finished with exit code 3", 1, true), "javac's output is in the console", { header("output"), text("output") })
check(#vim.fn.getqflist() == 1 and results[over .. "::demo.more.OverloadTests::quick"].status == "failed", "quickfix filled, tests failed", vim.fn.getqflist())
vim.cmd("cclose")
edit_source("int broken = nonsense;", "// broken")
for name, stop in pairs({ console = console.stop, neotest = function() neotest.run.stop(over) end }) do
  before = finals
  neotest.run.run(over)
  vim.wait(20000, function() return header("output"):find("Building…", 1, true) end, 5)
  stop()
  check(vim.wait(5000, function() return finals > before end, 5), name .. " stop cancels the build")
  vim.wait(500, function() return false end)
  check(header("output"):find("Stopped", 1, true) and results[over .. "::demo.more.OverloadTests::quick"].status ~= "passed", "header says so", header("output"))
end
check(run(over) and header("output"):find("1 failing, 3 passing", 1, true), "and the next run works", header("output"))
check(run(root .. "/src/test/java"), "directory run after all that")

-- windows
vim.api.nvim_win_close(win("output"), true)
vim.wait(300, function() return false end)
check(win("tree") == -1 and not console.is_open(), "closing one pane closes both")
vim.cmd("SpringBootTestConsole")
check(console.is_open() and vim.api.nvim_get_current_win() == win("tree"), ":SpringBootTestConsole reopens and focuses the tree")
console.close()
package.loaded["config.spring_run.test_console"] = nil
vim.cmd("bwipeout! " .. buf("tree")) vim.cmd("bwipeout! " .. buf("output"))
require("config.spring_run.test_console").open()
check(row("demo.ProbeTests") and header("output"):find("failing"), "a new session restores the last run from disk")
select("failsOnPurpose")
vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
check(vim.api.nvim_buf_get_name(0) == f and vim.fn.getline("."):find("failsOnPurpose"), "restored run still jumps to tests", vim.fn.getline("."))
print("probe done: " .. n .. " checks, " .. bad .. " failed")
vim.cmd(bad > 0 and "cquit 1" or "qa!")
