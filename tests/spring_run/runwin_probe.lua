-- The run window beyond plain runs: debugging, renames, filter, input,
-- library frames, browser URLs.
local root = assert(vim.env.PROBE_ROOT, "run through run.sh")
local port = vim.env.PROBE_PORT
local app = root .. "/src/main/java/demo/App.java"
local n, bad = 0, 0
local function check(ok, name, extra)
  n = n + 1
  if not ok then bad = bad + 1 end
  print((ok and "PASS " or "FAIL ") .. name .. ((not ok and extra ~= nil) and ("  -- " .. vim.inspect(extra)) or ""))
end
local function settle(ms) vim.wait(ms or 200, function() return false end) end
vim.o.columns, vim.o.lines = 180, 60

vim.fn.writefile(vim.split([[
package demo;

import org.slf4j.LoggerFactory;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;

@SpringBootApplication
public class App {
    public static void main(String[] args) throws Exception {
        System.out.println("env=" + System.getenv("PROBE_VAR"));
        var log = LoggerFactory.getLogger(App.class);
        if (args.length > 0) {
            System.out.print("Name? ");
            System.out.flush();
            var in = new java.util.Scanner(System.in);
            System.out.println("Hello " + in.nextLine());
            log.info("plain info");
            log.warn("careful");
            log.error("it broke", new IllegalStateException("needle"));
            while (in.hasNextLine()) {
                String line = in.nextLine();
                if (line.equals("quit")) return;
                log.info("info " + line);
                log.warn("warn " + line);
            }
        }
        SpringApplication.run(App.class, args);
        int answer = 42;
        System.out.println("answer=" + answer);
        try {
            org.springframework.util.Assert.notNull(null, "library frame");
        } catch (IllegalArgumentException e) {
            log.error("caught", e);
        }
    }
}]], "\n"), app)
vim.fn.writefile({ "server.port=" .. port, "server.servlet.context-path=/shop" }, root .. "/src/main/resources/application.properties")
local store = require("config.spring_run.store")
store.save(root, {
  { name = "Web", mainClass = "demo.App", module = "bootrun-probe", env = { PROBE_VAR = "one" } },
  { name = "Ask", mainClass = "demo.App", module = "bootrun-probe", args = "ask" },
})
vim.lsp.config("java_analyzer", { init_options = { downloadSources = false } }) -- no network
vim.cmd("edit " .. app)
local code_win = vim.api.nvim_get_current_win()
assert(vim.wait(180000, function()
  local c = vim.lsp.get_clients({ name = "java_analyzer" })[1]
  if not c then return false end
  local ok, r = pcall(function() return c:request_sync("java-analyzer/springBootMainClasses", {}, 15000) end)
  return ok and r and r.result and #r.result.mainClasses > 0
end, 500), "server not ready")
assert(vim.lsp.get_clients({ name = "java_analyzer" })[1].config.init_options.downloadSources == false)

local panel = require("config.spring_run.panel")
local run_log = require("config.spring_run.run_log")
local runner = require("config.spring_run")
local dap = require("dap")
local answers, prompts, notes = {}, {}, {}
vim.ui.input = function(opts, cb) table.insert(prompts, opts.prompt) local a = table.remove(answers, 1) vim.schedule(function() cb(a) end) end
vim.ui.select = function(items, _, cb)
  local a = table.remove(answers, 1)
  vim.schedule(function()
    for _, item in ipairs(items) do if type(item) == "string" and item:find(a, 1, true) then return cb(item) end end
    cb(nil)
  end)
end
local notify = vim.notify
vim.notify = function(msg, ...) table.insert(notes, msg) return notify(msg, ...) end
local function keys(k) vim.api.nvim_feedkeys(vim.keycode(k), "xt", false) settle() end
local function bufof(name)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b) == "java-analyzer-run://" .. root .. "/" .. name then return b end
  end
  return -1
end
local function text(name) return table.concat(vim.api.nvim_buf_get_lines(bufof(name), 0, -1, false), "\n") end
local function header(name)
  local w = vim.fn.bufwinid(bufof(name))
  return w == -1 and "" or vim.api.nvim_eval_statusline(vim.wo[w].winbar, { winid = w, use_winbar = true, maxwidth = 220 }).str
end
local function until_header(name, pat, ms) return vim.wait(ms or 60000, function() return header(name):find(pat) ~= nil end, 30) end
local function until_text(name, s, ms) return vim.wait(ms or 30000, function() return text(name):find(s, 1, true) ~= nil end, 30) end
local function jvms() return #vim.split(vim.trim(vim.system({ "pgrep", "-f", "^[^ ]*java .*" .. root .. "/target/classes.* demo.App" }):wait().stdout), "\n", { trimempty = true }) end
local function sessions() return vim.tbl_count(dap.sessions()) end
local function cursor_on(name, s)
  for i, l in ipairs(vim.split(text(name), "\n")) do
    if l:find(s, 1, true) then vim.api.nvim_win_set_cursor(0, { i, 0 }) return l end
  end
