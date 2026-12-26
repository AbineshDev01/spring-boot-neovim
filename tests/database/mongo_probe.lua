-- MongoDB on real servers; skipped without a url. Credentials go in the url:
--   PROBE_MONGO='mongodb://me:secret@localhost:27017/scratch?authSource=admin' tests/database/run.sh mongo
-- PROBE_MONGO_2: a second one, for example without a replica set, that is without
-- transactions. The probe drops the databases it is given.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
vim.o.columns, vim.o.lines = 200, 50
local database = require("config.database")
local grid = require("config.database.grid")
local sources = require("config.database.sources")
local java = T.root .. "/src/main/java/demo/"
vim.fn.writefile(vim.split([[
package demo;

import org.springframework.data.mongodb.core.mapping.Document;

@Document(collection = "people")
class Person {
    String name;
}]], "\n"), java .. "Person.java")
vim.fn.writefile(vim.split([[
package demo;

import org.springframework.data.mongodb.repository.Aggregation;
import org.springframework.data.mongodb.repository.MongoRepository;
import org.springframework.data.mongodb.repository.Query;

interface PersonRepository extends MongoRepository<Person, String> {
    @Query(value = "{ 'name' : ?0, age: { $gte: :#{#from} } }", fields = "{ name: 1 }")
    List<Person> named(String name, int from);

    @Query(value = "{ 'address.city' : '?0' }", count = true)
    long inCity(String city);

    @Aggregation(pipeline = { "{ $match: { age: { $gt: ?0 } } }", "{ $group: { _id: '$address.city', n: { $sum: 1 } } }" })
    List<Count> cities(int age);
}]], "\n"), java .. "PersonRepository.java")

local function type_value(text)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(text, "\n"))
  vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "xt", false)
