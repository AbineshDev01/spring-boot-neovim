-- Redis or Valkey on a real server; skipped without a url:
--   PROBE_REDIS='redis://me:secret@localhost:6379/3' tests/database/run.sh redis
-- PROBE_REDIS_TLS: a rediss:// url, PROBE_TRUST: a PKCS12 trust store (password
-- changeit) for its certificate. The probe empties the database in the url.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local url = vim.env.PROBE_REDIS
if not url then print("SKIP redis") T.done() return end
vim.o.columns, vim.o.lines = 200, 50
local database = require("config.database")
local sources = require("config.database.sources")
local java = T.root .. "/src/main/java/demo/"
vim.fn.writefile(vim.split([[
package demo;

import org.springframework.data.redis.core.RedisHash;

@RedisHash("cart")
class Cart {
    String id;
}]], "\n"), java .. "Cart.java")
local scheme, user, password, rest = url:match("^(.-//)([^:]*):([^@]*)@(.*)$")
local number = rest:match("/(%d+)")
sources.store(T.root, nil, { name = "cache", url = scheme .. rest, user = user, readOnly = false })
vim.cmd("edit " .. T.root .. "/pom.xml")
vim.cmd("Database")
local ctx = database.context()
T.secrets = { "wrong", password }
T.press("tree", "<CR>", "cache")
check(T.noted("WRONGPASS") and #T.secrets == 1, "a wrong password fails", T.notes)
T.press("tree", "<CR>", "cache")
check(wait(function() local c = database.connection(ctx) return c and c.loaded end, 10000), "connects", T.notes)
local c = database.connection(ctx)
local function ask(...)
  local result, words
  c.client:pipe("side", number, { ... }, function(replies, message) result, words = replies or { error = message }, message end)
  wait(function() return result end, 10000)
  return result[1], result
end
ask({ "FLUSHDB" })
ask({ "SET", "greeting", "Zoë says hi" }, { "SET", "user:1:name", "Ann", "EX", 5000 }, { "SET", "user:1:json", '{"a":{"b":[1,2]},"n":1.10}' }, { "SET", "user:2:name", "Bob" },
  { "HSET", "profile", "city", "Oslo", "zip", "0150" }, { "RPUSH", "queue", "a", "b", "c" }, { "SADD", "tags", "x", "y" }, { "ZADD", "ranks", "1.5", "one", "2", "two" },
  { "XADD", "events", "1-1", "kind", "start", "by", "me" }, { "XADD", "events", "2-1", "kind", "stop" }, { "SET", "\172\237\0\5t\0\3key", "\172\237\0\1" },
  { "HSET", "cart:1", "id", "1", "total", "9.90" }, { "HSET", "cart:2", "id", "2" }, { "SADD", "cart", "1", "2" }, { "SET", "a*b:1", "star" }, { "SET", "a*b:2", "star" })
local many = {}
for i = 1, 1500 do many[i] = { "SET", ("bulk:%04d"):format(i), i } end
ask(unpack(many))

local before = c.model
T.press("tree", "r", "cache")
wait(function() return c.model ~= before end, 5000)
check(wait(function() return T.row("tree", "db" .. number .. "  1515 keys") and T.row("tree", "loads more") end), "databases with key counts, keys in pages", T.lines("tree"))
T.press("tree", "<CR>", "loads more")
check(wait(function() return T.row("tree", "user:  3") and T.row("tree", "bulk:  1500$") and not T.row("tree", "loads more") end), "the next page", T.lines("tree"))
T.notes = {}
T.press("tree", "l", "user:  3")
T.press("tree", "l", "1:  2")
check(T.row("tree", "name  string  1h") and T.row("tree", "json  string$") and T.row("tree", "2:name  string$"), "folders by prefix, type and expiry", T.lines("tree"))
vim.wait(100)
check(#T.notes == 0, "without a word", T.notes)
check(T.text("tree"):find([["\xac\xed\x00\x05t\x00\x03key"  string]], 1, true), "binary keys", T.lines("tree"))
T.press("tree", "y", "name  string  1h")
check(vim.fn.getreg('"') == "user:1:name", "y copies the key")
T.inputs = { "user:2" } T.press("tree", "/")
check(wait(function() return T.row("tree", "user:2:name") and not T.row("tree", "bulk") end, 5000), "/ asks the server", T.lines("tree"))
T.inputs = { "" } T.press("tree", "/")
wait(function() return T.row("tree", "loads more") end, 5000)
T.press("tree", "<CR>", "loads more")
wait(function() return T.row("tree", "greeting") end, 5000)

local function open(pattern)
  T.press("tree", "<CR>", pattern) vim.wait(50) T.idle()
  return T.text("result")
end
local function type_value(text)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(text, "\n"))
  vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "xt", false)