end
local function line_of(s) for i, l in ipairs(vim.fn.readfile(app)) do if l:find(s, 1, true) then return i end end end

-- URLs
local function url(line) return select(2, run_log.endpoint(line)) end
local prefix = "2025-01-01T10:00:00.000Z  INFO 1 --- [main] o.s.b.w.e.tomcat.TomcatWebServer  : "
for _, case in ipairs({
  { "Tomcat started on port 8443 (https) with context path '/x'", "https://localhost:8443/x" },
  { "Tomcat started on port 8080 (http) with context path '/'", "http://localhost:8080" },
  { "Tomcat started on port(s): 8081 (http) with context path ''", "http://localhost:8081" },
  { "Tomcat started on ports 8443 (https), 8080 (http) with context path '/a/b'", "https://localhost:8443/a/b" },
  { "Tomcat started on ports 8080 (http), 8443 (https)", "http://localhost:8080" },
  { "Jetty started on port 8443 (ssl, http/1.1) with context path '/'", "https://localhost:8443" },
  { "Netty started on port 8080", "http://localhost:8080" },
  { "Netty RSocket started on port 7000", nil },
  { "gRPC Server started on port 9090", nil },
}) do
  check(url(prefix .. case[1]) == case[2], "url: " .. case[1], url(prefix .. case[1]))
end

-- run, then debug the same config from outside the window: the port is freed
vim.cmd("SpringBootRun Web")
check(until_header("Web", "Running on :" .. port), "runs", header("Web"))
local opened
vim.ui.open = function(u) opened = u end
panel.browse()
check(opened == "http://localhost:" .. port .. "/shop", "browser honours the context path", opened)
vim.api.nvim_win_set_cursor(code_win, { line_of("answer=" ), 0 })
dap.set_breakpoint()
local before = vim.fn.winlayout()
vim.cmd("SpringBootDebug Web")
check(until_header("Web", "Building"), "debug builds in the tab")
check(until_header("Web", "Debugging", 60000), "tab state Debugging", header("Web"))
local stopped = vim.wait(90000, function() return dap.session() ~= nil and dap.session().stopped_thread_id ~= nil end, 50)
check(stopped, "breakpoint hit", text("Web"))
settle(500)
check(jvms() == 1, "the running app was stopped first", jvms())
check(header("Web"):find("Debugging on :" .. port .. "  started in", 1, true), "port and startup time while debugging", header("Web"))
check(text("Web"):find("env=one", 1, true) and not text("Web"):find("answer=42", 1, true), "output so far, env", text("Web"))
check(not text("Web"):find("\27", 1, true), "no escape codes")
check(vim.api.nvim_win_get_buf(code_win) == vim.fn.bufnr(app) and vim.fn.bufwinid(bufof("Web")) ~= -1, "source in the code window, run window still there")
local heights = {}
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
  heights[vim.bo[vim.api.nvim_win_get_buf(w)].filetype] = vim.api.nvim_win_get_height(w)
