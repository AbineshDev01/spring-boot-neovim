-- Security rules, and logging in with Basic, a token or a cookie.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
local security = require("config.http.security")
local chains = security.parse([[
class SecurityConfig {
  static final String[] OPEN = { "/docs/**", "/health" };
  @Bean SecurityFilterChain api(HttpSecurity http) throws Exception {
    // .requestMatchers("/api/**").permitAll()
    return http.securityMatcher(apiRequests())
      .authorizeHttpRequests(a -> a
        .requestMatchers(OPEN).permitAll()
        .requestMatchers("/api/auth/**").permitAll()
        .requestMatchers(HttpMethod.POST, "/api/documents").hasRole("ADMIN")
        .requestMatchers("/api/documents/{id}").permitAll()
        .anyRequest().authenticated())
      .csrf(AbstractHttpConfigurer::disable)
      .httpBasic(Customizer.withDefaults()).build();
  }
}]])
local function is(method, path, wanted) local got = security.decide(chains, method, path) check(got == wanted, method .. " " .. path .. " is " .. wanted, { got, chains }) end
is("GET", "/docs/a/b", "open") is("GET", "/api/auth/login", "open") is("POST", "/api/documents", "secured") is("GET", "/api/documents", "secured")
is("GET", "/api/documents/{id}", "open") is("GET", "/api/documents/{id}/x", "secured") is("GET", "/api/x", "secured")
check(security.header(chains, "GET", "/api/x") == "Authorization: Basic {{username}} {{password}}", "with Basic")
local jwt = security.parse('SecurityFilterChain a(HttpSecurity h) { h.authorizeHttpRequests(a -> a.requestMatchers(custom()).permitAll().anyRequest().authenticated()).httpBasic(b -> b.disable()).addFilterBefore(f, X.class); }')
check(security.header(jwt, "GET", "/x") == "# may need Authorization: Bearer {{token}}", "what is not understood is only a hint", { jwt, security.header(jwt, "GET", "/x") })
check(security.header({}, "GET", "/x") == nil and security.header({}, "GET", "/x", true):find("^Authorization: Bearer"), "without rules only annotations count")

local port = tostring(tonumber(vim.env.PROBE_PORT) + 2)
vim.fn.writefile(vim.split([[
import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def do(self):
        self.rfile.read(int(self.headers.get('Content-Length') or 0))
        login = 'login' in self.path
        out = json.dumps({"data": {"accessToken": "tok1", "userId": 7}} if login else {"auth": self.headers.get('Authorization'), "cookie": self.headers.get('Cookie')}).encode()
        self.send_response(200)
        if login: self.send_header('Set-Cookie', 'SID=abc; Path=/')
        self.send_header('Content-Length', str(len(out))); self.end_headers(); self.wfile.write(out)
    do_GET = do_POST = do
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
]], "\n"), T.root .. "/server.py")
local server = vim.system({ "python3", T.root .. "/server.py", port })
T.settle(700)
vim.cmd("edit " .. T.root .. "/a.http")
vim.api.nvim_buf_set_lines(0, 0, -1, false, {
  "@host = http://localhost:" .. port,
  "### login", "POST {{host}}/login", "", "{}", "",
  "### bearer", "GET {{host}}/bearer", "Authorization: Bearer {{token}}", "",
  "### basic", "GET {{host}}/basic", "Authorization: Basic {{username}} {{password}}", "",
  "### custom", "POST {{host}}/login?x", "", "{}", "", '> {% client.global.set("user", response.body.data["userId"]); %}', "",
  "### custom2", "GET {{host}}/u", "Authorization: X {{user}}",
})
local function response() local b = vim.fn.bufnr("http://response") return b ~= -1 and table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") or "" end
local function send(where, wanted) T.at(where) T.keys("<CR>") check(wait(function() return response():find(wanted, 1, true) end, 6000), where .. " → " .. wanted, { response(), T.notes }) end
send("POST {{host}}/login", "tok1")
send("GET {{host}}/bearer", '"Bearer tok1"')
check(response():find('"SID=abc"', 1, true), "the cookie is sent", response())
T.answers = { "ann" }
vim.fn.inputsecret = function() return 'p"w x' end
send("GET {{host}}/basic", vim.base64.encode('ann:p"w x'))
send("POST {{host}}/login?x", "userId")
send("GET {{host}}/u", '"X 7"')
require("config.http.actions").forget()
vim.fn.inputsecret = function() return "typed" end
send("GET {{host}}/bearer", '"Bearer typed"')
check(response():find('"cookie": null', 1, true), "forgetting drops the cookie", response())
server:kill(9)
vim.cmd("silent! %bwipeout!")
T.done()
