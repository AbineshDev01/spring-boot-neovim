-- Talking to the java-analyzer LSP server for run configurations.

local M = {}

-- The Java project root of a buffer (or cwd). `bufnr` defaults to the
-- current buffer.
function M.project_root(bufnr)
  bufnr = bufnr or 0
  local root = require("config.java_root").find(bufnr) or vim.fs.root(bufnr, ".git")
  return root or vim.uv.cwd()
end

-- The java-analyzer client attached to `root` or a directory above it, if any.
function M.client(root)
  local clients = vim.lsp.get_clients({ name = "java_analyzer" })
  for _, client in ipairs(clients) do
    if client.root_dir == root then
      return client
    end
  end
  for _, client in ipairs(clients) do
    if client.root_dir and vim.fs.relpath(client.root_dir, root) then
      return client
    end
  end
  -- single attached client: good enough even if root matching fails
  if #clients == 1 then
    return clients[1]
  end
  return nil
end

-- Sends a request and calls `callback(err, result)`. Errors are shown to the
-- user before `callback(err)` is invoked. `root` overrides the project root
-- (needed when the current buffer is not in the project being asked about,
-- e.g. neotest's summary window).
function M.request(method, params, callback, root)
  root = root or M.project_root()
  local client = M.client(root)
  if not client then
    local msg = "java-analyzer is not attached to " .. root
    vim.notify(msg, vim.log.levels.ERROR)
    callback(msg, nil)
    return
  end
  local _, request_id = client.request(method, params, function(err, result)
    if err then
      vim.notify(string.format("%s failed: %s", method, err.message or vim.inspect(err)), vim.log.levels.ERROR)
    end
    callback(err, result)
  end)
  return request_id
end

-- Request from inside a coroutine; yields until the response arrives.
function M.await(method, params, root)
  local co = coroutine.running()
  if not co then
    error("spring_run: await must run inside a coroutine")
  end
  M.request(method, params, function(err, result)
    -- scheduled: without a client this callback fires before the yield below
    vim.schedule(function()
      local ok, problem = coroutine.resume(co, err, result)
      if not ok then
        error(debug.traceback(co, problem), 0) -- it would be lost otherwise
      end
    end)
  end, root)
  return coroutine.yield()
end

-- java-analyzer/springBootMainClasses. `callback(main_classes)`; empty table on
-- error. Each entry: { mainClass, module, file, range, mainMethod, line,
-- springBootApplication }.
function M.main_classes(callback)
  M.request("java-analyzer/springBootMainClasses", {}, function(err, result)
    local entries = (not err and result and result.mainClasses) or {}
    callback(entries)
  end)
end

-- java-analyzer/junitTests. `callback(classes)`; empty table on error. Each
-- entry: { class (binary name, nested via $), module, file, range, line,
-- methods = { { name, range, line } } }.
function M.tests(callback)
  M.request("java-analyzer/junitTests", {}, function(err, result)
    local entries = (not err and result and result.tests) or {}
    callback(entries)
  end)
end

-- java-analyzer/projectClasspath for the module containing `uri`.
-- `callback(info)`; nil on error. Fields used by the runner:
-- classPaths, outputDirs, sourceRoots, jdkHome, encoding, languageLevel.
-- `scope` is "runtime" (default) or "test".
function M.classpath(uri, callback, scope, root)
  M.request("java-analyzer/projectClasspath", { uri = uri, scope = scope or "runtime" }, function(err, result)
    if err or not result then
      callback(nil)
      return
    end
    callback(result)
  end, root)
end

return M
