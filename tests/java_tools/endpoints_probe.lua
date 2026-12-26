-- Against the real server and a real application: endpoints, a request to the
-- running application, health and log levels, reload, coverage, new tests.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local src = "src/main/java/shop/"
vim.fn.mkdir(T.root .. "/.java-analyzer", "p")
vim.fn.writefile({ vim.json.encode({ { name = "Shop", mainClass = "shop.ShopApplication", module = "java-tools-probe", args = "--management.endpoints.web.exposure.include=health,loggers" } }) }, T.root .. "/.java-analyzer/run-configs.json")
T.edit(src .. "OrderController.java")
check(T.ready(), "the project is imported")
T.answers = { "/orders/{product}/price" }
T.at("package") T.keys(" ja")
check(wait(function() return vim.api.nvim_win_get_cursor(0)[1] > 15 end, 8000), "the list of endpoints jumps to the method", T.asked)

local panel = require("config.spring_run.panel")
require("config.spring_run").run("Shop", T.root)
check(wait(function() return panel.running()[1] and panel.running()[1].state == "running" and panel.running()[1].port end, 90000), "the application runs")
vim.api.nvim_set_current_win(vim.fn.bufwinid(vim.fn.bufnr("OrderController.java")))
T.at("prices.price(product")
T.keys(" jh")
check(wait(function() return vim.bo.filetype == "http" end, 8000), "a request opens")
local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
check(text:find("### OrderController.price", 1, true) and text:find("GET {{host}}/orders/", 1, true), "for the method at the cursor", text)
T.keys("<CR>")
local function response() local b = vim.fn.bufnr("http://response") return b ~= -1 and vim.api.nvim_buf_get_lines(b, 0, -1, false)[1] or "" end
check(wait(function() return response():find("^%d+$") end, 8000), "the running application answers", { response(), text })

T.notes, T.answers = {}, { "Health" }
T.keys(" jo")
check(T.noted("The application is UP"), "health", T.notes)
T.answers = { "Log level", "shop  ", "DEBUG" }
T.keys(" jo")
local ok, all = T.noted("logs DEBUG")
check(ok, "a log level changes", { all, T.asked })

-- a saved change reaches the application through DevTools
T.edit(src .. "pricing/PriceService.java")
T.at("return amount * 100L")
vim.api.nvim_set_current_line("        return amount * 777L;")
vim.cmd("silent write")
local answer
check(wait(function()
  vim.wait(500)
  local port = panel.running()[1] and panel.running()[1].port
  answer = vim.system({ "curl", "-s", ("http://localhost:%s/orders/tea/price"):format(port or 1) }, { text = true }):wait().stdout
  return answer == "777"
end, 60000), "a saved change is live", { answer, T.notes })
panel.stop()
wait(function() return #panel.running() == 0 end, 20000)

-- a new test, run with coverage
T.answers = { "Create" }
T.keys(" jt")
check(wait(function() return vim.fs.basename(vim.api.nvim_buf_get_name(0)) == "PriceServiceTest.java" end, 8000), "a test is created")
check(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find("@InjectMocks", 1, true), "with mocks", vim.api.nvim_buf_get_lines(0, 0, -1, false))
T.at("void works()")
vim.api.nvim_buf_set_lines(0, vim.api.nvim_win_get_cursor(0)[1], vim.api.nvim_win_get_cursor(0)[1], false, { '        priceService.price("tea", 1);' })
vim.cmd("silent write")
T.settle(1500)
T.notes = {}
T.keys(" tc")
ok, all = T.noted("Coverage:", 90000)
check(ok, "coverage is measured", all)
T.keys(" jt")
wait(function() return vim.fs.basename(vim.api.nvim_buf_get_name(0)) == "PriceService.java" end, 5000)
local ns, groups = vim.api.nvim_get_namespaces()["java-coverage"], {}
for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do groups[mark[4].number_hl_group] = true end
check(groups.JavaCovered and groups.JavaNotCovered, "and the class shows it", groups)

vim.cmd("edit " .. T.root .. "/http/complete.http")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "GET http://localhost:1/" })
local paths
require("config.http.completion").new():get_completions({ bufnr = 0, cursor = { 1, 23 }, line = "GET http://localhost:1/" }, function(r) paths = r.items end)
wait(function() return paths end, 15000)
check(paths and #paths > 0 and paths[1].label:find("^/") and paths[1].textEdit.range.start.character == 22, "a .http file completes the endpoints", paths)
vim.cmd("silent! bwipeout!")
T.edit(src .. "OrderController.java")
T.answers = { "Create" }
T.keys(" jt")
wait(function() return vim.fs.basename(vim.api.nvim_buf_get_name(0)) == "OrderControllerTest.java" end, 8000)
vim.cmd("silent write")
local r = vim.system({ "mvn", "-o", "-q", "test-compile" }, { cwd = T.root, text = true }):wait()
check(r.code == 0, "the generated tests compile", (r.stdout or ""):sub(1, 1200))
vim.cmd("silent! %bwipeout!")
T.done()
