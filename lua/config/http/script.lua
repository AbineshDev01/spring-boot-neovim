-- Runs the scripts of .http files (`client.test`, `client.global.set`, …) with
-- Node. They get JSON and return JSON: no files, no processes. The JavaScript
-- files they import are read here, before they run.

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
  if (input.files) {
    // as modules, see RUNNER: these can import and wait
    Object.assign(globalThis, { client, request, response, jsonPath, console });
    return {
      timers(set, clear) {
        globalThis.setTimeout = (fn, ms, ...args) => set(() => { fn(...args); }, Number(ms) || 0);
        globalThis.clearTimeout = id => { clear(Number(id) || 0); };
        globalThis.sleep = ms => new Promise(done => { set(() => { done(); }, Number(ms) || 0); });
      },
      failed(e) { if (e !== exit) out.error = String(e); },
      result: () => JSON.stringify(out),
    };
  }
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
  const vm = require('node:vm');
  const context = vm.createContext(Object.create(null));
  context.INPUT = JSON.stringify(data);
  const answer = vm.runInContext(api, context, { timeout: 5000 });
  const write = text => process.stdout.write(text, () => process.exit());
  if (!data.files) return write(answer);
  answer.timers((fn, ms) => +setTimeout(fn, ms), id => clearTimeout(id));
  const modules = {};
  const make = (id, source) => modules[id] ??= new vm.SourceTextModule(source, { context, identifier: id });
  const link = (name, from) => {
    const path = (data.links[from.identifier] || {})[name];
    if (!path) throw new Error(`Cannot find ${name}: it must be a .js or .mjs file next to the one that imports it`);
    return make(path, data.files[path]);
  };
  (async () => {
    for (const [i, source] of data.scripts.entries()) {
      try {
        const script = make('script ' + (i + 1), source);
        await script.link(link);
        await script.evaluate({ timeout: 5000 });
      } catch (e) { answer.failed(e); break; }
    }
    write(answer.result());
  })();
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

-- Whether a script needs to run as a module.
local function is_module(source)
  return source:find("%f[%w]import%s*[%w{*\"']") ~= nil
    or source:find("%f[%w]await%f[%W]") ~= nil
    or source:find("%f[%w]setTimeout%f[%W]") ~= nil
end

-- Reads the files `source` imports, and those they import. `files` gets
-- [path] = source, `links` [importing module] = { [name] = path }.
local function read_imports(id, source, dir, files, links)
  links[id] = links[id] or vim.empty_dict()
  local found = {}
  for _, pattern in ipairs({ "%f[%w]from%s*[\"']([^\"'\n]+)[\"']", "%f[%w]import%s*[\"']([^\"'\n]+)[\"']" }) do
    for name in source:gmatch(pattern) do
      found[name] = true
    end
  end
  for name in pairs(found) do
    local base = vim.fs.normalize(vim.startswith(name, "/") and name or vim.fs.joinpath(dir, name))
    for _, path in ipairs({ base, base .. ".js", base .. ".mjs", base .. "/index.js" }) do
      local stat = path:find("%.m?js$") and vim.uv.fs_stat(path)
      if stat and stat.type == "file" then
        links[id][name] = path
        if not files[path] then
          files[path] = M.source({ path = path }, dir) or ""
          read_imports(path, files[path], vim.fs.dirname(path), files, links)
        end
        break
      end
    end
  end
end

local function object(values)
  return next(values) and values or vim.empty_dict()
end

--- Runs `sources`, which import relative to `data.dir`. data: { dir, globals, variables, environment, request, response }.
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
  if vim.iter(sources):any(is_module) then
    input.files, input.links = vim.empty_dict(), {}
    for i, source in ipairs(sources) do
      read_imports("script " .. i, source, data.dir, input.files, input.links)
    end
  end
  sandbox(function(switch)
    local cmd = { "node", "--no-warnings", "--experimental-vm-modules" }
    if switch ~= "" then
      table.insert(cmd, switch)
    end
    vim.list_extend(cmd, { "-e", RUNNER })
    vim.system(cmd, { 
      stdin = vim.json.encode({ API, input }),
      -- the environment may hold secrets
      clear_env = true,
      env = { PATH = vim.env.PATH, SystemRoot = vim.env.SystemRoot },
      timeout = 60000,
    }, vim.schedule_wrap(function(result)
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
