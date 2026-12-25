-- The configuration store, the dialog's safety, env files and gutter icons.
local root = assert(vim.env.PROBE_ROOT, "run through run.sh")
local app = root .. "/src/main/java/demo/App.java"
local tests = root .. "/src/test/java/demo/ProbeTests.java"
local json = root .. "/.java-analyzer/run-configs.json"
local n, bad = 0, 0
local function check(ok, name, extra)
  n = n + 1
  if not ok then bad = bad + 1 end
  print((ok and "PASS " or "FAIL ") .. name .. ((not ok and extra ~= nil) and ("  -- " .. vim.inspect(extra)) or ""))
end
local function settle(ms) vim.wait(ms or 200, function() return false end) end
local function write(path, text) local f = assert(io.open(path, "wb")) f:write(text) f:close() end
local function read(path) local f = io.open(path, "rb") if not f then return nil end local t = f:read("*a") f:close() return t end
local function mode(path) return bit.band(vim.uv.fs_stat(path).mode, 511) end
local function git(...) return vim.system({ "git", "-C", root, ... }):wait() end
vim.o.columns, vim.o.lines = 180, 50

local store = require("config.spring_run.store")
local env_file = require("config.spring_run.env_file")
local dialog = require("config.spring_run.dialog")
local panel = require("config.spring_run.panel")
local notes, answers, prompts = {}, {}, {}
vim.notify = function(message) table.insert(notes, tostring(message)) end
local function noted(text) return table.concat(notes, "\n"):find(text, 1, true) ~= nil end
-- an answer may be a function, to do something while the prompt is open
local function next_answer() local a = table.remove(answers, 1) if type(a) == "function" then return a() end return a end
vim.ui.input = function(_, cb) vim.schedule(function() cb(next_answer()) end) end
vim.ui.select = function(items, opts, cb)
  table.insert(prompts, opts.prompt)
  vim.schedule(function()
    local a = next_answer()
    for _, item in ipairs(items) do
      if a and (opts.format_item and opts.format_item(item) or item):find(a, 1, true) then return cb(item) end
    end
    cb(nil)
  end)
end
local function keys(k) vim.api.nvim_feedkeys(vim.keycode(k), "xt", false) settle() end
local function form()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.bo[b].filetype == "spring-boot-configs" and vim.api.nvim_buf_get_lines(b, 0, 1, false)[1]:find("^ Name") then return w, b end
  end
end
local function ftext() local _, b = form() return b and table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") or "" end
local function edit(label, ...)
  answers = { ... }
  local w = form()
  vim.api.nvim_set_current_win(w)
  for i, l in ipairs(vim.split(ftext(), "\n")) do if l:find("^%s+" .. label) then vim.api.nvim_win_set_cursor(w, { i, 0 }) end end
  keys("<CR>")
end
local function open(name) notes, prompts = {}, {} dialog.open(root, name) settle() end

