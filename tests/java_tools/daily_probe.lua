-- Other files, shared variables, uploads, silence, HTTP versions, script
-- functions, and the way to the controller.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local port = tostring(tonumber(vim.env.PROBE_PORT) + 8)
vim.fn.writefile(vim.split([[
import http.server, json, sys, time
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def do(self):
        body = self.rfile.read(int(self.headers.get('Content-Length') or 0)).decode('latin-1')
        if self.path == '/hang': time.sleep(20)
        out = json.dumps({"token": "tok-123456"} if self.path == '/login' else {"method": self.command, "path": self.path, "body": body, "headers": {k.lower(): v for k, v in self.headers.items()}, "version": self.request_version}).encode()
        self.send_response(500 if 'broken' in self.path else 200); self.send_header('Content-Length', str(len(out))); self.end_headers(); self.wfile.write(out)
    do_GET = do_POST = do_PURGE = do
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
]], "\n"), T.root .. "/server.py")
local server = vim.system({ "python3", T.root .. "/server.py", port })
T.settle(700)
local at_server = "http://localhost:" .. port
local buf
local function open(lines, name)
  vim.cmd("silent! edit! " .. T.root .. "/" .. (name or "q" .. vim.uv.hrtime()) .. ".http")
  buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
end
local function window() return vim.fn.bufwinid(vim.fn.bufnr("http://response")) end
local function response() local b = vim.fn.bufnr("http://response") return b ~= -1 and table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") or "" end
local function bar() return window() ~= -1 and vim.wo[window()].winbar or "" end
local function send(where, wanted, what)
  T.notes = {}
  T.at(where) T.keys("<CR>")
  check(wait(function() return response():find(wanted, 1, true) and not bar():find("sending") end, 6000), what, { response(), bar(), T.notes })
end
local function noted(where, wanted, what)
  T.notes = {}
  T.at(where) T.keys("<CR>")
  check(T.noted(wanted), what, T.notes)
end
local function mark(line)
  local m = vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_get_namespaces()["http-result"], { line - 1, 0 }, { line - 1, -1 }, { details = true })[1]
  return m and m[4].virt_text and m[4].virt_text[1][1] or ""
end

-- other files
vim.fn.mkdir(T.root .. "/sub/deep", "p")
vim.fn.writefile({ "file body" }, T.root .. "/sub/b.txt")
vim.fn.writefile({ "@host = " .. at_server, "@who = nobody", "### login", "POST {{host}}/login", "", "### greet", "POST {{host}}/greet/{{who}}", "", "< ./b.txt" }, T.root .. "/sub/a.http")
vim.fn.writefile({ "### ok", "GET " .. at_server .. "/1", "", "### bad", "GET " .. at_server .. "/broken" }, T.root .. "/sub/two.http")
vim.fn.writefile({ "run ./loop.http" }, T.root .. "/loop.http")
open({ "import sub/a.http", "@me = ann", "", "run #login", "run #greet (@who={{me}}, @x=1)", "", "###", "run sub/two.http", "", "### own", "GET " .. at_server .. "/own", "Authorization: Bearer {{token}}", "",
  "###", "run #own", "", "###", "run #nothing", "", "###", "run ./loop.http", "", "###", "run ./missing.http", "", "### custom", "PURGE " .. at_server .. "/cache", "", "###", "this is not a request" })
send("run #greet", '"path": "/greet/ann"', "run #name, with a value for it")
check(response():find("file body"), "files are read next to the file they are in", response())
send("run #login", "tok-123456", "run lines below each other are separate")
send("run #own", '"authorization": "Bearer tok-123456"', "a token from another file, own requests")
T.at("run sub/two.http") T.keys("<CR>")
check(wait(function() return mark(8):find("1 of 2 requests failed: bad", 1, true) end, 5000), "run file.http", mark(8))
noted("run #nothing", "No request is named nothing", "an unknown name")
noted("run ./loop.http", "run each other", "files that run each other")
noted("run ./missing.http", "Cannot read", "a missing file")
send("PURGE", '"method": "PURGE"', "own methods")
noted("this is not", "is not a request", "a line that is no request is not sent")

