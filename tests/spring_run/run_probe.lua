local root = assert(vim.env.PROBE_ROOT, "run through run.sh")
local port = vim.env.PROBE_PORT -- port + 1 is free for a probe too
local other_port = tostring(tonumber(port) + 1)
local app = root .. "/src/main/java/demo/App.java"
local json = root .. "/.java-analyzer/run-configs.json"
local n, bad = 0, 0
local function check(ok, name, extra)
  n = n + 1
  if not ok then bad = bad + 1 end
  print((ok and "PASS " or "FAIL ") .. name .. ((not ok and extra ~= nil) and ("  -- " .. vim.inspect(extra)) or ""))
end
local function settle(ms) vim.wait(ms or 200, function() return false end) end
vim.o.columns, vim.o.lines = 180, 50
vim.fn.writefile({ '[{"name":"First","mainClass":"demo.App","module":"bootrun-probe","env":{"PROBE_VAR":"one","DB_PASSWORD":"hunter2"},"workingDirectory":null}]' }, json)
vim.cmd("edit " .. app)
local code_win = vim.api.nvim_get_current_win()
assert(vim.wait(180000, function()
  local c = vim.lsp.get_clients({ name = "java_analyzer" })[1]
  if not c then return false end
  local ok, r = pcall(function() return c:request_sync("java-analyzer/springBootMainClasses", {}, 15000) end)
  return ok and r and r.result and #r.result.mainClasses > 0
end, 500), "server not ready")
local store = require("config.spring_run.store")
local panel = require("config.spring_run.panel")
local dialog = require("config.spring_run.dialog")
local answers = {}
vim.ui.input = function(_, cb) local a = table.remove(answers, 1) vim.schedule(function() cb(a) end) end
vim.ui.select = function(items, opts, cb)
  local a = table.remove(answers, 1)
  vim.schedule(function()
    for _, item in ipairs(items) do
      if (opts.format_item and opts.format_item(item) or item):find(a, 1, true) then return cb(item) end
    end
    cb(nil)
  end)
end
local function keys(k) vim.api.nvim_feedkeys(vim.keycode(k), "xt", false) settle() end
local function bufof(name) return vim.fn.bufnr("java-analyzer-run://" .. root .. "/" .. name) end
local function text(name) return table.concat(vim.api.nvim_buf_get_lines(bufof(name), 0, -1, false), "\n") end
local function header(name)
  local w = vim.fn.bufwinid(bufof(name))
  return w == -1 and "" or vim.api.nvim_eval_statusline(vim.wo[w].winbar, { winid = w, use_winbar = true, maxwidth = 220 }).str
end
local function until_header(name, pat, ms) return vim.wait(ms or 60000, function() return header(name):find(pat) ~= nil end, 30) end
local function http() return vim.system({ "curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", "http://localhost:" .. port .. "/" }):wait().stdout end
local function apps() return #vim.split(vim.trim(vim.system({ "pgrep", "-f", "^[^ ]*java .*" .. root .. "/target/classes.* demo.App" }):wait().stdout), "\n", { trimempty = true }) end

