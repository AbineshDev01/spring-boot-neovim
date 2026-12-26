-- WebSocket connections, held by Node: it has a client built in.

local exec = require("config.http.exec")

local M = {}

-- Reads a line with { url, headers, protocols, messages, quiet, graphql }, then
-- messages to send as JSON strings. Writes events as lines of JSON.
local RUNNER = [[
const say = (kind, text) => process.stdout.write(JSON.stringify([kind, text === undefined ? '' : String(text)]) + '\n');
const lines = require('node:readline').createInterface({ input: process.stdin });
let failed, socket, queue = [], got = 0, options, timer, opened = false;
const quiet = () => {
  clearTimeout(timer);
  if (options.quiet && !queue.length) timer = setTimeout(() => socket.close(1000), options.quiet);
};
const send = text => {
  // STOMP frames end with a zero byte, and with an empty line when they have no body
  socket.send(options.stomp ? text + (/\n\n/.test(text) ? '' : '\n\n') + '\0' : text);
  say('sent', text);
};
const next = () => {
  while (queue.length && got >= queue[0].wait) { got -= queue[0].wait; send(queue.shift().text); }
  quiet();
};
const start = () => {
  if (typeof WebSocket === 'undefined') { say('error', 'WebSockets need Node.js 22 or newer'); process.exit(); }
  try { socket = new WebSocket(options.url, { protocols: options.protocols, headers: options.headers }); }
  catch (e) { say('error', e.message); process.exit(); }
  socket.binaryType = 'arraybuffer';
  socket.onopen = () => { opened = true; say('open', socket.protocol); queue = options.messages; next(); };
  socket.onmessage = e => {
    if (typeof e.data !== 'string') { got++; say('got', '(binary, ' + e.data.byteLength + ' B)'); return next(); }
    if (options.graphql) {
      let type; try { type = JSON.parse(e.data).type; } catch (x) {}
      if (type === 'ping') return socket.send('{"type":"pong"}');
      say('got', e.data);
      if (type === 'complete' || type === 'error') return socket.close(1000);
    } else if (options.stomp) {
      if (!e.data.trim()) return; // a heartbeat
      say('got', e.data.replace(/\0\s*$/, ''));
    } else say('got', e.data);
    got++; next();
  };
  socket.onerror = e => { const c = e.error && (e.error.cause || e.error); const why = (c && (c.message || c.code)) || e.message;
    if (opened) return say('note', why || 'The connection failed');
    // Node does not say whether anything listens there
    const at = new URL(options.url), port = at.port || (at.protocol === 'wss:' ? 443 : 80);
    failed = new Promise(done => {
      const end = text => { say('error', text); done(); };
      const socket = require('node:net').connect({ port, host: at.hostname.replace(/^\[|\]$/g, ''), timeout: 2000 });
      socket.on('connect', () => { socket.destroy(); end(why || 'The server did not accept a WebSocket here. The path may be wrong, or it needs a login.'); });
      socket.on('error', e => end(e.code || e.message)).on('timeout', () => { socket.destroy(); end('ETIMEDOUT'); });
    }); };
  socket.onclose = async e => { await failed; say('close', e.code + (e.reason ? ' ' + e.reason : '')); setTimeout(() => process.exit(), 20); };
};
lines.on('line', line => {
  const value = JSON.parse(line);
  if (!options) { options = value; start(); }
  else if (opened && socket.readyState === 1) send(value);
}).on('close', () => {
  if (socket && socket.readyState < 2) socket.close(1000);
  setTimeout(() => process.exit(), 1000);
});
]]

local ARROW = { sent = "→", got = "←", note = "!", close = "closed" }

--- Like exec.run; `messages` as prepare.lua makes them. The response has a
--- function `send(text)` while the connection is open. Cancelling closes it.
function M.run(request, messages, on_part, on_done)
  local response = { headers = {}, body = "", redirects = {} }
  local started, lines, rest, scheduled, over = vim.uv.hrtime(), {}, "", false, false
  local headers, protocols = vim.empty_dict(), {}
  for _, pair in ipairs(request.headers) do
    local name = pair[1]:lower()
    if name == "sec-websocket-protocol" then
      protocols = vim.split(pair[2], "%s*,%s*")
    elseif name ~= "content-type" then
      headers[pair[1]] = pair[2]
    end
  end
  local cookies = not request.options["no-cookie-jar"] and exec.cookies_for(request.url)
  if cookies and not headers.Cookie then
    headers.Cookie = cookies
  end

  local function update()
    response.body = table.concat(lines, "\n")
    response.ms = (vim.uv.hrtime() - started) / 1e6
  end

  local function event(kind, text)
    if kind == "open" then
      response.status, response.reason = "101", "Switching Protocols"
    elseif kind == "error" then
      response.error = response.error or text
    else
      table.insert(lines, ("%s %s %s"):format(os.date("%H:%M:%S"), ARROW[kind], text))
    end
  end

  local env = { NODE_OPTIONS = "" }
  if exec.is_local(request.url) then
    env.NODE_TLS_REJECT_UNAUTHORIZED = "0" -- development certificates are self-signed
  end
  local ok, process = pcall(vim.system, { "node", "--no-warnings", "-e", RUNNER }, {
    stdin = true,
    env = env,
    stdout = vim.schedule_wrap(function(_, data)
      if not data then
        return
      end
      rest = rest .. data
      while true do
        local line, after = rest:match("^([^\n]*)\n(.*)$")
        if not line then
          break
        end
        rest = after
        local fine, value = pcall(vim.json.decode, line)
        if fine then
          event(value[1], value[2])
        end
      end
      if not scheduled then
        scheduled = true
        vim.defer_fn(function()
          scheduled = false
          if not over then
            update()
            on_part(response)
          end
        end, 80)
      end
    end),
  }, function(result)
    -- after the output, which is scheduled too
    vim.defer_fn(function()
      over, response.send = true, nil
      update()
      if response.error and response.error:find("ECONNREFUSED", 1, true) then
        response.code = 7 -- as curl says it
      end
      if not response.status and not response.error then
        response.error = vim.trim(result.stderr or "") ~= "" and vim.trim(result.stderr) or "Closed before it was open"
      end
      on_done(response)
    end, 10)
  end)
  if not ok then
    response.error = "WebSockets need Node.js 22 or newer, which is not installed"
    on_done(response)
    return function() end
  end
  process:write(vim.json.encode({
    url = request.url,
    headers = headers,
    protocols = protocols,
    messages = messages,
    quiet = request.batch and 1000 or 0,
    graphql = request.graphql or false,
    stomp = vim.iter(protocols):any(function(name)
      return name:lower():find("stomp", 1, true) ~= nil
    end),
  }) .. "\n")
  response.send = function(text)
    if not over then
      process:write(vim.json.encode(text) .. "\n")
    end
  end
  return function()
    if not over then
      process:write(nil)
    end
  end
end

return M
