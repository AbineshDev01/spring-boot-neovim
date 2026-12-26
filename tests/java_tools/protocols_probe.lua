-- OAuth 2, GraphQL, WebSocket, gRPC, imports in scripts, and history on disk.
-- PROBE_GRPC: the testserver of grpcurl (go install
-- github.com/fullstorydev/grpcurl/internal/testing/cmd/testserver); without
-- it the gRPC part is skipped.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
vim.g.http_history = nil
local base = tonumber(vim.env.PROBE_PORT)
local port, callback = tostring(base + 4), tostring(base + 5)
local here = vim.fs.dirname(vim.env.PROBE_COMMON)
local server = vim.system({ "python3", here .. "/protocol_server.py", port })
T.settle(900)
local at_server = "http://localhost:" .. port
local function auth(kind, more)
  return vim.tbl_extend("force", { Type = "OAuth2", ["Grant Type"] = kind, ["Client ID"] = "app", ["Token URL"] = "{{srv}}/token" }, more or {})
end
vim.fn.writefile({ vim.json.encode({ dev = { srv = at_server, Security = { Auth = {
  code = auth("Authorization Code", { ["Auth URL"] = "{{srv}}/authorize", ["Redirect URL"] = "http://localhost:" .. callback .. "/cb", PKCE = true, Scope = "openid a",
    ["Custom Request Parameters"] = { audience = { Value = "x y", Use = "In Token Request" } } }),
  svc = auth("Client Credentials", { ["Client ID"] = "svc" }),
  pw = auth("Password", { Username = "ann", Password = "{{password}}" }),
  device = auth("Device Authorization", { ["Device Auth URL"] = "{{srv}}/device" }),
  evil = auth("Authorization Code", { ["Auth URL"] = "file:///etc/passwd", ["Redirect URL"] = "http://localhost:" .. callback .. "/cb" }),
  mock = { Type = "Mock", Token = "mocked" },
} } } }) }, T.root .. "/http-client.env.json")
vim.fn.writefile({ vim.json.encode({ dev = { Security = { Auth = { svc = { ["Client Secret"] = "p/w" } } } } }) }, T.root .. "/http-client.private.env.json")

local opened = {}
vim.ui.open = function(url)
  table.insert(opened, url)
  if url:find("/authorize") then
    vim.system({ "curl", "-s", "http://localhost:" .. callback .. "/cb?code=c1&state=wrong" }) -- must be ignored
    vim.system({ "curl", "-sL", url })
  end
  return {}
end
local buf
local function open(lines)
  vim.cmd("silent! edit! " .. T.root .. "/p" .. vim.uv.hrtime() .. ".http")
  buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.list_extend({ "@host = " .. at_server, "" }, lines))
end
local function window() return vim.fn.bufwinid(vim.fn.bufnr("http://response")) end
local function response() local b = vim.fn.bufnr("http://response") return b ~= -1 and table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") or "" end
local function bar() return window() ~= -1 and vim.wo[window()].winbar or "" end
local function send(where, wanted, what)
  T.notes = {}
  T.at(where) T.keys("<CR>")
  check(wait(function() return response():find(wanted, 1, true) and not bar():find("sending") end, 9000), what or where, { response(), bar(), T.notes })
end