end
print("windows while debugging: " .. vim.inspect(heights))
check(heights["dap-repl"] and heights.java >= 5 and heights["spring-boot-run"] >= 5, "dap-ui and the run window share the screen", heights)
local repl
for _, b in ipairs(vim.api.nvim_list_bufs()) do if vim.bo[b].filetype == "dap-repl" then repl = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") end end
check(repl and repl:find("env=one", 1, true) and not repl:find("\27", 1, true), "the REPL still gets the output, readable")
local ns = vim.api.nvim_get_namespaces()["java-analyzer-test-output"]
local colored = vim.iter(vim.api.nvim_buf_get_extmarks(bufof("Web"), ns, 0, -1, { details = true })):any(function(m) return m[4].hl_group == "DiagnosticOk" end)
check(colored, "log colors while debugging")
notes = {}
panel.open() answers = { "x" } keys("a")
check(#prompts == 0 and (notes[1] or ""):find("No input while debugging"), "no input for a debugged app", notes)
dap.continue()
check(until_text("Web", "answer=42"), "continue, output arrives", text("Web"))
check(until_text("Web", "library frame"), "stack trace", text("Web"))
panel.stop()
check(until_header("Web", "Stopped", 15000) and jvms() == 0 and sessions() == 0, "stop ends the session and the JVM", { header("Web"), jvms(), sessions() })
check(text("Web"):find("Process finished with exit code", 1, true), "trailer")
settle(500)
check(vim.deep_equal(vim.fn.winlayout(), before), "window layout is back", vim.fn.winlayout())
dap.clear_breakpoints()

-- frames, own and library
vim.api.nvim_set_current_win(vim.fn.bufwinid(bufof("Web")))
cursor_on("Web", "at demo.App.main(") keys("<CR>")
check(vim.api.nvim_buf_get_name(0) == app and vim.fn.getline("."):find("Assert.notNull", 1, true), "own frame", vim.fn.getline("."))
panel.open()
local frame = cursor_on("Web", "at org.springframework.util.Assert.notNull(") keys("<CR>")
vim.wait(20000, function() return vim.api.nvim_buf_get_name(0):find("Assert%.java$") ~= nil end, 50)
check(vim.api.nvim_buf_get_name(0):find("Assert%.java$") and vim.api.nvim_get_current_win() == code_win, "library frame opens the class", vim.api.nvim_buf_get_name(0))
local wanted = math.min(tonumber(frame:match(":(%d+)%)")), vim.api.nvim_buf_line_count(0))
check(vim.fn.line(".") == wanted, "at the frame's line", { vim.fn.line("."), wanted })
local out = require("config.spring_run.test_output")
local view = { source_roots = { root .. "/src/main/java" }, own = {} }
out.goto_line(view, "\tat java.base/java.util.ArrayList$Itr.next(ArrayList.java:99999)")
vim.wait(20000, function() return vim.api.nvim_buf_get_name(0):find("ArrayList%.java$") ~= nil end, 50)
check(vim.api.nvim_buf_get_name(0):find("ArrayList%.java$") and vim.fn.line(".") == vim.fn.line("$"), "JDK class, module prefix, line clamped", { vim.api.nvim_buf_get_name(0), vim.fn.line(".") })
notes = {}
out.goto_line(view, "\tat no.such.Thing.run(Thing.java:1)")
vim.wait(10000, function() return #notes > 0 end, 50)
check((notes[1] or ""):find("No source found for no.such.Thing", 1, true), "unknown class says so", notes)
settle(2000)
local servers = #vim.lsp.get_clients({ name = "java_analyzer" })
check(servers == 1, "library sources reuse the project's server", servers)
check(require("config.spring_run.lsp").client(root .. "/src/main/java").root_dir == root, "the project's server is still found")
vim.cmd("buffer " .. vim.fn.bufnr(app))

-- rerun as a run after debugging; restart by nvim-dap itself
vim.cmd("SpringBootDebug Web")
check(until_header("Web", "Debugging on") and until_text("Web", "library frame"), "debug again")
dap.restart()
check(vim.wait(20000, function() return not text("Web"):find("library frame", 1, true) end, 10) and until_text("Web", "library frame") and until_header("Web", "Debugging on"), "nvim-dap's restart keeps the tab", header("Web"))
check(sessions() == 1 and jvms() == 1, "one session", { sessions(), jvms() })
panel.rerun()
check(until_header("Web", "Running on") and sessions() == 0 and jvms() == 1, "rerun replaces the session by a process", { header("Web"), sessions(), jvms() })
-- stop while the debugger is still launching
panel.debug()
check(until_header("Web", "Debugging"), "debug button")
panel.stop()
check(until_header("Web", "Stopped", 15000), "stop while launching", header("Web"))
settle(1500)
check(jvms() == 0 and sessions() == 0, "nothing is left behind", { jvms(), sessions() })

-- launched with the cursor in the run window
vim.api.nvim_set_current_win(code_win)
vim.api.nvim_win_set_cursor(code_win, { line_of("answer="), 0 })
dap.set_breakpoint()
panel.open() keys("d")
check(vim.wait(90000, function() return dap.session() ~= nil and dap.session().stopped_thread_id ~= nil end, 50), "d in the run window")
settle(500)
check(header("Web"):find("Debugging") and vim.api.nvim_win_get_buf(code_win) == vim.fn.bufnr(app), "the source does not replace the run window")
panel.stop() until_header("Web", "Stopped", 15000)
dap.clear_breakpoints()
vim.api.nvim_set_current_win(code_win)

-- rename while running
vim.cmd("SpringBootRun Web") until_header("Web", "Running on")
local buf = bufof("Web")
local configs = store.load(root)
configs[1].name = "Shop 100%"
store.save(root, configs)
panel.renamed(root, "Web", "Shop 100%")
check(bufof("Shop 100%") == buf and bufof("Web") == -1 and header("Shop 100%"):find("Shop 100%%.*Running on"), "the tab is renamed, still running", header("Shop 100%"))
check(jvms() == 1, "the process survives a rename")
panel.rerun()
check(until_header("Shop 100%", "Building") and until_header("Shop 100%", "Running on") and jvms() == 1 and bufof("Shop 100%") == buf, "rerun after a rename", jvms())
runner.run("Shop 100%", root)
check(until_header("Shop 100%", "Building") and until_header("Shop 100%", "Running on") and jvms() == 1 and bufof("Shop 100%") == buf, "a new launch reuses the tab", jvms())
-- the old name is free again
table.insert(configs, { name = "Web", mainClass = "demo.App", module = "bootrun-probe" })
store.save(root, configs)
panel.stop() until_header("Shop 100%", "Stopped")
runner.run("Web", root)
check(until_header("Web", "Running on"), "a new config may take the old name", header("Web"))
-- deleted
table.remove(configs)
store.save(root, configs)
notes = {}
panel.rerun()
check((notes[1] or ""):find("Web was deleted", 1, true) and jvms() == 1, "rerun of a deleted config says so", notes)
panel.renamed(root, "Shop 100%", "Web")
check(bufof("Web") == buf and vim.wait(10000, function() return jvms() == 0 end, 50), "a rename onto a deleted config's tab replaces it", jvms())
configs[1].name = "Web"
store.save(root, configs)

-- input
vim.cmd("SpringBootRun Ask")
until_text("Ask", "classpath entries") settle(1500)
panel.open()
prompts, answers = {}, { "Ann" }
keys("a")
check(prompts[1] == "Name? ", "the program's prompt is shown", prompts)
check(until_text("Ask", "Name? Ann\nHello Ann"), "input is echoed and arrives", text("Ask"))
until_text("Ask", "needle")

-- filter
local full = text("Ask")
answers = { "WARN" } keys("f")
check(header("Ask"):find("Filter: WARN+", 1, true), "header states the filter", header("Ask"))
local function shows(s) return text("Ask"):find(s, 1, true) ~= nil end
check(shows("careful") and shows("it broke") and shows("\tat demo.App.main") and shows("needle") and not shows("plain info") and not shows("Hello"), "WARN: warnings, errors and their stack traces", text("Ask"))
answers = { "one" } keys("a")
check(until_text("Ask", "warn one", 5000) and not shows("info one"), "live output respects the filter", text("Ask"))
answers = { "ERROR" } keys("f")
check(shows("it broke") and shows("needle") and not shows("careful"), "ERROR", text("Ask"))
answers = { "All" } keys("f")
check(shows(full) and shows("info one") and not header("Ask"):find("Filter"), "clearing restores everything", text("Ask"))
answers = { "Text", "NEEDLE" } keys("f") settle()
check(shows("it broke") and shows("needle") and not shows("careful") and header("Ask"):find('Filter: "NEEDLE"', 1, true), "a text in the stack trace finds the whole entry", { header("Ask"), text("Ask") })
answers = { "two needle" } keys("a")
check(until_text("Ask", "warn two needle", 5000) and shows("info two needle"), "live text filter")
answers = { "quit" } keys("a")
check(until_header("Ask", "Exit code 0", 10000) and shows("Process finished with exit code 0"), "end of the program", header("Ask"))
answers = { "INFO" } keys("f") answers = { "All" } keys("f")
check(shows(full) and text("Ask"):find("Process finished with exit code 0$"), "the trailer stays last", text("Ask"))
notes = {} keys("a")
check((notes[1] or ""):find("Nothing is running", 1, true), "no input without a process", notes)
keys("c")
check(text("Ask") == "", "clear")

-- crash under the debugger: exit code
configs[1].args, configs[1].vmArgs = "", "-Dserver.port=99999"
store.save(root, configs)
runner.debug("Web", root)
check(until_header("Web", "Exit code 1") and text("Web"):find("Process finished with exit code 1", 1, true), "exit code of a debugged app", header("Web"))
configs[1].vmArgs = "-XX:NoSuchFlag"
store.save(root, configs)
runner.debug("Web", root) until_header("Web", "Building")
check(vim.wait(30000, function() local h = header("Web") return h ~= "" and not h:find("Building") and not h:find("Debugging") end, 50), "a JVM that does not start ends the tab too", header("Web"))
print("after a failed launch: " .. header("Web") .. "\n" .. text("Web"))
check(jvms() == 0 and sessions() == 0, "clean at the end", { jvms(), sessions() })
print("probe done: " .. n .. " checks, " .. bad .. " failed")
vim.cmd(bad > 0 and "cquit 1" or "qa!")
