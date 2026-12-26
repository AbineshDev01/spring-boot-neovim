-- The refactoring menu: forms, preview, apply, undo; the result must compile.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local src = "src/main/java/shop/"
local service = src .. "pricing/PriceService.java"
local function compiles(name)
  local r = vim.system({ "mvn", "-o", "-q", "clean", "compile" }, { cwd = T.root, text = true }):wait()
  check(r.code == 0, name, (r.stdout or ""):sub(1, 1500))
end
local function menu(where, ...)
  T.at(where)
  T.answers = { ... }
  T.asked = {}
  T.notes = {}
  T.keys(" jf")
  T.settle(300)
end
local function on(filetype)
  local ok = wait(function() return T.win(filetype) ~= nil end, 10000)
  if ok then vim.api.nvim_set_current_win(T.win(filetype)) end
  return ok
end
local function row(text)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  T.at(text)
end
local function apply(name)
  check(on("diff"), name .. ": preview", T.notes)
  local shown = T.text("diff")
  T.keys("<CR>")
  local ok, all = T.noted("changed")
  check(ok, name .. ": applied", all)
  check(T.win("java-refactor") == nil and T.win("diff") == nil, name .. ": windows are closed")
  return shown
end
local function undo(name)
  vim.cmd("JavaRefactor undo")
  local ok, all = T.noted("Undone")
  check(ok, name .. ": undone", all)
  T.settle(300)
end

T.edit(service)
check(T.ready(), "the project is imported")
local original = T.read(service)

-- the menu
menu("price(String", false)
check(wait(function() return T.asked[1] end, 10000), "the menu opens")
for _, item in ipairs({ "Rename", "Change signature", "Extract superclass", "Introduce parameter object", "Extract variable" }) do
  check(T.asked[1] and T.asked[1]:find(item, 1, true), "the menu has " .. item, T.asked)
end
check(not T.asked[1]:find("Undo") and not T.asked[1]:find("Invert"), "and nothing that is impossible here", T.asked)

-- change signature
menu("price(String", "Change signature")
check(on("java-refactor"), "the form opens")
T.answers = { "unitPrice" } row("Name") T.keys("<CR>")
T.answers = { "java.util.Locale locale", "java.util.Locale.ROOT" } T.keys("a")
check(T.text("java-refactor"):find("java.util.Locale locale   calls pass java.util.Locale.ROOT", 1, true), "a parameter is added", T.text("java-refactor"))
row("int amount") T.keys("K")
check(T.text("java-refactor"):find("1 +int amount\n.*2 +String product"), "parameters move", T.text("java-refactor"))
T.keys("p")
check(on("diff"), "change signature: preview")
local shown = T.text("diff")
check(shown:find("OrderController.java", 1, true) and shown:find("+        return prices.unitPrice(amount, product, java.util.Locale.ROOT);", 1, true), "the preview shows the calls", shown)
check(T.read(service) == original, "nothing is written yet")
T.keys("q")
check(T.win("java-refactor") and vim.api.nvim_get_current_win() == T.win("java-refactor"), "q goes back to the form")
T.keys("p")
apply("change signature")
check(T.read(service):find("unitPrice(int amount, String product, java.util.Locale locale)", 1, true), "it is written")
compiles("change signature compiles")
undo("change signature")
check(T.read(service) == original, "the file is as before", T.read(service))
compiles("and compiles again")