end
local function submit()
  T.press("result", "W")
  local shown = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  T.notes = {}
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
  wait(function() return #T.notes > 0 end, 15000)
  vim.wait(50) T.idle()
  return shown
end

local function probe(name, stored, password)
  local function named(text) return name .. ": " .. text end
  sources.store(T.root, nil, { name = name, url = stored.url, user = stored.user, readOnly = false })
  if T.sql_win then vim.api.nvim_set_current_win(T.sql_win) end
  vim.cmd("edit " .. T.root .. "/pom.xml")
  if T.win("tree") == -1 then vim.cmd("Database") end
  local ctx = database.context()
  database.refresh_sources(ctx)
  wait(function() return T.row("tree", name) end)
  T.secrets, T.notes = { "wrong", password }, {}
  T.press("tree", "<CR>", name)
  check(T.noted("Cannot connect") and #T.secrets == 1, named("a wrong password fails"), T.notes)
  T.press("tree", "<CR>", name)
  check(wait(function() local c = database.connection(ctx) return c and c.name == name and c.loaded end, 30000), named("connects"), T.notes)
  local c = database.connection(ctx)
  local function q(text, all)
    local result
    c.client:request("run", { text, 0, 0, 0, 0 }, function(r) result = r end)
    wait(function() return result end, 30000)
    assert(all or not result.error, result.error)
    return result
  end
  q("db.dropDatabase()")
  q([[db.people.insertMany([
    { _id: ObjectId("65f000000000000000000001"), name: "Zoë", age: 41, visits: NumberLong("9007199254740993"), score: 2.0, price: NumberDecimal("9.90"),
      born: ISODate("1985-03-04T05:06:07.089Z"), ok: true, address: { city: "Oslo", no: NumberLong(5) }, tags: ["a", "b"], none: null },
    { _id: ObjectId("65f000000000000000000002"), name: "Bob", age: 17, address: { city: "Rome" } },
    { _id: "text-id", name: "Ann", age: 30, address: { city: "Oslo" } }])]])
  q("db.people.createIndex({ name: 1, age: -1 }, { unique: true })")
  q("db['odd-name'].insertOne({ a: 1 })")
  q("db.many.insertMany([" .. ("{ x: 1 },"):rep(1200) .. "])")

  T.press("tree", "r", name)
  check(wait(function() return T.row("tree", "people") and T.row("tree", "odd%-name") end), named("collections"), T.lines("tree"))
  T.notes = {}
  T.press("tree", "l", "people$")
  check(wait(function() return T.row("tree", "address%.city  string$") end, 10000), named("sampled fields"), T.lines("tree"))
  check(#T.notes == 0, named("without a word"), T.notes)
  check(T.row("tree", "_id  objectId|string") and T.row("tree", "tags  array<string>%?$") and T.row("tree", "name_1_age_%-1 %(name, age %-1%) unique"), named("types and indexes"), T.lines("tree"))
  T.press("tree", "y", "people$")
  check(vim.fn.getreg('"') == "people", named("y copies the name"))
  T.inputs = { "odd" } T.press("tree", "/")
  check(T.row("tree", "odd%-name") and not T.row("tree", "people"), named("/ filters"), T.lines("tree"))
  T.inputs = { "" } T.press("tree", "/")

  -- the grid
  T.press("tree", "<CR>", "many$") vim.wait(50) T.idle()
  check(#T.lines("result") == 501, named("a page"), #T.lines("result"))
  T.press("result", "]") T.press("result", "]") vim.wait(50) T.idle()
  T.press("result", "]") vim.wait(50) T.idle()
  check(#T.lines("result") == 201 and T.winbar("result"):find("rows 1001–1200"), named("the last page"), T.winbar("result"))
  T.press("tree", "<CR>", "people$") vim.wait(50) T.idle()
  local header = T.lines("result")[1] or ""
  check(header:find("_id.*name.*age.*address.*visits.*tags"), named("a column per field"), T.lines("result"))
  check(T.row("result", "9007199254740993") and T.row("result", "1985%-03%-04T05:06:07.089Z") and T.row("result", "NumberLong%(5%)"), named("values"), T.lines("result"))
  T.press("result", "<CR>", "Zoë", '{"city"')
  local cell = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  check(cell:find('{\n  "city": "Oslo",\n  "no": NumberLong', 1, true), named("a nested value, indented"), cell)
  vim.api.nvim_feedkeys("q", "xt", false)
  T.press("result", "s", "_id", "age") vim.wait(50) T.idle()
  check(T.lines("result")[2]:find("Bob"), named("sorts on the server"), T.lines("result"))
  T.inputs = { "{ age: { $gt: 20 }, name: /o/i }" } T.press("result", "f") vim.wait(50) T.idle()
  check(#T.lines("result") == 2 and T.row("result", "Zoë"), named("filters"), T.lines("result"))
  T.inputs, T.notes = { "{ age: " }, {} T.press("result", "f")
  check(T.noted("Not a filter"), named("a wrong filter"))
  T.inputs = { "" } T.press("result", "f") vim.wait(50) T.idle()

  -- editing keeps the types
  for _, edit in ipairs({ { " 41 ", "42" }, { "9007199254740993", "9007199254740995" }, { "2.0", "3" }, { "9.90", "10.10" }, { "1985", "1990-01-02" },
    { "true", "false" }, { '{"city"', '{"city": "Bergen", "no": NumberLong(6)}' }, { "<null>", "now text" } }) do
    T.press("result", "i", "Zoë", edit[1]) type_value(edit[2])
  end
  T.notes = {}
  T.press("result", "i", "Bob", "17") type_value("old")
  check(T.noted("Not a value of type int"), named("a text is no number"))
  T.press("result", "i", "Zoë", "65f")
  check(T.noted("_id of a document cannot change"), named("nor is _id edited"))
  local shown = submit()
  check(shown:find('db.people.updateOne({ _id: ObjectId("65f000000000000000000001"), age: { $eq: 41 }', 1, true) and shown:find('visits: NumberLong("9007199254740995")', 1, true), named("shows what it runs"), shown)
  local types = q('db.people.aggregate([{ $match: { name: "Zoë" } }, { $project: { _id: 0, t: { $map: { input: { $objectToArray: "$$ROOT" }, in: { $concat: ["$$this.k", ":", { $type: "$$this.v" }] } } } } }])').rows[1][1].text
  check(types == '["_id:objectId", "name:string", "age:int", "visits:long", "score:double", "price:decimal", "born:date", "ok:bool", "address:object", "tags:array", "none:string"]', named("with their types"), { types, T.notes })
  check(q('db.people.countDocuments({ name: "Zoë", age: 42, "address.no": { $type: "long" }, born: ISODate("1990-01-02"), score: 3 })').rows[1][1].text == "1", named("and values"))

  -- somebody else was faster: nothing is written
  T.press("result", "i", "Ann", "30") type_value("31")
  T.press("result", "i", "Bob", "17") type_value("18")
  q('db.people.updateOne({ name: "Ann" }, { $set: { age: 99 } })')
  submit()
  check(T.noted("changed or deleted by somebody else") and q("db.people.countDocuments({ age: 18 })").rows[1][1].text == "0", named("a conflict writes nothing"), T.notes)
  T.press("result", "u") T.press("result", "r") vim.wait(50) T.idle()
  -- the second change breaks a unique index: the first goes back
  T.press("result", "i", "Bob", "17") type_value("18")
  T.press("result", "o")
  local columns = grid.current().result.columns
  local edit = require("config.database.grid_edit")
  local row = edit.row_count(grid.current())
  for i, column in ipairs(columns) do
    if column.name == "name" then edit.set(grid.current(), row, i, "Ann") end
    if column.name == "age" then edit.set(grid.current(), row, i, { text = "99", size = 2, type = "int" }) end
  end
  submit()
  check(T.noted("duplicate key") and q("db.people.countDocuments({ age: 18 })").rows[1][1].text == "0", named("a failure takes the others back"), T.notes)
  T.press("result", "u")
  T.press("result", "dd", "Ann")
  shown = submit()
  check(shown:find('db.people.deleteOne({ _id: "text-id" });', 1, true) and q("db.people.countDocuments()").rows[1][1].text == "2", named("deletes"), { shown, T.notes })
  T.choices, T.inputs = { "JSON" }, { T.root .. "/people.json" }
  T.press("result", "E")
  local exported = vim.json.decode(table.concat(vim.fn.readfile(T.root .. "/people.json"), "\n"))
  check(#exported == 2 and exported[2]._id["$oid"] and exported[2].address.city == "Bergen", named("exports JSON"), exported)

  -- the console
  vim.cmd("wincmd p")
  T.press("tree", "c", name)
  T.sql_win = vim.api.nvim_get_current_win()
  check(vim.bo.filetype == "mongodb" and vim.api.nvim_buf_get_name(0):find("%.mongodb$"), named("c opens a console"), vim.bo.filetype)
  local text = T.run("db.people.find({age: {$gt: 3}}, {name: 1}).sort({name: 1}).limit(10)")
  check(text:find("Bob") and not text:find("Oslo") and not text:find("address"), named("find"), text)
  text = T.run('db.people.aggregate([{$group: {_id: "$address.city", n: {$sum: 1}}}, {$sort: {_id: 1}}])')
  check(text:find("Bergen") and text:find("Rome"), named("aggregate"), text)
  check(T.run('db.people.distinct("address.city")'):find("Rome"), named("distinct"), T.text("result"))
  check(T.run("db.many.countDocuments({x: 1})"):find("1200"), named("countDocuments"))
  check(T.run("show collections"):find("odd%-name") and T.run("show dbs"):find("admin"), named("show"), T.lines("result"))
  check(T.run("db.people.getIndexes()"):find("name_1_age_%-1"), named("getIndexes"), T.lines("result"))
  check(T.run('db.runCommand({ping: 1})'):find("ok"), named("runCommand"))
  check(T.run('db.getCollection("odd-name").insertOne({at: new Date(), id: UUID("00112233-4455-6677-8899-aabbccddeeff")})'):find("insertedId"), named("insertOne"), T.text("result"))
  check(T.run('db.people.updateMany({name: /^b/i}, {$inc: {age: 1}})'):find("nModified"), named("updateMany"), T.text("result"))
  check(T.run('db.people.replaceOne({name: "Bob"}, {name: "Bob", age: 5})'):find("nModified") and T.run('db.people.find({age: 5})'):find("Bob"), named("replaceOne"), T.lines("result"))
  text = T.run("db.people.find({age: {$foo: 1}})")
  local mark = vim.diagnostic.get(vim.api.nvim_win_get_buf(T.sql_win))[1] or {}
  check(text:find("$foo", 1, true) and mark.col == 22, named("the server's error is marked"), { text, mark })
  T.run("db.people.find({\n  age: }\n)")
  mark = vim.diagnostic.get(vim.api.nvim_win_get_buf(T.sql_win))[1] or {}
  check(mark.lnum == 1 and mark.col == 7 and mark.message == "Expected a value", named("so is wrong syntax"), mark)
  T.confirms = { 2 }
  T.run("db.people.deleteMany({})")
  check(#T.confirms == 0 and q("db.people.countDocuments()").rows[1][1].text == "2", named("deleteMany({}) asks first"), { T.confirms, T.asked[#T.asked], q("db.people.find()").rows })
  vim.api.nvim_set_current_win(T.sql_win)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'db.many.find({$where: "sleep(100) || true"})' })
  local started = vim.uv.now()
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
  wait(function() return T.winbar("result"):find("Running…") ~= nil end, 5000) vim.wait(500)
  vim.api.nvim_set_current_win(T.sql_win)
  vim.api.nvim_feedkeys(vim.keycode("<C-c>"), "xt", false)
  T.idle()
  check(vim.uv.now() - started < 8000 and T.winbar("result"):find("Cancelled"), named("cancel"), { vim.uv.now() - started, T.winbar("result"), T.lines("result") })
  text = T.run("use other_db")
  check(wait(function() return c.model.current == "other_db" and c.loaded end, 5000), named("use"), c.model.current)
  T.run("use " .. stored.database)
  wait(function() return c.model.current == stored.database and c.loaded and #T.lines("tree") > 4 end, 5000)

  -- completion
  local function offers(source, label)
    local at, found = source:find("|", 1, true), nil
    c.type.complete(ctx, (source:gsub("|", "")), at - 1, function(items) found = items end)
    wait(function() return found end, 10000)
    for _, item in ipairs(found) do if item.label == label then return item.insertText end end
  end
  check(offers("db.pe|", "people") and offers("db.o|", "odd-name") == 'getCollection("odd-name")', named("completes collections"))
  check(offers("db.people.find({ad|", "address.city") == '"address.city"' and offers('db.people.find({"address.|', "address.city") == "address.city", named("and fields"))

  -- Java
  vim.api.nvim_set_current_win(T.sql_win)
  vim.cmd("edit " .. java .. "Person.java")
  T.notes = {}
  vim.cmd("DatabaseTable") vim.wait(300) T.idle()
  check(T.winbar("result"):find("people") and T.row("result", "Bob"), named("the collection of a @Document"), { T.lines("result"), T.notes })
  local function run_at(pattern)
    vim.api.nvim_set_current_win(T.sql_win)
    vim.cmd("edit " .. java .. "PersonRepository.java")
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    assert(vim.fn.search(pattern) > 0, pattern)
    T.notes = {}
    vim.cmd("DatabaseRunQuery") vim.wait(300) T.idle()
    return T.text("result")
  end
  T.inputs = { "Zoë", "18" }
  text = run_at("named(")
  check(text:find("Zoë") and not text:find("Bergen"), named("a repository's @Query"), { text, T.notes })
  T.inputs = { "Bergen" }
  check(run_at("count = true"):find("count.*1"), named("one that counts"), { T.text("result"), T.notes })
  T.inputs = { "10" }
  check(run_at("cities("):find("Bergen"), named("an @Aggregation"), { T.text("result"), T.notes })

  -- read-only
  T.press("tree", "R", name) wait(function() return c.read_only end, 3000)
  local refused = q("db.people.deleteMany({x: 1})", true)
  check((refused.error or ""):find("read%-only"), named("read-only is also the helper's business"), refused)
  vim.api.nvim_set_current_win(T.sql_win)
  vim.cmd("edit " .. T.root .. "/.java-analyzer/database/" .. name .. ".mongodb")
  T.notes = {}
  T.run("db.people.insertOne({a: 1})")
  check(T.noted("is read-only, not run"), named("and refused before"), T.notes)
  T.press("tree", "R", name) wait(function() return not c.read_only end, 3000)
  check(not vim.system({ "ps", "axww" }, { text = true }):wait().stdout:find(password, 1, true), named("the password is not in ps"))
  T.confirms = { 1 }
  T.run("db.dropDatabase()")
  T.press("tree", "d", name)
  check(wait(function() return not T.row("tree", "people") end, 5000), named("disconnects"), T.lines("tree"))
end

local any
for name, url in vim.spairs({ mongo = vim.env.PROBE_MONGO, mongo2 = vim.env.PROBE_MONGO_2 }) do
  any = true
  local scheme, user, password, rest = url:match("^(.-//)([^:]*):([^@]*)@(.*)$")
  probe(name, { url = scheme .. rest, user = user, database = rest:match("/([^?]*)") }, vim.uri_decode(password))
  local leaked = T.files_with(T.root, vim.uri_decode(password))
  check(#leaked == 0, name .. ": the password is in no file", leaked)
end
if not any then print("SKIP mongo") end
T.done()
