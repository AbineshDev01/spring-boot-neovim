-- Lists, JSONPath, comparing, Digest, proxy, fake data, imports, and requests
-- for GraphQL, WebSocket and gRPC handlers.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local port = tostring(tonumber(vim.env.PROBE_PORT) + 20)
vim.env.HTTP_PROBE_VALUE = "from-env"
vim.fn.writefile(vim.split([[
import hashlib, http.server, json, re, sys
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    log = []
    def send(self, code, body, *headers):
        body = body.encode(); self.send_response(code)
        for h in headers: self.send_header(*h)
        self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def do(self):
        got = self.rfile.read(int(self.headers.get('Content-Length') or 0)).decode()
        if self.path == '/log': return self.send(200, json.dumps(H.log), ('Content-Type', 'application/json'))
        if self.path == '/clear': H.log.clear(); return self.send(200, '{}')
        if self.path == '/digest':
            auth = self.headers.get('Authorization') or ''
            f = dict((k, a or b) for k, a, b in re.findall(r'(\w+)=(?:"([^"]*)"|([^\s,]+))', auth))
            md5 = lambda t: hashlib.md5(t.encode()).hexdigest()
            if f.get('response') and f['response'] == md5(':'.join([md5('ann:r:s3 cret'), f['nonce'], f['nc'], f['cnonce'], f['qop'], md5('%s:/digest' % self.command)])):
                return self.send(200, json.dumps({'in': True, 'body': got}), ('Content-Type', 'application/json'))
            return self.send(401, '{"error":"login"}', ('WWW-Authenticate', 'Digest realm="r", nonce="abc", qop="auth", algorithm=MD5'), ('Content-Type', 'application/json'))
        H.log.append({'path': self.path, 'body': got})
        code = 500 if self.path == '/items/bad' else 200
        self.send(code, json.dumps({'path': self.path, 'body': got, 'env': self.headers.get('X-Env'), 'items': [{'id': 5, 'name': 'pen'}, {'id': 6, 'name': 'ink'}]}), ('Content-Type', 'application/json'))
    do_GET = do_POST = do_PUT = do_DELETE = do
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
]], "\n"), T.root .. "/server.py")
local server = vim.system({ "python3", T.root .. "/server.py", port })
T.settle(700)
local buf
local function text(b) return table.concat(vim.api.nvim_buf_get_lines(b or 0, 0, -1, false), "\n") end
local function open(lines)
  vim.cmd("silent! edit! " .. T.root .. "/b" .. vim.uv.hrtime() .. ".http")
  buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.list_extend({ "@host = http://localhost:" .. port, "" }, lines))
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
end
local function window() return vim.fn.bufwinid(vim.fn.bufnr("http://response")) end
local function response() local b = vim.fn.bufnr("http://response") return b ~= -1 and text(b) or "" end
local function bar() return window() ~= -1 and vim.wo[window()].winbar or "" end
local function done() return wait(function() return bar() ~= "" and not bar():find("sending") and not bar():find("receiving") end, 8000) end
local function send(where, ms) T.at(where) T.keys("<CR>") T.settle(80) done() T.settle(ms or 50) end
local function get(path) return vim.system({ "curl", "-s", "http://127.0.0.1:" .. port .. path }):wait().stdout end
local function log() local l = vim.json.decode(get("/log")) get("/clear") return l end
local function paths() return vim.tbl_map(function(one) return one.path end, log()) end