-- a mistake keeps the form
menu("price(String", "Change signature")
on("java-refactor")
T.answers = { "not a name" } row("Name") T.keys("<CR>") T.keys("p")
T.settle(1500)
check(T.win("java-refactor") and not T.win("diff") and #T.notes > 0, "a wrong name is reported and the form stays", T.notes)
T.keys("q")

-- code that changes while the preview is open
menu("isCheap(String", "Invert", "isDear")
check(on("diff"), "invert boolean: preview")
vim.api.nvim_buf_set_lines(vim.fn.bufnr(T.root .. "/" .. service), 0, 0, false, { "// changed" })
T.keys("<CR>")
check(T.noted("this is the new preview"), "a change meanwhile shows the new preview")
apply("invert boolean")
check(vim.bo[vim.fn.bufnr(T.root .. "/" .. service)].modified, "a file with own unsaved changes stays unsaved")
check(T.read(src .. "OrderController.java"):find('!prices.isDear("tea")', 1, true), "the others are saved", T.read(src .. "OrderController.java"))
vim.cmd("silent wall")
compiles("invert boolean compiles")
undo("invert boolean")
vim.cmd("silent wall")
compiles("undone, it compiles")

-- the rest: each applied, compiled and undone
local function case(name, file, where, answers, form, expected)
  T.edit(file)
  menu(where, unpack(answers))
  if form then
    if not on("java-refactor") then return check(false, name .. ": form", { T.asked, T.notes }) end
    form()
    T.keys("p")
  end
  apply(name)
  for path, text in pairs(expected) do
    local content = T.read(path)
    check(text == false and content == nil or text and content and content:find(text, 1, true), name .. ": " .. vim.fs.basename(path), content)
  end
  compiles(name .. " compiles")
  undo(name)
  for path in pairs(expected) do
    check(vim.fn.bufloaded(T.root .. "/" .. path) == 0 or not vim.bo[vim.fn.bufnr(T.root .. "/" .. path)].modified, name .. ": saved after undo")
  end
end
vim.cmd("edit " .. T.root .. "/" .. service)
vim.api.nvim_buf_set_lines(0, 0, 1, false, {})
vim.cmd("silent write")
check(T.read(service) == original, "back at the start", T.read(service))

case("extract interface", service, "PriceService {", { "Extract interface" }, function()
  T.answers = { "Prices" } row("Name") T.keys("<CR>")
  row("isCheap") T.keys("<CR>")
end, { [src .. "pricing/Prices.java"] = "long price(String product, int amount);", [service] = "implements Prices" })
check(T.read(src .. "pricing/Prices.java") == nil, "undo deletes the new file")
case("move to a package", service, "class PriceService", { "Move", "Another package", "Other package", "shop.money.core" }, nil,
  { [src .. "money/core/PriceService.java"] = "package shop.money.core;", [service] = false, [src .. "OrderController.java"] = "import shop.money.core.PriceService;" })
check(T.read(service) == original, "undo moves it back", T.read(service))
case("move a static method", service, "currency()", { "Move", "OrderController", "OrderController" }, nil,
  { [src .. "OrderController.java"] = "String currency()" })
case("parameter object", service, "price(String", { "parameter object" }, function()
  T.answers = { "PriceRequest" } row("Class name") T.keys("<CR>")
end, { [src .. "pricing/PriceRequest.java"] = "record PriceRequest(String product, int amount)" })
case("extract superclass", src .. "pricing/PriceLog.java", "class PriceLog", { "Extract superclass" }, function()
  T.answers = { "AskLog" } row("Name") T.keys("<CR>")
  row("onAsked") T.keys("<CR>")
end, { [src .. "pricing/AskLog.java"] = "onAsked(PriceAsked", [src .. "pricing/PriceLog.java"] = "extends AskLog" })
case("pull up", src .. "ShopController.java", "total()", { "Pull members up" }, function() end,
  { [src .. "BaseController.java"] = "int total()" })
case("push down", src .. "BaseController.java", "class BaseController", { "Push members down" }, function()
  row("ready()") T.keys("<CR>")
end, { [src .. "ShopController.java"] = "boolean ready()", [src .. "OrderController.java"] = "boolean ready()" })

-- what cannot be done is said, and nothing changes
T.edit(src .. "OrderController.java")
menu("greeting()", "Pull members up")
on("java-refactor")
T.keys("p")
check(T.noted("`prices` is a final field"), "a field set in the constructor cannot move up")
T.keys("q")
vim.cmd("silent! %bwipeout!")
T.done()
