-- Runs the scripts of .http files (`client.test`, `client.global.set`, …) with
-- Node. They get JSON and return JSON: no files, no processes. The JavaScript
-- files they import are read here, before they run.

local dynamic = require("config.http.dynamic")
local file = require("config.http.file")

local M = {}

-- Runs inside of a separate V8 context; INPUT is a JSON string.
local API = [=[
(function () {
  const input = JSON.parse(INPUT);
  // text in, text out: an object from outside would open the sandbox
  const bridge = BRIDGE;
  delete globalThis.BRIDGE;
  const ask = (name, ...args) => {
    const [ok, value] = JSON.parse(bridge(name, JSON.stringify(args)));
    if (!ok) throw new Error(value);
    return value;
  };
  const out = { globals: {}, cleared: [], variables: {}, tests: [], logs: [] };
  const text = v => typeof v === 'string' ? v : v instanceof Error ? String(v) : JSON.stringify(v);
  const globals = Object.assign({}, input.globals);
  const store = (from, changed, typed) => ({
    get: n => n in from ? from[n] : null,
    set: (n, v) => { from[n] = v; changed[n] = typed || typeof v === 'string' ? v : JSON.stringify(v); },
    isEmpty: () => Object.keys(from).length === 0,
    clear: n => { delete from[n]; delete changed[n]; out.cleared.push(n); },
    clearAll: () => { for (const n of Object.keys(from)) { delete from[n]; delete changed[n]; out.cleared.push(n); } },
  });
  const exit = { exit: true };
  const recode = (text, from, to) => ask('recode', String(text), from, to);
  const hasher = (algorithm, key) => {
    const parts = [];
    const add = encoding => text => { parts.push(recode(text, encoding, 'base64')); return self; };
    const self = {
      updateWithText: add('utf8'), updateWithHex: add('hex'), updateWithBase64: add('base64'),
      digest: () => {
        const sum = ask('hash', algorithm, key, parts);
        return { toHex: () => recode(sum, 'base64', 'hex'), toBase64: url => url ? recode(sum, 'base64', 'base64url') : sum };
      },
    };
    return self;
  };
  const crypto = { hmac: {}, randomUUID: () => ask('uuid') };
  for (const name of ['md5', 'sha1', 'sha256', 'sha384', 'sha512']) {
    crypto[name] = () => hasher(name, null);
    crypto.hmac[name] = () => ({
      withTextSecret: s => hasher(name, recode(s, 'utf8', 'base64')),
      withHexSecret: s => hasher(name, recode(s, 'hex', 'base64')),
      withBase64Secret: s => hasher(name, String(s)),
    });
  }
  class URLSearchParams {
    #list = []; #changed;
    constructor(from = '', changed) {
      if (typeof from === 'string') {
        const plain = s => decodeURIComponent(s.replace(/\+/g, ' '));
        for (const part of from.replace(/^\?/, '').split('&')) if (part) { const at = (part + '=').indexOf('='); this.#list.push([plain(part.slice(0, at)), plain(part.slice(at + 1))]); }
      } else for (const [n, v] of from[Symbol.iterator] ? from : Object.entries(from)) this.#list.push([String(n), String(v)]);
      this.#changed = changed || (() => {});
    }
    get(n) { const p = this.#list.find(p => p[0] === n); return p ? p[1] : null; }
    getAll(n) { return this.#list.filter(p => p[0] === n).map(p => p[1]); }
    has(n) { return this.#list.some(p => p[0] === n); }
    append(n, v) { this.#list.push([String(n), String(v)]); this.#changed(); }
    delete(n) { this.#list = this.#list.filter(p => p[0] !== n); this.#changed(); }
    set(n, v) {
      const at = this.#list.findIndex(p => p[0] === n);
      if (at < 0) return this.append(n, v);
      this.#list = this.#list.filter((p, i) => p[0] !== n || i === at); this.#list[at] = [n, String(v)]; this.#changed();
    }
    forEach(fn) { for (const [n, v] of this.#list) fn(v, n, this); }
    keys() { return this.#list.map(p => p[0]).values(); }
    values() { return this.#list.map(p => p[1]).values(); }
    entries() { return this.#list.map(p => [...p]).values(); }
    [Symbol.iterator]() { return this.entries(); }
    toString() { return this.#list.map(p => p.map(s => encodeURIComponent(s).replace(/%20/g, '+')).join('=')).join('&'); }
  }
  class URL {
    #parts; #params;
    constructor(href, base) { this.#take(ask('url', String(href), base === undefined ? null : String(base))); }
    #take(parts) { this.#parts = parts; this.#params = new URLSearchParams(parts.search, () => { this.#parts = ask('url', this.href, null, 'search', this.#params.toString()); }); }
    _get(name) { return this.#parts[name]; }
    _set(name, value) { this.#take(ask('url', this.href, null, name, String(value))); }
    get searchParams() { return this.#params; }
    toString() { return this.href; }
    toJSON() { return this.href; }
  }
  for (const name of ['href', 'protocol', 'username', 'password', 'host', 'hostname', 'port', 'pathname', 'search', 'hash', 'origin'])
    Object.defineProperty(URL.prototype, name, { get() { return this._get(name); }, set(v) { if (name !== 'origin') this._set(name, v); } });
  const allHeaders = Object.assign({}, input.headers);
  out.headers = allHeaders;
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
    variables: store(variables, out.variables, true),
    environment: { get: n => n in input.environment ? input.environment[n] : null },
  };
  client.global.headers = {
    set: (n, v) => { allHeaders[n] = String(v); },
    clear: n => { delete allHeaders[n]; },
    clearAll: () => { for (const n of Object.keys(allHeaders)) delete allHeaders[n]; },
  };
  client.variables = { global: client.global, request: request.variables, environment: request.environment, file: store(Object.assign({}, input.file), {}) };
  request.iteration = () => input.iteration;
  request.templateValue = i => input.templates[i] ?? null;
  const between = (low, high) => low + Math.random() * (high - low);
  const letters = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ';
  const some = from => (n = 10) => Array.from({ length: n }, () => from[Math.floor(between(0, from.length))]).join('');
  const $random = {
    integer: (low = 0, high = 1000) => Math.floor(between(low, high)), float: (low = 0, high = 1000) => between(low, high),
    alphabetic: some(letters), alphanumeric: some(letters + '0123456789_'), hexadecimal: some('0123456789abcdef'),
    get uuid() { return crypto.randomUUID(); },
  };
  // made-up names and the like come prepared: see `made_up`
  for (const [path, values] of Object.entries(input.random)) {
    const next = () => { values.push(values.shift()); return values[values.length - 1]; };
    const [, names, args] = /^([\w.]+)(\(.*)?$/.exec(path);
    const keys = names.split('.'), last = keys.pop();
    let at = $random;
    for (const key of keys) at = at[key] ??= {};
    if (args) {
      const known = at[last] ??= Object.assign((...a) => (known.of[JSON.stringify(a)] || (() => null))(), { of: {} });
      try { known.of[JSON.stringify(new Function('return [' + args.slice(1, -1) + ']')())] = next; } catch (e) { }
    } else if (!(last in at)) Object.defineProperty(at, last, { get: next });
  }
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
  Object.assign(globalThis, {
    client, request, response, jsonPath, console, crypto, URL, URLSearchParams,
    btoa: text => recode(text, 'latin1', 'base64'),
    atob: text => recode(text, 'base64', 'latin1'),
    $random, $env: input.env, get $uuid() { return crypto.randomUUID(); },
    $timestamp: Math.floor(Date.now() / 1000), $isoTimestamp: new Date().toISOString().replace(/\.\d+/, ''),
    $randomInt: $random.integer(0, 1001),
    structuredClone: value => JSON.parse(JSON.stringify(value)),
  });
  globalThis.window = globalThis;
  if (input.files) {
    // as modules, see RUNNER: these can import and wait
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
    try { new Function(source)(); }
    catch (e) { if (e !== exit) { out.error = String(e); } break; }
  }
  return JSON.stringify(out);
})()
]=]

local RUNNER = [=[
let input = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', d => input += d).on('end', () => {
  const [api, data] = JSON.parse(input);
  const vm = require('node:vm');
  const context = vm.createContext(Object.create(null));
  context.INPUT = JSON.stringify(data);
  const crypto = require('node:crypto');
  const PARTS = ['href', 'protocol', 'username', 'password', 'host', 'hostname', 'port', 'pathname', 'search', 'hash', 'origin'];
  const helpers = {
    recode: (text, from, to) => Buffer.from(text, from).toString(to),
    uuid: () => crypto.randomUUID(),
    hash: (algorithm, key, parts) => {
      const sum = key === null ? crypto.createHash(algorithm) : crypto.createHmac(algorithm, Buffer.from(key, 'base64'));
      for (const part of parts) sum.update(Buffer.from(part, 'base64'));
      return sum.digest('base64');
    },
    url: (href, base, name, value) => {
      const url = base === null ? new URL(href) : new URL(href, base);
      if (PARTS.includes(name)) url[name] = value;
      return Object.fromEntries(PARTS.map(p => [p, url[p]]));
    },
  };
  context.BRIDGE = (name, args) => {
    try { return JSON.stringify([true, helpers[name](...JSON.parse(args))]); }
    catch (e) { return JSON.stringify([false, String(e && e.message || e)]); }
  };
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
]=]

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

-- Values for the `$random.name.fullName` in `sources`, and those of the
-- `$env.NAME`: a script itself has no access to either.
local function made_up(sources)
  local random, env = {}, {}
  for _, source in pairs(sources) do
    for path, after in source:gmatch("%$random%.([%w.]+)()") do
      local arguments = source:match("^%([^()]*%)", after) or ""
      local values = {}
      for i = 1, 30 do
        values[i] = dynamic.value("$random." .. path .. arguments, "/", {})
      end
      if path:find("%.") and #values > 0 then
        random[path .. (arguments ~= "()" and arguments or "")] = values
      end
    end
    for name in source:gmatch("%$env%.([%a_][%w_]*)") do
      env[name] = vim.env[name]
    end
  end
  return random, env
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
    file = object(data.file or {}),
    headers = object(data.headers or {}),
    request = data.request,
    response = data.response,
  }
  if vim.iter(sources):any(is_module) then
    input.files, input.links = vim.empty_dict(), {}
    for i, source in ipairs(sources) do
      read_imports("script " .. i, source, data.dir, input.files, input.links)
    end
  end
  local random, env = made_up(vim.list_extend(vim.tbl_values(input.files or {}), sources))
  input.random, input.env = object(random), object(env)
  input.iteration, input.templates = data.iteration or 0, data.templates or {}
  require("config.http.session").script_env = vim.tbl_extend("force", require("config.http.session").script_env, env)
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
