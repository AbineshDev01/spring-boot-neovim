-- No server: the languages of the MongoDB, Redis and Elasticsearch consoles, what
-- counts as reading, urls with credentials, and reading Java.
local T = dofile(vim.env.PROBE_COMMON)
local check = T.check
local literal = require("config.database.literal")
local shell = require("config.database.mongo_shell")
local mongo = require("config.database.mongo")
local redis = require("config.database.redis")
local commands = require("config.database.redis_commands")
local elastic = require("config.database.elastic")

-- literals
local function json(text, options)
  local node, problem = literal.parse_all(text, options)
  if node then node, problem = literal.try(literal.json, node) end
  return node or (problem.offset .. " " .. problem.message)
end
for text, expected in pairs({
  ["{age: {$gt: 3}, 'a.b': \"x\",}"] = [[{"age":{"$gt":3},"a.b":"x"}]],
  ["[1, -2.50, .5, 1e3, 12345678901234567890] // end"] = "[1,-2.50,0.5,1e3,12345678901234567890]",
  [ [['it\'s "q" \x41 \u00e9 \n']] ] = [["it's \"q\" \u0041 \u00e9 \n"]],
  ['ObjectId("65f000000000000000000001")'] = '{"$oid":"65f000000000000000000001"}',
  ['new Date("2026-01-02")'] = '{"$date":"2026-01-02T00:00:00Z"}',
  ['ISODate("2026-01-02T03:04:05.678+0200")'] = '{"$date":"2026-01-02T03:04:05.678+02:00"}',
  ['NumberLong("9007199254740993")'] = '{"$numberLong":"9007199254740993"}',
  ["NumberLong(5)"] = '{"$numberLong":"5"}',
  ["/^a\\/[/]b/i"] = '{"$regularExpression":{"pattern":"^a/[/]b","options":"i"}}',
  ['UUID("00112233-4455-6677-8899-aabbccddeeff")'] = '{"$binary":{"base64":"ABEiM0RVZneImaq7zN3u/w==","subType":"04"}}',
  ["{a: /* no */ null, b: [true, false]}"] = '{"a":null,"b":[true,false]}',
  ["{a: 1"] = "1 This { is not closed",
  ["{a 1}"] = "4 Expected : behind a",
  ["{a: b}"] = "5 Not a value: b (strings need quotes)",
  ["'abc"] = "1 This string does not end",
  ["{a: 1 b: 2}"] = "7 Expected , or }",
  ['ObjectId("xyz")'] = "10 Wrong argument of ObjectId",
}) do
  check(json(text) == expected, "literal " .. text, json(text))
end
check(json('{"q": """a "b"\nc""" # x\n}', { strict = true, hash = true }) == [[{"q":"a \"b\"\nc"}]], "Kibana's strings")
check(json("{a: 1}", { strict = true }) == "2 Expected a key", "strict JSON", json("{a: 1}", { strict = true }))

