-- What IntelliJ's HTTP client does beyond sending one request.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local port = tostring(tonumber(vim.env.PROBE_PORT) + 3)
vim.fn.writefile(vim.split([[
import http.server, json, sys, time
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def send(self, code, body, *headers):
        body = body.encode(); self.send_response(code)
        for h in headers: self.send_header(*h)
        self.send_header('Content-Length', str(len(body))); self.end_headers()
        if self.command != 'HEAD': self.wfile.write(body)
    def do(self):
        got = self.rfile.read(int(self.headers.get('Content-Length') or 0)).decode()
        p = self.path
        if p == '/stream':
            self.send_response(200); self.send_header('Content-Type', 'text/event-stream'); self.send_header('Connection', 'close'); self.end_headers()
            for i in range(200):
                self.wfile.write(('data: part%d\n\n' % i).encode()); self.wfile.flush(); time.sleep(0.5)
        elif p == '/old': self.send(302, 'moved', ('Location', '/new?x=1'))
        elif p == '/keep': self.send(307, '', ('Location', 'echo'))
        elif p == '/loop': self.send(302, '', ('Location', '/loop'))
        elif p == '/away': self.send(302, '', ('Location', 'http://127.0.0.1:%s/echo' % sys.argv[1]))
        elif p == '/none': self.send(404, '{"error":"no"}', ('Content-Type', 'application/json'))
        else: self.send(200, json.dumps({'method': self.command, 'path': p, 'body': got, 'auth': self.headers.get('Authorization'), 'x': self.headers.get('X-Id'), 'items': [{'id': 5}, {'id': 6}]}), ('Content-Type', 'application/json'))
    do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = do
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
]], "\n"), T.root .. "/server.py")
local server = vim.system({ "python3", T.root .. "/server.py", port })
T.settle(700)
local buf
local function open(lines)
  vim.cmd("silent! edit! " .. T.root .. "/b" .. vim.uv.hrtime() .. ".http")
  buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.list_extend({ "@host = http://localhost:" .. port, "" }, lines))
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
end
local function window() return vim.fn.bufwinid(vim.fn.bufnr("http://response")) end
local function response() local b = vim.fn.bufnr("http://response") return b ~= -1 and table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") or "" end
local function bar() return window() ~= -1 and vim.wo[window()].winbar or "" end
local function done() return wait(function() return bar() ~= "" and not bar():find("sending") and not bar():find("receiving") end, 8000) end
local function send(where) T.at(where) T.keys("<CR>") T.settle(80) done() T.settle(50) end
local function marks(name)
  return vim.tbl_map(function(m) return m[4].sign_text and vim.trim(m[4].sign_text) or m[4].virt_text and m[4].virt_text[1][1] end,
    vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_get_namespaces()[name], 0, -1, { details = true }))
end