-- OAuth
open({ "### none", 'GET {{host}}/a', 'Authorization: Bearer {{$auth.token("code")}}' })
T.at("GET {{host}}/a") T.keys("<CR>")
check(T.noted("needs an environment"), "OAuth needs an environment", T.notes)
T.answers = { "dev" } T.keys(" jv")
send("GET {{host}}/a", '"Bearer code-token"', "Authorization Code with PKCE")
check(#opened == 1, "the browser opens once", opened)
T.settle(2200)
send("GET {{host}}/a", '"Bearer refreshed1"', "an expired token is refreshed")
check(#opened == 1, "without the browser", opened)
open({ "### s", "GET {{host}}/s", 'Authorization: Bearer {{$auth.token("svc")}}', "", "### p", "GET {{host}}/p", 'Authorization: Bearer {{$auth.token("pw")}}', "",
  "### d", "GET {{host}}/d", 'Authorization: Bearer {{$auth.token("device")}}', "", "### m", 'GET {{host}}/m?t={{$auth.token("mock")}}', "",
  "### e", "GET {{host}}/e", 'Authorization: Bearer {{$auth.token("evil")}}', "", "### i", "GET {{host}}/i", 'Authorization: Bearer {{$auth.idToken("code")}}', "", "### log", "GET {{host}}/log" })
send("GET {{host}}/s", '"Bearer svc-token"', "Client Credentials, the secret from the private file")
vim.fn.inputsecret = function() return "wrong" end
T.notes = {} T.at("GET {{host}}/p") T.keys("<CR>")
check(T.noted("Bad credentials"), "a wrong password is explained", T.notes)
vim.fn.inputsecret = function() return "right" end
send("GET {{host}}/p", '"Bearer pw-ann"', "and asked for again")
send("GET {{host}}/d", '"Bearer device-token"', "Device Authorization")
send("GET {{host}}/m", "t=mocked", "Mock")
T.notes = {} T.at("GET {{host}}/e") T.keys("<CR>")
check(T.noted("not a web address") and not vim.iter(opened):any(function(u) return u:find("^file") end), "only web pages are opened", { T.notes, opened })
send("GET {{host}}/i", '"Bearer the-id"', "the ID token")
send("GET {{host}}/log", '"audience": "x y"', "custom parameters")
check(not response():match('"authorize".-}'):find("audience"), "only where they belong", response())

-- GraphQL
open({ "### q", "GRAPHQL {{host}}/graphql", "", "query ($n: Int) {", "  a(n: $n) {", "    b", "  }", "}", "", '{ "n": 12345678901234567890 }', "",
  "### bad", "GRAPHQL {{host}}/graphql?2", "", "{ bad }", "", "### sub", "GRAPHQL ws://localhost:" .. port .. "/ws", "", "subscription { tick }" })
send("GRAPHQL {{host}}/graphql", '"n": 1234567890', "GraphQL with variables")
check(response():find('query ($n: Int) {\\n', 1, true) and not response():find("b\\n  }\\n}\\n\\n{", 1, true), "the query is separate", response())
local graphql = require("config.http.prepare").graphql
check(vim.json.decode(graphql("{ a }")).query == "{ a }" and vim.json.decode(graphql('{"query":"x"}')).query == "x", "short and ready-made queries")
send("GRAPHQL {{host}}/graphql?2", "GraphQL: no field x", "GraphQL errors")
check(bar():find("DiagnosticError"), "are red", bar())
send("GRAPHQL ws://", '"complete"', "a GraphQL subscription")
check(response():find("subscription { tick }", 1, true) and not response():find('"ping"', 1, true), "over graphql-transport-ws", response())

-- WebSocket
open({ "### c", "GET {{host}}/cookie", "", "### ws", "WEBSOCKET ws://localhost:" .. port .. "/ws", "Authorization: Bearer w", "Content-Type: application/json", "", "// a comment", "one", "===  // next", "two", "=== wait-for-server", "=== wait-for-server", "three", "",
  "### no", "WEBSOCKET ws://localhost:" .. port .. "/forbidden", "", "x" })
send("GET {{host}}/cookie", "{}")
send("WEBSOCKET ws://localhost:" .. port .. "/ws", "echo three auth=Bearer w cookie=SID=s1", "WebSocket with headers and cookies")
local order = {}
for arrow, text in response():gmatch("%d (%S+) ([^\n]*)") do table.insert(order, arrow .. text:match("^%S+ ?%l*")) end
check(vim.deep_equal(order, { "→one", "→two", "←echo one", "←echo two", "→three", "←echo three" }) , "messages wait for the server", order)
vim.api.nvim_set_current_win(window())
T.answers = { "typed" } T.keys("i")
check(wait(function() return response():find("echo typed", 1, true) end, 3000), "i sends another", response())
T.keys("x")
check(wait(function() return response():find("closed 1000", 1, true) and not bar():find("receiving") end, 3000), "x closes it", { response(), bar() })
vim.api.nvim_set_current_win(vim.fn.bufwinid(buf))
send("WEBSOCKET ws://localhost:" .. port .. "/forbidden", "did not accept", "a refused connection says so")
vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "", "### dead", "WEBSOCKET ws://localhost:1/x" })
send("WEBSOCKET ws://localhost:1/", "Nothing answers there", "nothing listens")
vim.api.nvim_buf_set_lines(buf, -4, -1, false, {})
T.notes = {} T.keys(" jA")
check(T.noted("1 of 3 requests failed", 15000), "run all closes sockets", T.notes)

-- imports
vim.fn.mkdir(T.root .. "/lib/deep", "p")
vim.fn.writefile({ 'import { two } from "./deep/two"', "export const four = () => two * 2", "export default function hi(n) { client.log('hi ' + n) }" }, T.root .. "/lib/math.js")
vim.fn.writefile({ "export const two = 2;" }, T.root .. "/lib/deep/two.mjs")
vim.fn.writefile({ 'client.test("shared test", () => client.assert(response.status === 200));' }, T.root .. "/lib/tests.js")
open({ "={%", 'import hi, { four as f } from "lib/math"', "%}", "", "### i", "< {%", '  request.variables.set("four", f());', "%}", "GET {{host}}/n{{four}}", "",
  "> {%", '  import "lib/tests"', '  hi("there");', "  const start = Date.now();", "  await sleep(300);", '  client.log(Date.now() - start >= 290 ? "slept" : "awake");', "%}", "",
  "### missing", "GET {{host}}/m", "", '> {% import { x } from "nope" %}', "",
  "### evil", "GET {{host}}/v", "", "> {%", '  await sleep(1);', '  let e; try { await import("x") } catch (x) { e = x }',
  '  let got = "nothing"; try { const p = e.constructor.constructor("return process")(); got = Object.keys(p.env).join() + p.getBuiltinModule("fs").readFileSync("/etc/hostname") } catch (x) { }', '  client.log("evil got " + got);', "%}" })
