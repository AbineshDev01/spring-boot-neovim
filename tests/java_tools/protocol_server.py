"""Plays an OAuth 2 server, a GraphQL server and a WebSocket server."""
import base64, hashlib, http.server, json, struct, sys, time, urllib.parse

codes, refreshed, polls, log = {}, [0], [0], []


class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, code, body, *headers):
        body = (body if isinstance(body, str) else json.dumps(body)).encode()
        self.send_response(code)
        for h in headers:
            self.send_header(*h)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def token(self, form):
        kind = form.get("grant_type", "")
        basic = self.headers.get("Authorization", "")
        log.append([kind, form, basic])
        if kind == "authorization_code":
            challenge, redirect = codes.pop(form["code"], (None, None))
            made = base64.urlsafe_b64encode(hashlib.sha256(form["code_verifier"].encode()).digest()).decode().rstrip("=")
            if made != challenge or redirect != form["redirect_uri"]:
                return self.reply(400, {"error": "invalid_grant"})
            return self.reply(200, {"access_token": "code-token", "id_token": "the-id", "refresh_token": "r1", "expires_in": 2})
        if kind == "refresh_token":
            refreshed[0] += 1
            return self.reply(200, {"access_token": "refreshed%d" % refreshed[0], "expires_in": 3600})
        if kind == "client_credentials":
            ok = basic == "Basic " + base64.b64encode(b"svc:p%2Fw").decode()
            return self.reply(200 if ok else 401, {"access_token": "svc-token"} if ok else {"error": "invalid_client"})
        if kind == "password":
            ok = form["password"] == "right"
            return self.reply(200 if ok else 400, {"access_token": "pw-" + form["username"]} if ok else {"error": "invalid_grant", "error_description": "Bad credentials"})
        if kind.endswith("device_code"):
            polls[0] += 1
            return self.reply(400, {"error": "authorization_pending"}) if polls[0] < 2 else self.reply(200, {"access_token": "device-token"})
        self.reply(400, {"error": "unsupported_grant_type"})

    def websocket(self):
        key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
        protocol = self.headers.get("Sec-WebSocket-Protocol")
        if protocol:
            self.send_header("Sec-WebSocket-Protocol", protocol)
        self.end_headers()

        def send(text):
            data = text.encode()
            self.wfile.write(bytes([0x81]) + (bytes([len(data)]) if len(data) < 126 else b"\x7e" + struct.pack(">H", len(data))) + data)
            self.wfile.flush()

        while True:
            first, second = self.rfile.read(2)
            size = second & 127
            if size == 126:
                size = struct.unpack(">H", self.rfile.read(2))[0]
            mask = self.rfile.read(4)
            data = bytes(b ^ mask[i % 4] for i, b in enumerate(self.rfile.read(size)))
            if first & 15 == 8:
                self.wfile.write(bytes([0x88, len(data)]) + data)
                self.close_connection = True
                return
            text = data.decode()
            if protocol:
                message = json.loads(text)
                if message["type"] == "connection_init":
                    send('{"type":"connection_ack"}')
                elif message["type"] == "subscribe":
                    send('{"type":"ping"}')
                    send(json.dumps({"id": "1", "type": "next", "payload": {"data": message["payload"]}}))
                    send('{"id":"1","type":"complete"}')
            else:
                send("echo %s auth=%s cookie=%s" % (text, self.headers.get("Authorization"), self.headers.get("Cookie")))

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        query = dict(urllib.parse.parse_qsl(url.query))
        if self.headers.get("Upgrade", "").lower() == "websocket":
            return self.websocket() if url.path == "/ws" else self.reply(403, "{}")
        if url.path == "/authorize":
            codes["c1"] = (query["code_challenge"], query["redirect_uri"])
            log.append(["authorize", query, ""])
            to = query["redirect_uri"] + "?" + urllib.parse.urlencode({"code": "c1", "state": query["state"]})
            return self.reply(302, "", ("Location", to))
        if url.path == "/log":
            return self.reply(200, log)
        if url.path == "/cookie":
            return self.reply(200, {}, ("Set-Cookie", "SID=s1; Path=/; HttpOnly"))
        self.reply(200, {"auth": self.headers.get("Authorization"), "path": self.path})

    def do_POST(self):
        text = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        if self.path == "/token":
            return self.token(dict(urllib.parse.parse_qsl(text)))
        if self.path == "/device":
            return self.reply(200, {"device_code": "d", "user_code": "AB-12", "verification_uri": "http://localhost/enter", "interval": 0.2})
        if self.path.startswith("/graphql"):
            got = json.loads(text)
            return self.reply(200, {"errors": [{"message": "no field x"}]} if "bad" in got["query"] else {"data": got})
        if self.path == "/login":
            return self.reply(200, {"token": "SECRET-TOKEN"})
        self.reply(200, {"body": text})

    def log_message(self, *a):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
