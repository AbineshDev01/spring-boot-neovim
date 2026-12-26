-- .http files against a small server; no language server needed.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local port = tonumber(vim.env.PROBE_PORT) + 1
local script = T.root .. "/server.py"
vim.fn.writefile(vim.split([[
import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def do(self):
        n = int(self.headers.get('Content-Length') or 0)
        body = self.rfile.read(n).decode('latin-1')
        out = json.dumps({"method": self.command, "path": self.path, "auth": self.headers.get('Authorization'), "type": self.headers.get('Content-Type'), "body": body}).encode()
        self.send_response(404 if 'missing' in self.path else 200)
        self.send_header('Content-Type', 'application/json'); self.send_header('Content-Length', str(len(out))); self.end_headers()
        self.wfile.write(out)
    do_GET = do_POST = do_PUT = do_DELETE = do
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
]], "\n"), script)
local server = vim.system({ "python3", script, tostring(port) })
T.settle(700)
local endpoints = require("config.http.endpoints")
local text = table.concat(endpoints.request({
  methods = { "PUT" }, path = "/users/{id}", basePath = "/api", handler = "UserController.update", secured = "x",
  parameters = { { ["in"] = "path", name = "id", example = "1", required = true }, { ["in"] = "query", name = "q", example = "a b", required = true }, { ["in"] = "query", name = "page", example = "0", required = false } },
  body = { contentType = "application/json", exampleText = '{\n  "name": "x"\n}' },
}), "\n")
check(text == '### UserController.update\n# optional: page=0\nPUT {{host}}/api/users/1?q=a%20b\nAuthorization: Bearer {{token}}\nContent-Type: application/json\n\n{\n  "name": "x"\n}', "a request is written", text)

vim.cmd("edit " .. T.root .. "/a.http")
vim.fn.writefile({ "< from file" }, T.root .. "/file.txt")
vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.list_extend(vim.split("@host = http://localhost:" .. port .. "\n\n" .. text, "\n"), {
  "", "### missing", "GET {{host}}/missing", "",
  "### upload", "POST {{host}}/up", "Content-Type: multipart/form-data; boundary=b", "", "--b", 'Content-Disposition: form-data; name="f"; filename="f"', "", "< ./file.txt", "--b--", "",
  "### remote", "DELETE https://prod.example.com/x", "",
  "### tricky", "POST {{host}}/t", "X-A: 1", "", '@/etc/hostname "q" \\n é',
}))
local buf = vim.api.nvim_get_current_buf()
local function response() local b = vim.fn.bufnr("http://response") return b ~= -1 and table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") or "" end
local function send(where, wanted)
  T.at(where)
  T.keys("<CR>")
  local ok = wait(function() return response():find(wanted, 1, true) end, 6000)
  check(ok, where .. " → " .. wanted, { response(), T.notes })
end
local secrets = 0
vim.fn.inputsecret = function() secrets = secrets + 1 return "s3cret" end
send("PUT {{host}}", '"auth": "Bearer s3cret"')
check(response():find('"path": "/api/users/1?q=a%20b"', 1, true) and response():find([[\"name\": \"x\"]], 1, true), "path and body arrive", response())
T.settle(400)
send("PUT {{host}}", '"method": "PUT"')
check(secrets == 1, "a token is asked once", secrets)
check(not table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false)):find("s3cret"), "and never written")
send("GET {{host}}/missing", '"path": "/missing"')
local win = vim.fn.bufwinid(vim.fn.bufnr("http://response"))
check(vim.wo[win].winbar:find("404 Not Found", 1, true), "the status is shown", vim.wo[win].winbar)
send("POST {{host}}/up", [[\r\n\r\n< from file\n\r\n--b--\r\n]])
send("POST {{host}}/t", [[@/etc/hostname \"q\" \\n]])
local confirmed
vim.fn.confirm = function(message) confirmed = message return 2 end
T.at("DELETE https") T.keys("<CR>") T.settle(200)
check(confirmed and confirmed:find("prod.example.com"), "changing a remote server asks first", confirmed)
server:kill(9)
T.settle(200)
send("GET {{host}}/missing", "Nothing answers there")

local notes, summary = require("config.http.sql").report({
  "2026 DEBUG 1 --- [exec-1] org.hibernate.SQL                        : select * from a", "x",
  "2026 DEBUG 1 --- [exec-1] org.hibernate.SQL : ", "    select", "        b", "Hibernate: select b", "Hibernate: select b",
})
check(summary == "4 SQL statements" and notes[2] == "! 3× select b", "repeated SQL is noticed", { notes, summary })
local json = require("config.http.json").format('{"b":[],"a":{ },"n":12345678901234567890,"s":"a\\"{,","l":[1,true]}')
check(table.concat(json, "\n") == '{\n  "b": [],\n  "a": {},\n  "n": 12345678901234567890,\n  "s": "a\\"{,",\n  "l": [\n    1,\n    true\n  ]\n}', "JSON keeps order and digits", json)
vim.cmd("silent! %bwipeout!")
T.done()
