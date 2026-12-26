-- Icons for beans, advice and events, and following them.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local gutter = require("config.spring_gutter")
local src = "src/main/java/shop/"
T.edit(src .. "OrderController.java")
check(T.ready(), "the project is imported")
local ns = vim.api.nvim_get_namespaces()["spring-gutter"]
local function icons()
  local found = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do
    table.insert(found, mark[2] + 1 .. mark[4].sign_hl_group:gsub("SpringGutter", " "))
  end
  return found
end
local function file() return vim.fs.basename(vim.api.nvim_buf_get_name(0)) .. ":" .. vim.api.nvim_win_get_cursor(0)[1] end
check(wait(function() return #icons() > 0 end), "the injection has an icon", icons())
T.at("PriceService prices)")
T.keys(" jg")
check(wait(function() return file() == "PriceService.java:7" end, 5000), "an injection leads to its bean", file())
check(wait(function() return #icons() >= 3 end), "bean, advised method and event have icons", icons())
T.keys(" jg")
check(wait(function() return file():find("OrderController") end, 5000), "a bean leads to where it is injected", file())
T.edit(src .. "pricing/PriceService.java")
T.at("price(String")
T.keys(" jg")
check(wait(function() return file() == "PriceLog.java:12" end, 5000), "a method leads to its advice", file())
wait(function() return #icons() >= 2 end)
T.keys(" jg")
check(wait(function() return file() == "PriceService.java:14" end, 5000), "advice leads to what it advises", file())
T.at("publishEvent")
T.keys(" jg")
check(wait(function() return file() == "PriceLog.java:15" end, 5000), "an event leads to its listener", file())
T.notes = {}
T.at("package")
T.keys(" jg")
check(T.noted("Nothing in Spring"), "a line without links says so")

-- changes
T.edit(src .. "pricing/PriceService.java")
wait(function() return #icons() >= 3 end)
local before = #icons()
vim.api.nvim_buf_set_lines(0, 0, 0, false, { "// one more line" })
T.at("price(String")
T.keys(" jg")
check(wait(function() return file():find("PriceLog") end, 5000), "links work while the text moved", file())
T.edit(src .. "pricing/PriceService.java")
T.at("events.publishEvent")
vim.cmd("normal! dd")
check(wait(function() return #icons() == before - 1 end, 10000), "a removed event loses its icon", icons())
T.edit(src .. "pricing/PriceLog.java")
check(wait(function() return #icons() == 2 end, 10000), "and its listener, in another file, too", icons())
vim.cmd("silent! %bwipeout!")
T.done()