-- JSONPath
local jsonpath = require("config.http.jsonpath")
local store = '{"a":{"x y":[1,2,3]},"books":[{"t":"A","p":8,"n":12345678901234567890},{"t":"B \\"]","p":20,"i":"9"}],"t":"top"}'
for path, want in pairs({
  ["$.books[*].t"] = '"A" "B \\"]"', ["$..t"] = '"top" "A" "B \\"]"', ["$.books[?(@.p < 10)].t"] = '"A"', ["$.books[?(@.i)].p"] = "20",
  ["$.a['x y'][-1]"] = "3", ["$.a['x y'][0:2]"] = "1 2", ["$.a['x y'].length()"] = "3", ["$.books[0].n"] = "12345678901234567890",
  ["$.books[?(@.t == 'A' && @.p >= 8)].p"] = "8", ["$.books[?(@.t == 'A' || @.p > 9)].p"] = "8 20", ["$.books[0,1].p"] = "8 20", ["$.no"] = "", ["$"] = store,
}) do
  local found = jsonpath.query(store, path)
  local have = found and table.concat(found, " ")
  check(have == want or path == "$..t" and #found == 3, "JSONPath " .. path, found)
end
check(jsonpath.query(store, "$.books[") == nil and jsonpath.query("no json", "$.a") == nil, "wrong paths and texts are errors")

-- lists
vim.fn.writefile({ vim.json.encode({ dev = {
  ids = { "a", "b", "c" }, users = { { id = 1, name = "Ann" }, { id = 2, name = "Bob" } }, client = { host = "deep", big = 1234567 }, none = {}, mixed = { "x", "bad" },
} }) }, T.root .. "/http-client.env.json")
T.answers = { "dev" }
open({ "### each", "GET {{host}}/items/{{ids}}", "", "### pairs", "POST {{host}}/users/{{users[*].id}}", "", "{{users[*].name}}", "",
  "### object", "GET {{host}}/{{client.host}}/{{$.client.big}}", "", "### empty", "GET {{host}}/{{none}}", "", "### one fails", "GET {{host}}/items/{{mixed}}", "",
  "### script", "< {%", "  const names = ['x', 'y'];", "  request.variables.set('list', names);", "%}", "GET {{host}}/s/{{list}}", "",
  "> {%", "  client.global.set('seen' + request.iteration(), request.templateValue(1));", "%}", "", "### seen", "GET {{host}}/{{seen0}}-{{seen1}}",
  "", "### random", "GET {{host}}/r?n={{$random.name.firstName}}&z={{$random.address.zipCode}}&m={{$random.email}}", "",
  "### script values", "< {%", "  request.variables.set('e', $env.HTTP_PROBE_VALUE + '-' + typeof process);", "  request.variables.set('f', $random.name.firstName + $random.integer(5, 6));", "%}",
  "GET {{host}}/{{e}}/{{f}}", "", "### unknown", "GET {{host}}/{{$random.nothing.here}}" })
T.keys(" jv") T.settle(100)
log()
send("GET {{host}}/items/{{ids}}", 600)
check(vim.deep_equal(paths(), { "/items/a", "/items/b", "/items/c" }), "a list sends a request for each item")
send("POST {{host}}/users", 600)
local sent = log()
check(#sent == 2 and sent[2].path == "/users/2" and sent[2].body == "Bob", "lists of a JSONPath go together", sent)
send("GET {{host}}/{{client.host}}")
check(vim.deep_equal(paths(), { "/deep/1234567" }), "fields of objects")
T.at("GET {{host}}/{{none}}") T.keys("<CR>")
check(T.noted("is empty", 3000) and #log() == 0, "an empty list sends nothing")
send("GET {{host}}/items/{{mixed}}", 500)
local mark = vim.inspect(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true }))
check(#log() == 2 and mark:find("1 of 2 requests failed", 1, true), "failures in a list are counted", mark)
send("GET {{host}}/s/{{list}}", 900)
local l = log()
check(#l == 2 and l[2].path == "/s/y", "a list set by a script", l)
send("GET {{host}}/{{seen0}}")
check(vim.deep_equal(paths(), { "/x-y" }), "iteration() and templateValue()", { response(), T.notes })
send("GET {{host}}/r?n=")
l = log()
check(l[1] and l[1].path:find("^/r%?n=%a+&z=%d%d%d%d%d&m=[%w.]+@example%.com$"), "made-up names and addresses", l)
send("GET {{host}}/{{e}}", 300)
l = log()
check(l[1] and l[1].path:find("^/from%-env%-undefined/%a+5$"), "$env and $random in scripts, still in the sandbox", { l, T.notes })
T.notes = {}
T.at("GET {{host}}/{{$random.nothing") T.keys("<CR>")
check(T.noted("is not known", 3000) and #log() == 0, "unknown made-up values are said")
local faker = require("config.http.faker")
local bad = vim.tbl_filter(function(name) return type(faker.value(name)) ~= "string" or type(faker.value(name, "de")) ~= "string" end, faker.names())
check(#bad == 0, "all made-up values work", bad)

-- filter and compare
vim.g.http_history = nil
open({ "### filter", "GET {{host}}/one", "", "### other", "GET {{host}}/two" })
send("GET {{host}}/one") send("GET {{host}}/two", 200)
T.answers = { "$.items[*].name" }
vim.api.nvim_set_current_win(window()) T.keys("F")
check(wait(function() return response():find('"ink"') and not response():find('"id"') end, 2000) and bar():find("only"), "F filters a response", { response(), bar() })
T.answers = { "one" }
T.keys("d")
check(wait(function() return #vim.api.nvim_list_tabpages() == 2 end, 3000), "d compares it with an earlier one", T.asked[#T.asked])
local wins = vim.api.nvim_tabpage_list_wins(0)
check(#wins == 2 and vim.wo[wins[1]].diff and text(vim.api.nvim_win_get_buf(wins[1])):find('"/one"') and text(vim.api.nvim_win_get_buf(wins[2])):find('"/two"'), "side by side")
T.keys("q")
check(#vim.api.nvim_list_tabpages() == 1, "q closes the comparison")
T.answers = { "" }
vim.api.nvim_set_current_win(window()) T.keys("F")
check(wait(function() return response():find('"id"') end, 2000), "an empty filter shows all again")
vim.api.nvim_set_current_win(vim.fn.bufwinid(buf))
vim.g.http_history = false

-- Digest and proxy
open({ "### right", "POST {{host}}/digest", 'Authorization: Digest ann "s3 cret"', "", "hello", "", "### plain", "POST {{host}}/digest", "Authorization: Digest ann {{pw}}", "", "hello", "",
  "### wrong", "GET {{host}}/digest", "Authorization: Digest ann nope", "", "### proxied", "GET http://api.example.com/x" })
T.answers = { "s3 cret" }
vim.fn.inputsecret = function() return "s3 cret" end
send("Authorization: Digest ann {{pw}}")
check(response():find('"in": true', 1, true) and response():find("hello"), "a Digest login", { response(), bar(), T.notes })
send("Authorization: Digest ann nope")
check(bar():find("401") and response():find("login"), "a wrong password shows the answer", { response(), bar() })
log()
vim.g.http_client_proxy = "http://127.0.0.1:" .. port
local asked
vim.fn.confirm = function(message) asked = message return 1 end
send("GET http://api.example.com/x", 300)
check(asked and asked:find("HTTP_PROBE_VALUE", 1, true), "what a script read from the environment is asked about before it leaves", asked)
check(paths()[1] == "http://api.example.com/x", "the proxy is used", { bar(), T.notes, response(), T.asked[#T.asked] })
vim.g.http_client_proxy = nil

-- Postman
local function json_file(name, value) vim.fn.writefile({ vim.json.encode(value) }, T.root .. "/" .. name) return T.root .. "/" .. name end
local collection = json_file("shop.postman.json", {
  info = { name = "My Shop: v1", schema = "https://schema.getpostman.com/json/collection/v2.1.0/collection.json" },
  auth = { type = "bearer", bearer = { { key = "token", value = "{{my token}}" } } },
  variable = { { key = "base url", value = "http://localhost:" .. port } },
  item = {
    { name = "Users", item = { { name = "Create", event = { { listen = "test", script = { exec = { "pm.test('x')" } } } }, request = { method = "POST",
      header = { { key = "X-Env", value = "{{$guid}}" }, { key = "X-Off", value = "1", disabled = true } },
      url = { raw = "{{base url}}/users/:id/{{x}}?q=1", variable = { { key = "id", value = "7" } } }, body = { mode = "raw", raw = '{\n  "a": "{{b}}"\n}', options = { raw = { language = "json" } } } } } } },
    { name = "Form", request = { method = "POST", auth = { type = "basic", basic = { { key = "username", value = "ann" }, { key = "password", value = "{{pw}}" } } }, url = "{{base url}}/form",
      body = { mode = "urlencoded", urlencoded = { { key = "a b", value = "c&{{d}}" } } } } },
    { name = "Upload", request = { method = "POST", auth = { type = "noauth" }, url = "{{base url}}/up", header = { { key = "Content-Type", value = "multipart/form-data" } },
      body = { mode = "formdata", formdata = { { key = "f", type = "file", src = "/tmp/x.png" }, { key = "t", value = "v", type = "text" } } } } },
    { name = "Graph", request = { method = "POST", url = "{{base url}}/graphql", body = { mode = "graphql", graphql = { query = "query { a }", variables = '{"x":1}' } } } },
  },
})
T.notes = {}
vim.cmd("HttpImport " .. collection)
local got = text()
check(vim.api.nvim_buf_get_name(0):find("/http/My%-Shop%-v1.http$") and T.noted("4 requests; 1 scripts were left out"), "a Postman collection", { vim.api.nvim_buf_get_name(0), T.notes })
for _, part in ipairs({ "@base-url = http://localhost:" .. port, "### Users / Create\n# its Postman script is not converted\nPOST {{base-url}}/users/7/{{x}}?q=1\nAuthorization: Bearer {{my-token}}\nX-Env: {{$uuid}}\nContent-Type: application/json\n\n{\n  \"a\": \"{{b}}\"\n}",
  "Authorization: Basic ann {{pw}}\nContent-Type: application/x-www-form-urlencoded\n\na%20b=c%26{{d}}", "GRAPHQL {{base-url}}/graphql\nAuthorization: Bearer {{my-token}}\n\nquery { a }\n\n{\"x\":1}",
  "POST {{base-url}}/up\nContent-Type: multipart/form-data; boundary=boundary\n\n--boundary\nContent-Disposition: form-data; name=\"f\"; filename=\"x.png\"\nContent-Type: application/octet-stream\n\n< /tmp/x.png\n--boundary\nContent-Disposition: form-data; name=\"t\"\n\nv\n--boundary--" }) do
  check(got:find(part, 1, true), "  has " .. part:sub(1, 40):gsub("\n", " "), got)
end
local environment = json_file("env.postman.json", { name = "stage", values = { { key = "host", value = "http://x", enabled = true }, { key = "api key", value = "abc", type = "secret", enabled = true }, { key = "off", value = "1", enabled = false } } })
T.notes = {}
vim.cmd("HttpImport " .. environment)
local public, private = vim.json.decode(T.read("http-client.env.json")), T.read("http/http-client.private.env.json") or T.read("http-client.private.env.json")
check(public.stage and public.stage.host == "http://x" and public.stage["api-key"] == nil and public.dev.client.host == "deep", "a Postman environment is added", public)
check(private and vim.json.decode(private).stage["api-key"] == "abc", "its secrets go to the private file", private)
vim.cmd("HttpImport " .. environment)
check(T.noted("already", 2000), "an environment is not replaced")

-- OpenAPI
vim.fn.writefile(vim.split([[
openapi: 3.0.3   # a comment
info: { title: "Pet API", version: 1.0.0 }
servers:
  - url: /v1
security:
- bearer: []
paths:
  /pets/{petId}:
    parameters:
      - name: petId
        in: path
        required: true
        schema: {type: integer}
    get:
      summary: >-
        Find a
        pet
      parameters:
        - $ref: '#/components/parameters/Verbose'
        - {name: tag, in: query, required: true, schema: {type: string, enum: [big, small]}}
      responses: {"200": {description: "ok: really"}}
    delete:
      operationId: deletePet
      security: []
      deprecated: true
  /pets:
    post:
      requestBody:
        content:
          application/json:
            schema:
              $ref: "#/components/schemas/Pet"
  /photos:
    post:
      security:
        - key: []
      requestBody:
        content:
          multipart/form-data:
            schema:
              type: object
              properties:
                file: { type: string, format: binary }
                note: { type: string }
components:
  parameters:
    Verbose: {name: verbose, in: query, schema: {type: boolean}}
  securitySchemes:
    bearer: {type: http, scheme: bearer}
    key: {type: apiKey, in: header, name: X-Key}
  schemas:
    Base:
      type: object
      properties:
        id: {type: integer, readOnly: true}
        name: {type: string, example: "Rex # 1"}
    Pet:
      allOf:
        - $ref: '#/components/schemas/Base'
        - type: object
          properties:
            born: {type: string, format: date}
            tags:
              type: array
              items: {type: string}
            parent:
              $ref: '#/components/schemas/Pet'
]], "\n"), T.root .. "/api.yaml")
T.notes = {}
vim.cmd("HttpImport " .. T.root .. "/api.yaml")
got = text()
check(got:find("^@host = http://localhost:8080/v1\n") and T.noted("4 requests"), "an OpenAPI description", got)
check(got:find("### Find a pet\n# optional: verbose=true\nGET {{host}}/pets/1?tag=big\nAuthorization: Bearer {{token}}", 1, true), "  parameters and login", got)
check(got:find("### deletePet\n# deprecated\nDELETE {{host}}/pets/1\n\n", 1, true), "  no login where none is needed", got)
check(got:find('Content-Type: application/json\n\n{\n  "name": "Rex # 1",\n  "born": "2025-01-31",\n  "tags": [\n    "string"\n  ],\n  "parent": {', 1, true), "  a body from the schemas", got)
check(got:find('X-Key: {{key}}\nContent-Type: multipart/form-data; boundary=boundary\n\n--boundary\nContent-Disposition: form-data; name="file"; filename="file.txt"', 1, true), "  an upload", got)
vim.fn.writefile({ "a: [1, 2" }, T.root .. "/broken.yaml") T.notes = {}
vim.cmd("HttpImport " .. T.root .. "/broken.yaml")
check(T.noted("does not end", 2000), "a broken file is said")

-- GraphQL, STOMP, WebSocket and gRPC
local function file(path, lines) vim.fn.mkdir(vim.fs.dirname(T.root .. "/" .. path), "p") vim.fn.writefile(vim.split(lines, "\n"), T.root .. "/" .. path) return T.root .. "/" .. path end
local J, R = "src/main/java/shop/", "src/main/resources/"
file(R .. "graphql/schema.graphqls", [[
"""The start { of } it"""
type Query { bookById(id: ID!, lang: String = "en"): Book books(first: Int): [Book!]! }
type Mutation { addBook(input: BookInput!): Book @auth(role: "x") }
type Subscription { added: Book! }
type Book implements Node & Named { id: ID! title: String! kind: Kind author: Author reviews(first: Int!): [String] }
type Author { name: String books: [Book] }
input BookInput { title: String! kind: Kind = NOVEL pages: [Int!] }
enum Kind { "long" NOVEL SHORT }
extend type Query { ping: String }]])
local graph = file(J .. "BookGraph.java", [[
package shop;
@Controller
class BookGraph {
  // @QueryMapping("no")
  @QueryMapping
  Book bookById(@Argument String id) { return null; }
  @MutationMapping("addBook")
  @PreAuthorize("hasRole('X')")
  Book add(@Argument BookInput input) { return null; }
  @SubscriptionMapping
  Flux<Book> added() { return null; }
  @SchemaMapping(typeName = "Book", field = "author")
  Author author(Book book) { return null; }
}]])
file(J .. "SocketConfig.java", [[
package shop;
class SocketConfig implements WebSocketMessageBrokerConfigurer {
  public void registerStompEndpoints(StompEndpointRegistry r) { r.addEndpoint("/sock").withSockJS(); r.addEndpoint("/live").setAllowedOrigins("*"); }
  public void configureMessageBroker(MessageBrokerRegistry r) { r.setApplicationDestinationPrefixes("/app"); }
}]])
local chat = file(J .. "ChatController.java", [[
package shop;
@Controller
@MessageMapping("/chat")
class ChatController {
  @MessageMapping("/{room}/send")
  @SendTo("/topic/{room}")
  ChatMessage send(@DestinationVariable String room, @Payload ChatMessage message) { return message; }
}]])
local raw = file(J .. "RawConfig.java", [[
package shop;
class RawConfig implements WebSocketConfigurer {
  public void registerWebSocketHandlers(WebSocketHandlerRegistry registry) {
    registry.addHandler(new EchoHandler(), "/echo");
  }
}]])
local proto = file("src/main/proto/orders.proto", [[
syntax = "proto3";
package shop.v1;
import "google/protobuf/timestamp.proto";
service Orders {
  rpc GetOrder (GetOrderRequest) returns (Order);
  rpc Watch (stream GetOrderRequest) returns (stream Order) { option (x) = { a: 1 }; }
}
message GetOrderRequest {
  enum View { option allow_alias = true; VIEW_BASIC = 0; VIEW_FULL = 1; }
  message Range { google.protobuf.Timestamp from_time = 1; }
  int64 order_id = 1 [deprecated = true];
  repeated Range ranges = 2;
  View view = 3;
  map<string, int32> counts = 4;
  oneof who { string email = 5; string phone = 6; }
  reserved 9, 10;
}
message Order { int64 id = 1; }]])
local grpc = file(J .. "OrderGrpc.java", [[
package shop;
class OrderGrpc extends OrdersGrpc.OrdersImplBase {
  @Override
  public void getOrder(GetOrderRequest request, StreamObserver<Order> observer) { }
}]])
local function create(path, where, choice)
  T.notes, T.answers = {}, { choice }
  vim.cmd("silent! edit! " .. path) T.settle(200) T.at(where)
  require("config.http.endpoints").open_request()
  wait(function() return vim.bo.filetype == "http" end, 20000) wait(function() return #T.notes > 0 end, 5000)
  local result = text() vim.cmd("silent! write! ++p") return result
end
vim.cmd("silent! edit! " .. graph)
wait(function() return #vim.lsp.get_clients({ name = "java_analyzer" }) > 0 or #vim.lsp.get_clients() > 0 end, 20000) T.settle(3000)
got = create(graph, "Book bookById")
local p = vim.env.PROBE_PORT
check(got:find("### query bookById\n# optional: lang: String\nGRAPHQL {{host}}/graphql\n", 1, true) and got:find('query ($id: ID!) {\n  bookById(id: $id) {\n    id\n    title\n    kind\n    author {\n      name\n    }\n  }\n}\n\n{\n  "id": "1"\n}', 1, true) == nil
  and got:find("query ($id: ID!) {\n  bookById(id: $id) {\n    id\n    title\n    kind\n    author {\n      name\n", 1, true) and got:find('{\n  "id": "1"\n}', 1, true), "a GraphQL query from Java", got)
got = create(graph, "Book add(")
check(got:find('mutation ($input: BookInput!) {\n  addBook(input: $input) {', 1, true) and got:find('"kind": "NOVEL"', 1, true), "a mutation is added to the file", got)
got = create(graph, "Flux<Book> added")
check(got:find("GRAPHQL ws://localhost:" .. p .. "/graphql", 1, true) and got:find("subscription {\n  added {", 1, true), "a subscription", got)
got = create(graph, "package shop", "bookById")
check(select(2, got:gsub("### query bookById", "")) == 1, "elsewhere in the file it asks, and nothing is added twice", got)
got = create(T.root .. "/" .. R .. "graphql/schema.graphqls", "extend type Query", "ping")
check(got:find("query {\n  ping\n}", 1, true), "from the schema", got)
got = create(chat, "ChatMessage send")
check(got:find("WEBSOCKET ws://localhost:" .. p .. "/live\nSec-WebSocket-Protocol: v12.stomp\n", 1, true)
  and got:find("SUBSCRIBE\nid:1\ndestination:/topic/1\n\n===\nSEND\ndestination:/app/chat/1/send\ncontent-type:application/json\n\n{}", 1, true), "a STOMP handler", got)
got = create(raw, "addHandler")
check(got:find("WEBSOCKET ws://localhost:" .. p .. "/echo\n", 1, true), "a WebSocket handler", got)
got = create(proto, "rpc GetOrder")
check(got:find('GRPC localhost:9090/shop.v1.Orders/GetOrder\n\n{\n  "orderId": "1",\n  "ranges": [\n    {\n      "fromTime": "2025-01-31T12:00:00Z"\n    }\n  ],\n  "view": "VIEW_BASIC",\n  "counts": {\n    "key": 1\n  },\n  "email": "string"\n}', 1, true), "a gRPC method from its .proto file", got)
got = create(proto, "rpc Watch")
check(got:find("Orders/Watch\n", 1, true), "a method with options", got)
got = create(grpc, "public void getOrder")
check(select(2, got:gsub("### gRPC GetOrder", "")) == 1, "a gRPC service in Java", got)
got = create(T.root .. "/" .. J .. "OrderController.java", "Mapping(")
check(got:find("{{host}}", 1, true), "controllers work as before", got)
server:kill(9)
vim.cmd("silent! %bwipeout!")
T.done()