-- the shell
local text = [[
// users
db.users.find({age: {$gt: 3}}, {name: 1})
  .sort({name: 1}).limit(10)
db.getCollection("odd-name").countDocuments(); show collections
use shop
db.users.find({age: })
db.a.b.deleteMany({})]]
local list = shell.statements(text)
check(#list == 6 and list[1].text:find("limit%(10%)$") and list[3].text == "show collections" and list[5].text == "db.users.find({age: })", "splits statements", list)
check(mongo.statement_at(text, text:find("limit")).text == list[1].text and mongo.statement_at(text, #text).text == "db.a.b.deleteMany({})", "the one under the cursor")
local _, problem = shell.parse(list[5].text)
check(problem and list[5].text:sub(problem.offset, problem.offset) == "}", "where the mistake is", problem)
local function request(source) local command, err = shell.parse(source) if command then command, err = shell.request(command) end return command or err.message end
check(request(list[1].text) == '{"db":null,"op":"find","collection":"users","filter":{"age":{"$gt":3}},"projection":{"name":1},"sort":{"name":1},"limit":10}', "find", request(list[1].text))
check(request("db.a.b.updateMany({x: 1}, {$set: {y: 2}}, {upsert: true})") == '{"db":null,"op":"command","command":{"update":"a.b","updates":[{"q":{"x":1},"u":{"$set":{"y":2}},"multi":true,"upsert":true}]}}', "updateMany")
check(request("db.a.updateOne({}, {y: 2})"):find("$set", 1, true) and request("db.a.replaceOne({}, {$set: {y: 2}})"):find("whole document"), "operators and documents are not mixed up")
check(request("db.a.createIndex({b: 1, c: -1}, {unique: true})"):find('"name":"b_1_c_-1","unique":true', 1, true), "createIndex")
check(request("db.a.mapReduce()"):find("Not supported here: mapReduce"), "what is not supported says so")
local function class(type, source) return type.classify(type.statements(source)[1]) end
for source, expected in pairs({
  ["db.a.find()"] = "reads", ["db.a.aggregate([{$match: {}}])"] = "reads", ["db.a.aggregate([{$match: {}}, {$out: 'b'}])"] = "writes",
  ["db.a.aggregate({$merge: {into: 'b'}})"] = "writes", ["db.a.distinct('x')"] = "reads", ["db.a.insertOne({})"] = "writes",
  ["db.a.deleteMany({})"] = "asks", ["db.a.deleteMany({x: 1})"] = "writes", ["db.a.updateMany({}, {$set: {a: 1}})"] = "asks",
  ["db.a.drop()"] = "asks", ["db.dropDatabase()"] = "asks", ["db.runCommand({ping: 1})"] = "reads", ["db.runCommand('ping')"] = "reads",
  ["db.runCommand({shutdown: 1})"] = "asks", ["db.runCommand({aggregate: 'a', pipeline: [{$out: 'b'}], cursor: {}})"] = "asks",
  ["db.adminCommand({somethingNew: 1})"] = "asks", ["show dbs"] = "reads",
}) do
  local c = class(mongo, source)
  check((c.danger and "asks" or c.reads and "reads" or "writes") == expected, expected .. ": " .. source, c)
end
local spring = { text = [[db.u.find({ 'name' : ?0, age: { $gt: ?1 }, city: '?0', at: :#{#from}, r: { $regex: '^?0' } })]], spring = true }
local names = vim.tbl_map(function(p) return p.key end, mongo.parameters(spring))
check(vim.deep_equal(names, { "?0", "?1", ":#{#from}" }), "Spring's parameters", names)
local bound = mongo.bind(spring, { ["?0"] = "Zoë", ["?1"] = "5", [":#{#from}"] = 'ISODate("2026-01-02")' })
check(bound == [[db.u.find({ 'name' : "Zoë", age: { $gt: 5 }, city: "Zoë", at: ISODate("2026-01-02"), r: { $regex: "^Zoë" } })]], "filled in", bound)

-- Redis
local words = commands.parse([[SET "a \"b\"\n\x01" 'it''s' plain]])
check(words == nil, "a quote right behind a quote is refused")
words = commands.parse([[SET "a \"b\"\n\x01" 'it\'s' {json:1}]])
check(vim.deep_equal(words, { "SET", 'a "b"\n\1', "it's", "{json:1}" }), "quoting", words)
check(commands.shown({ "SET", "a b", "", "x\1", "Zoë", "\172\237" }) == [[SET "a b" "" "x\x01" "Zoë" "\xac\xed"]], "and back", commands.shown({ "SET", "a b", "", "x\1", "Zoë", "\172\237" }))
local _, quote = commands.parse('GET "abc')
check(quote.offset == 5, "where the quote opened", quote)
check(#redis.statements("GET a\n\n# no\n  TTL b\n") == 2, "a command per line")
for source, expected in pairs({
  ["GET a"] = "reads", ["set a b"] = "writes", ["EVAL 'return 1' 0"] = "writes", ["FLUSHALL"] = "asks", ["flushdb async"] = "asks",
  ["CONFIG GET *"] = "reads", ["CONFIG SET a b"] = "asks", ["SHUTDOWN"] = "asks", ["KEYS *"] = "asks", ["NEWCOMMAND a"] = "writes",
  ["CLIENT LIST"] = "reads", ["CLIENT KILL 1"] = "asks", ["DEBUG SLEEP 1"] = "asks", ["SORT a STORE b"] = "writes", ["GETEX a"] = "writes",
}) do
  local c = class(redis, source)
  check((c.danger and "asks" or c.reads and "reads" or "writes") == expected, expected .. ": " .. source, c)
end
check(redis.is_secret({ text = "AUTH me pw" }) and redis.is_secret({ text = "CONFIG SET requirepass x" }) and not redis.is_secret({ text = "GET author" }), "passwords stay out of the history")
-- replies in pieces
local replies = {}
local feed = require("config.database.redis_client").reader(function(reply, kind) table.insert(replies, { kind, reply }) end)
local wire = "+OK\r\n:12345678901234567890\r\n$-1\r\n$4\r\na\r\nb\r\n-ERR no\r\n*2\r\n*1\r\n:1\r\n$0\r\n\r\n%1\r\n+k\r\n#t\r\n*-1\r\n,1.5\r\n_\r\n"
for i = 1, #wire do feed(wire:sub(i, i)) end
check(vim.deep_equal(replies, { { "status", "OK" }, { "integer", "12345678901234567890" }, { "nil", vim.NIL }, { "string", "a\r\nb" }, { "error", { error = "ERR no" } },
  { "array", { { "1" }, "" } }, { "array", { { "k", "true" }, map = true } }, { "nil", vim.NIL }, { "double", "1.5" }, { "nil", vim.NIL } }), "every reply type, a byte at a time", replies)

-- Elasticsearch
local kibana = "# all\nGET /books/_search\n{\n  \"query\": {} // x\n}\n\nPOST /books/_doc\n{\"a\": 1}\nGET _cat/indices?v"
local requests = elastic.statements(kibana)
check(#requests == 3 and requests[3].text == "GET _cat/indices?v" and requests[2].text == 'POST /books/_doc\n{"a": 1}', "splits requests", requests)
local parse = require("config.database.elastic_client").parse
check(parse(requests[1].text).body == '{"query":{}}' and parse(requests[2].text).body_from == 18, "bodies", parse(requests[1].text))
local _, bad = parse('GET /b/_search\n{"query": {"term": }}')
check(bad.offset == 35, "where the mistake is", bad)
for source, expected in pairs({
  ["GET /a/_search"] = "reads", ["POST /a/_search\n{}"] = "reads", ["POST a/_count"] = "reads", ["POST /a/_doc"] = "writes", ["POST /_search/scroll"] = "reads",
  ["POST /a/_doc/_search"] = "writes", ["PUT /a"] = "writes", ["DELETE /a"] = "asks", ["DELETE /a/_doc/1"] = "writes", ["DELETE /_all"] = "asks",
  ['POST /a/_delete_by_query\n{"query":{"match_all":{}}}'] = "asks", ['POST /a/_delete_by_query\n{"query":{"term":{"a":1}}}'] = "writes", ["POST /_bulk"] = "writes",
  ["POST /_something_new"] = "writes",
}) do
  local c = class(elastic, source)
  check((c.danger and "asks" or c.reads and "reads" or "writes") == expected, expected .. ": " .. source, c)
end

-- urls
local sources = require("config.database.sources")
for url, shown in pairs({
  ["redis://:s3cret@h:1/0"] = "redis://h:1/0", ["redis://s3cret@h:1"] = "redis://h:1", ["mongodb://me:s3cret@a,b/db?w=1"] = "mongodb://a,b/db",
  ["https://me:s3@cret@h:9200"] = "https://h:9200", ["mongodb://h/db?w=1"] = "mongodb://h/db?w=1",
}) do
  check(sources.shown_url(url) == shown, "shown: " .. shown, sources.shown_url(url))
end
check(sources.has_password("redis://s3cret@h") and sources.has_password("mongodb+srv://a:b@h") and not sources.has_password("mongodb://h/x"), "a password in a url is noticed")
local connecting = require("config.database.connecting")
local function options(url, more)
  return connecting.options({ passwords = {}, ask = {} }, vim.tbl_extend("force", { name = "x", url = url, missing = {}, cwd = "/" }, more or {}))
end
local o = options("mongodb://me:p%40ss@h/db", { user = "other", password = "no" })
check(o.url == "mongodb://h/db" and o.user == "me" and o.password == "p@ss", "credentials of the url win", o)
local message = connecting.error({ name = "x", url = "redis://:p%40ss@h" }, options("redis://:p%40ss@h"), "no p@ss or p%40ss at redis://:p%40ss@h")
check(not message:find("p@ss", 1, true) and not message:find("p%40ss", 1, true), "and stay out of messages", message)

-- the driver is named when there is none
local home = vim.env.HOME
vim.env.HOME = T.root
mongo.connect(T.root, { url = "mongodb://h" }, function(_, err)
  check(err:find("org.mongodb:mongodb-driver-sync", 1, true) and err:find("mvn dependency:get -Dartifact=", 1, true), "no driver", err)
end)
vim.env.HOME = home

-- Java
local document_of = require("config.database.java_nosql").document_of
local function document(source) local d, err = document_of(source, nil, 1) return d and d.kind .. " " .. d.name or err end
check(document('@Document(collection = "people") class Person {}') == "mongo people" and document('@Document("p") class Person {}') == "mongo p", "@Document")
check(document("package a.b; @Document class OrderItem {}") == "mongo orderItem" and document("package a.b; @RedisHash class Cart {}") == "redis a.b.Cart", "default names")
check(document('@Document(indexName = "books") class Book {}') == "elastic books" and document("@Document(indexName = Names.X) class Book {}"):find("not a literal"), "an index")

-- completion
local complete = require("config.database.completion_nosql")
local function offers(type, source, word)
  local at = source:find("|", 1, true)
  local found
  complete[type]({ connections = {} }, (source:gsub("|", "")), at - 1, function(items, typed)
    for _, item in ipairs(items) do if item.label == word then found = typed end end
  end)
  return found
end
check(offers("mongo", "db.users.fi|", "findOne") == "fi" and offers("mongo", "db.users.find({}).so|", "sort") == "so", "methods")
check(offers("mongo", "db.users.find({age: {$g|", "$gte") == "$g" and offers("mongo", "db.users.updateOne({}, {$s|", "$set") == "$s" and not offers("mongo", "db.users.find({}, {$s|", "$set"), "operators")
check(offers("redis", "HG|", "HGETALL") == "HG" and offers("redis", "GET a\nconfig |", "GET") == "", "Redis commands")
check(offers("elastic", "GET /books/_se|", "_search") == "_se" and offers("elastic", 'GET /books/_search\n{"que|', "query") == "que", "Elasticsearch")
T.done()