-- variables
vim.env.PROBE_API_KEY = "key-from-env"
vim.fn.writefile({ '{ "$shared": { "host": "' .. at_server .. '", "level": "shared" }, "dev": { "level": "dev" } }' }, T.root .. "/http-client.env.json")
vim.fn.writefile({ '{ "$shared": { "level": "private" } }' }, T.root .. "/http-client.private.env.json")
open({ "### a", "GET {{host}}/{{level}}/{{$env.PROBE_API_KEY}}", "", ">>! {{$projectRoot}}/sub/out.json", "", "### b", "GET https://remote.example.com/{{$env.PROBE_API_KEY}}", "", "### c", 'GET {{host}}/ü x/a|b?q="1"&l[]=2&k=%41' }, "env")
send("GET {{host}}/{{level}}", '"/private/key-from-env"', "$shared without an environment, and $env")
check(vim.uv.fs_stat(T.root .. "/sub/out.json"), "$projectRoot")
T.answers = { "dev" } T.keys(" jv")
send("GET {{host}}/{{level}}", '"/dev/key-from-env"', "the environment wins over $shared")
package.loaded["config.http.session"] = nil
check(require("config.http.session").env(T.root) == "dev", "the environment is known after a restart")
T.asked = {} T.answers = { "dev" }
check(not vim.tbl_contains(require("config.http.file").environments(T.root), "$shared"), "$shared is no environment")
local confirmed
vim.fn.confirm = function(m) confirmed = m return 2 end
T.at("GET https://remote") T.keys("<CR>") T.settle(200)
check(confirmed and confirmed:find("PROBE_API_KEY"), "values of the user's environment do not leave unasked", confirmed)
send('GET {{host}}/ü', '/%C3%BC%20x/a%7Cb?q=%221%22&l%5B%5D=2&k=%41', "addresses are encoded once")

-- silence and versions
open({ "### h", "# @timeout 400 ms", "GET " .. at_server .. "/hang", "", "### v", "GET " .. at_server .. "/v HTTP/1.0" })
send("GET " .. at_server .. "/hang", "Nothing arrived for 0.4 s", "@timeout ends silence")
send("GET " .. at_server .. "/v", '"version": "HTTP/1.0"', "the HTTP version is used")

-- certificates
local made = vim.system({ "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", T.root .. "/k.pem", "-out", T.root .. "/c.pem", "-days", "2", "-subj", "/CN=localhost" }):wait()
if made.code == 0 then
  local tls_port = tostring(tonumber(port) + 1)
  vim.fn.writefile({ "import http.server, ssl, sys", "class H(http.server.BaseHTTPRequestHandler):", "    def do_GET(self):", "        cn = dict(x[0] for x in self.connection.getpeercert()['subject'])['commonName'].encode()", "        self.send_response(200); self.end_headers(); self.wfile.write(b'client ' + cn)", "    def log_message(self, *a): pass",
    "s = http.server.HTTPServer(('127.0.0.1', int(sys.argv[1])), H)", "c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(sys.argv[2] + '/c.pem', sys.argv[2] + '/k.pem'); c.verify_mode = ssl.CERT_REQUIRED; c.load_verify_locations(sys.argv[2] + '/c.pem')", "s.socket = c.wrap_socket(s.socket, server_side=True); s.serve_forever()" }, T.root .. "/tls.py")
  local tls = vim.system({ "python3", T.root .. "/tls.py", tls_port, T.root })
  T.settle(700)
  vim.fn.writefile({ '{ "dev": { "SSLConfiguration": { "clientCertificate": "c.pem", "clientCertificateKey": { "path": "k.pem" } } } }' }, T.root .. "/http-client.private.env.json")
  open({ "GET https://localhost:" .. tls_port .. "/" }, "tls")
  send("GET https", "client localhost", "client certificates")
  tls:kill(9)
end