-- <leader>jr reuses the stored config
settle(1500)
vim.fn.search("void main")
vim.fn.maparg("<leader>jr", "n", false, true).callback()
check(until_header("First", "Building"), "<leader>jr uses the stored config, window shows Building")
check(until_header("First", "Running on :" .. port .. "  started in [%d.]+ s"), "header: running, port, startup time", header("First"))
check(#store.load(root) == 1, "<leader>jr created no duplicate config")
check(vim.api.nvim_get_current_win() == code_win, "focus stays in the code")
check(text("First"):find("env=one cwd=" .. root, 1, true), "env and null workingDirectory work")
check(not text("First"):find("\27", 1, true) and text("First"):find("<%d+ classpath entries>"), "clean text, short command line")
local ns = vim.api.nvim_get_namespaces()["java-analyzer-test-output"]
local colors = 0
for _, m in ipairs(vim.api.nvim_buf_get_extmarks(bufof("First"), ns, 0, -1, { details = true })) do
  if m[4].hl_group == "DiagnosticOk" or m[4].hl_group == "DiagnosticHint" then colors = colors + 1 end
end
check(colors > 5, "Spring's log colors", colors)
check(http() == "404", "app answers", http())
local url
vim.ui.open = function(u) url = u end
panel.browse()
check(url == "http://localhost:" .. port, "browse opens the port")

-- run again while running: one process, rebuilt
vim.cmd("SpringBootRun First")
check(until_header("First", "Building") and until_header("First", "Running on") and apps() == 1, "running again replaces the process", apps())
panel.stop()
check(until_header("First", "Stopped", 15000) and apps() == 0, "stop", header("First"))

-- dialog
dialog.open(root)
settle()
local form
local function find_form()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.bo[b].filetype == "spring-boot-configs" and vim.api.nvim_buf_get_lines(b, 0, 1, false)[1]:find("^ Name") then form = w end
  end
end
find_form()
local function ftext() return table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(form), 0, -1, false), "\n") end
check(ftext():find("DB_PASSWORD%s+••••") and not ftext():find("hunter2") and ftext():find("PROBE_VAR%s+one"), "form masks secrets only", ftext())
keys("v") check(ftext():find("hunter2"), "v reveals") keys("v")
keys("c")
check(#store.load(root) == 2 and store.load(root)[2].name == "First (2)", "c copies")
keys("<Tab>")
local function edit(label, ...)
  answers = { ... }
  for i, l in ipairs(vim.split(ftext(), "\n")) do if l:find("^%s+" .. label) then vim.api.nvim_win_set_cursor(form, { i, 0 }) end end
  keys("<CR>") settle(600)
end
edit("Name", "Crash")
check(#store.load(root) == 2 and store.load(root)[2].name == "Crash", "rename does not duplicate", store.load(root))
edit("Name", "First")
check(store.load(root)[2].name == "Crash", "a taken name is refused")
edit("Program arguments", "boom")
edit("VM options", "-Xmx256m")
edit("Working directory", "src")
edit("Active profiles", "dev", "Done")
edit("Environment", "PROBE_VAR=a, b;EXTRA=2")
local c = store.load(root)[2]
check(c.args == "boom" and c.vmArgs == "-Xmx256m" and c.workingDirectory == "src" and c.activeProfiles[1] == "dev" and c.env.EXTRA == "2" and c.env.PROBE_VAR == "a, b", "all fields saved", c)
check(store.load(root)[1].env.EXTRA == nil and store.load(root)[1].args == "", "the original is untouched")
edit("Active profiles", "－ dev", "Done")
check(#store.load(root)[2].activeProfiles == 0, "profiles can be removed again")
for i, l in ipairs(vim.split(ftext(), "\n")) do if l:find("EXTRA") then vim.api.nvim_win_set_cursor(form, { i, 0 }) end end
keys("x")
check(store.load(root)[2].env.EXTRA == nil and store.load(root)[2].env.DB_PASSWORD == "hunter2", "x removes a variable")
check(#vim.fn.readfile(json) > 10, "json is readable")
-- run from the dialog: crash after start
keys("r")
check(vim.api.nvim_get_current_win() == code_win, "dialog closed, focus back")
check(until_header("Crash", "Exit code 1") or until_header("Crash", "Exit code"), "crash shows the exit code", header("Crash"))
check(text("Crash"):find("-Xmx256m -cp", 1, true) and text("Crash"):find("demo.App boom", 1, true), "VM options and arguments are passed")
check(vim.deep_equal(panel.split_args([[ a "b c"  -Dx="y z" "" ]]), { "a", "b c", "-Dx=y z", "" }), "argument quoting")
check(header("Crash"):find("First") and header("Crash"):find("Crash"), "one tab per config")
check(text("Crash"):find("cwd=" .. root .. "/src", 1, true) and text("Crash"):find("Process finished with exit code", 1, true), "working directory, trailer")
panel.open()
for i, l in ipairs(vim.split(text("Crash"), "\n")) do if l:find("at demo.App.explode", 1, true) then vim.api.nvim_win_set_cursor(0, { i, 0 }) end end
keys("<CR>")
check(vim.api.nvim_get_current_win() == code_win and vim.fn.getline("."):find("IllegalStateException"), "<CR> on a frame", vim.fn.line("."))
panel.select_tab(1)
check(header("First") ~= "" and header("Crash") == "", "tabs switch")
panel.select_tab(2)
check(not vim.wo[vim.fn.bufwinid(bufof("Crash"))].number, "no line numbers after switching tabs")
panel.select_tab(1)

-- resources
vim.fn.writefile({ "server.port=" .. other_port }, root .. "/src/main/resources/application.properties")
vim.cmd("SpringBootRun First")
check(until_header("First", "Running on :" .. other_port), "edited application.properties takes effect", header("First"))
vim.fn.writefile({ "server.port=" .. port }, root .. "/src/main/resources/application.properties")
panel.stop() until_header("First", "Stopped")

-- broken build
local src = vim.fn.readfile(app)
vim.fn.writefile({ "package demo; class Broken { int x = \"s\"; }" }, root .. "/src/main/java/demo/Broken.java")
vim.cmd("SpringBootRun First")
check(until_header("First", "Build failed") and text("First"):find("Broken.java:1: error", 1, true), "build errors appear in the window", text("First"))
check(#vim.fn.getqflist() > 0 and vim.fn.getqflist({ winid = 0 }).winid == 0, "quickfix filled, not opened")
vim.fn.delete(root .. "/src/main/java/demo/Broken.java")
-- cancel while building
vim.cmd("SpringBootRun First") until_header("First", "Building") panel.stop() settle(5000)
check(header("First"):find("Stopped") and apps() == 0, "stop during the build cancels the launch", header("First"))
-- shares the bottom with the test console
require("config.spring_run.test_console").begin({ label = "x", log_dir = "/nonexistent" }) settle(400)
check(header("First") == "", "test console replaces the run window")
panel.open()
check(header("First") ~= "" and not require("config.spring_run.test_console").is_open(), "and the other way round")
-- debug gets the same settings
local dap, launched = require("dap"), nil
local real_run = dap.run
dap.run = function(cfg) launched = cfg end
require("config.spring_run").debug("Crash", root)
vim.wait(30000, function() return launched ~= nil end)
check(launched and launched.args[1] == "boom" and launched.vmArgs == "-Xmx256m" and launched.env.PROBE_VAR == "a, b" and launched.cwd == root .. "/src", "debug passes arguments, env and directory", launched)
dap.run = real_run
-- delete, first config
dialog.open(root, "Crash") settle() answers = { "Delete" } keys("x") settle(400)
check(#store.load(root) == 1, "x deletes after asking")
keys("q")
vim.fn.delete(json)
answers = {}
vim.cmd("SpringBootRun") settle(1500)
check(#store.load(root) == 1 and store.load(root)[1].name == "App", "run without configs opens the dialog with a new one", store.load(root))
keys("q")
print("probe done: " .. n .. " checks, " .. bad .. " failed")
vim.cmd(bad > 0 and "cquit 1" or "qa!")
