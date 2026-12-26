-- Runs the scripts of .http files (`client.test`, `client.global.set`, …) with
-- Node. They get JSON and return JSON: no files, no processes, no modules.

local file = require("config.http.file")

local M = {}

-- Runs inside of a separate V8 context; INPUT is a JSON string.
local API = [=[
(function () {
  const input = JSON.parse(INPUT);
  const out = { globals: {}, cleared: [], variables: {}, tests: [], logs: [] };
  const text = v => typeof v === 'string' ? v : v instanceof Error ? String(v) : JSON.stringify(v);
  const globals = Object.assign({}, input.globals);
  const store = (from, changed) => ({
    get: n => n in from ? from[n] : null,
    set: (n, v) => { from[n] = v; changed[n] = typeof v === 'string' ? v : JSON.stringify(v); },
    isEmpty: () => Object.keys(from).length === 0,
    clear: n => { delete from[n]; delete changed[n]; out.cleared.push(n); },
    clearAll: () => { for (const n of Object.keys(from)) { delete from[n]; delete changed[n]; out.cleared.push(n); } },
  });
  const exit = { exit: true };
  const client = {
    global: store(globals, out.globals),
    test(name, fn) {
      try { fn(); out.tests.push({ name: String(name), ok: true }); }
      catch (e) { if (e === exit) throw e; out.tests.push({ name: String(name), ok: false, message: String(e && e.message || e) }); }
    },
    assert(condition, message) { if (!condition) throw new Error(message || 'assertion failed'); },
    log: (...parts) => { out.logs.push(parts.map(text).join(' ')); },
    exit() { throw exit; },
  };
  const headers = list => ({
    valueOf: n => { const h = list.find(h => h[0].toLowerCase() === n.toLowerCase()); return h ? h[1] : null; },
    valuesOf: n => list.filter(h => h[0].toLowerCase() === n.toLowerCase()).map(h => h[1]),
    findByName: n => { const h = list.find(h => h[0].toLowerCase() === n.toLowerCase()); return h ? { name: h[0], value: () => h[1] } : null; },
  });
  const jsonPath = (value, path) => {
    let found = [value];
    for (const m of path.replace(/^\$/, '').matchAll(/\.\.([\w$-]+)|\.?\[\*\]|\.\*|\.([\w$-]+)|\[(\d+)\]|\[['"]([^'"]+)['"]\]/g)) {
      if (m[1]) {
        const deep = v => v && typeof v === 'object' ? (m[1] in v ? [v[m[1]]] : []).concat(...Object.values(v).map(deep)) : [];
        found = [].concat(...found.map(deep));
      } else if (/\*/.test(m[0])) found = [].concat(...found.map(v => v && typeof v === 'object' ? Object.values(v) : []));
      else { const k = m[2] ?? m[3] ?? m[4]; found = found.filter(v => v != null && Object(v)[k] !== undefined).map(v => v[k]); }
    }
    return /\*|\.\./.test(path) ? found : found.length ? found[0] : null;
  };
  const variables = Object.assign({}, input.variables);
  const request = {
    method: input.request.method,
    url: { getRaw: () => input.request.url, tryGetSubstituted: () => input.request.url },
    body: { getRaw: () => input.request.body, tryGetSubstituted: () => input.request.body },
    headers: { all: () => input.request.headers.map(h => ({ name: h[0], getRawValue: () => h[1] })), findByName: headers(input.request.headers).findByName },
    variables: store(variables, out.variables),
    environment: { get: n => n in input.environment ? input.environment[n] : null },
  };
  let response;
  if (input.response) {
    const type = headers(input.response.headers).valueOf('content-type') || '';
    let body = input.response.body;
    if (/json/.test(type) || /^\s*[\[{]/.test(body)) { try { body = JSON.parse(body); } catch (e) {} }
    response = {
      status: input.response.status, body, headers: headers(input.response.headers),
      contentType: { mimeType: type.split(';')[0].trim(), charset: (/charset=([\w-]+)/.exec(type) || [])[1] || '' },
    };
  }
  const console = { log: client.log, info: client.log, warn: client.log, error: client.log };
  for (const source of input.scripts) {
    try { new Function('client', 'request', 'response', 'jsonPath', 'console', source)(client, request, response, jsonPath, console); }
    catch (e) { if (e !== exit) { out.error = String(e); } break; }
  }
  return JSON.stringify(out);
})()
]=]

local RUNNER = [[
let input = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', d => input += d).on('end', () => {
  const [api, data] = JSON.parse(input);
  const context = Object.create(null);
  context.INPUT = JSON.stringify(data);
  process.stdout.write(require('node:vm').runInNewContext(api, context, { timeout: 5000 }));
});
]]

local flag -- node's switch for its sandbox, "" when it has none

local function sandbox(callback)
  if flag then
    return callback(flag)
  end
  vim.system({ "node", "--version" }, { text = true }, vim.schedule_wrap(function(result)
    local major, minor = (result.stdout or ""):match("v(%d+)%.(%d+)")
    major, minor = tonumber(major) or 0, tonumber(minor) or 0
    flag = (major > 23 or major == 23 and minor >= 5 or major == 22 and minor >= 13) and "--permission"
      or major >= 20 and "--experimental-permission"
      or ""
    callback(flag)
  end))
end

--- The source of a script: `text` between {% and %}, or the file it names.
--- nil and a message when it cannot be read.
function M.source(script, dir)
  if script.text then
    return script.text
  end
  local path = vim.startswith(script.path, "/") and script.path or vim.fs.joinpath(dir, script.path)
  local input = io.open(path, "rb")
  if not input then
    return nil, "Cannot read " .. path
  end
  local text = input:read("*a")
  input:close()
  return text
end

local function object(values)
  return next(values) and values or vim.empty_dict()
end

--- Runs `sources`. data: { globals, variables, environment, request, response }.
--- `callback(result)`: { globals, cleared, variables, tests, logs, error }.
function M.run(sources, data, callback)
  local empty = { globals = {}, cleared = {}, variables = {}, tests = {}, logs = {} }
  if vim.fn.executable("node") == 0 then
    -- the most common script works without
    if data.response then
      local ok, body = pcall(vim.json.decode, data.response.body, { luanil = { object = true, array = true } })
      empty.globals = ok and file.captures(table.concat(sources, "\n"), body) or {}
    end
    if not next(empty.globals) then
      empty.error = "Scripts in .http files need Node.js, which is not installed"
    end
    return callback(empty)
  end
  local input = {
    scripts = sources,
    globals = object(data.globals),
    variables = object(data.variables or {}),
    environment = object(data.environment or {}),
    request = data.request,
    response = data.response,
  }
  sandbox(function(switch)
    local cmd = { "node", "--no-warnings" }
    if switch ~= "" then
      table.insert(cmd, switch)
    end
    vim.list_extend(cmd, { "-e", RUNNER })
    vim.system(cmd, { stdin = vim.json.encode({ API, input }), env = { NODE_OPTIONS = "" } }, vim.schedule_wrap(function(result)
      local ok, answer = pcall(vim.json.decode, result.stdout or "", { luanil = { object = true, array = true } })
      if not ok or type(answer) ~= "table" then
        empty.error = "The script failed: " .. ((result.stderr or ""):match("[^\n]*Error[^\n]*") or "no answer")
        answer = empty
      end
      callback(answer)
    end))
  end)
end

return M