-- a file that does not parse
local broken = '[\n  {"name":"Mine","mainClass":"demo.App",\n   oops}\n]\n'
write(json, broken)
local configs, err = store.load(root)
check(#configs == 0 and err and noted("Cannot parse"), "load reports a broken file")
check(store.save(root, { store.default("New", "demo.App", "m") }) == false and read(json) == broken, "save refuses to overwrite it")
answers = {}
open()
check(form() == nil and #prompts == 1 and read(json) == broken, "the dialog does not open over it")
dialog.new(root) settle()
check(form() == nil and read(json) == broken, "neither does adding one")
answers = { "Open the file" }
open()
check(vim.api.nvim_buf_get_name(0) == json and vim.fn.line(".") == 3, "it opens at the error", { vim.api.nvim_buf_get_name(0), vim.fn.line(".") })
vim.cmd("bwipeout!")
write(json, '{"name":"not a list"}')
check(select(2, store.load(root)) ~= nil and not store.save(root, {}), "neither is a file that is not a list")

-- saving
local original = '[{"name":"A","mainClass":"demo.App","module":"m","future":{"x":[1]},"none":null,"env":{"PORT":81,"NUL":null}},{"note":"no main class"},{"name":"Odd","mainClass":"x","activeProfiles":"dev"},{"name":"B","mainClass":"demo.B","module":"m","workingDirectory":null}]'
write(json, original)
open("A")
check(noted("2 entries"), "entries that are not understood are mentioned")
edit("Name", nil)
edit("VM options", nil)
edit("VM options", "")
check(read(json) == original, "cancelled and empty edits do not touch the file")
edit("VM options", "-Xmx1g")
local raw = vim.json.decode(read(json))
check(#raw == 4 and raw[1].vmArgs == "-Xmx1g" and vim.deep_equal(raw[1].future, { x = { 1 } }) and raw[1].none == vim.NIL, "unknown fields survive", raw)
check(raw[3].note == "no main class" and raw[4].activeProfiles == "dev", "entries that are not understood survive", raw)
check(mode(json) == 384, "json is private", mode(json))
check(read(root .. "/.java-analyzer/.gitignore") == "*\n", ".java-analyzer ignores itself")
check(#vim.fn.glob(json .. ".*", false, true) == 0, "no temporary files left")
check(vim.deep_equal(store.env(root, store.find(store.load(root), "A")), { PORT = "81" }), "numbers become text, null is unset")
write(root .. "/.java-analyzer/.gitignore", "mine\n")
edit("VM options", "-Xmx2g")
check(read(root .. "/.java-analyzer/.gitignore") == "mine\n", "an existing .gitignore is left alone")

-- rename notifies the run window
local renamed
local real_renamed = panel.renamed
panel.renamed = function(...) renamed = { ... } end
edit("Name", "B")
check(renamed == nil, "a refused rename is not announced")
edit("Name", "A2")
check(vim.deep_equal(renamed, { root, "A", "A2" }), "a rename is announced", renamed)

-- changed outside while open
renamed, notes = nil, {}
local outside = '[{"name":"Outside","mainClass":"demo.App","module":"m"}]'
edit("Name", function() write(json, outside) return "Lost" end)
check(read(json) == outside and noted("changed outside") and ftext():find("Outside") and not renamed, "an outside change wins and is shown", ftext())
edit("VM options", "-Xmx3g")
check(store.load(root)[1].name == "Outside" and store.load(root)[1].vmArgs == "-Xmx3g", "and can be edited then")
edit("VM options", function() write(json, broken) return "x" end)
check(form() == nil and read(json) == broken, "a file broken meanwhile is kept, the dialog closes")
panel.renamed = real_renamed

-- a symlinked file stays a symlink
write(root .. "/shared.json", outside)
vim.fn.delete(json)
vim.uv.fs_symlink(root .. "/shared.json", json)
check(store.save(root, { store.default("L", "demo.App", "m") }) and vim.uv.fs_lstat(json).type == "link" and read(root .. "/shared.json"):find('"L"'), "a symlink stays one")
vim.fn.delete(json)
check(store.save(root, {}) and not read(json), "nothing to store creates no file")

-- which configuration tests use
write(json, '[{"name":"A","mainClass":"demo.App","module":"m"},{"name":"B","mainClass":"demo.B","module":"m"},{"name":"C","mainClass":"demo.C","module":"o"}]')
local function for_tests(module) return (store.for_tests(store.load(root), module) or {}).name end
check(for_tests("m") == "A" and for_tests("o") == "C" and for_tests("none") == nil, "tests use the module's first configuration")
open("A")
check(ftext():find("Used for tests%s+yes %(first"), "shown as such", ftext())
open("B")
check(ftext():find("Used for tests%s+no"), "the other one is not")
edit("Used for tests")
check(for_tests("m") == "B" and ftext():find("Used for tests%s+yes\n"), "it can be chosen")
open("A") edit("Used for tests")
local marked = vim.tbl_filter(function(c) return c.useForTests end, store.load(root))
check(#marked == 1 and marked[1].name == "A", "at most one per module", marked)
vim.api.nvim_set_current_win(vim.fn.win_getid(1)) dialog.open(root, "A") settle() keys("c")
check(#store.load(root) == 4 and store.load(root)[2].useForTests == nil, "a copy is not marked too")
edit("Used for tests") edit("Used for tests")
check(#vim.tbl_filter(function(c) return c.useForTests end, store.load(root)) == 0, "and it can be unmarked")

-- parsing
local env, lines = env_file.parse('\239\187\191A=1\r\n# comment\r\n\r\nexport B = two words # note\r\nC="x \\"y\\"\\nz" # note\r\nD=\'a # $b\\n\'\nE=\nF=a#b=c\nG=#none\nA=last\nnonsense\nH="open\n')
check(vim.deep_equal(env, { A = "last", B = "two words", C = 'x "y"\nz', D = "a # $b\\n", E = "", F = "a#b=c", G = "" }), "env file syntax", env)
check(vim.deep_equal(lines, { 11, 12 }), "bad lines are reported", lines)
for key, value in pairs({ DB_PASSWORD = "x", DB_PWD = "x", URL = "jdbc:postgresql://h/db?user=u&password=x", REDIS = "redis://:x@h:1", AMQP = "amqp://u:x@h", AZURE = "Endpoint=h;SharedAccessKey=x", SPRING_APPLICATION_JSON = '{"db.password": "x"}' }) do
  check(env_file.is_secret(key, value), key .. " is masked")
end
for key, value in pairs({ URL = "jdbc:postgresql://localhost:5432/db", HOST = "http://localhost:8080/a", MAIL = "me@example.org", DB_PASSWORD = "" }) do
  check(not env_file.is_secret(key, value), key .. " '" .. value .. "' is not")
end

-- env files of a configuration
write(root .. "/dev.env", "FROM_FILE=file\nBOTH=file\n")
write(json, '[{"name":"A","mainClass":"demo.App","module":"m","env":{"BOTH":"config"}}]')
open("A")
edit("Env file", "dev.env")
local a = store.load(root)[1]
check(a.envFile == "dev.env" and ftext():find("Env file%s+dev.env"), "the env file is a field")
check(vim.deep_equal(store.env(root, a), { FROM_FILE = "file", BOTH = "config" }), "the configuration overrides the env file", store.env(root, a))
edit("Env file", "gone.env")
notes = {}
check(vim.deep_equal(store.env(root, store.load(root)[1]), { BOTH = "config" }) and noted("Env file not found"), "a missing env file is a warning", notes)
edit("Env file", "")
check(store.load(root)[1].envFile == nil, "and can be cleared")

-- moving secrets
local secret_configs = [=[[{"name":"A","mainClass":"demo.App","module":"m","env":{"PLAIN":"p","DB_PASSWORD":"it's \"$q\" \\n #1","DB_URL":"jdbc:x://h?password=x","API_TOKEN":"new"}}]]=]
local want = { PLAIN = "p", DB_PASSWORD = 'it\'s "$q" \\n #1', DB_URL = "jdbc:x://h?password=x", API_TOKEN = "new" }
write(json, secret_configs)
write(root .. "/.env", "# keep me\r\nOTHER=o\r\nexport API_TOKEN=old\r\n")
write(root .. "/.gitignore", "target")
git("init", "-q")
open("A")
check(ftext():find("DB_URL%s+•") and ftext():find("PLAIN%s+p"), "embedded credentials are masked")
answers = { "Cancel" } keys("m")
check(read(json) == secret_configs and read(root .. "/.env"):find("API_TOKEN=old"), "cancelling moves nothing")
check(prompts[1]:find("API_TOKEN, DB_PASSWORD, DB_URL to .env", 1, true) and prompts[1]:find("replacing API_TOKEN there", 1, true) and prompts[1]:find("NOT ignored"), "it says what happens", prompts)
answers = { ".gitignore" } keys("m") settle(400)
a = store.load(root)[1]
check(vim.deep_equal(a.env, { PLAIN = "p" }) and a.envFile == ".env", "secrets left the json", vim.tbl_keys(a.env))
want.OTHER = "o"
check(vim.deep_equal(store.env(root, a), want), "a run still gets the same values")
check(read(root .. "/.env"):find("^# keep me\r\nOTHER=o\r\nexport API_TOKEN=new\r\n") and mode(root .. "/.env") == 384, "the env file keeps its other lines and is private")
check(read(root .. "/.gitignore") == "target\n/.env\n" and git("check-ignore", "-q", ".env").code == 0, "the env file is ignored", read(root .. "/.gitignore"))
answers = {} notes = {} keys("m")
check(noted("No secret-looking"), "nothing left to move")
-- an env file git already tracks cannot be ignored
write(root .. "/tracked.env", "X=1\n")
git("add", "-f", "tracked.env")
write(json, (secret_configs:gsub('"module"', '"envFile":"tracked.env","module"')))
open("A") answers = { ".gitignore" } keys("m") settle(400)
check(noted("tracked by git") and read(root .. "/tracked.env") == "X=1\n" and store.load(root)[1].env.API_TOKEN == "new", "secrets are not moved to a tracked file", notes)
write(root .. "/multi.env", 'CERT="one\ntwo"\n')
write(json, (secret_configs:gsub('"module"', '"envFile":"multi.env","module"')))
open("A") answers = { "Move" } keys("m") settle(400)
check(noted("fix it first") and read(root .. "/multi.env") == 'CERT="one\ntwo"\n' and store.load(root)[1].env.API_TOKEN == "new", "an env file we cannot read fully is left alone", notes)
dialog.close()

-- gutter icons follow the file
vim.cmd("edit " .. app)
assert(vim.wait(180000, function()
  local c = vim.lsp.get_clients({ name = "java_analyzer" })[1]
  if not c then return false end
  local ok, r = pcall(function() return c:request_sync("java-analyzer/springBootMainClasses", {}, 15000) end)
  return ok and r and r.result and #r.result.mainClasses > 0
end, 500), "server not ready")
local function signs(group)
  local rows = {}
  for _, sign in ipairs(vim.fn.sign_getplaced("%", { group = group })[1].signs) do rows[sign.lnum] = true end
  return rows
end
local function count(group) return vim.tbl_count(signs(group)) end
local function shows(group, text, expected)
  return vim.wait(10000, function() return (signs(group)[vim.fn.search(text, "nw")] ~= nil) == expected end, 50)
end
vim.cmd("silent write")
check(shows("spring-boot-run", "void main", true), "main has an icon")
local source = vim.api.nvim_buf_get_lines(0, 0, -1, false)
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "package demo;", "public class App { public static void explode() {} }" })
vim.cmd("silent write")
check(vim.wait(10000, function() return count("spring-boot-run") == 0 end, 50), "no icon once main is gone", count("spring-boot-run"))
vim.api.nvim_buf_set_lines(0, 0, -1, false, source)
vim.cmd("silent write")
check(shows("spring-boot-run", "void main", true), "and back again")
vim.fn.search("void main")
write(json, broken)
local ran = false
local runner = require("config.spring_run")
local real_run = runner.run
runner.run = function() ran = true end
notes = {}
vim.fn.maparg("<leader>jr", "n", false, true).callback()
check(not ran and noted("Cannot parse") and read(json) == broken, "<leader>jr leaves a broken file alone")
runner.run = real_run
vim.cmd("edit " .. tests)
assert(vim.wait(20000, function() return #vim.lsp.get_clients({ bufnr = 0, name = "java_analyzer" }) > 0 end, 50))
check(shows("java-analyzer-test", "void passes", true) and shows("java-analyzer-test", "void notATest", false), "tests have icons")
local before = count("java-analyzer-test")
vim.fn.append(vim.fn.search("void notATest", "nw") - 1, "    @Test")
vim.cmd("silent write")
check(shows("java-analyzer-test", "void notATest", true) and count("java-analyzer-test") == before + 1, "a new test gets one on save", count("java-analyzer-test"))
vim.fn.deletebufline("%", vim.fn.search("void notATest", "nw") - 1)
vim.cmd("silent write")
check(vim.wait(10000, function() return count("java-analyzer-test") == before end, 50) and shows("java-analyzer-test", "void notATest", false), "and loses it again", count("java-analyzer-test"))
print("probe done: " .. n .. " checks, " .. bad .. " failed")
vim.cmd(bad > 0 and "cquit 1" or "qa!")