end
local function submit()
  T.press("result", "W")
  local shown = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  T.notes = {}
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
  wait(function() return #T.notes > 0 end, 10000)
  vim.wait(50) T.idle()
  return shown
end

-- every type
check(open("greeting"):find("greeting │ string │ <null> │ Zoë says hi"), "a string", T.lines("result"))
T.press("result", "i", "greeting", "Zoë") type_value("two words")
T.press("result", "i", "greeting", "<null>") type_value("100")
local shown = submit()
check(shown == 'MULTI\nSET greeting "two words" KEEPTTL\nEXPIRE greeting 100\nEXEC', "shows the commands", shown)
check(ask({ "GET", "greeting" }) == "two words" and tonumber((ask({ "TTL", "greeting" }))) > 90, "sets value and expiry", T.notes)
T.press("result", "N", "greeting", tostring((ask({ "TTL", "greeting" })))) submit()
check(ask({ "TTL", "greeting" }) == "-1", "N keeps the key forever", T.notes)
T.press("result", "i", "greeting", "two") type_value("mine")
ask({ "SET", "greeting", "theirs" })
submit()
check(T.noted("somebody else") and ask({ "GET", "greeting" }) == "theirs", "a conflict writes nothing", T.notes)
T.press("result", "u") T.press("result", "r") vim.wait(50) T.idle()
T.press("result", "dd", "greeting") submit()
check(ask({ "EXISTS", "greeting" }) == "0", "dd deletes the key")
check(open("profile"):find("city +│ Oslo") and T.row("result", "zip +│ 0150"), "a hash", T.lines("result"))
T.press("result", "i", "city", "Oslo") type_value("Rome")
T.press("result", "dd", "zip")
T.press("result", "o") T.press("result", "i", "<default>", "<default>") type_value("land")
T.press("result", "i", "land", "<default>") type_value("it")
shown = submit()
check(shown == "MULTI\nHSET profile city Rome\nHDEL profile zip\nHSET profile land it\nEXEC", "editing fields", shown)
check(vim.deep_equal((ask({ "HMGET", "profile", "city", "zip", "land" })), { "Rome", vim.NIL, "it" }), "of the hash", T.notes)
check(open("queue"):find("0 │ a"), "a list", T.lines("result"))
T.press("result", "i", "1 │ b", "b") type_value("B") submit()
check(ask({ "LINDEX", "queue", 1 }) == "B", "LSET", T.notes)
check(open("tags"):find("member"), "a set", T.lines("result"))
T.press("result", "dd", "x") submit()
check(ask({ "SMEMBERS", "tags" })[1] == "y", "SREM", T.notes)
check(open("ranks"):find("one +│ +1.5"), "a sorted set", T.lines("result"))
T.press("result", "i", "one", "1.5") type_value("7") submit()
check(ask({ "ZSCORE", "ranks", "one" }) == "7", "ZADD", T.notes)
T.inputs = { "t*" } T.press("result", "f") vim.wait(50) T.idle()
check(#T.lines("result") == 2 and T.row("result", "two"), "f filters by a pattern", T.lines("result"))
check(open("events"):find("id +│ kind +│ by") and T.row("result", "2%-1 │ stop"), "a stream", T.lines("result"))
T.notes = {} T.press("result", "i", "2%-1", "stop")
check(T.noted("cannot change"), "which stays as it is")
open("bulk:")
check(#T.lines("result") == 501, "<CR> on a folder shows its keys", #T.lines("result"))
T.press("result", "]") vim.wait(50) T.idle() T.press("result", "]") vim.wait(50) T.idle()
check(T.winbar("result"):find("rows 1001–1500  "), "in pages", T.winbar("result"))
T.press("result", "s", "bulk", " │") vim.wait(50)
check(T.lines("result")[2]:find("bulk:"), "sorted here", T.lines("result")[2])
open("a%*b:")
check(#T.lines("result") == 3, "a prefix is no pattern", T.lines("result"))
open("user:  3")
T.press("result", "<CR>", "json", '{"a"')
local cell = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
check(cell:find('"n": 1.10', 1, true) and cell:find('\n    "b": [', 1, true), "JSON is indented", cell)
vim.api.nvim_feedkeys("q", "xt", false)
T.choices, T.inputs = { "CSV" }, { T.root .. "/user.csv" }
T.press("result", "E")
check(#vim.fn.readfile(T.root .. "/user.csv") == 4, "exports", vim.fn.readfile(T.root .. "/user.csv"))

-- the console
vim.cmd("wincmd p")
T.press("tree", "c", "cache")
T.sql_win = vim.api.nvim_get_current_win()
check(vim.bo.filetype == "redis", "c opens a console", vim.bo.filetype)
for command, expected in pairs({
  ["PING"] = "status.*PONG", ["GET nothing"] = "nil.*<null>", ["DBSIZE"] = "integer.*15", ["HGETALL profile"] = "field.*city +│ Rome", ["LRANGE queue 0 -1"] = "2 │ B",
  ["XRANGE events - +"] = '1%-1 │ {"kind":"start","by":"me"}', ["SCAN 0 COUNT 1"] = "2 │ %[", ["EVAL 'return {1,{2,\"x\"}}' 0"] = '2 │ %["2","x"%]', ["INFO server"] = "redis_version:",
  ["ZRANGE ranks 0 -1 WITHSCORES"] = "one +│ +7", ['SET q "a \\"b\\"\\n"'] = "OK", ["NOSUCH a"] = "ERR unknown command", ["LPUSH profile a"] = "WRONGTYPE",
}) do
  local text = T.run(command)
  check(text:find(expected), command, text)
end
check(ask({ "GET", "q" }) == 'a "b"\n', "quoting is redis-cli's")
T.run('GET "abc')
local mark = vim.diagnostic.get(vim.api.nvim_win_get_buf(T.sql_win))[1] or {}
check(mark.lnum == 0 and mark.col == 4 and mark.message:find("not closed"), "wrong quoting is marked", mark)
T.run("MULTI\nSET m 1\nINCR m\nEXEC")
check(T.text("result"):find("2 │ 2") and ask({ "GET", "m" }) == "2", "MULTI across commands", T.lines("result"))
T.confirms = { 2 }
T.run("FLUSHDB")
check(#T.confirms == 0 and tonumber((ask({ "DBSIZE" }))) > 1500, "FLUSHDB asks first")
check(T.run("SUBSCRIBE news"):find("not supported here"), "SUBSCRIBE is refused")
vim.api.nvim_set_current_win(T.sql_win)
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "BLPOP nothing 30" })
local started = vim.uv.now()
vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
wait(function() return T.winbar("result"):find("Running…") ~= nil end, 5000) vim.wait(200)
check(ask({ "PING" }) == "PONG", "a blocked console does not block the windows")
vim.api.nvim_set_current_win(T.sql_win)
vim.api.nvim_feedkeys(vim.keycode("<C-c>"), "xt", false)
T.idle()
check(vim.uv.now() - started < 5000 and T.winbar("result"):find("Cancelled"), "cancel", T.winbar("result"))
check(T.run("PING"):find("PONG"), "and the console works again")
local function console_db() T.run("CLIENT INFO") return require("config.database.grid").current().result.rows[1][1]:match(" db=(%d+)") end
T.run("SELECT 0")
check(wait(function() return c.model.current == "0" and c.loaded end, 5000) and console_db() == "0", "SELECT changes the database", c.model.current)
T.press("tree", "s", "db" .. number)
check(wait(function() return c.model.current == number and c.loaded end, 5000) and console_db() == number, "so does s in the tree", c.model.current)
T.run("AUTH " .. user .. " nonsense")
check(#T.files_with(T.root .. "/.java-analyzer/database", "PING") > 0 and not table.concat(vim.fn.readfile(T.root .. "/.java-analyzer/database/history.json")):find("nonsense"), "AUTH stays out of the history")
local items
c.type.complete(ctx, "GET user:1:", 11, function(found) items = found end)
wait(function() return items end, 5000)
check(#items == 2, "completes keys", items)

-- Java
vim.api.nvim_set_current_win(T.sql_win)
vim.cmd("edit " .. java .. "Cart.java")
vim.cmd("DatabaseTable") vim.wait(300) T.idle()
check(T.row("result", 'cart:1 │ hash │ <null> │ {"id":"1","total":"9.90"}') and #T.lines("result") == 3, "the keys of a @RedisHash", T.lines("result"))

-- read-only
T.press("tree", "R", "cache") wait(function() return c.read_only end, 3000)
local refused
c.client:request("run", { "SET a 1", 0, 0, 0, 0 }, function(r) refused = r end)
wait(function() return refused end, 3000)
check((refused.error or ""):find("read%-only"), "read-only is checked twice", refused)
T.press("tree", "R", "cache") wait(function() return not c.read_only end, 3000)

-- an idle connection the server closed is opened again
ask({ "CLIENT", "KILL", "TYPE", "normal", "SKIPME", "no" })
vim.wait(200)
check(ask({ "PING" }) == "PONG", "reconnects")
ask({ "FLUSHDB" })

-- TLS
if vim.env.PROBE_REDIS_TLS then
  local function connect(options)
    local result
    c.type.connect(T.root, vim.tbl_extend("force", { url = vim.env.PROBE_REDIS_TLS:gsub("//.*@", "//"), password = password }, options or {}), function(db, info) result = { db, info } end)
    wait(function() return result end, 30000)
    return result
  end
  local without = connect()
  check(not without[1] and without[2]:find("TLS: "), "an unknown certificate is refused", without)
  vim.env.JAVA_TOOL_OPTIONS = "-Djavax.net.ssl.trustStore=" .. vim.env.PROBE_TRUST .. " -Djavax.net.ssl.trustStorePassword=changeit"
  local with = connect()
  check(with[1] and with[2].product ~= "", "TLS", with[2])
  local big, reply = ("x"):rep(3000000), nil
  with[1]:pipe("side", nil, { { "SET", "big", big }, { "GET", "big" }, { "DEL", "big" } }, function(replies) reply = replies end)
  wait(function() return reply end, 20000)
  check(reply and reply[2] == big, "a large value both ways")
  check(not vim.system({ "ps", "axww" }, { text = true }):wait().stdout:find(password, 1, true), "the password is not in ps")
  with[1]:close()
  vim.env.JAVA_TOOL_OPTIONS = nil
end
T.press("tree", "d", "cache")
check(wait(function() return not T.row("tree", "db0") end, 5000), "disconnects", T.lines("tree"))
check(#T.files_with(T.root, password) == 0, "the password is in no file", T.files_with(T.root, password))
T.done()