-- scripts
open({ "### s", "< {%", '  client.global.headers.set("X-All", "yes");', '  request.variables.set("sig", crypto.hmac.sha256().withTextSecret("k").updateWithText("a").updateWithText("b").digest().toHex());', "%}",
  "GET {{host}}/s?{{sig}}", "", "> {%",
  '  const u = new URL("http://h:1/p?a=1&b=x%20y"); u.searchParams.set("a", "2 3"); u.pathname = "/new";',
  '  client.log(btoa("hi"), atob("aGk="), crypto.md5().updateWithText("").digest().toHex(), String(u), u.searchParams.get("b"), new URLSearchParams({ q: "a&b" }).toString());',
  '  client.log("vars", client.variables.environment.get("host") !== null, client.variables.request.get("sig").length, crypto.randomUUID().length);',
  '  let got = "nothing"; for (const f of [crypto.md5, URL, btoa, u.searchParams.get]) try { got = typeof f.constructor("return process")(); } catch (e) { }',
  '  try { new URL("nope") } catch (e) { try { got += typeof e.constructor.constructor("return process")() } catch (x) { } }', '  client.log("evil " + got);', "%}", "", "### t", "GET {{host}}/t" }, "env")
local sum = vim.trim(vim.system({ "openssl", "dgst", "-sha256", "-hmac", "k" }, { stdin = "ab", text = true }):wait().stdout or ""):match("%x+$")
send("GET {{host}}/s", "?" .. sum, "crypto in scripts")
check(response():find("aGk= hi d41d8cd98f00b204e9800998ecf8427e http://h:1/new?a=2+3&b=x+y x y q=a%26b", 1, true), "btoa, atob, URL, URLSearchParams", response())
check(response():find("vars true 64 36", 1, true), "client.variables", response())
check(response():find("evil nothing", 1, true), "none of them opens the sandbox", response())
send("GET {{host}}/t", '"x-all": "yes"', "headers for all requests")
server:kill(9)

-- the controller
vim.fn.writefile(vim.split([[package shop;
import org.springframework.web.bind.annotation.*;
import org.springframework.web.multipart.MultipartFile;
@RestController
public class UploadController {
    @PostMapping("/files")
    public String upload(@RequestParam("doc") MultipartFile doc) { return doc.getName(); }
}]], "\n"), T.root .. "/src/main/java/shop/UploadController.java")
T.edit("src/main/java/shop/OrderController.java")
check(T.ready(), "the project is imported")
local endpoints
require("config.http.endpoints").all(0, function(list) endpoints = list end)
wait(function() return endpoints end, 15000)
local one = vim.iter(endpoints):find(function(e) return e.path:find("{") and e.methods[1] == "GET" end) or endpoints[1]
local real = one.path:gsub("{[^}]*}", "7")
local base = "http://localhost:" .. vim.env.PROBE_PORT
local wrong = one.path:match("^/[^/]+/[^/]+") or one.path
open({ "### good", one.methods[1] .. " " .. base .. real, "", "### none", "GET " .. base .. wrong .. "/a/b/c/d/e", "", "### method", "PATCH " .. base .. real, "", "### other", "GET " .. base .. "/actuator/health", "", "### away", "GET http://localhost:1" .. wrong .. "/a/b/c/d/e" }, "http/go")
local function hints() return vim.tbl_map(function(d) return d.lnum + 1 .. " " .. d.message end, vim.diagnostic.get(buf)) end
vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
check(wait(function() return #hints() == 2 end, 8000) and hints()[1]:find("^5 No controller") and hints()[2]:find("^8 .*not PATCH"), "requests nothing answers are marked, others are not", { hints(), real })
vim.api.nvim_win_set_cursor(0, { 2, 0 }) T.keys("gd")
check(wait(function() return vim.uri_from_bufnr(0) == one.location.uri end, 5000) and vim.api.nvim_win_get_cursor(0)[1] == one.location.range.start.line + 1, "gd goes to the method", { vim.api.nvim_buf_get_name(0), one.location })
T.edit("src/main/java/shop/UploadController.java")
T.at("public String upload")
T.answers = { T.root .. "/sub/b.txt" }
T.keys(" jh")
local function written() return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n") end
check(wait(function() return written():find("< " .. T.root .. "/sub/b.txt", 1, true) end, 8000) and written():find('name="doc"; filename="b.txt"\nContent-Type: text/plain', 1, true), "an upload asks for its file", written())
vim.cmd("silent! %bwipeout!")
T.done()
