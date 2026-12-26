-- Elasticsearch or OpenSearch on a real server; skipped without a url:
--   PROBE_ELASTIC='https://me:secret@localhost:9200' CURL_CA_BUNDLE=ca.crt tests/database/run.sh elastic
-- The probe deletes and creates the indices probe-books and probe-other.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local url = vim.env.PROBE_ELASTIC
if not url then print("SKIP elastic") T.done() return end
vim.o.columns, vim.o.lines = 200, 50
local database = require("config.database")
local grid = require("config.database.grid")
local sources = require("config.database.sources")
local java = T.root .. "/src/main/java/demo/"
vim.fn.writefile(vim.split([[
package demo;

import org.springframework.data.elasticsearch.annotations.Document;
import org.springframework.data.elasticsearch.annotations.Query;
import org.springframework.data.elasticsearch.repository.ElasticsearchRepository;

@Document(indexName = "probe-books")
class Book {
    String title;
}

interface BookRepository extends ElasticsearchRepository<Book, String> {
    @Query("{\"match\": {\"title\": {\"query\": \"?0\"}}}")
    List<Book> titled(String title);
}]], "\n"), java .. "Book.java")
local scheme, user, password, rest = url:match("^(.-//)([^:]*):([^@]*)@(.*)$")
sources.store(T.root, nil, { name = "search", url = scheme .. rest, user = user, readOnly = false })
vim.cmd("edit " .. T.root .. "/pom.xml")
vim.cmd("Database")
local ctx = database.context()
T.secrets = { "wrong", password }
T.press("tree", "<CR>", "search")
check(T.noted("unable to authenticate") and #T.secrets == 1, "a wrong password fails", T.notes)
T.press("tree", "<CR>", "search")
check(wait(function() local c = database.connection(ctx) return c and c.loaded end, 20000), "connects", T.notes)
local c = database.connection(ctx)
local function q(method, path, body)
  local result
  c.client:http(method, path, body, function(text, status) result = { text, status } end)
  wait(function() return result end, 30000)
  return result[1], result[2]
end
q("DELETE", "/probe-books") q("DELETE", "/probe-other")
q("PUT", "/probe-books", [[{"settings": {"number_of_replicas": 0}, "aliases": {"probe-library": {}}, "mappings": {"properties": {
  "title": {"type": "text", "fields": {"keyword": {"type": "keyword"}}}, "pages": {"type": "integer"}, "big": {"type": "long"}, "author": {"properties": {"name": {"type": "keyword"}}}}}}]])
local bulk = {}
for i = 1, 1200 do
  table.insert(bulk, ('{"index": {"_id": "%d"}}\n{"title": "Book %04d", "pages": %d, "big": 9007199254740993, "author": {"name": "Zoë \\"Q\\""}%s}'):format(i, i, i, i == 7 and ', "tags": ["a", "b"], "gone": null' or ""))
end
q("POST", "/probe-books/_bulk?refresh=true", table.concat(bulk, "\n") .. "\n")

local before = c.model
T.press("tree", "r", "search")
wait(function() return c.model ~= before end, 10000)
check(wait(function() return T.row("tree", "probe%-books  1200 docs, .*green") and T.row("tree", "probe%-library  → probe%-books") end, 10000), "indices and aliases", T.lines("tree"))
T.notes = {}
T.press("tree", "l", "probe%-books")
check(wait(function() return T.row("tree", "title.keyword  keyword") and T.row("tree", "author.name  keyword") and T.row("tree", "pages  integer") end, 5000), "the fields of a mapping", T.lines("tree"))
check(#T.notes == 0, "without a word", T.notes)
T.press("tree", "<CR>", "probe%-books  ") vim.wait(50) T.idle()
check(#T.lines("result") == 501 and T.lines("result")[1]:find("_id.*title.*pages.*author.*tags"), "documents, a column per field", T.lines("result")[1])
check(T.row("result", '9007199254740993 │ {"name": "Zoë \\"Q\\""}'), "values as they are", T.lines("result")[2])
T.press("result", "]") vim.wait(50) T.idle() T.press("result", "]") vim.wait(50) T.idle()
check(T.winbar("result"):find("rows 1001–1200  "), "pages", T.winbar("result"))
T.press("result", "s", "_id", "title") vim.wait(50) T.idle() T.press("result", "s", "_id", "title") vim.wait(50) T.idle()
check(T.lines("result")[2]:find("Book 1200"), "sorts a text by its keyword", T.lines("result")[2])
T.inputs = { "pages:<3 OR title:0009" } T.press("result", "f") vim.wait(50) T.idle()
check(#T.lines("result") == 4, "filters with a query string", T.lines("result"))
T.inputs = { '{ "range": { "pages": { "lte": 5 } } }' } T.press("result", "f") vim.wait(50) T.idle()
check(#T.lines("result") == 6, "or a query", T.lines("result"))
T.notes = {} T.press("result", "i", "Book")
check(T.noted("can only be read"), "read-only")
T.inputs = { "" } T.press("result", "f") vim.wait(50) T.idle()
T.choices, T.inputs = { "JSON" }, { T.root .. "/books.json" }
T.press("result", "E")
wait(function() return vim.uv.fs_stat(T.root .. "/books.json") end, 20000)
local exported = table.concat(vim.fn.readfile(T.root .. "/books.json"), "\n")
check(#vim.json.decode(exported) == 1200 and exported:find('"big": 9007199254740993', 1, true), "exports all of it", #exported)

vim.cmd("wincmd p")
T.press("tree", "c", "search")
T.sql_win = vim.api.nvim_get_current_win()
check(vim.bo.filetype == "elasticsearch", "c opens a console", vim.bo.filetype)
local text = T.run('GET /probe-books/_search\n{\n  "query": { "term": { "title.keyword": "Book 0007" } } // one\n}')
check(#T.lines("result") == 2 and text:find('%["a", "b"%] │ <null>'), "a search", text)
text = T.run('POST /probe-books/_search\n{"size": 0, "aggs": {"most": {"max": {"field": "pages"}}}}')
check(text:find('most +│ .*1200'), "aggregations", text)
check(T.run("GET _cat/indices/probe-books?v"):find("docs.count"), "text replies", T.lines("result"))
check(T.run("GET /_cat/aliases/probe-library?format=json"):find("probe%-books"), "lists", T.lines("result"))
check(T.run('PUT /probe-other/_doc/1?refresh=true\n{"a": """x "y" z"""}'):find("created"), "writes", T.lines("result"))
check(T.run("GET /probe-other/_doc/1"):find('x "y" z'), "a document", T.lines("result"))
local function mark() return vim.diagnostic.get(vim.api.nvim_win_get_buf(T.sql_win))[1] or {} end
T.run('GET /probe-books/_search\n{\n  "query": { "term": }\n}')
check(mark().lnum == 2 and mark().col == 21, "wrong JSON is marked", mark())
text = T.run('GET /probe-books/_search\n{\n  "query": { "nonsense": {} }\n}')
check(text:find("unknown query") and mark().lnum == 2, "and what the server does not know", { text, mark() })
check(T.run("GET /probe-nothing/_search"):find("no such index"), "other errors", T.lines("result"))
T.confirms = { 2 }
T.run("DELETE /probe-books")
check(#T.confirms == 0 and select(2, q("HEAD", "/probe-books")) == 200, "DELETE asks first")
local items
c.type.complete(ctx, "GET /probe-b", 12, function(found) items = found end)
check(vim.iter(items):any(function(item) return item.label == "probe-books" end), "completes indices")
items = nil
c.type.complete(ctx, 'GET /probe-books/_search\n{"query": {"term": {"auth', 50, function(found) items = found end)
wait(function() return items end, 5000)
check(vim.iter(items):any(function(item) return item.label == "author.name" and item.insertText == "author.name" end), "and fields")

vim.api.nvim_set_current_win(T.sql_win)
vim.cmd("edit " .. java .. "Book.java")
vim.cmd("DatabaseTable") vim.wait(300) T.idle()
check(#T.lines("result") == 501 and T.winbar("result"):find("probe%-books"), "the index of a @Document", { #T.lines("result"), T.notes })
vim.api.nvim_set_current_win(T.sql_win)
vim.fn.search("titled")
T.inputs, T.notes = { "0042" }, {}
vim.cmd("DatabaseRunQuery") vim.wait(300) T.idle()
check(#T.lines("result") == 2 and T.row("result", "Book 0042"), "a repository's @Query", { T.lines("result"), T.notes })

T.press("tree", "R", "search") wait(function() return c.read_only end, 3000)
local refused
c.client:request("run", { "DELETE /probe-other", 0, 0, 0, 0 }, function(r) refused = r end)
wait(function() return refused end, 3000)
check((refused.error or ""):find("read%-only"), "read-only is checked twice", refused)
-- a slow request, to look at the command line of curl
local seen
c.client:request("run", { "GET /_cluster/health?wait_for_nodes=9&timeout=20s", 0, 0, 0, 1 }, function(r) seen = r end)
vim.wait(500)
local ps = vim.system({ "ps", "axww" }, { text = true }):wait().stdout
check(ps:find("curl -q", 1, true) and not ps:find(password, 1, true), "the password is not in ps")
c.client:cancel(c.client.last_id)
check(seen and seen.cancelled, "cancel", seen)
q("DELETE", "/probe-books") q("DELETE", "/probe-other")
T.press("tree", "d", "search")
check(wait(function() return not T.row("tree", "probe") end, 5000), "disconnects", T.lines("tree"))
check(#T.files_with(T.root, password) == 0, "the password is in no file", T.files_with(T.root, password))
vim.env.CURL_CA_BUNDLE = nil
if scheme == "https://" then
  local err
  c.type.connect(T.root, { url = scheme .. rest, user = user, password = password }, function(_, message) err = message end)
  wait(function() return err end, 10000)
  check((err or ""):find("certificate"), "an unknown certificate is refused", err)
end
T.done()
