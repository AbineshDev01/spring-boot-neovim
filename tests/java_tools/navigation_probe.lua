-- Whole addresses behind the mappings, and from an address to its method.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local main, test = "src/main/java/shop/UserController.java", "src/test/java/shop/Calls.java"
local function file(path, lines) vim.fn.writefile(lines, T.root .. "/" .. path) end
file(main, {
  "package shop;", "", "import org.springframework.web.bind.annotation.*;", "",
  "@RestController", '@RequestMapping("/api/users")', "class UserController {",
  "  @GetMapping", '  String all() { return ""; }',
  '  @GetMapping("/{id}")', '  String one(@PathVariable long id) { return ""; }',
  '  @PutMapping("/{id}")', '  String update(@PathVariable long id) { return ""; }',
  '  @GetMapping("/me")', '  String me() { return ""; }', "}",
})
file(test, {
  "package shop;", "", "class Calls {", "  void a() {",
  '    mvc.perform(put("/api/users/{id}", 1));',
  '    rest.getForObject("http://localhost:8080/api/users/me?x=1", String.class);',
  '    rest.getForObject("/api/users/" + id, String.class);',
  '    rest.delete("/api/users/7");',
  "  }", "}",
})
T.edit(main)
check(T.ready(), "the project is imported")
local buf, ns = vim.api.nvim_get_current_buf(), vim.api.nvim_create_namespace("spring-endpoint-paths")
local function hints()
  return vim.tbl_map(function(mark)
    return (mark[2] + 1) .. mark[4].virt_text[1][1]
  end, vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true }))
end
local wanted = { "8  GET /api/users", "10  GET /api/users/{id}", "12  PUT /api/users/{id}", "14  GET /api/users/me" }
check(wait(function() return vim.deep_equal(hints(), wanted) end, 20000), "whole addresses", hints())
vim.api.nvim_buf_set_lines(buf, 5, 6, false, { '@RequestMapping("/v2")' })
vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
check(wait(function() return hints()[2] == "10  GET /v2/{id}" end), "they follow the class mapping", hints())
vim.cmd("SpringEndpointPaths")
check(#hints() == 0, "hidden")
vim.cmd("SpringEndpointPaths")
check(wait(function() return #hints() == 4 end), "shown again")
vim.cmd("silent undo")
vim.cmd("silent write")

local function goes(text, line)
  T.edit(test)
  T.at(text)
  T.keys(" jg")
  local there = wait(function() return vim.fn.expand("%:t") == "UserController.java" and vim.fn.line(".") == line end, 5000)
  check(there, text .. " leads to line " .. line, { vim.fn.expand("%:t"), vim.fn.line("."), T.notes })
end
T.settle(10500) -- the list of endpoints is kept for ten seconds
goes("/api/users/{id}", 13)
goes("localhost:8080", 15)
goes('/api/users/"', 11)
T.edit(test) T.at("/api/users/7") T.notes = {}
T.keys(" jg")
check(T.noted("No method answers DELETE /api/users/7"), "another method is no match")
T.answers = { "PUT" }
vim.cmd("SpringEndpoint https://example.org/api/users/5?tab=1")
check(wait(function() return vim.fn.expand("%:t") == "UserController.java" and vim.fn.line(".") == 13 end, 5000), "a pasted address asks which method")

-- who calls it
vim.fn.mkdir(T.root .. "/web", "p")
file("web/a.ts", { "fetch(`/api/users/${id}`);", "axios.put(`/api/users/${id}`, u);", 'fetch("/api/users/me");', 'fetch("/api/usersettings/1");' })
file("web/a.http", { "GET {{host}}/api/users/5", "", "###", "PUT {{host}}/api/users/5" })
local function callers(text)
  T.edit(main)
  T.at(text)
  T.asked, T.answers = {}, { false }
  T.keys(" jW")
  wait(function() return #T.asked > 0 end, 8000)
  T.settle(100)
  return T.asked[1] or ""
end
local put = callers("String update")
check(put:find("a.http:4", 1, true) and put:find("a.ts:2", 1, true) and put:find("Calls.java:5", 1, true), "callers of PUT", put)
check(not put:find("a.ts:1", 1, true) and not put:find("a.http:1", 1, true), "not those of GET", put)
local get = callers("String one")
check(get:find("a.ts:1", 1, true) and get:find("Calls.java:7", 1, true), "callers of GET", get)
check(not get:find("a.ts:3", 1, true) and not get:find("usersettings", 1, true), "not those of another path", get)
T.done()