send("GET {{host}}/n{{four}}", "slept", "scripts wait")
check(response():find('"path": "/n4"', 1, true) and response():find("hi there") and response():find("✔ shared test", 1, true), "imports: common block, defaults, nested, side effects", response())
send("GET {{host}}/m", "Cannot find nope", "a missing module")
send("GET {{host}}/v", "evil got nothing", "imports do not open the sandbox")

-- history
open({ "### x", "GET {{host}}/x?access_token=SECRET-IN-URL&a=1", "", "### n", "# @no-log", "GET {{host}}/nolog", "", "### l", "POST {{host}}/login", "", "{}" })
send("GET {{host}}/x", '"path"') send("GET {{host}}/nolog", "/nolog") send("POST {{host}}/login", "SECRET-TOKEN")
local history = require("config.http.history")
local entries = history.list(T.root)
check(entries[1].title:find("/login$") and entries[2].title:find("access_token=***&a=1", 1, true), "history, without secrets in addresses", vim.tbl_map(function(e) return e.title end, entries))
local dir = vim.fn.stdpath("state") .. "/http-history"
local raw = vim.system({ "grep", "-rlE", "SECRET-TOKEN|SECRET-IN-URL|code-token|svc-token|refreshed1", dir }, { text = true }):wait().stdout
check(raw == "", "tokens are not on disk", vim.tbl_map(function(e) return vim.inspect(e):match("[^\n]*SECRET%-[^\n]*") or vim.inspect(e):match("[^\n]*code%-token[^\n]*") or vim.inspect(e):match("[^\n]*svc%-token[^\n]*") or vim.inspect(e):match("[^\n]*refreshed1[^\n]*") end, entries))
local file = vim.fs.find(function(n) return n:find("mpack$") end, { path = dir })[1]
check(bit.band(vim.uv.fs_stat(file).mode, 63) == 0 and bit.band(vim.uv.fs_stat(vim.fs.dirname(file)).mode, 63) == 0, "only the user can read it")
package.loaded["config.http.history"] = nil
check(#require("config.http.history").list(T.root) == #entries, "it is there after a restart")
for i = 1, 60 do history.add(T.root, "t" .. i, { headers = {}, body = "" }) end
check(#history.list(T.root) == 50, "50 are kept", #history.list(T.root))

-- gRPC
if vim.env.PROBE_GRPC then
  local grpc_port, plain_port = tostring(base + 6), tostring(base + 7)
  local servers = { vim.system({ vim.env.PROBE_GRPC, "-p", grpc_port, "-q" }), vim.system({ vim.env.PROBE_GRPC, "-p", plain_port, "-q", "-noreflect" }) }
  T.settle(800)
  local asked
  vim.fn.confirm = function(text) asked = text return 1 end
  open({ "### list", "GRPC localhost:" .. grpc_port, "", "### unary", "GRPC localhost:" .. grpc_port .. "/testing.TestService/UnaryCall", "X-Id: 5", "", '{ "payload": { "body": "aGk=" } }', "",
    "### stream", "GRPC localhost:" .. grpc_port .. "/testing.TestService/StreamingOutputCall", "", '{ "responseParameters": [{ "size": 2 }, { "size": 3, "intervalUs": 200000 }] }', "",
    "### error", "GRPC localhost:" .. grpc_port .. "/testing.TestService/EmptyCall", "fail-early: 5", "", "### down", "GRPC localhost:1/a.B/C", "",
    "### proto", "GRPC localhost:" .. plain_port .. "/testing.TestService/EmptyCall" })
  T.at("### list") vim.cmd("normal! j") T.keys("<CR>")
  check(wait(function() return response():find("testing.TestService", 1, true) end, 90000), "gRPC services" .. (asked and ", after a download" or ""), { response(), T.notes, asked })
  send("GRPC localhost:" .. grpc_port .. "/testing.TestService/UnaryCall", '"aGk="', "a gRPC call")
  check(bar():find("0 OK"), "with its status", bar())
  send("GRPC localhost:" .. grpc_port .. "/testing.TestService/StreamingOutputCall", "}\n{", "a gRPC stream")
  send("GRPC localhost:" .. grpc_port .. "/testing.TestService/EmptyCall", "Code: NotFound", "a gRPC error")
  check(bar():find("5 NotFound") and bar():find("DiagnosticError"), "is red", bar())
  send("GRPC localhost:1/", "Nothing answers there", "a server that is down")
  send("GRPC localhost:" .. plain_port, "no .proto files", "no reflection and no files")
  vim.fn.mkdir(T.root .. "/src/main/proto/x", "p")
  vim.fn.writefile({ 'syntax = "proto3";', "package testing;", "message Empty {}", "service TestService { rpc EmptyCall(Empty) returns (Empty); }" }, T.root .. "/src/main/proto/x/t.proto")
  send("GRPC localhost:" .. plain_port, "{}", "the project's .proto files")
  for _, one in ipairs(servers) do one:kill(9) end
end
T.keys(" jF")
check(#history.list(T.root) == 0, "forgetting deletes the history")
server:kill(9)
vim.cmd("silent! %bwipeout!")
T.done()