-- streams
open({ "### stream", "GET {{host}}/stream", "", "### new", "GET {{host}}/echo" })
check(#marks("http-run") == 2, "each request has an icon", marks("http-run"))
T.at("GET {{host}}/stream") T.keys("<CR>")
check(wait(function() return response():find("part1\n") end, 4000) and bar():find("receiving"), "a stream shows while it arrives", { response(), bar() })
vim.api.nvim_set_current_win(window()) T.keys("x")
check(wait(function() return bar():find("cancelled") end, 3000) and response():find("part1"), "x stops it and keeps what came", bar())
vim.api.nvim_set_current_win(vim.fn.bufwinid(buf))
T.at("GET {{host}}/stream") T.keys("<CR>") T.settle(900)
send("GET {{host}}/echo")
check(response():find('"path": "/echo"', 1, true), "a new request replaces a stream", { response(), bar() })
check(vim.deep_equal(marks("http-result")[1], "cancelled") and marks("http-result")[2]:find("✔ 200 OK"), "results stand next to the requests", marks("http-result"))

-- redirects and options
open({ "### a", "GET {{host}}/old", "", "### b", "# @no-redirect", "GET {{host}}/old", "", "### c", "POST {{host}}/keep", "", "hello", "",
  "### d", "GET {{host}}/loop", "", "### e", "GET {{host}}/away", "Authorization: Bearer s", "", "### f", "# @timeout 1", "GET {{host}}/stream", "", "### g", "HEAD {{host}}/echo" })
send("GET {{host}}/old")
check(response():find("/new?x=1", 1, true), "redirects are followed", response())
vim.api.nvim_win_set_cursor(0, { 8, 0 }) T.keys("<CR>") T.settle(100) done()
check(response():find("moved") and bar():find("302"), "unless @no-redirect", { response(), bar() })
send("POST {{host}}/keep")
check(response():find('"method": "POST"', 1, true) and response():find("hello"), "307 keeps method and body", response())
send("GET {{host}}/loop") check(response():find("Too many redirects"), "a loop ends", response())
send("GET {{host}}/away") check(response():find('"auth": null', 1, true), "another host does not get the token", response())
vim.api.nvim_win_set_cursor(0, { 24, 0 }) T.keys("<CR>") T.settle(2200)
check(response():find("part2") and bar():find("receiving"), "@timeout lets a stream go on", { response(), bar() })
send("HEAD {{host}}") check(bar():find("200 OK"), "HEAD", bar())

-- scripts
open({ "### pre", "< {%", '  request.variables.set("id", "x" + (40 + 2));', "%}", "POST {{host}}/echo", "X-Id: {{id}}", "", '{ "a": "{{$random.integer(5, 6)}}" }', "",
  "> {%", '  client.test("status", () => client.assert(response.status === 200, "bad"));', '  client.test("fails", function () { client.assert(response.body.items[0].id === 6, "id is " + response.body.items[0].id); });',
  '  client.global.set("second", jsonPath(response.body, "$.items[1].id"));', '  client.log("type", response.contentType.mimeType);', "%}", "",
  ">>! out/saved.json", "", "### use", "GET {{host}}/n/{{second}}", "",
  "### expected", "GET {{host}}/none", "", '> {% client.test("is missing", () => client.assert(response.status === 404)); %}', "",
  "### evil", "GET {{host}}/echo", "", '> {% client.log(typeof require, typeof process, typeof fetch, client.log.constructor("return typeof process")()); %}' })
send("POST {{host}}/echo")
local text = response()
check(text:find("✔ status", 1, true) and text:find("✘ fails: id is 5", 1, true) and text:find("type application/json", 1, true), "tests and logs", text)
check(text:find('"x": "x42"', 1, true) and text:find([[\"a\": \"5\"]], 1, true), "a script before the request, and random values", text)
check(not text:find("client.test", 1, true), "scripts are not part of the body")
check((T.read("out/saved.json") or ""):find('"items"'), "the body is saved")
check(bar():find("1 of 2 tests passed"), "the count is shown", bar())
send("GET {{host}}/n/{{second}}") check(response():find('"path": "/n/6"', 1, true), "a value goes to the next request", response())
T.at("### expected") vim.cmd("normal! j") T.keys("<CR>") T.settle(300) done()
check(marks("http-result")[3]:find("✔ 404"), "a test may expect a 404", marks("http-result"))
T.at("### evil") vim.cmd("normal! j") T.keys("<CR>") T.settle(300) done()
check(response():find("undefined undefined undefined undefined", 1, true), "scripts cannot reach the system", response())

-- all, history
T.notes = {} T.keys(" jA")
check(T.noted("1 of 4 requests failed: pre", 15000), "all requests run", T.notes)
T.answers = { "/n/6" } T.keys(" jH")
check(wait(function() return response():find('"path": "/n/6"', 1, true) end, 3000), "earlier responses can be seen", T.asked)

-- curl
local curl = require("config.http.curl")
local function parsed(command, wanted) local lines, why = curl.parse(command) check(lines and table.concat(lines, "\n") == wanted, "curl: " .. command:sub(1, 40):gsub("\n", " "), lines and table.concat(lines, "\n") or why) end
parsed([[curl -X POST 'https://a.b/c?d=1' \
  -H 'Content-Type: application/json' --compressed -sS -u me:pw \
  --data-raw $'{"x":"it\'s \u00e9"}']], '### /c\nPOST https://a.b/c?d=1\nContent-Type: application/json\nAuthorization: Basic me pw\n\n{"x":"it\'s é"}')
parsed([[curl localhost:8080/x -d a=1 -d "b=2"]], "### /x\nPOST http://localhost:8080/x\nContent-Type: application/x-www-form-urlencoded\n\na=1&b=2")
parsed([[curl -G http://h/q --data-urlencode "s=a b&c"]], "### /q\nGET http://h/q?s=a%20b%26c")
parsed([[curl -F "f=@/tmp/x.png;type=image/png" -F n=1 http://h/up]], '### /up\nPOST http://h/up\nContent-Type: multipart/form-data; boundary=boundary\n\n--boundary\nContent-Disposition: form-data; name="f"; filename="x.png"\n\n< /tmp/x.png\n--boundary\nContent-Disposition: form-data; name="n"\n\n1\n--boundary--')
check(curl.parse("wget x") == nil, "curl: others are refused")
local command = curl.command({ method = "POST", url = "http://localhost:" .. port .. "/echo", headers = { { "X-Id", "it's" } }, options = {} }, "a'b\nc")
local out = vim.system({ "sh", "-c", command }, { text = true }):wait().stdout
check(out:find([["body": "a'b\nc"]], 1, true) and out:find([["x": "it's"]], 1, true), "a copied command works in a shell", { command, out })

-- completion
local at = require("config.http.completion").at
local lines = { "### x", "", "Con", "", "{", "" }
check(at({ "### x", "PO" }, 2, "PO").kind == "method", "completes methods")
check(at({ "### x", "GET {{host}}/or" }, 2, "GET {{host}}/or").kind == "path", "endpoints")
check(at({ "GET x", "Con" }, 2, "Con").kind == "header" and vim.tbl_contains(at({ "GET x", "Accept: " }, 2, "Accept: ").values, "application/json"), "headers and values")
check(at({ "GET {{ho" }, 1, "GET {{ho").from == 6 and at({ "GET x", "", "{" }, 3, "{") == nil, "variables, and nothing in a body", at({ "GET {{ho" }, 1, "GET {{ho"))
local items
require("config.http.completion").new():get_completions({ bufnr = buf, cursor = { 1, 2 }, line = "{{" }, function(r) items = r.items end)
check(vim.iter(items):any(function(i) return i.label == "host" and i.textEdit.newText == "host}}" end), "with the names of this file", items)
server:kill(9)
vim.cmd("silent! %bwipeout!")
T.done()
